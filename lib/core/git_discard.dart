import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'services/git_process.dart';

// A hard link pins the original file identity even if its name is reused.
// Publishing a link is also atomic and always fails if the destination exists.
// dart:io's rename can silently replace the destination on desktop systems.
void linkFileExclusive(File source, File destination) {
  final ok = using((arena) {
    if (Platform.isWindows) {
      final link = DynamicLibrary.open('kernel32.dll')
          .lookupFunction<
            Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>),
            int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>)
          >('CreateHardLinkW');
      return link(
            destination.path.toNativeUtf16(allocator: arena),
            source.path.toNativeUtf16(allocator: arena),
            nullptr,
          ) !=
          0;
    }
    final link = DynamicLibrary.process()
        .lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Utf8>),
          int Function(Pointer<Utf8>, Pointer<Utf8>)
        >('link');
    return link(
          source.path.toNativeUtf8(allocator: arena),
          destination.path.toNativeUtf8(allocator: arena),
        ) ==
        0;
  });
  if (!ok) {
    throw FileSystemException(
      'Cannot create an exclusive hard link',
      destination.path,
    );
  }
}

Future<FileSystemEntityType> _type(String path) =>
    FileSystemEntity.type(path, followLinks: false);

Future<void> _linkInBackground(File source, File destination) =>
    Isolate.run(() => linkFileExclusive(source, destination));

Future<DiscardFileStamp> _pinDiscardFile(
  File target,
  File pin,
  DiscardFileStamp before,
) => Isolate.run(() {
  if (stampDiscardFile(target.path) != before) {
    throw StateError('File changed during discard');
  }
  if (before.type != FileSystemEntityType.file) return before;
  linkFileExclusive(target, pin);
  final pinned = stampDiscardFile(pin.path);
  if (pinned.modified != before.modified || pinned.size != before.size ||
      !FileSystemEntity.identicalSync(target.path, pin.path)) {
    throw StateError('File changed during discard');
  }
  return pinned;
});

Future<DiscardFileStamp> _readStamp(String path) =>
    Isolate.run(() => stampDiscardFile(path));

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

  Future<void> checkIdentity(File file) async {
    if (await _type(file.path) != FileSystemEntityType.file ||
        !await FileSystemEntity.identical(file.path, pin.path)) {
      throw StateError('File was replaced during discard');
    }
  }

  try {
    await checkCommit();
    final pinned = await _pinDiscardFile(target, pin, before);
    if (exists) {
      await checkIdentity(target);
    }
    // A hard link tracks identity but also sees writes to the same inode.
    final hashArgs = ['hash-object', '--no-filters', '--', pin.path];
    final digest = exists ? await git(hashArgs) : null;
    if (exists && await _readStamp(pin.path) != pinned) {
      throw StateError('File changed while discard was reading it');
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
        await checkIdentity(target);
        if (!await canCommit()) throw StateError('Workspace or editor changed');
        await target.rename(backup.path);
      }
      try {
        DiscardFileStamp? movedStamp;
        if (exists) {
          await checkIdentity(backup);
          movedStamp = await _readStamp(backup.path);
          if (await git(['hash-object', '--no-filters', '--', backup.path]) !=
              digest) {
            throw StateError('File contents changed during discard');
          }
        }
        await checkCommit();
        if (movedStamp != null) {
          await checkIdentity(backup);
          if (await _readStamp(backup.path) != movedStamp) {
            throw StateError('File changed during discard');
          }
        }
        if (!delete) await _linkInBackground(restored, target);
        if (delete && await _type(target.path) != FileSystemEntityType.notFound) {
          throw StateError('A file still exists at the requested path');
        }
      } catch (error) {
        if (exists) {
          try {
            await checkPath();
            await _linkInBackground(backup, target);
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
