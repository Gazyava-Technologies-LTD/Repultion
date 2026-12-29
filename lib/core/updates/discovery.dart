import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../diag_reporter.dart';
import '../models.dart';

import 'transfer.dart' show createUpdateHttpClient;
import 'version.dart';

/// Official machine-readable Antigravity releases feed documented in
/// https://antigravity.google/llms.txt (schema: /schemas/v1/releases.json).
const String kAntigravityReleasesApiUrl = 'https://antigravity.google/api/releases.json';

const String kAntigravityChangelogMdUrl = 'https://antigravity.google/docs/changelog.md';

const String kAntigravityHubUpdaterReleasesUrl =
    'https://antigravity-hub-auto-updater-974169037036.us-central1.run.app/releases';

const String kAntigravitySiteOrigin = 'https://antigravity.google';

const String kAntigravityStorageOrigin =
    'https://storage.googleapis.com/antigravity-public/antigravity-hub';

const int _maxAsarHeaderBytes = 16 * 1024 * 1024;

const int _maxPackageJsonBytes = 256 * 1024;

const int _maxUpdateMetadataBytes = 2 * 1024 * 1024;

const int maxInstallerBytes = 1024 * 1024 * 1024;

String antigravityDownloadUrlForPlatform() {
  if (Platform.isWindows) return '$kAntigravitySiteOrigin/download/?os=windows';
  if (Platform.isMacOS) return '$kAntigravitySiteOrigin/download/?os=mac';
  if (Platform.isLinux) return '$kAntigravitySiteOrigin/download/?os=linux';
  return '$kAntigravitySiteOrigin/download/';
}

/// Builds the official GCS download URL for a specific Antigravity 2.0 (`hub`)
/// release package on the current OS/architecture.
String hubPackageDownloadUrl(String version, String executionId) {
  if (!_releaseVersion.hasMatch(version) ||
      !_executionId.hasMatch(executionId)) {
    throw const FormatException(
      'Invalid Antigravity package version or execution ID',
    );
  }
  final base = '$kAntigravityStorageOrigin/$version-$executionId';
  final arch = normalizedCpuArch();
  if (Platform.isWindows) {
    if (arch == 'arm64') {
      final file = version == '2.0.0'
          ? 'Antigravity.exe'
          : 'Antigravity-arm64.exe';
      return '$base/windows-arm/$file';
    }
    final file = version == '2.0.0' ? 'Antigravity.exe' : 'Antigravity-x64.exe';
    return '$base/windows-x64/$file';
  }
  if (Platform.isMacOS) {
    final plat = arch == 'arm64' ? 'darwin-arm' : 'darwin-x64';
    return '$base/$plat/Antigravity.dmg';
  }
  final plat = arch == 'arm64' ? 'linux-arm' : 'linux-x64';
  return '$base/$plat/Antigravity.tar.gz';
}

final _releaseVersion = RegExp(
  r'^v?\d+(?:\.\d+)+(?:-[a-zA-Z0-9]+(?:[.-][a-zA-Z0-9]+)*)?$',
);

final _executionId = RegExp(r'^[a-zA-Z0-9_-]+$');

String normalizedCpuArch() => switch (Abi.current()) {
  Abi.windowsArm64 || Abi.macosArm64 || Abi.linuxArm64 => 'arm64',
  Abi.windowsX64 || Abi.macosX64 || Abi.linuxX64 => 'x64',
  _ => throw UnsupportedError(
    'Standalone Antigravity packages are unavailable for ${Abi.current()}',
  ),
};

String languageServerBinaryName() =>
    Platform.isWindows ? 'language_server.exe' : 'language_server';

bool hasOriginalLanguageServerName(String path) {
  final name = p.basename(path);
  return (Platform.isWindows ? name.toLowerCase() : name) ==
      languageServerBinaryName();
}

String? managedBackendBinaryPath(Directory root, String version) {
  final absoluteRoot = p.normalize(p.absolute(root.path));
  if (p.equals(absoluteRoot, p.rootPrefix(absoluteRoot)) ||
      !_releaseVersion.hasMatch(version)) {
    return null;
  }
  return p.join(absoluteRoot, version, languageServerBinaryName());
}

/// Extracts the managed backend semver if [binaryPath] points inside
/// `<managedRoot>/<version>/<binaryName>`, or returns `null` otherwise.
String? managedBackendVersionForPath(Directory managedRoot, String binaryPath) {
  final trimmed = binaryPath.trim();
  if (trimmed.isEmpty) return null;
  final rootPath = p.normalize(p.absolute(managedRoot.path));
  final normalized = p.normalize(p.absolute(trimmed));
  final binaryDir = p.dirname(normalized);
  if (!p.equals(p.dirname(binaryDir), rootPath)) return null;
  final version = p.basename(binaryDir);
  if (!_releaseVersion.hasMatch(version)) return null;
  final expected = managedBackendBinaryPath(managedRoot, version);
  return expected != null && sameBackendPath(expected, normalized)
      ? version
      : null;
}

class _BackendLockEntry {
  _BackendLockEntry(this.raf, this.heldMode, {this.gateRaf});

  RandomAccessFile raf;
  RandomAccessFile? gateRaf;
  FileLock heldMode;
  final Set<Object> sharedOwners = {};
  Object? exclusiveOwner;
}

/// Coordinates standalone managed backend version leases and exclusive
/// delete/install locks both across independent controllers in the same process
/// and across separate Repultion OS processes via `<managedRoot>/.leases/`.
///
/// Uses:
/// 1. A SINGLE process-wide [RandomAccessFile] per `(managedRoot, version)`
///    with owner reference counting so closing one owner's lease never drops
///    POSIX `fcntl` locks still held for another in-process owner.
/// 2. A two-lock gate protocol (`<version>.gate.lock` before `<version>.lock`)
///    so Windows `shared <-> exclusive` transitions (which require unlocking
///    before re-locking `<version>.lock`) never expose an unprotected gap to
///    other processes. If an external process bypasses the gate and forces a
///    transition conflict, the coordinator drops the in-memory lease rather
///    than reporting a phantom lock.
class BackendVersionLockCoordinator {
  static final Map<String, _BackendLockEntry> _entries = {};

  /// Test-only hook invoked on Windows right after unlocking `<version>.lock`
  /// and before re-locking it during an upgrade/downgrade transition (while
  /// `<version>.gate.lock` is held exclusively).
  @visibleForTesting
  static void Function()? debugOnLockTransitionGap;

  static String _key(Directory managedRoot, String version) {
    final rootPath = p.normalize(p.absolute(managedRoot.path));
    final normalizedRoot = Platform.isWindows || Platform.isMacOS
        ? rootPath.toLowerCase()
        : rootPath;
    return '$normalizedRoot\x00${version.trim()}';
  }

  static File _lockFile(Directory managedRoot, String version) => File(
    p.join(
      p.normalize(p.absolute(managedRoot.path)),
      '.leases',
      '${version.trim()}.lock',
    ),
  );

  static File _gateFile(Directory managedRoot, String version) => File(
    p.join(
      p.normalize(p.absolute(managedRoot.path)),
      '.leases',
      '${version.trim()}.gate.lock',
    ),
  );

  static void _releaseRaf(RandomAccessFile? raf) {
    if (raf == null) return;
    try {
      raf.unlockSync();
    } on FileSystemException {
      // ignore-silent-catch: unlock on close fallback.
    }
    try {
      raf.closeSync();
    } on FileSystemException {
      // ignore-silent-catch: best-effort handle cleanup.
    }
  }

  static void _closeEntry(String key, _BackendLockEntry entry) {
    _entries.remove(key);
    entry.sharedOwners.clear();
    entry.exclusiveOwner = null;
    _releaseRaf(entry.raf);
    _releaseRaf(entry.gateRaf);
    entry.gateRaf = null;
  }

  static RandomAccessFile? _tryLockFile(File file, FileLock mode) {
    RandomAccessFile? raf;
    try {
      file.parent.createSync(recursive: true);
      raf = file.openSync(mode: FileMode.append);
      raf.lockSync(mode);
      return raf;
    } on FileSystemException {
      try {
        raf?.closeSync();
      } on FileSystemException {
        // ignore-silent-catch: lock acquisition already failed.
      }
      return null;
    }
  }

  /// Returns `true` if [owner] currently holds an active in-process shared
  /// lease backed by a live OS lock for `(managedRoot, version)`.
  static bool hasInProcessSharedLease(
    Directory managedRoot,
    String version,
    Object owner,
  ) {
    final trimmed = version.trim();
    if (!_releaseVersion.hasMatch(trimmed)) return false;
    final entry = _entries[_key(managedRoot, trimmed)];
    return entry != null && entry.sharedOwners.contains(owner);
  }

  /// Acquires a shared lease on [version] for [owner]. Returns `false` when
  /// another controller or OS process currently holds an exclusive delete or
  /// install lock (or is in a gated transition).
  static bool tryAcquireSharedLease(
    Directory managedRoot,
    String version,
    Object owner,
  ) {
    final trimmed = version.trim();
    if (!_releaseVersion.hasMatch(trimmed)) return false;
    final key = _key(managedRoot, trimmed);
    final existing = _entries[key];
    if (existing != null) {
      if (existing.exclusiveOwner != null &&
          !identical(existing.exclusiveOwner, owner)) {
        return false;
      }
      existing.sharedOwners.add(owner);
      return true;
    }
    // Acquire short-lived shared gate lock so we cannot race with another
    // process's exclusive mutation or Windows upgrade/downgrade transition.
    final gateRaf = _tryLockFile(_gateFile(managedRoot, trimmed), FileLock.shared);
    if (gateRaf == null) return false;
    RandomAccessFile? raf;
    try {
      raf = _tryLockFile(_lockFile(managedRoot, trimmed), FileLock.shared);
    } finally {
      _releaseRaf(gateRaf);
    }
    if (raf == null) return false;
    final entry = _BackendLockEntry(raf, FileLock.shared);
    entry.sharedOwners.add(owner);
    _entries[key] = entry;
    return true;
  }

  /// Releases a previously acquired shared lease for [owner]. Keeps the OS lock
  /// open until the last in-process shared/exclusive owner releases it.
  static void releaseSharedLease(
    Directory managedRoot,
    String version,
    Object owner,
  ) {
    final key = _key(managedRoot, version);
    final entry = _entries[key];
    if (entry == null) return;
    entry.sharedOwners.remove(owner);
    if (entry.sharedOwners.isEmpty && entry.exclusiveOwner == null) {
      _closeEntry(key, entry);
    }
  }

  /// Returns `true` if another controller instance or external OS process
  /// currently holds a shared lease or exclusive lock on [version].
  ///
  /// Never opens or closes a probe file descriptor while this process already
  /// holds a lock on the same lock file (which would drop POSIX `fcntl` locks).
  static bool isLeasedByAnother(
    Directory managedRoot,
    String version,
    Object owner,
  ) {
    final trimmed = version.trim();
    if (!_releaseVersion.hasMatch(trimmed)) return false;
    final key = _key(managedRoot, trimmed);
    final existing = _entries[key];
    if (existing != null) {
      if (existing.exclusiveOwner != null &&
          !identical(existing.exclusiveOwner, owner)) {
        return true;
      }
      if (existing.sharedOwners.any((o) => !identical(o, owner))) {
        return true;
      }
      // This process already holds the single FD for `owner` alone; do not
      // open/close a probe FD on the same inode (POSIX fcntl hazard).
      return false;
    }
    // Safe to probe: this process holds no locks on either lock file.
    for (final file in [
      _gateFile(managedRoot, trimmed),
      _lockFile(managedRoot, trimmed),
    ]) {
      if (!file.existsSync()) continue;
      final probe = _tryLockFile(file, FileLock.exclusive);
      if (probe == null) return true;
      _releaseRaf(probe);
    }
    return false;
  }

  /// Acquires an exclusive lock on [version] for destructive mutations
  /// (delete, install, reinstall).
  ///
  /// Always acquires `<version>.gate.lock` exclusively first so no other
  /// process can open a new lease or enter an exclusive transition concurrently.
  /// When [allowUpgradeFromOwnShared] is `true`, if ONLY [owner] holds a
  /// shared lease in this process, upgrades `<version>.lock` while holding the
  /// exclusive gate lock; if restoring the shared lock ever fails after a
  /// conflict, drops the in-memory entry immediately rather than leaving a
  /// phantom lease.
  static bool tryAcquireExclusiveLock(
    Directory managedRoot,
    String version,
    Object owner, {
    bool allowUpgradeFromOwnShared = false,
  }) {
    final trimmed = version.trim();
    if (!_releaseVersion.hasMatch(trimmed)) return false;
    final key = _key(managedRoot, trimmed);
    final existing = _entries[key];
    if (existing != null) {
      if (existing.exclusiveOwner != null) {
        return identical(existing.exclusiveOwner, owner);
      }
      final otherShared = existing.sharedOwners.any(
        (o) => !identical(o, owner),
      );
      if (otherShared) return false;
      if (!allowUpgradeFromOwnShared || !existing.sharedOwners.contains(owner)) {
        return false;
      }
    }

    final gateRaf = _tryLockFile(
      _gateFile(managedRoot, trimmed),
      FileLock.exclusive,
    );
    if (gateRaf == null) return false;

    if (existing != null) {
      // Upgrade single FD from shared -> exclusive while holding gateRaf.
      try {
        if (Platform.isWindows) {
          existing.raf.unlockSync();
          debugOnLockTransitionGap?.call();
        }
        existing.raf.lockSync(FileLock.exclusive);
        existing.gateRaf = gateRaf;
        existing.heldMode = FileLock.exclusive;
        existing.exclusiveOwner = owner;
        return true;
      } on FileSystemException {
        if (Platform.isWindows) {
          try {
            existing.raf.lockSync(FileLock.shared);
            existing.heldMode = FileLock.shared;
          } on FileSystemException {
            // Lost the OS shared lock (e.g. rogue external process bypassed
            // gate.lock): drop in-memory state instead of claiming a phantom lease.
            _closeEntry(key, existing);
          }
        }
        _releaseRaf(gateRaf);
        return false;
      }
    }

    final raf = _tryLockFile(_lockFile(managedRoot, trimmed), FileLock.exclusive);
    if (raf == null) {
      _releaseRaf(gateRaf);
      return false;
    }
    final entry = _BackendLockEntry(raf, FileLock.exclusive, gateRaf: gateRaf)
      ..exclusiveOwner = owner;
    _entries[key] = entry;
    return true;
  }

  /// Releases an exclusive lock held by [owner]. If [owner] still holds a
  /// shared lease on the same version, downgrades `<version>.lock` back to
  /// shared while keeping `<version>.gate.lock` held exclusively, then releases
  /// the gate lock. Drops the in-memory entry if re-acquiring shared fails.
  static void releaseExclusiveLock(
    Directory managedRoot,
    String version,
    Object owner,
  ) {
    final key = _key(managedRoot, version);
    final entry = _entries[key];
    if (entry == null || !identical(entry.exclusiveOwner, owner)) return;
    entry.exclusiveOwner = null;
    if (entry.sharedOwners.isEmpty) {
      _closeEntry(key, entry);
      return;
    }
    try {
      if (Platform.isWindows) {
        entry.raf.unlockSync();
        debugOnLockTransitionGap?.call();
      }
      entry.raf.lockSync(FileLock.shared);
      entry.heldMode = FileLock.shared;
      final gate = entry.gateRaf;
      entry.gateRaf = null;
      _releaseRaf(gate);
    } on FileSystemException {
      // Failed to restore shared lock: clear in-memory entry rather than
      // keeping a false shared lease in memory.
      _closeEntry(key, entry);
    }
  }
}

bool sameBackendPath(String first, String second) =>
    p.equals(p.normalize(p.absolute(first)), p.normalize(p.absolute(second)));

/// Root directory where AgyClient stores standalone extracted `language_server`
/// binaries by version (`<root>/<version>/language_server(.exe)`).
Directory managedBackendsRootDir() {
  if (Platform.isWindows) {
    final local = Platform.environment['LOCALAPPDATA'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.systemTemp.path;
    return Directory(p.join(local, 'AgyClient', 'backends'));
  }
  if (Platform.isMacOS) {
    final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
    return Directory(p.join(home, 'Library', 'Application Support', 'AgyClient', 'backends'));
  }
  final xdg = Platform.environment['XDG_DATA_HOME'];
  if (xdg != null && xdg.trim().isNotEmpty) {
    return Directory(p.join(xdg.trim(), 'AgyClient', 'backends'));
  }
  final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
  return Directory(p.join(home, '.local', 'share', 'AgyClient', 'backends'));
}

/// Reads `package.json -> version` directly from an Electron `app.asar` archive.
String? parseVersionFromAsar(File asarFile) {
  if (!asarFile.existsSync()) return null;
  RandomAccessFile? raf;
  try {
    raf = asarFile.openSync(mode: FileMode.read);
    final fileLen = raf.lengthSync();
    if (fileLen < 16) return null;

    final prefix = raf.readSync(16);
    if (prefix.length < 16) return null;
    final bd = ByteData.sublistView(prefix);
    final headerTotalSize = bd.getUint32(4, Endian.little);
    final jsonLen = bd.getUint32(12, Endian.little);
    if (jsonLen == 0 ||
        jsonLen > _maxAsarHeaderBytes ||
        16 + jsonLen > fileLen ||
        8 + headerTotalSize > fileLen) {
      return null;
    }

    final headerBytes = raf.readSync(jsonLen);
    if (headerBytes.length < jsonLen) return null;
    final header = jsonDecode(utf8.decode(headerBytes));
    if (header is! Map<String, dynamic>) return null;
    final files = header['files'];
    if (files is! Map<String, dynamic>) return null;
    final pkgEntry = files['package.json'];
    if (pkgEntry is! Map<String, dynamic>) return null;

    final offset = int.tryParse(pkgEntry['offset']?.toString() ?? '');
    final size = (pkgEntry['size'] as num?)?.toInt();
    if (offset == null ||
        offset < 0 ||
        size == null ||
        size <= 0 ||
        size > _maxPackageJsonBytes) {
      return null;
    }

    final dataOffset = 8 + headerTotalSize + offset;
    if (dataOffset + size > fileLen) return null;
    raf.setPositionSync(dataOffset);
    final pkgBytes = raf.readSync(size);
    if (pkgBytes.length < size) return null;

    final pkgJson = jsonDecode(utf8.decode(pkgBytes));
    if (pkgJson is! Map<String, dynamic>) return null;
    final version = pkgJson['version']?.toString().trim() ?? '';
    return version.isEmpty ? null : version;
  } catch (_) {
    return null;
  } finally {
    try {
      raf?.closeSync();
    } catch (e) {
      reportCaughtError('UPDATE_ASAR', e, null, 'DEBUG');
    }
  }
}

/// Detects the installed Antigravity version for [languageServerBinaryPath].
String detectInstalledAntigravityVersion(String? languageServerBinaryPath) {
  final raw = languageServerBinaryPath?.trim() ?? '';
  if (raw.isEmpty) return '';

  final binDir = p.dirname(raw);

  // 0. AgyClient-managed standalone backend metadata: <dir>/version.txt
  final versionTxt = File(p.join(binDir, 'version.txt'));
  if (versionTxt.existsSync()) {
    try {
      final v = versionTxt.readAsStringSync().trim();
      if (v.isNotEmpty) return v;
    } catch (e) {
      reportCaughtError('UPDATE_VERSION', e, null, 'DEBUG');
    }
  }

  final resourcesDir = p.dirname(binDir);

  // 1. Standard Electron packaged app: <App>/resources/app.asar -> package.json
  final asarVersion = parseVersionFromAsar(File(p.join(resourcesDir, 'app.asar')));
  if (asarVersion != null && asarVersion.isNotEmpty) {
    return asarVersion;
  }

  // 2. Unpacked Electron app: <App>/resources/app/package.json
  final unpackedPkg = File(p.join(resourcesDir, 'app', 'package.json'));
  if (unpackedPkg.existsSync()) {
    try {
      final decoded = jsonDecode(unpackedPkg.readAsStringSync());
      if (decoded is Map<String, dynamic>) {
        final v = decoded['version']?.toString().trim() ?? '';
        if (v.isNotEmpty) return v;
      }
    } catch (e) {
      reportCaughtError('UPDATE_VERSION', e, null, 'DEBUG');
    }
  }

  // 3. macOS app bundle: Antigravity.app/Contents/Info.plist
  final contentsDir = p.dirname(resourcesDir);
  final infoPlist = File(p.join(contentsDir, 'Info.plist'));
  if (infoPlist.existsSync()) {
    try {
      final text = infoPlist.readAsStringSync();
      final match = RegExp(
        r'<key>CFBundleShortVersionString</key>\s*<string>([^<]+)</string>',
      ).firstMatch(text);
      final v = match?.group(1)?.trim() ?? '';
      if (v.isNotEmpty) return v;
    } catch (e) {
      reportCaughtError('UPDATE_VERSION', e, null, 'DEBUG');
    }
  }

  return '';
}

/// Scans managed standalone `language_server` installs plus the system/custom binary.
List<InstalledBackendVersion> scanInstalledBackends({
  String? activeBinaryPath,
  String? discoveredBinaryPath,
  Directory? managedRootOverride,
}) {
  final byPath = <String, InstalledBackendVersion>{};
  final managedRoot = managedRootOverride ?? managedBackendsRootDir();

  void addCandidate(String? pathStr, String source) {
    final trimmed = pathStr?.trim() ?? '';
    if (trimmed.isEmpty || !hasOriginalLanguageServerName(trimmed)) return;
    final norm = p.normalize(p.absolute(trimmed));
    final file = File(norm);
    try {
      if (FileSystemEntity.typeSync(norm, followLinks: false) !=
              FileSystemEntityType.file ||
          file.lengthSync() == 0) {
        return;
      }
    } on FileSystemException {
      return;
    }
    final rootPath = p.normalize(p.absolute(managedRoot.path));
    if (p.isWithin(rootPath, norm)) {
      final dir = Directory(p.dirname(norm));
      final expected = managedBackendBinaryPath(managedRoot, p.basename(dir.path));
      if (expected == null ||
          !sameBackendPath(expected, norm) ||
          FileSystemEntity.typeSync(rootPath, followLinks: false) !=
              FileSystemEntityType.directory ||
          !isManagedBackendReady(dir)) {
        return;
      }
      source = 'managed';
    }
    final key = Platform.isWindows ? norm.toLowerCase() : norm;
    if (byPath.containsKey(key)) return;
    final version = detectInstalledAntigravityVersion(norm);
    final sizeBytes = source == 'managed'
        ? _directorySizeBytes(Directory(p.dirname(norm)))
        : _safeFileLength(file);
    byPath[key] = InstalledBackendVersion(
      version: version,
      binaryPath: norm,
      source: source,
      sizeBytes: sizeBytes,
    );
  }

  try {
    if (FileSystemEntity.typeSync(managedRoot.path, followLinks: false) ==
        FileSystemEntityType.directory) {
      final binName = languageServerBinaryName();
      for (final entity in managedRoot.listSync(followLinks: false)) {
        if (entity is Directory) {
          addCandidate(p.join(entity.path, binName), 'managed');
        }
      }
    }
  } catch (e) {
    reportCaughtError('SCAN_BACKENDS', e, null, 'DEBUG');
  }

  addCandidate(discoveredBinaryPath, 'system');
  addCandidate(activeBinaryPath, 'custom');

  final list = byPath.values.toList();
  list.sort((a, b) {
    if (a.version.isNotEmpty && b.version.isNotEmpty) {
      final cmp = compareSemver(b.version, a.version);
      if (cmp != 0) return cmp;
    } else if (a.version.isNotEmpty) {
      return -1;
    } else if (b.version.isNotEmpty) {
      return 1;
    }
    return a.source.compareTo(b.source);
  });
  return list;
}

int? _safeFileLength(File file) {
  try {
    return file.lengthSync();
  } on FileSystemException {
    return null;
  }
}

int _directorySizeBytes(Directory dir) {
  var total = 0;
  try {
    if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return 0;
    }
    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is File) {
        try {
          total += entity.lengthSync();
        } on FileSystemException catch (e) {
          reportCaughtError('SCAN_BACKENDS', e, null, 'DEBUG');
        }
      }
    }
  } on FileSystemException {
    return total;
  }
  return total;
}

/// Safely removes a standalone managed backend directory `<managedRoot>/<version>`
/// without following symlinks and returns the approximate number of bytes freed.
int deleteManagedBackendDir(Directory managedRoot, String version) {
  final trimmed = version.trim();
  if (!_releaseVersion.hasMatch(trimmed)) {
    throw ArgumentError('Invalid backend version: $version');
  }
  final rootPath = p.normalize(p.absolute(managedRoot.path));
  if (p.equals(rootPath, p.rootPrefix(rootPath))) {
    throw StateError('Refusing to delete inside filesystem root');
  }
  if (FileSystemEntity.typeSync(rootPath, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw FileSystemException('Managed backends directory not found', rootPath);
  }
  final targetPath = p.normalize(p.join(rootPath, trimmed));
  if (!p.equals(p.dirname(targetPath), rootPath)) {
    throw StateError('Resolved path escapes managed backends root');
  }
  final targetType = FileSystemEntity.typeSync(targetPath, followLinks: false);
  if (targetType == FileSystemEntityType.notFound) {
    return 0;
  }
  if (targetType != FileSystemEntityType.directory) {
    throw FileSystemException(
      'Refusing to delete non-directory backend entry',
      targetPath,
    );
  }
  final targetDir = Directory(targetPath);
  final freedBytes = _directorySizeBytes(targetDir);
  targetDir.deleteSync(recursive: true);
  return freedBytes;
}

bool isManagedBackendReady(Directory dir) {
  try {
    if (FileSystemEntity.typeSync(dir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return false;
    }
    final version = p.basename(dir.path);
    if (!_releaseVersion.hasMatch(version)) return false;
    final markerPath = p.join(dir.path, 'version.txt');
    if (FileSystemEntity.typeSync(markerPath, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    if (File(markerPath).readAsStringSync().trim() != version) return false;
    final binPath = p.join(dir.path, languageServerBinaryName());
    if (FileSystemEntity.typeSync(binPath, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    final stat = File(binPath).statSync();
    if (stat.type != FileSystemEntityType.file || stat.size == 0) return false;
    final sizeMarkerPath = p.join(dir.path, '.install-size');
    final sizeType = FileSystemEntity.typeSync(
      sizeMarkerPath,
      followLinks: false,
    );
    if (sizeType == FileSystemEntityType.notFound) {
      return true; // Installations from older clients.
    }
    if (sizeType != FileSystemEntityType.file) {
      return false;
    }
    return int.tryParse(File(sizeMarkerPath).readAsStringSync().trim()) ==
        stat.size;
  } on IOException {
    return false;
  } on FormatException {
    return false;
  }
}

class ParsedReleaseNotes {
  const ParsedReleaseNotes({
    this.summary = '',
    this.improvements = const [],
    this.fixes = const [],
    this.patches = const [],
  });

  final String summary;
  final List<String> improvements;
  final List<String> fixes;
  final List<String> patches;
}

/// Parses the `## Antigravity App` section of `https://antigravity.google/docs/changelog.md`
/// into per-version structured notes (`version -> ParsedReleaseNotes`).
Map<String, ParsedReleaseNotes> parseAppChangelogMarkdown(String markdown) {
  final result = <String, ParsedReleaseNotes>{};
  final lines = const LineSplitter().convert(markdown);

  var inAppSection = false;
  String? currentVersion;
  String? currentBucket; // improvements | fixes | patches
  final summaryBuf = <String>[];
  var improvements = <String>[];
  var fixes = <String>[];
  var patches = <String>[];

  void flush() {
    final ver = currentVersion;
    if (ver == null || ver.isEmpty) return;
    result[ver] = ParsedReleaseNotes(
      summary: summaryBuf.join(' ').trim(),
      improvements: List.unmodifiable(improvements),
      fixes: List.unmodifiable(fixes),
      patches: List.unmodifiable(patches),
    );
  }

  final versionHeadingRe = RegExp(r'^###\s+\[v?([0-9]+\.[0-9]+[^\]]*)\]');
  final bulletRe = RegExp(r'^[\*\-]\s+(.*)$');

  for (final rawLine in lines) {
    final line = rawLine.trim();
    if (line.startsWith('## ')) {
      if (line == '## Antigravity App') {
        inAppSection = true;
        continue;
      } else if (inAppSection) {
        flush();
        break;
      }
    }
    if (!inAppSection) continue;

    final vm = versionHeadingRe.firstMatch(line);
    if (vm != null) {
      flush();
      currentVersion = vm.group(1)!.trim();
      currentBucket = null;
      summaryBuf.clear();
      improvements = <String>[];
      fixes = <String>[];
      patches = <String>[];
      continue;
    }

    if (currentVersion == null) continue;
    if (line.isEmpty || line == '---' || line == 'Latest') continue;
    if (line.startsWith('### ')) {
      // Release title heading — already carried by releases.json description.
      continue;
    }

    final lower = line.toLowerCase();
    if (lower.startsWith('**improvements')) {
      currentBucket = 'improvements';
      continue;
    }
    if (lower.startsWith('**fixes')) {
      currentBucket = 'fixes';
      continue;
    }
    if (lower.startsWith('**patches')) {
      currentBucket = 'patches';
      continue;
    }

    final bm = bulletRe.firstMatch(line);
    if (bm != null && currentBucket != null) {
      final item = bm.group(1)!.trim();
      if (item.isNotEmpty) {
        switch (currentBucket) {
          case 'improvements':
            improvements.add(item);
            break;
          case 'fixes':
            fixes.add(item);
            break;
          case 'patches':
            patches.add(item);
            break;
        }
      }
      continue;
    }

    // Capture the first introductory paragraph before bullet lists.
    if (currentBucket == null && summaryBuf.isEmpty && !_looksLikeDateLine(line)) {
      summaryBuf.add(line);
    }
  }

  flush();
  return result;
}

bool _looksLikeDateLine(String line) {
  return RegExp(
    r'^(January|February|March|April|May|June|July|August|September|October|November|December)\s+\d{1,2},\s+\d{4}$',
  ).hasMatch(line);
}

/// Returns releases in [releases] between [fromVersion] and [toVersion] (newest first).
///
/// - When upgrading (`fromVersion < toVersion`): returns all releases `v` with
///   `fromVersion < v <= toVersion`.
/// - When downgrading (`toVersion < fromVersion`): returns all releases `v` with
///   `toVersion < v <= fromVersion` (the changes that would be rolled back).
/// - When equal or `fromVersion` is empty: returns `[toVersion]` if found.
List<HubReleaseInfo> changelogBetweenVersions(
  List<HubReleaseInfo> releases,
  String fromVersion,
  String toVersion,
) {
  final from = fromVersion.trim();
  final to = toVersion.trim();
  if (releases.isEmpty || to.isEmpty) return const [];

  if (from.isEmpty || compareSemver(from, to) == 0) {
    final exact = releases.where((r) => compareSemver(r.version, to) == 0).toList();
    return exact.isNotEmpty ? exact : [releases.first];
  }

  final isUpgrade = compareSemver(to, from) > 0;
  final low = isUpgrade ? from : to;
  final high = isUpgrade ? to : from;

  final filtered = releases.where((r) {
    return compareSemver(r.version, low) > 0 && compareSemver(r.version, high) <= 0;
  }).toList();
  filtered.sort((a, b) => compareSemver(b.version, a.version));
  return filtered;
}

typedef HubPackageIntegrity = ({String sha256, int? size});

HubPackageIntegrity _extractPackageIntegrity(Map<String, dynamic> item) {
  final primaryHash = item['sha256']?.toString().trim() ?? '';
  final rawHash = primaryHash.isNotEmpty
      ? primaryHash
      : (item['sha_256']?.toString().trim() ?? '');
  final String sha256;
  if (rawHash.isEmpty) {
    sha256 = '';
  } else if (isValidSha256Hex(rawHash)) {
    sha256 = rawHash.toLowerCase();
  } else {
    reportCaughtError(
      'UPDATE_EXEC_IDS',
      FormatException(
        'Ignoring invalid package SHA-256 for v${item['version'] ?? ''}',
      ),
      null,
      'WARN',
    );
    sha256 = '';
  }
  final rawSize = item['size'];
  final int? parsedSize;
  if (rawSize is int) {
    parsedSize = rawSize > 0 ? rawSize : null;
  } else if (rawSize is num) {
    parsedSize =
        rawSize.isFinite &&
            rawSize == rawSize.truncateToDouble() &&
            rawSize > 0 &&
            rawSize <= 9007199254740991
        ? rawSize.toInt()
        : null;
  } else if (rawSize is String) {
    final v = int.tryParse(rawSize.trim());
    parsedSize = v != null && v > 0 ? v : null;
  } else {
    parsedSize = null;
  }
  return (sha256: sha256, size: parsedSize);
}

/// Parses `https://antigravity.google/api/releases.json` (`latest.hub` + `releases`)
/// merged with optional [executionIds], [packageMetadata], [executionIdsError],
/// and [changelogNotes], and compares against [currentVersion].
BackendUpdateStatus parseHubReleaseFromApi(
  Map<String, dynamic> json, {
  String currentVersion = '',
  String? downloadUrl,
  Map<String, String> executionIds = const {},
  Map<String, HubPackageIntegrity> packageMetadata = const {},
  String? executionIdsError,
  Map<String, ParsedReleaseNotes> changelogNotes = const {},
  List<InstalledBackendVersion> installedBackends = const [],
}) {
  final latestMap = json['latest'];
  final hub = latestMap is Map<String, dynamic> ? latestMap['hub'] : null;
  if (hub is! Map<String, dynamic>) {
    return BackendUpdateStatus(
      currentVersion: currentVersion,
      checked: false,
      hasError: true,
      message: 'Antigravity release feed did not contain latest.hub metadata.',
      installedBackends: installedBackends,
    );
  }

  final latestVersion = hub['version']?.toString().trim() ?? '';
  if (latestVersion.isEmpty) {
    return BackendUpdateStatus(
      currentVersion: currentVersion,
      checked: false,
      hasError: true,
      message: 'Antigravity release feed returned an empty version.',
      installedBackends: installedBackends,
    );
  }

  final releaseDate = hub['date']?.toString().trim() ?? '';
  final relUrl = hub['url']?.toString().trim() ?? '';
  final changelogUrl = _resolveSiteUrl(relUrl);
  final effectiveDownloadUrl = downloadUrl ?? antigravityDownloadUrlForPlatform();

  final releases = <HubReleaseInfo>[];
  final seenVersions = <String>{};
  final rawReleases = json['releases'];
  if (rawReleases is List) {
    for (final item in rawReleases) {
      if (item is! Map<String, dynamic>) continue;
      if (item['product']?.toString() != 'hub') continue;
      final ver = item['version']?.toString().trim() ?? '';
      if (ver.isEmpty || !seenVersions.add(ver)) continue;
      final changes = item['changes'] is Map<String, dynamic>
          ? item['changes'] as Map<String, dynamic>
          : const <String, dynamic>{};
      final notes = changelogNotes[ver];
      final itemIntegrity = _extractPackageIntegrity(item);
      final feedIntegrity = packageMetadata[ver];
      releases.add(
        HubReleaseInfo(
          version: ver,
          date: item['date']?.toString().trim() ?? '',
          description: item['description']?.toString().trim() ?? '',
          executionId: executionIds[ver] ?? '',
          changelogUrl: _resolveSiteUrl(item['url']?.toString().trim() ?? ''),
          improvementsCount: (changes['improvements'] as num?)?.toInt() ?? 0,
          fixesCount: (changes['fixes'] as num?)?.toInt() ?? 0,
          patchesCount: (changes['patches'] as num?)?.toInt() ?? 0,
          summary: notes?.summary ?? '',
          improvements: notes?.improvements ?? const [],
          fixes: notes?.fixes ?? const [],
          patches: notes?.patches ?? const [],
          packageSha256: feedIntegrity != null && feedIntegrity.sha256.isNotEmpty
              ? feedIntegrity.sha256
              : itemIntegrity.sha256,
          packageSize: feedIntegrity?.size ?? itemIntegrity.size,
        ),
      );
    }
  }

  // Also include versions present in executionIds (updater feed) that may not yet
  // appear in releases.json.
  for (final entry in executionIds.entries) {
    final ver = entry.key.trim();
    if (ver.isEmpty || !seenVersions.add(ver)) continue;
    final notes = changelogNotes[ver];
    final feedIntegrity = packageMetadata[ver];
    releases.add(
      HubReleaseInfo(
        version: ver,
        executionId: entry.value,
        summary: notes?.summary ?? '',
        improvements: notes?.improvements ?? const [],
        fixes: notes?.fixes ?? const [],
        patches: notes?.patches ?? const [],
        packageSha256: feedIntegrity?.sha256 ?? '',
        packageSize: feedIntegrity?.size,
      ),
    );
  }
  releases.sort((a, b) => compareSemver(b.version, a.version));

  final trimmedExecErr = executionIdsError?.trim() ?? '';
  final unavailableNote = trimmedExecErr.isNotEmpty
      ? 'Package index unavailable ($trimmedExecErr); direct installs are unavailable.'
      : '';

  if (currentVersion.isEmpty) {
    final baseMessage =
        'Local version could not be detected. Latest Antigravity release is $latestVersion'
        '${releaseDate.isNotEmpty ? ' ($releaseDate)' : ''}.';
    return BackendUpdateStatus(
      currentVersion: '',
      latestVersion: latestVersion,
      releaseDate: releaseDate,
      changelogUrl: changelogUrl,
      downloadUrl: effectiveDownloadUrl,
      updateAvailable: false,
      checked: true,
      message: unavailableNote.isNotEmpty
          ? '$baseMessage $unavailableNote'
          : baseMessage,
      releases: releases,
      installedBackends: installedBackends,
    );
  }

  final updateAvailable = compareSemver(latestVersion, currentVersion) > 0;
  return BackendUpdateStatus(
    currentVersion: currentVersion,
    latestVersion: latestVersion,
    releaseDate: releaseDate,
    changelogUrl: changelogUrl,
    downloadUrl: effectiveDownloadUrl,
    updateAvailable: updateAvailable,
    checked: true,
    message: unavailableNote,
    releases: releases,
    installedBackends: installedBackends,
  );
}

String _resolveSiteUrl(String raw) {
  if (raw.isEmpty) return '';
  if (raw.startsWith('http://') || raw.startsWith('https://')) return raw;
  return '$kAntigravitySiteOrigin$raw';
}

Future<String> _httpGetText(String url, {Duration timeout = const Duration(seconds: 12)}) async {
  final client = createUpdateHttpClient()..connectionTimeout = timeout;
  final elapsed = Stopwatch()..start();
  final uri = Uri.parse(url);
  try {
    final request = await client.getUrl(uri).timeout(timeout);
    request.headers.set(HttpHeaders.userAgentHeader, 'AgyClient');
    final response = await request.close().timeout(timeout - elapsed.elapsed);
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('HTTP ${response.statusCode}', uri: uri);
    }
    final body = BytesBuilder(copy: false);
    await for (final chunk in boundedResponse(
      response, uri, _maxUpdateMetadataBytes, elapsed, timeout, timeout,
    )) {
      body.add(chunk);
    }
    return utf8.decode(body.takeBytes());
  } finally {
    client.close(force: true);
  }
}

Stream<List<int>> boundedResponse(
  HttpClientResponse response,
  Uri uri,
  int maxBytes,
  Stopwatch elapsed,
  Duration deadline,
  Duration idleTimeout,
) async* {
  if (response.contentLength > maxBytes) {
    throw HttpException('Download exceeds $maxBytes bytes', uri: uri);
  }
  final chunks = StreamIterator(response);
  var received = 0;
  try {
    while (true) {
      final remaining = deadline - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('Download deadline exceeded', deadline);
      }
      if (!await chunks.moveNext().timeout(
        remaining < idleTimeout ? remaining : idleTimeout,
      )) {
        return;
      }
      final chunk = chunks.current;
      received += chunk.length;
      if (received > maxBytes) {
        throw HttpException('Download exceeds $maxBytes bytes', uri: uri);
      }
      yield chunk;
    }
  } finally {
    await chunks.cancel();
  }
}

/// Checks the official Antigravity releases API, updater release index, and
/// markdown changelog against the locally installed backend binary.
Future<BackendUpdateStatus> checkAntigravityBackendUpdates({
  String? binaryPath,
  String? discoveredBinaryPath,
  Directory? managedRootOverride,
  Duration timeout = const Duration(seconds: 12),
}) async {
  final (currentVersion, installedBackends) = await Isolate.run(() => (
    detectInstalledAntigravityVersion(binaryPath),
    scanInstalledBackends(
      activeBinaryPath: binaryPath,
      discoveredBinaryPath: discoveredBinaryPath,
      managedRootOverride: managedRootOverride,
    ),
  ));

  final releasesJsonFuture = _httpGetText(kAntigravityReleasesApiUrl, timeout: timeout);
  final executionIdsFuture = _httpGetText(kAntigravityHubUpdaterReleasesUrl, timeout: timeout)
      .then((raw) {
        final decoded = jsonDecode(raw);
        final List<dynamic> list;
        if (decoded is List) {
          list = decoded;
        } else if (decoded is Map<String, dynamic> &&
            decoded['versions'] is List) {
          list = decoded['versions'] as List;
        } else {
          throw const FormatException('Unexpected updater release index format');
        }
        final map = <String, String>{};
        final metadata = <String, HubPackageIntegrity>{};
        for (final item in list) {
          if (item is Map<String, dynamic>) {
            final v = item['version']?.toString().trim() ?? '';
            final id = item['execution_id']?.toString().trim() ?? '';
            if (v.isNotEmpty && id.isNotEmpty) {
              map[v] = id;
              final integrity = _extractPackageIntegrity(item);
              if (integrity.sha256.isNotEmpty || integrity.size != null) {
                metadata[v] = integrity;
              }
            }
          }
        }
        return (ids: map, metadata: metadata, error: null as String?);
      })
      .catchError((Object e, StackTrace st) {
        reportCaughtError('UPDATE_EXEC_IDS', e, st, 'WARN');
        final reason = e is HttpException
            ? e.message
            : (e is FormatException ? e.message : e.toString());
        return (
          ids: const <String, String>{},
          metadata: const <String, HubPackageIntegrity>{},
          error: reason,
        );
      });

  final changelogFuture = _httpGetText(kAntigravityChangelogMdUrl, timeout: timeout)
      .then(parseAppChangelogMarkdown)
      .catchError((Object e) {
        reportCaughtError('UPDATE_CHANGELOG', e, null, 'DEBUG');
        return <String, ParsedReleaseNotes>{};
      });

  final releasesBody = await releasesJsonFuture;
  final decoded = jsonDecode(releasesBody);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Unexpected JSON root in releases API');
  }

  final executionResult = await executionIdsFuture;
  final changelogNotes = await changelogFuture;

  return parseHubReleaseFromApi(
    decoded,
    currentVersion: currentVersion,
    executionIds: executionResult.ids,
    packageMetadata: executionResult.metadata,
    executionIdsError: executionResult.error,
    changelogNotes: changelogNotes,
    installedBackends: installedBackends,
  );
}
