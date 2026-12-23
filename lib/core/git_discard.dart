import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'diag_reporter.dart';
import 'services/git_process.dart';

typedef FileLinker = void Function(File source, File destination);
typedef ChmodRunner = ProcessResult Function(String mode, String path);

@visibleForTesting
FileLinker? debugLinkFileExclusive;

@visibleForTesting
ChmodRunner? debugChmodRunner;

const leftoverReviewFileMinAge = Duration(minutes: 30);
const _skippedSweepDirs = {'.git', 'node_modules', '.dart_tool', 'build'};

final _leftoverReviewFilePattern = RegExp(
  r'^\.agy-review-(\d+)-[0-9a-f]+\.(?:original|tmp)$',
);

/// Runs file ops in a background isolate in production, or in-place when
/// test hooks are set so tests can intercept link/chmod calls.
Future<T> runDiscardFileOp<T>(FutureOr<T> Function() action) =>
    debugLinkFileExclusive != null || debugChmodRunner != null
    ? Future.sync(action)
    : Isolate.run(action);

bool tryPreserveFileModeSync(int mode, String path) {
  if (Platform.isWindows) return true;
  if (FileSystemEntity.typeSync(path, followLinks: false) !=
      FileSystemEntityType.file) {
    reportCaughtError(
      'FILE_MODE',
      'Skipped chmod for non-regular file: $path',
      null,
      'WARN',
    );
    return false;
  }
  final modeStr = (mode & 0x1ff).toRadixString(8);
  final override = debugChmodRunner;
  try {
    final result = override != null
        ? override(modeStr, path)
        : Process.runSync('chmod', [modeStr, '--', path]);
    if (result.exitCode != 0) {
      reportCaughtError(
        'FILE_MODE',
        'chmod $modeStr failed for $path (exit ${result.exitCode}): ${result.stderr}',
        null,
        'WARN',
      );
      return false;
    }
    return true;
  } on ProcessException catch (e) {
    reportCaughtError(
      'FILE_MODE',
      'chmod $modeStr failed for $path: $e',
      null,
      'WARN',
    );
    return false;
  } on FileSystemException catch (e) {
    reportCaughtError(
      'FILE_MODE',
      'chmod $modeStr failed for $path: $e',
      null,
      'WARN',
    );
    return false;
  }
}

bool isHardLinkUnsupportedError(FileSystemException error) {
  final code = error.osError?.errorCode;
  if (code == null) return false;
  if (Platform.isWindows) {
    return code == 1 || // ERROR_INVALID_FUNCTION
        code == 5 || // ERROR_ACCESS_DENIED
        code == 17 || // ERROR_NOT_SAME_DEVICE
        code == 50; // ERROR_NOT_SUPPORTED
  }
  if (Platform.isMacOS || Platform.isIOS) {
    return code == 1 || // EPERM
        code == 18 || // EXDEV
        code == 45 || // ENOTSUP
        code == 102; // EOPNOTSUPP
  }
  return code == 1 || // EPERM
      code == 18 || // EXDEV
      code == 95; // ENOTSUP / EOPNOTSUPP
}

bool _isCrossDeviceError(FileSystemException error) {
  final code = error.osError?.errorCode;
  if (code == null) return false;
  return Platform.isWindows ? code == 17 : code == 18;
}

bool _isPidAliveBestEffort(int targetPid) {
  if (targetPid <= 0) return false;
  if (targetPid == pid) return true;
  if (Platform.isLinux) {
    final proc = Directory('/proc');
    if (proc.existsSync()) {
      return Directory('/proc/$targetPid').existsSync();
    }
  }
  return false;
}

int _callPosixLink(File source, File destination) => using((arena) {
  final lib = DynamicLibrary.process();
  final link = lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Utf8>),
        int Function(Pointer<Utf8>, Pointer<Utf8>)
      >('link');
  final errnoLocation = lib
      .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
        Platform.isMacOS || Platform.isIOS ? '__error' : '__errno_location',
      );
  final rc = link(
    source.path.toNativeUtf8(allocator: arena),
    destination.path.toNativeUtf8(allocator: arena),
  );
  return rc == 0 ? 0 : errnoLocation().value;
});

int _callWindowsLink(File source, File destination) => using((arena) {
  final kernel = DynamicLibrary.open('kernel32.dll');
  final link = kernel
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>),
        int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>)
      >('CreateHardLinkW');
  final getLastError = kernel.lookupFunction<Uint32 Function(), int Function()>(
    'GetLastError',
  );
  final ok = link(
    destination.path.toNativeUtf16(allocator: arena),
    source.path.toNativeUtf16(allocator: arena),
    nullptr,
  );
  return ok != 0 ? 0 : getLastError();
});

// A hard link pins the original file identity even if its name is reused.
// Publishing a link is also atomic and always fails if the destination exists.
// dart:io's rename can silently replace the destination on desktop systems.
void linkFileExclusive(File source, File destination) {
  final override = debugLinkFileExclusive;
  if (override != null) {
    override(source, destination);
    return;
  }
  final errCode = Platform.isWindows
      ? _callWindowsLink(source, destination)
      : _callPosixLink(source, destination);
  if (errCode != 0) {
    throw FileSystemException(
      'Cannot create an exclusive hard link',
      destination.path,
      OSError('link failed', errCode),
    );
  }
}

bool filesHaveIdenticalBytesSync(File a, File b) {
  if (FileSystemEntity.typeSync(a.path, followLinks: false) !=
          FileSystemEntityType.file ||
      FileSystemEntity.typeSync(b.path, followLinks: false) !=
          FileSystemEntityType.file) {
    return false;
  }
  final first = a.openSync();
  try {
    final second = b.openSync();
    try {
      final length = first.lengthSync();
      if (length != second.lengthSync()) return false;
      const chunkSize = 64 * 1024;
      var offset = 0;
      while (offset < length) {
        final remaining = length - offset;
        final toRead = remaining < chunkSize ? remaining : chunkSize;
        final left = first.readSync(toRead);
        final right = second.readSync(toRead);
        if (left.isEmpty || left.length != right.length) return false;
        for (var i = 0; i < left.length; i++) {
          if (left[i] != right[i]) return false;
        }
        offset += left.length;
      }
      return first.readByteSync() == -1 && second.readByteSync() == -1;
    } finally {
      second.closeSync();
    }
  } finally {
    first.closeSync();
  }
}

void copyFileExclusiveSync(
  File source,
  File destination, {
  bool preserveMode = true,
}) {
  final beforeSource = stampDiscardFile(source.path);
  if (beforeSource.type != FileSystemEntityType.file) {
    throw FileSystemException('Source is not a regular file', source.path);
  }
  destination.createSync(exclusive: true);
  try {
    if (FileSystemEntity.typeSync(destination.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException(
        'Destination is not a regular file',
        destination.path,
      );
    }
    final input = source.openSync();
    try {
      final output = destination.openSync(mode: FileMode.write);
      try {
        const chunkSize = 64 * 1024;
        while (true) {
          final chunk = input.readSync(chunkSize);
          if (chunk.isEmpty) break;
          output.writeFromSync(chunk);
        }
        output.flushSync();
      } finally {
        output.closeSync();
      }
    } finally {
      input.closeSync();
    }
    if (FileSystemEntity.typeSync(destination.path, followLinks: false) !=
            FileSystemEntityType.file ||
        !filesHaveIdenticalBytesSync(source, destination)) {
      throw StateError('Copied file verification failed: ${destination.path}');
    }
  } catch (_) {
    try {
      if (FileSystemEntity.typeSync(destination.path, followLinks: false) ==
          FileSystemEntityType.file) {
        destination.deleteSync();
      }
    } on PathNotFoundException {
      // ignore-silent-catch: destination disappeared during cleanup.
    } catch (cleanupError) {
      reportCaughtError('COPY_CLEANUP', cleanupError, null, 'WARN');
    }
    rethrow;
  }
  // Best-effort permission preservation runs after copy verification so
  // chmod failures on FAT/exFAT/SMB/CIFS never delete the copied file.
  if (preserveMode &&
      !Platform.isWindows &&
      FileSystemEntity.typeSync(destination.path, followLinks: false) ==
          FileSystemEntityType.file) {
    final sourceMode = beforeSource.mode & 0x1ff;
    final destMode = FileStat.statSync(destination.path).mode & 0x1ff;
    if (sourceMode != destMode) {
      tryPreserveFileModeSync(sourceMode, destination.path);
    }
  }
}

/// Pins [source] at [destination]. Returns true when pinned by a hard link,
/// or false when it fell back to a verified exclusive copy.
bool pinFileExclusiveSync(File source, File destination) {
  try {
    linkFileExclusive(source, destination);
    return true;
  } on FileSystemException catch (e) {
    if (!isHardLinkUnsupportedError(e)) rethrow;
    final before = stampDiscardFile(source.path);
    if (before.type != FileSystemEntityType.file) {
      throw StateError('Only regular files can be pinned');
    }
    try {
      copyFileExclusiveSync(source, destination, preserveMode: false);
      if (stampDiscardFile(source.path) != before) {
        try {
          if (FileSystemEntity.typeSync(destination.path, followLinks: false) ==
              FileSystemEntityType.file) {
            destination.deleteSync();
          }
        } on PathNotFoundException {
          // ignore-silent-catch: destination disappeared during cleanup.
        } catch (cleanupError) {
          reportCaughtError('COPY_CLEANUP', cleanupError, null, 'WARN');
        }
        throw StateError('File changed while creating a safe copy');
      }
      return false;
    } on FileSystemException catch (copyError) {
      throw FileSystemException(
        'Hard links are unsupported on this filesystem and safe copy fallback failed: ${copyError.message}',
        destination.path,
        copyError.osError ?? e.osError,
      );
    }
  }
}

/// Publishes [source] at [destination] without replacing existing entries.
void publishFileExclusiveSync(
  File source,
  File destination, {
  bool preserveMode = true,
}) {
  try {
    linkFileExclusive(source, destination);
    return;
  } on FileSystemException catch (e) {
    if (!isHardLinkUnsupportedError(e)) rethrow;
    try {
      copyFileExclusiveSync(source, destination, preserveMode: preserveMode);
    } on FileSystemException catch (copyError) {
      throw FileSystemException(
        'Hard links are unsupported on this filesystem and safe copy fallback failed: ${copyError.message}',
        destination.path,
        copyError.osError ?? e.osError,
      );
    }
  }
}

/// Removes stale `.agy-review-<pid>-<hex>.(original|tmp)` regular files under
/// [rootPath] without following symlinks inside the workspace tree. Skips
/// `.git`, `node_modules`, `.dart_tool`, `build`, files owned by this or live
/// processes (best-effort via `/proc` on Linux), and files newer than [minAge].
Future<int> sweepLeftoverReviewFiles(
  String rootPath, {
  Duration minAge = leftoverReviewFileMinAge,
}) async {
  final now = DateTime.now();
  final result = await Isolate.run(() {
    var deleted = 0;
    final errors = <String>[];
    final String resolvedRoot;
    try {
      resolvedRoot = p.normalize(
        Directory(rootPath).resolveSymbolicLinksSync(),
      );
    } on FileSystemException {
      return (deleted: 0, errors: errors);
    }
    if (FileSystemEntity.typeSync(resolvedRoot, followLinks: false) !=
        FileSystemEntityType.directory) {
      return (deleted: 0, errors: errors);
    }
    final pending = <Directory>[Directory(resolvedRoot)];
    while (pending.isNotEmpty) {
      final dir = pending.removeLast();
      final List<FileSystemEntity> entries;
      try {
        entries = dir.listSync(recursive: false, followLinks: false);
      } on PathNotFoundException {
        continue;
      } on FileSystemException catch (e) {
        errors.add('${dir.path}: $e');
        continue;
      }
      for (final entry in entries) {
        final FileSystemEntityType type;
        try {
          type = FileSystemEntity.typeSync(entry.path, followLinks: false);
        } on PathNotFoundException {
          continue;
        } on FileSystemException catch (e) {
          errors.add('${entry.path}: $e');
          continue;
        }
        if (type == FileSystemEntityType.link) continue;
        final name = p.basename(entry.path);
        if (type == FileSystemEntityType.directory) {
          if (_skippedSweepDirs.contains(name)) continue;
          pending.add(Directory(entry.path));
          continue;
        }
        final match = _leftoverReviewFilePattern.firstMatch(name);
        if (type != FileSystemEntityType.file || match == null) continue;
        final filePid = int.tryParse(match.group(1)!);
        if (filePid == null ||
            filePid == pid ||
            _isPidAliveBestEffort(filePid)) {
          continue;
        }
        try {
          final stat = FileStat.statSync(entry.path);
          if (stat.type != FileSystemEntityType.file ||
              now.difference(stat.modified) < minAge) {
            continue;
          }
          if (FileSystemEntity.typeSync(entry.path, followLinks: false) !=
              FileSystemEntityType.file) {
            continue;
          }
          File(entry.path).deleteSync();
          deleted++;
        } on PathNotFoundException {
          continue;
        } on FileSystemException catch (e) {
          errors.add('${entry.path}: $e');
        }
      }
    }
    return (deleted: deleted, errors: errors);
  });
  for (final error in result.errors) {
    reportCaughtError('REVIEW_SWEEP', error, null, 'DEBUG');
  }
  return result.deleted;
}

Future<FileSystemEntityType> _type(String path) =>
    FileSystemEntity.type(path, followLinks: false);

Future<void> _publishInBackground(File source, File destination) =>
    runDiscardFileOp(() => publishFileExclusiveSync(source, destination));

Future<({DiscardFileStamp pinned, bool hardLinked})> _pinDiscardFile(
  File target,
  File pin,
  DiscardFileStamp before,
) => runDiscardFileOp(() {
  if (stampDiscardFile(target.path) != before) {
    throw StateError('File changed during discard');
  }
  if (before.type != FileSystemEntityType.file) {
    return (pinned: before, hardLinked: true);
  }
  final hardLinked = pinFileExclusiveSync(target, pin);
  final pinned = stampDiscardFile(pin.path);
  if (hardLinked) {
    if (pinned.modified != before.modified ||
        pinned.size != before.size ||
        !FileSystemEntity.identicalSync(target.path, pin.path)) {
      throw StateError('File changed during discard');
    }
  } else if (stampDiscardFile(target.path) != before ||
      !filesHaveIdenticalBytesSync(target, pin)) {
    throw StateError('File changed during discard');
  }
  return (pinned: pinned, hardLinked: hardLinked);
});

Future<DiscardFileStamp> _readStamp(String path) =>
    runDiscardFileOp(() => stampDiscardFile(path));

typedef DiscardFileStamp = ({
  FileSystemEntityType type,
  DateTime changed,
  DateTime modified,
  int mode,
  int size,
  int? windowsChangeTime,
});

// The invocation-time stamp must precede the first yield to the editor.
DiscardFileStamp stampDiscardFile(String path) {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  final stat = FileStat.statSync(path);
  return (
    type: type,
    changed: stat.changed,
    modified: stat.modified,
    mode: stat.mode,
    size: stat.size,
    windowsChangeTime: Platform.isWindows && type == FileSystemEntityType.file
        ? _windowsChangeTime(path)
        : null,
  );
}

// Dart exposes creation time on Windows, which survives an in-place rewrite.
int _windowsChangeTime(String path) => using((arena) {
  final kernel = DynamicLibrary.open('kernel32.dll');
  final open = kernel.lookupFunction<
    IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
    int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
  >('CreateFileW');
  final info = kernel.lookupFunction<
    Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32),
    int Function(int, int, Pointer<Void>, int)
  >('GetFileInformationByHandleEx');
  final close = kernel.lookupFunction<Int32 Function(IntPtr), int Function(int)>(
    'CloseHandle',
  );
  final handle = open(
    path.toNativeUtf16(allocator: arena),
    0x80, // FILE_READ_ATTRIBUTES
    7, // Share read, write and delete.
    nullptr,
    3, // OPEN_EXISTING
    0x00200000, // FILE_FLAG_OPEN_REPARSE_POINT
    0,
  );
  if (handle == -1) throw FileSystemException('Cannot open file attributes', path);
  try {
    final basicInfo = arena<Int64>(5);
    if (info(handle, 0, basicInfo.cast(), 40) == 0) {
      throw FileSystemException('Cannot read file attributes', path);
    }
    return basicInfo[3]; // FILE_BASIC_INFO.ChangeTime
  } finally {
    close(handle);
  }
});

/// Git is only allowed to check out into a private, empty directory. Never
/// pass the working path to checkout or clean: both can remove whole trees.
Future<bool> discardGitFile({
  required String repo,
  required String relativePath,
  required FutureOr<bool> Function() canCommit,
  required Future<bool> Function()? confirmDelete,
  Future<bool> Function()? confirmDiscard,
  DiscardFileStamp? initialStamp,
  FutureOr<void> Function()? beforeIndexCheck,
  Map<String, String>? gitEnvironment,
}) async {
  final parts = p.split(relativePath);
  if (relativePath.isEmpty ||
      p.isAbsolute(relativePath) ||
      parts.contains('..') ||
      p.normalize(relativePath) == '.' ||
      parts.any((part) => part.toLowerCase() == '.git')) {
    throw ArgumentError('Expected a file inside the active workspace');
  }
  final relative = p.normalize(relativePath);
  final spec = p.posix.joinAll(p.split(relative));
  final target = File(p.join(repo, relative));
  Future<void> checkPath() async {
    if (await _type(repo) != FileSystemEntityType.directory) {
      throw StateError('Expected a regular workspace directory');
    }
    var parent = target.parent.path;
    while (!p.equals(parent, repo)) {
      if (!p.isWithin(repo, parent) ||
          await _type(parent) != FileSystemEntityType.directory) {
        throw StateError('Expected a directory inside the workspace');
      }
      parent = p.dirname(parent);
    }
  }

  Future<void> checkCommit() async {
    await checkPath();
    if (!await canCommit()) throw StateError('Workspace or editor changed');
  }

  final before = initialStamp ?? stampDiscardFile(target.path);
  await checkCommit();
  final type = before.type;
  final exists = type == FileSystemEntityType.file;
  if (!exists && type != FileSystemEntityType.notFound) {
    throw StateError('Only regular files can be discarded');
  }

  Future<String> git(List<String> args) async {
    final result = await runGitProcess(
      ['--literal-pathspecs', ...args],
      workingDirectory: repo,
      environment: gitEnvironment,
    );
    if (!result.ok) throw StateError(result.stderr.trim());
    return result.stdout;
  }

  // Keep temporary names outside the working tree during confirmation.
  final paths = const LineSplitter().convert(
    await git(['rev-parse', '--show-prefix', '--path-format=absolute', '--git-path', 'index']),
  );
  if (paths.length != 2 || !p.isAbsolute(paths.last)) {
    throw StateError('Cannot locate Git index');
  }
  final lock = File('${paths.last}.lock');
  final scratch = await lock.parent.createTemp('agy-discard-');
  final pin = File(p.join(scratch.path, 'original'));
  final backup = File(p.join(scratch.path, 'moved'));
  final stage = Directory(p.join(scratch.path, 'stage'));
  final restored = File(p.join(stage.path, paths.first, relative));

  Future<String> indexEntry() async {
    final entry = await git(['ls-files', '--stage', '-z', '--', spec]);
    if (entry.isEmpty) {
      final other = await git([
        'ls-files',
        '--others',
        '--exclude-standard',
        '-z',
        '--',
        spec,
      ]);
      if (!exists || other != '$spec\x00') {
        throw StateError('Not a single untracked file');
      }
    } else {
      final match = RegExp(r'^100(?:644|755) [0-9a-f]+ 0\t').firstMatch(entry);
      if (match == null || entry.substring(match.end) != '$spec\x00') {
        throw StateError('Expected one regular file at index stage 0');
      }
    }
    return entry;
  }

  var hardLinked = true;
  Future<void> checkIdentity(File file, DiscardFileStamp expectedStamp) async {
    if (hardLinked) {
      if (await _type(file.path) != FileSystemEntityType.file ||
          !await FileSystemEntity.identical(file.path, pin.path)) {
        throw StateError('File was replaced during discard');
      }
      return;
    }
    final valid = await runDiscardFileOp(
      () =>
          FileSystemEntity.typeSync(file.path, followLinks: false) ==
              FileSystemEntityType.file &&
          (stampDiscardFile(file.path) == expectedStamp) &&
          filesHaveIdenticalBytesSync(file, pin),
    );
    if (!valid) {
      throw StateError('File was replaced during discard');
    }
  }

  try {
    await checkCommit();
    final pinResult = await _pinDiscardFile(target, pin, before);
    final pinned = pinResult.pinned;
    hardLinked = pinResult.hardLinked;
    if (exists) {
      await checkIdentity(target, before);
    }
    // A hard link tracks identity but also sees writes to the same inode.
    // Without a hard link, hash the live target path directly.
    final hashArgs = [
      'hash-object',
      '--no-filters',
      '--',
      hardLinked ? pin.path : target.path,
    ];
    final digest = exists ? await git(hashArgs) : null;
    if (exists && await _readStamp(pin.path) != pinned) {
      throw StateError('File changed while discard was reading it');
    }
    if (exists && !hardLinked) {
      await checkIdentity(target, before);
    }
    if (beforeIndexCheck != null) await beforeIndexCheck();
    final entry = await indexEntry();
    final delete = entry.isEmpty;
    if (delete) {
      if (confirmDelete == null || !await confirmDelete()) {
        throw StateError('Deletion cancelled');
      }
    } else if (confirmDiscard != null && !await confirmDiscard()) {
      throw StateError('Discard cancelled');
    }

    // Serialize the final index check with git add, checkout, etc. Never
    // remove another Git process's lock if exclusive creation failed.
    await lock.create(exclusive: true);
    try {
      if (await indexEntry() != entry) throw StateError('Git index changed');
      if (!delete) {
        await stage.create();
        final prefix = stage.path.replaceAll(Platform.pathSeparator, '/');
        await git(['checkout-index', '--prefix=$prefix/', '--', spec]);
        if (await _type(restored.path) != FileSystemEntityType.file) {
          throw StateError('Git did not restore a regular file');
        }
      }
      if (exists && await git(hashArgs) != digest) {
        throw StateError('File contents changed during discard');
      }
      await checkCommit();
      if (exists) {
        await checkIdentity(target, before);
        if (!await canCommit()) throw StateError('Workspace or editor changed');
        try {
          await target.rename(backup.path);
        } on FileSystemException catch (e) {
          if (_isCrossDeviceError(e)) {
            throw FileSystemException(
              'Cannot move file across filesystems (e.g. --separate-git-dir): ${e.message}',
              target.path,
              e.osError,
            );
          }
          rethrow;
        }
      }
      try {
        DiscardFileStamp? movedStamp;
        if (exists) {
          if (hardLinked) {
            await checkIdentity(backup, before);
          } else if (await _type(backup.path) != FileSystemEntityType.file ||
              !await runDiscardFileOp(
                () => filesHaveIdenticalBytesSync(backup, pin),
              )) {
            throw StateError('File contents changed during discard');
          }
          movedStamp = await _readStamp(backup.path);
          if (await git(['hash-object', '--no-filters', '--', backup.path]) !=
              digest) {
            throw StateError('File contents changed during discard');
          }
        }
        await checkCommit();
        if (movedStamp != null) {
          await checkIdentity(backup, movedStamp);
          if (await _readStamp(backup.path) != movedStamp) {
            throw StateError('File changed during discard');
          }
        }
        if (!delete) await _publishInBackground(restored, target);
        if (delete && await _type(target.path) != FileSystemEntityType.notFound) {
          throw StateError('A file still exists at the requested path');
        }
      } catch (error) {
        if (exists) {
          try {
            await checkPath();
            await _publishInBackground(backup, target);
            await backup.delete();
          } catch (_) {
            throw StateError('$error. Original retained at ${backup.path}');
          }
        }
        rethrow;
      }
      if (exists) await backup.delete();
      return delete;
    } finally {
      await lock.delete();
    }
  } finally {
    // Never recursively delete a directory, even on failure. A backup left
    // after a concurrent write must remain recoverable.
    if (await pin.exists()) await pin.delete();
    if (await restored.exists()) await restored.delete();
    var dir = restored.parent;
    while (p.isWithin(scratch.path, dir.path)) {
      if (await dir.exists()) await dir.delete();
      dir = dir.parent;
    }
    if (await _type(backup.path) == FileSystemEntityType.notFound) {
      await scratch.delete();
    }
  }
}
