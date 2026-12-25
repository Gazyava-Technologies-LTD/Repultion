import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';
import '../models.dart';

import 'discovery.dart';
import 'integrity.dart';
import 'transfer.dart' show createUpdateHttpClient;
import 'verification.dart';

String? _lookupEnvCaseInsensitive(Map<String, String> env, String key) {
  final exact = env[key];
  if (exact != null) return exact;
  final target = key.toLowerCase();
  for (final entry in env.entries) {
    if (entry.key.toLowerCase() == target) {
      return entry.value;
    }
  }
  return null;
}

String? _cleanAbsoluteDir(String? raw, p.Context pathContext) {
  if (raw == null) return null;
  var cleaned = raw.trim();
  if (cleaned.length >= 2 &&
      cleaned.startsWith('"') &&
      cleaned.endsWith('"')) {
    cleaned = cleaned.substring(1, cleaned.length - 1).trim();
  }
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    return null;
  }
  if (pathContext.style == p.Style.windows) {
    final isDriveOrUnc = RegExp(
      r'^(?:[a-zA-Z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+)',
    ).hasMatch(cleaned);
    if (!isDriveOrUnc) return null;
  }
  if (!pathContext.isAbsolute(cleaned)) {
    return null;
  }
  return pathContext.normalize(cleaned);
}

/// Builds deduplicated absolute candidate paths for `7z.exe` on Windows,
/// ignoring bare names, empty entries, `.`, and any relative paths.
List<String> windowsSevenZipCandidates({
  Map<String, String>? environment,
  p.Context? pathContext,
  String pathSeparator = ';',
}) {
  final env = environment ?? Platform.environment;
  final ctx = pathContext ?? p.windows;
  final candidates = <String>[];
  final seen = <String>{};

  void addCandidate(String? dirPath, [List<String> subSegments = const []]) {
    final absDir = _cleanAbsoluteDir(dirPath, ctx);
    if (absDir == null) return;
    final exePath = ctx.normalize(
      ctx.joinAll([absDir, ...subSegments, '7z.exe']),
    );
    final dedupeKey = ctx.style == p.Style.windows
        ? exePath.toLowerCase()
        : exePath;
    if (seen.add(dedupeKey)) {
      candidates.add(exePath);
    }
  }

  final programFiles = _lookupEnvCaseInsensitive(env, 'ProgramFiles');
  if (_cleanAbsoluteDir(programFiles, ctx) != null) {
    addCandidate(programFiles, const ['7-Zip']);
  } else if (ctx.style == p.Style.windows) {
    addCandidate(r'C:\Program Files', const ['7-Zip']);
  }

  addCandidate(_lookupEnvCaseInsensitive(env, 'ProgramW6432'), const ['7-Zip']);

  final programFilesX86 = _lookupEnvCaseInsensitive(env, 'ProgramFiles(x86)');
  if (_cleanAbsoluteDir(programFilesX86, ctx) != null) {
    addCandidate(programFilesX86, const ['7-Zip']);
  } else if (ctx.style == p.Style.windows) {
    addCandidate(r'C:\Program Files (x86)', const ['7-Zip']);
  }

  final localAppData = _lookupEnvCaseInsensitive(env, 'LOCALAPPDATA');
  addCandidate(localAppData, const ['Programs', '7-Zip']);
  addCandidate(localAppData, const ['Microsoft', 'WindowsApps']);

  final rawPath = _lookupEnvCaseInsensitive(env, 'PATH') ?? '';
  for (final entry in rawPath.split(pathSeparator)) {
    addCandidate(entry);
  }

  return candidates;
}

/// Finds a working `7z.exe` executable from explicit installation locations
/// and absolute `PATH` directories.
String? findSevenZipWindows({
  Map<String, String>? environment,
  p.Context? pathContext,
  String pathSeparator = ';',
  bool Function(String executablePath)? probeExecutable,
}) {
  final candidates = windowsSevenZipCandidates(
    environment: environment,
    pathContext: pathContext,
    pathSeparator: pathSeparator,
  );
  final probe = probeExecutable ?? _probeSevenZipExecutable;
  for (final cand in candidates) {
    try {
      if (probe(cand)) return cand;
    } catch (e) {
      reportCaughtError('UPDATE_TOOL_PROBE', e, null, 'DEBUG');
    }
  }
  return null;
}

bool _probeSevenZipExecutable(String executablePath) {
  final res = Process.runSync(executablePath, const ['--help']);
  return res.exitCode == 0;
}

/// Finds a working `7z` executable on Windows.
String? _findSevenZipWindows() => findSevenZipWindows();

const Duration kBackendLeftoverRetention = Duration(minutes: 60);

/// Removes stale `agy_ls_install_*` entries from [tempDir] and
/// `.agy-backend-*` staging entries from [managedRoot] older than [maxAge]
/// (defaults to 60 minutes), without following symlinks.
Future<void> sweepStaleBackendLeftovers({
  Directory? managedRoot,
  Directory? tempDir,
  DateTime? now,
  Duration maxAge = kBackendLeftoverRetention,
}) async {
  final cutoff = (now ?? DateTime.now()).subtract(maxAge);
  await _sweepPrefixedDir(
    tempDir ?? Directory.systemTemp,
    'agy_ls_install_',
    cutoff,
  );
  await _sweepPrefixedDir(
    managedRoot ?? managedBackendsRootDir(),
    '.agy-backend-',
    cutoff,
  );
}

Future<void> _sweepPrefixedDir(
  Directory root,
  String prefix,
  DateTime cutoff,
) async {
  try {
    final rootType = await FileSystemEntity.type(
      root.path,
      followLinks: false,
    );
    if (rootType != FileSystemEntityType.directory) return;
    await for (final entity in root.list(followLinks: false)) {
      if (!p.basename(entity.path).startsWith(prefix)) continue;
      if (entity is Link) continue;
      try {
        final entityType = await FileSystemEntity.type(
          entity.path,
          followLinks: false,
        );
        if (entityType != FileSystemEntityType.file &&
            entityType != FileSystemEntityType.directory) {
          continue;
        }
        final stat = await entity.stat();
        if (stat.modified.isAfter(cutoff)) continue;
        await entity.delete(recursive: true);
      } catch (e, st) {
        reportCaughtError('UPDATE_SWEEP_ITEM', e, st, 'DEBUG');
      }
    }
  } catch (e, st) {
    reportCaughtError('UPDATE_SWEEP', e, st, 'DEBUG');
  }
}

Future<void> _backendInstallCommit = Future.value();

Future<bool> _isVerifiedManagedBackendReady(
  Directory dir,
  File binary,
  SignatureCommandRunner runCommand,
) async {
  if (!await _checkManagedBackendReady(dir)) return false;
  try {
    await verifyInstalledLanguageServer(binary.path, runCommand: runCommand);
    return true;
  } on Exception {
    return false;
  } on StateError {
    return false;
  }
}

Future<bool> _checkManagedBackendReady(Directory dir) =>
    Isolate.run(() => isManagedBackendReady(dir));

Future<void> _checkInstallTargets(Directory destDir, List<String> names) =>
    Isolate.run(() => _assertNoSymlinkedInstallTargets(destDir, names));

typedef _PreparedBinary = ({
  String path,
  int size,
  int mode,
  DateTime modified,
  DateTime changed,
  String sha256,
});

Future<_PreparedBinary> _readPreparedBinary(Directory prepared, String name) async {
  final binary = File(p.join(prepared.path, name));
  final staging = prepared.parent;
  final targets = [name];
  if (FileSystemEntity.typeSync(staging.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw FileSystemException('Invalid backend staging directory', staging.path);
  }
  _assertNoSymlinkedInstallTargets(prepared, targets);
  final resolved = binary.resolveSymbolicLinksSync();
  final before = binary.statSync();
  final hash = await sha256File(binary);
  _assertNoSymlinkedInstallTargets(prepared, targets);
  final after = binary.statSync();
  if (FileSystemEntity.typeSync(staging.path, followLinks: false) !=
          FileSystemEntityType.directory ||
      !sameBackendPath(resolved, binary.resolveSymbolicLinksSync()) ||
      !sameBackendPath(
        resolved,
        p.join(staging.resolveSymbolicLinksSync(), p.basename(prepared.path), name),
      ) ||
      before.size != after.size ||
      before.mode != after.mode ||
      before.modified != after.modified ||
      before.changed != after.changed) {
    throw FileSystemException('Prepared language_server changed before publishing', binary.path);
  }
  return (
    path: resolved,
    size: after.size,
    mode: after.mode,
    modified: after.modified,
    changed: after.changed,
    sha256: hash,
  );
}

Future<_PreparedBinary> _snapshotPreparedBinary(Directory prepared, String name) =>
    Isolate.run(() => _readPreparedBinary(prepared, name));

Future<void> _publishPreparedBackend(
  Directory prepared,
  Directory destDir,
  String binName,
  Directory root,
  _ManagedBackendReinstall? reinstall,
  _PreparedBinary expected,
) => Isolate.run(() async {
  final actual = await _readPreparedBinary(prepared, binName);
  final sizeMarker = p.join(prepared.path, '.install-size');
  if (expected != actual ||
      FileSystemEntity.typeSync(sizeMarker, followLinks: false) !=
          FileSystemEntityType.file ||
      !isManagedBackendReady(prepared)) {
    throw FileSystemException('Prepared language_server changed before publishing', actual.path);
  }
  reinstall?.checkSync();
  commitPreparedBackend(
    prepared: prepared,
    destDir: destDir,
    binName: binName,
    backupParent: root,
  );
});

class _ManagedBackendReinstall {
  _ManagedBackendReinstall._(
    this.configuredRoot,
    this.root,
    this.version,
    this.requestedPath,
    this._directoryBefore,
    this._binaryBefore,
  );

  final Directory configuredRoot;
  final Directory root;
  final String version;
  final String requestedPath;
  final FileStat _directoryBefore;
  final FileStat _binaryBefore;

  Directory get _destination => Directory(p.join(root.path, version));

  static Future<_ManagedBackendReinstall> prepare(
    Directory configuredRoot,
    String version,
    String binaryPath,
  ) async {
    final expected = managedBackendBinaryPath(configuredRoot, version);
    if (expected == null || !sameBackendPath(expected, binaryPath)) {
      throw FileSystemException(
        'Reinstall requires a managed backend',
        binaryPath,
      );
    }
    final root = await Isolate.run(() => _resolveRootSync(configuredRoot));
    final resolvedBinary = managedBackendBinaryPath(root, version);
    if (resolvedBinary == null) {
      throw FileSystemException(
        'Cannot reinstall at the filesystem root',
        root.path,
      );
    }
    final reinstall = _ManagedBackendReinstall._(
      configuredRoot,
      root,
      version,
      binaryPath,
      await Directory(p.dirname(resolvedBinary)).stat(),
      await File(resolvedBinary).stat(),
    );
    await reinstall.check();
    return reinstall;
  }

  static Directory _resolveRootSync(Directory root) {
    if (FileSystemEntity.typeSync(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException(
        'Reinstall requires a regular managed directory',
        root.path,
      );
    }
    return Directory(root.resolveSymbolicLinksSync());
  }

  Future<void> check() => Isolate.run(checkSync);

  void checkSync() {
    final currentRoot = _resolveRootSync(configuredRoot);
    final destination = _destination;
    final binary = File(p.join(destination.path, languageServerBinaryName()));
    if (!sameBackendPath(currentRoot.path, root.path) ||
        !isManagedBackendReady(destination) ||
        !_sameFile(_directoryBefore, destination.statSync()) ||
        !_sameFile(_binaryBefore, binary.statSync())) {
      throw FileSystemException(
        'Managed installation changed before reinstall',
        requestedPath,
      );
    }
    _assertNoSymlinkedInstallTargets(root, const ['.agy-install.lock']);
  }

  static bool _sameFile(FileStat before, FileStat after) =>
      before.type == after.type &&
      before.size == after.size &&
      before.mode == after.mode &&
      before.modified == after.modified &&
      before.changed == after.changed;
}

/// Downloads the official Antigravity release archive for [release] and extracts
/// ONLY `language_server(.exe)` into AgyClient's managed backends directory,
/// without installing the Electron/React desktop application.
Future<String> installLanguageServerVersion(
  HubReleaseInfo release, {
  void Function(String stage, double? progress)? onProgress,
  Directory? managedRootOverride,
  Directory? tempDirOverride,
  DateTime? now,
  Duration Function()? elapsedOverride,
  String? reinstallBinaryPath,
  SignatureCommandRunner signatureCommandRunner = Process.run,
}) async {
  if (release.executionId.isEmpty) {
    throw StateError(
      'No direct package metadata available for v${release.version}. '
      'Refresh updates first or pick another version.',
    );
  }

  final packageUrl = hubPackageDownloadUrl(
    release.version,
    release.executionId,
  );
  final configuredRoot = managedRootOverride ?? managedBackendsRootDir();
  final reinstall = reinstallBinaryPath == null
      ? null
      : await _ManagedBackendReinstall.prepare(
          configuredRoot,
          release.version,
          reinstallBinaryPath,
        );
  final root = reinstall?.root ?? configuredRoot;
  final destDir = Directory(p.join(root.path, release.version));
  final binName = languageServerBinaryName();
  final finalBin = File(p.join(destDir.path, binName));
  final targetNames = <String>[binName, '.install-size', 'version.txt'];

  await _checkInstallTargets(destDir, targetNames);

  // An explicit reinstall always validates a fresh package.
  if (reinstall == null &&
      await _isVerifiedManagedBackendReady(
        destDir,
        finalBin,
        signatureCommandRunner,
      )) {
    return finalBin.path;
  }

  final sevenZip = Platform.isWindows
      ? await Isolate.run(_findSevenZipWindows)
      : null;
  if (Platform.isWindows && sevenZip == null) {
    throw StateError(
      '7-Zip (7z.exe) is required on Windows to extract language_server.exe without running the Electron installer. '
      'Install it via "winget install 7zip.7zip" and retry.',
    );
  }

  final installTempRoot = tempDirOverride ?? Directory.systemTemp;
  await sweepStaleBackendLeftovers(
    managedRoot: root,
    tempDir: installTempRoot,
    now: now,
  );
  final tmpDir = await installTempRoot.createTemp('agy_ls_install_');
  final uri = Uri.parse(packageUrl);
  final archiveName = p.basename(uri.path);
  final archiveFile = File(p.join(tmpDir.path, archiveName));

  final client = createUpdateHttpClient()
    ..autoUncompress = false
    ..connectionTimeout = const Duration(seconds: 20);
  Directory? staging;
  try {
    onProgress?.call(
      'Downloading Antigravity v${release.version} package…',
      0.0,
    );
    const idleTimeout = Duration(seconds: 30);
    const deadline = Duration(minutes: 15);
    final elapsed = Stopwatch()..start();
    final readElapsed = elapsedOverride ?? () => elapsed.elapsed;
    final req = await client.getUrl(uri).timeout(idleTimeout);
    req.headers.set(HttpHeaders.userAgentHeader, 'AgyClient');
    final resp = await req.close().timeout(idleTimeout);
    if (resp.statusCode != HttpStatus.ok) {
      throw HttpException(
        'Failed to download package (HTTP ${resp.statusCode})',
        uri: uri,
      );
    }

    final totalBytes = resp.contentLength;
    final expectedSize = release.packageSize;
    final expectedSha256 = release.packageSha256.trim().toLowerCase();
    if (expectedSha256.isNotEmpty && !isValidSha256Hex(expectedSha256)) {
      throw const FormatException('Invalid Antigravity package SHA-256 metadata');
    }
    if (expectedSize != null &&
        expectedSize > 0 &&
        totalBytes > 0 &&
        totalBytes != expectedSize) {
      throw FormatException(
        'Antigravity package size mismatch '
        '(expected $expectedSize bytes, server reported $totalBytes bytes)',
      );
    }
    var receivedBytes = 0;
    var lastProgressAt = readElapsed();
    int? lastProgressPercent = totalBytes > 0 ? 0 : null;
    final archive = await archiveFile.open(mode: FileMode.write);
    try {
      await for (final chunk in boundedResponse(
        resp,
        uri,
        maxInstallerBytes,
        elapsed,
        deadline,
        idleTimeout,
      )) {
        await archive.writeFrom(chunk);
        receivedBytes += chunk.length;
        final progressAt = readElapsed();
        if (totalBytes > 0) {
          final progress = (receivedBytes / totalBytes).clamp(0.0, 1.0);
          final percent = (progress * 100).floor();
          final isComplete = receivedBytes >= totalBytes;
          if (!isComplete &&
              (percent == lastProgressPercent ||
                  progressAt - lastProgressAt <
                      const Duration(milliseconds: 100))) {
            continue;
          }
          lastProgressAt = progressAt;
          lastProgressPercent = percent;
          final mbDone = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
          final mbTotal = (totalBytes / (1024 * 1024)).toStringAsFixed(1);
          onProgress?.call(
            'Downloading v${release.version} ($mbDone / $mbTotal MB)…',
            progress,
          );
        } else {
          if (progressAt - lastProgressAt < const Duration(milliseconds: 100)) {
            continue;
          }
          lastProgressAt = progressAt;
          final mbDone = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
          onProgress?.call(
            'Downloading v${release.version} ($mbDone MB)…',
            null,
          );
        }
      }
    } finally {
      await archive.close();
    }
    if (receivedBytes == 0 ||
        (totalBytes >= 0 && receivedBytes != totalBytes)) {
      throw const FormatException('Incomplete Antigravity package download');
    }
    if (expectedSize != null &&
        expectedSize > 0 &&
        receivedBytes != expectedSize) {
      throw FormatException(
        'Downloaded Antigravity package size mismatch '
        '(expected $expectedSize bytes, got $receivedBytes bytes)',
      );
    }
    if (expectedSha256.isNotEmpty) {
      onProgress?.call('Checking SHA-256 for v${release.version}…', null);
      final actualSha256 = await sha256FileInIsolate(archiveFile.path);
      if (actualSha256.toLowerCase() != expectedSha256) {
        throw FormatException(
          'Antigravity package SHA-256 mismatch '
          '(expected $expectedSha256, got $actualSha256)',
        );
      }
    }

    onProgress?.call('Extracting $binName only (skipping Electron app)…', null);
    if (reinstall == null) {
      await root.create(recursive: true);
    } else {
      await reinstall.check();
    }
    staging = await root.createTemp('.agy-backend-');
    final prepared = await Directory(p.join(staging.path, release.version))
        .create();

    if (sevenZip != null) {
      await _extractWindowsLanguageServer(
        sevenZip,
        archiveFile,
        tmpDir,
        prepared,
      );
    } else if (Platform.isLinux) {
      await _extractLinuxLanguageServer(archiveFile, tmpDir, prepared);
    } else if (Platform.isMacOS) {
      await _extractMacOsLanguageServer(archiveFile, tmpDir, prepared);
    } else {
      throw UnsupportedError('Unsupported platform for standalone extraction');
    }

    final expected = await _snapshotPreparedBinary(prepared, binName);
    await File(p.join(prepared.path, '.install-size'))
        .writeAsString('${expected.size}', flush: true);
    await File(p.join(prepared.path, 'version.txt'))
        .writeAsString(release.version, flush: true);

    // POSIX file locks are process-wide, so also serialize commits in this isolate.
    final previousCommit = _backendInstallCommit;
    final commitDone = Completer<void>();
    _backendInstallCommit = commitDone.future;
    await previousCommit;
    try {
      await reinstall?.check();
      final lock = await File(p.join(root.path, '.agy-install.lock'))
          .open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.blockingExclusive);
        await _checkInstallTargets(destDir, targetNames);
        if (reinstall == null && await _isVerifiedManagedBackendReady(
          destDir,
          finalBin,
          signatureCommandRunner,
        )) {
          return finalBin.path;
        }
        await verifyInstalledLanguageServer(
          expected.path,
          runCommand: signatureCommandRunner,
        );
        final formatCheckOnly = isLanguageServerFormatCheckOnly(
          operatingSystem: Platform.operatingSystem,
          hasPackageSha256: expectedSha256.isNotEmpty,
        );
        onProgress?.call(
          formatCheckOnly
              ? 'Publishing v${release.version} (format check only)…'
              : 'Publishing verified v${release.version}…',
          null,
        );
        await _publishPreparedBackend(
          prepared,
          destDir,
          binName,
          root,
          reinstall,
          expected,
        );
      } finally {
        await lock.close();
      }
    } finally {
      commitDone.complete();
    }
    return finalBin.path;
  } finally {
    client.close(force: true);
    try {
      await tmpDir.delete(recursive: true);
    } catch (e) {
      reportCaughtError('UPDATE_CLEANUP', e, null, 'DEBUG');
    }
    try {
      await staging?.delete(recursive: true);
    } catch (e) {
      reportCaughtError('UPDATE_CLEANUP', e, null, 'DEBUG');
    }
  }
}

void _assertNoSymlinkedInstallTargets(
  Directory destDir,
  List<String> targetNames,
) {
  if (FileSystemEntity.isLinkSync(destDir.path)) {
    throw FileSystemException(
      'Cannot replace a linked backend directory',
      destDir.path,
    );
  }
  final destType = FileSystemEntity.typeSync(destDir.path, followLinks: false);
  if (destType == FileSystemEntityType.notFound) return;
  if (destType != FileSystemEntityType.directory) {
    throw FileSystemException(
      'Backend destination path is not a directory',
      destDir.path,
    );
  }
  for (final name in targetNames) {
    final targetPath = p.join(destDir.path, name);
    if (FileSystemEntity.isLinkSync(targetPath)) {
      throw FileSystemException(
        'Cannot replace a linked backend file',
        targetPath,
      );
    }
    final entryType = FileSystemEntity.typeSync(
      targetPath,
      followLinks: false,
    );
    if (entryType != FileSystemEntityType.notFound &&
        entryType != FileSystemEntityType.file) {
      throw FileSystemException(
        'Backend target path is not a regular file',
        targetPath,
      );
    }
  }
}

void _moveFileSafe(File source, String destinationPath) {
  if (FileSystemEntity.isLinkSync(source.path)) {
    throw FileSystemException('Refusing to move symlinked file', source.path);
  }
  if (FileSystemEntity.isLinkSync(destinationPath)) {
    throw FileSystemException(
      'Cannot replace a linked backend file',
      destinationPath,
    );
  }
  try {
    source.renameSync(destinationPath);
  } on FileSystemException catch (error) {
    final exdevCode = Platform.isWindows ? 17 : 18;
    if (error.osError?.errorCode != exdevCode) rethrow;
    // Cross-volume fallback: stage inside destination directory, then rename atomically.
    final destDir = Directory(p.dirname(destinationPath));
    final tempDir = destDir.createTempSync('.agy-move-');
    try {
      final tempCopy = File(
        p.join(tempDir.path, p.basename(destinationPath)),
      );
      source.copySync(tempCopy.path);
      tempCopy.renameSync(destinationPath);
      try {
        source.deleteSync();
      } catch (e) {
        reportCaughtError('UPDATE_CLEANUP', e, null, 'DEBUG');
      }
    } finally {
      try {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      } catch (e) {
        reportCaughtError('UPDATE_CLEANUP', e, null, 'DEBUG');
      }
    }
  }
}

/// Atomically installs or repairs a staged backend directory into [destDir],
/// refusing symlinks and rolling back backed-up targets if any move fails.
void commitPreparedBackend({
  required Directory prepared,
  required Directory destDir,
  required String binName,
  Directory? backupParent,
  void Function(File source, String destinationPath)? moveFile,
}) {
  final targetNames = <String>[binName, '.install-size', 'version.txt'];
  _assertNoSymlinkedInstallTargets(destDir, targetNames);
  for (final name in targetNames) {
    final srcPath = p.join(prepared.path, name);
    if (FileSystemEntity.isLinkSync(srcPath) ||
        FileSystemEntity.typeSync(srcPath, followLinks: false) !=
            FileSystemEntityType.file) {
      throw FileSystemException('Missing staged backend file', srcPath);
    }
  }

  final destType = FileSystemEntity.typeSync(destDir.path, followLinks: false);
  if (destType == FileSystemEntityType.notFound) {
    prepared.renameSync(destDir.path);
    return;
  }

  // Repair old partial installs while keeping unrelated files in place.
  final move = moveFile ?? _moveFileSafe;
  final backupRoot = (backupParent ?? destDir.parent).createTempSync(
    '.agy-repair-backup-',
  );
  final backedUp = <String>[];
  final stagedIntoDest = <String>[];
  var canDeleteBackupRoot = false;

  try {
    // Phase 1: move existing target files into backupRoot before mutating destDir.
    for (final name in targetNames) {
      final destPath = p.join(destDir.path, name);
      if (FileSystemEntity.isLinkSync(destPath)) {
        throw FileSystemException(
          'Cannot replace a linked backend file',
          destPath,
        );
      }
      final entryType = FileSystemEntity.typeSync(
        destPath,
        followLinks: false,
      );
      if (entryType == FileSystemEntityType.notFound) continue;
      if (entryType != FileSystemEntityType.file) {
        throw FileSystemException(
          'Backend target path is not a regular file',
          destPath,
        );
      }
      move(File(destPath), p.join(backupRoot.path, name));
      backedUp.add(name);
    }

    // Phase 2: move prepared target files into destDir.
    for (final name in targetNames) {
      final destPath = p.join(destDir.path, name);
      if (FileSystemEntity.isLinkSync(destPath)) {
        throw FileSystemException(
          'Cannot replace a linked backend file',
          destPath,
        );
      }
      stagedIntoDest.add(name);
      move(File(p.join(prepared.path, name)), destPath);
    }
    canDeleteBackupRoot = true;
  } catch (error) {
    for (final name in stagedIntoDest.reversed) {
      final destPath = p.join(destDir.path, name);
      try {
        if (FileSystemEntity.typeSync(destPath, followLinks: false) ==
            FileSystemEntityType.file) {
          File(destPath).deleteSync();
        }
      } catch (e) {
        reportCaughtError('UPDATE_ROLLBACK', e);
      }
    }
    final restoreErrors = <Object>[];
    for (final name in backedUp.reversed) {
      final backupPath = p.join(backupRoot.path, name);
      final destPath = p.join(destDir.path, name);
      try {
        if (FileSystemEntity.typeSync(backupPath, followLinks: false) ==
            FileSystemEntityType.file) {
          move(File(backupPath), destPath);
        }
      } catch (restoreError) {
        restoreErrors.add(restoreError);
      }
    }
    if (restoreErrors.isEmpty) {
      canDeleteBackupRoot = true;
      rethrow;
    }
    throw StateError(
      'Backend repair failed ($error) and rollback could not restore all '
      'files (${restoreErrors.first}); backups retained at ${backupRoot.path}',
    );
  } finally {
    if (canDeleteBackupRoot) {
      try {
        if (backupRoot.existsSync()) {
          backupRoot.deleteSync(recursive: true);
        }
      } catch (e) {
        reportCaughtError('UPDATE_CLEANUP', e, null, 'DEBUG');
      }
    }
  }
}

Future<void> _extractWindowsLanguageServer(
  String sevenZip,
  File installerExe,
  Directory tmpDir,
  Directory destDir,
) async {
  final stage1 = await Directory(p.join(tmpDir.path, 'stage1')).create();
  // Step 1: Extract embedded .7z payload (e.g. $PLUGINSDIR/app-64.7z) or direct language_server.exe.
  final res1 = await Process.run(sevenZip, [
    'e',
    installerExe.path,
    '-o${stage1.path}',
    '*.7z',
    'language_server.exe',
    '-r',
    '-y',
  ]);
  if (res1.exitCode != 0 && res1.exitCode != 1) {
    throw StateError('7z failed to inspect installer: ${res1.stderr}');
  }

  final directBin = File(p.join(stage1.path, 'language_server.exe'));
  if (await FileSystemEntity.type(directBin.path, followLinks: false) ==
          FileSystemEntityType.file && await directBin.length() > 0) {
    await directBin.copy(p.join(destDir.path, 'language_server.exe'));
    return;
  }

  final payloadName = normalizedCpuArch() == 'arm64'
      ? 'app-arm64.7z'
      : 'app-64.7z';
  final payloads = await stage1
      .list(followLinks: false)
      .where((f) => f is File && f.path.toLowerCase().endsWith('.7z'))
      .toList();
  final payload =
      payloads
          .where((f) => p.basename(f.path).toLowerCase() == payloadName)
          .firstOrNull ??
      (payloads.length == 1 ? payloads.single : null);
  if (payload == null) {
    throw StateError('Installer did not contain a matching app .7z payload');
  }

  final res2 = await Process.run(sevenZip, [
    'e',
    payload.path,
    '-o${destDir.path}',
    'resources/bin/language_server.exe',
    '-y',
  ]);
  if (res2.exitCode != 0) {
    throw StateError(
      '7z failed to extract language_server.exe: ${res2.stderr}',
    );
  }
}

bool _isMacOsResourcesBinFile(Directory root, String filePath) {
  final relDir = p.dirname(
    p.relative(p.normalize(filePath), from: p.normalize(root.path)),
  );
  final parts = p.split(relDir);
  for (var i = 0; i + 1 < parts.length; i++) {
    if (parts[i] == 'Resources' && parts[i + 1] == 'bin') {
      return true;
    }
  }
  return false;
}

/// Finds a non-symlink `language_server` binary under [root] without following
/// directory or file symlinks (such as macOS DMG `Applications -> /Applications`).
File? findExtractedLanguageServer(
  Directory root, {
  bool macOsBundleLayout = false,
}) {
  for (final entity in root.listSync(recursive: true, followLinks: false)) {
    if (entity is Link || entity is! File) continue;
    if (FileSystemEntity.isLinkSync(entity.path)) continue;
    if (p.basename(entity.path) != 'language_server') continue;
    if (macOsBundleLayout && !_isMacOsResourcesBinFile(root, entity.path)) {
      continue;
    }
    return entity;
  }
  return null;
}

Future<void> _extractLinuxLanguageServer(
  File tarGzFile,
  Directory tmpDir,
  Directory destDir,
) async {
  final stage = await Directory(p.join(tmpDir.path, 'extract')).create();
  final res = await Process.run('tar', [
    '-xzf',
    tarGzFile.path,
    '-C',
    stage.path,
    '--wildcards',
    '*/resources/bin/language_server',
  ]);
  if (res.exitCode != 0) {
    throw StateError('tar failed to extract language_server: ${res.stderr}');
  }
  final found = await Isolate.run(() => findExtractedLanguageServer(stage));
  if (found == null) {
    throw StateError('language_server not found inside Linux archive');
  }
  final outPath = p.join(destDir.path, 'language_server');
  await found.copy(outPath);
  await _makeExecutable(outPath);
}

Future<void> _extractMacOsLanguageServer(
  File dmgFile,
  Directory tmpDir,
  Directory destDir,
) async {
  final mountPoint = await Directory(p.join(tmpDir.path, 'mnt')).create();
  final attach = await Process.run('hdiutil', [
    'attach',
    '-nobrowse',
    '-readonly',
    '-mountpoint',
    mountPoint.path,
    dmgFile.path,
  ]);
  if (attach.exitCode != 0) {
    throw StateError('hdiutil attach failed: ${attach.stderr}');
  }
  try {
    final found = await Isolate.run(() => findExtractedLanguageServer(
      mountPoint,
      macOsBundleLayout: true,
    ));
    if (found == null) {
      throw StateError('language_server not found inside macOS DMG');
    }
    final outPath = p.join(destDir.path, 'language_server');
    await found.copy(outPath);
    await _makeExecutable(outPath);
  } finally {
    try {
      await Process.run('hdiutil', [
        'detach',
        mountPoint.path,
        '-force',
        '-quiet',
      ]);
    } catch (e) {
      reportCaughtError('UPDATE_DMG', e, null, 'DEBUG');
    }
  }
}

Future<void> _makeExecutable(String path) async {
  final result = await Process.run('chmod', ['+x', path]);
  if (result.exitCode != 0) {
    throw FileSystemException(
      'Could not mark language_server executable',
      path,
    );
  }
}
