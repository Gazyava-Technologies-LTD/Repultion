import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import 'diag_reporter.dart';
import 'update_checker.dart' show compareSemver;

/// Build-time application version injected via `--dart-define=APP_VERSION=...`.
const String kRepultionAppVersion = String.fromEnvironment(
  'APP_VERSION',
  defaultValue: '0.2.0',
);

/// GitHub repository hosting official Repultion desktop releases.
const String kRepultionReleasesRepo = 'Gazyava-Technologies-LTD/Repultion';

/// Fixed Inno Setup AppId matching `windows/installer/repultion.iss`.
const String kRepultionInnoAppId = '{8F3B4D92-6C1E-4A7B-9E25-3D7A1C4E8B6F}';

/// GitHub Releases API endpoint for Repultion.
const String kRepultionReleasesApiUrl =
    'https://api.github.com/repos/$kRepultionReleasesRepo/releases?per_page=30';

/// Human-facing GitHub latest release page.
const String kRepultionReleasesPageUrl =
    'https://github.com/$kRepultionReleasesRepo/releases/latest';

/// Prefix for temporary files and staging directories owned by the app updater.
const String kRepultionOtaTempPrefix = 'repultion-ota-';

/// Minimum gap between automatic (non-forced) release checks.
const Duration kAppUpdateAutoThrottle = Duration(minutes: 30);

/// Default interval between background release checks when enabled.
const Duration kAppUpdateAutoInterval = Duration(hours: 6);

const int _kMaxMetadataBytes = 4 * 1024 * 1024;
const int _kMaxAssetBytes = 512 * 1024 * 1024;
const Duration _kMetadataTimeout = Duration(seconds: 15);
const Duration _kDownloadIdleTimeout = Duration(seconds: 30);
const Duration _kDownloadDeadline = Duration(minutes: 20);
const Duration _kLeftoverRetention = Duration(minutes: 10);

// ---------------------------------------------------------------------------
// Pure-Dart streaming FIPS 180-4 SHA-256
// ---------------------------------------------------------------------------

final Uint32List _sha256Init = _computeSha256InitialHash();
final Uint32List _sha256RoundK = _computeSha256RoundConstants();

List<int> _firstPrimes(int count) {
  final primes = <int>[];
  var candidate = 2;
  while (primes.length < count) {
    var prime = true;
    for (final existing in primes) {
      if (existing * existing > candidate) break;
      if (candidate % existing == 0) {
        prime = false;
        break;
      }
    }
    if (prime) primes.add(candidate);
    candidate++;
  }
  return primes;
}

int _fractionalBits32(double value) {
  final frac = value - value.floorToDouble();
  return (frac * 4294967296.0).floor() & 0xffffffff;
}

Uint32List _computeSha256InitialHash() {
  final primes = _firstPrimes(8);
  final out = Uint32List(8);
  for (var i = 0; i < 8; i++) {
    out[i] = _fractionalBits32(math.sqrt(primes[i]));
  }
  return out;
}

Uint32List _computeSha256RoundConstants() {
  final primes = _firstPrimes(64);
  final out = Uint32List(64);
  for (var i = 0; i < 64; i++) {
    out[i] = _fractionalBits32(math.pow(primes[i], 1.0 / 3.0).toDouble());
  }
  return out;
}

/// Incremental streaming SHA-256 implementation conforming to FIPS 180-4.
class Sha256Sink {
  Sha256Sink() {
    _h.setAll(0, _sha256Init);
  }

  final Uint32List _h = Uint32List(8);
  final Uint32List _schedule = Uint32List(64);
  final Uint8List _block = Uint8List(64);
  int _blockPos = 0;
  int _totalBytes = 0;
  bool _closed = false;
  String? _hexDigest;

  /// Appends [chunk] bytes into the running hash.
  void add(List<int> chunk) {
    if (_closed) {
      throw StateError('Cannot add bytes after Sha256Sink has been closed.');
    }
    var offset = 0;
    final len = chunk.length;
    _totalBytes += len;
    while (offset < len) {
      final take = math.min(64 - _blockPos, len - offset);
      for (var i = 0; i < take; i++) {
        _block[_blockPos + i] = chunk[offset + i] & 0xff;
      }
      _blockPos += take;
      offset += take;
      if (_blockPos == 64) {
        _compress(_block);
        _blockPos = 0;
      }
    }
  }

  /// Finalizes padding and returns the lowercase 64-character hex digest.
  String close() {
    if (_closed) return _hexDigest!;
    _closed = true;

    _block[_blockPos++] = 0x80;
    if (_blockPos > 56) {
      _block.fillRange(_blockPos, 64, 0);
      _compress(_block);
      _blockPos = 0;
    }
    _block.fillRange(_blockPos, 56, 0);

    final highBits = (_totalBytes >>> 29) & 0xffffffff;
    final lowBits = (_totalBytes << 3) & 0xffffffff;
    final tail = ByteData.sublistView(_block, 56, 64);
    tail.setUint32(0, highBits, Endian.big);
    tail.setUint32(4, lowBits, Endian.big);
    _compress(_block);

    final sb = StringBuffer();
    for (var i = 0; i < 8; i++) {
      sb.write(_h[i].toRadixString(16).padLeft(8, '0'));
    }
    _hexDigest = sb.toString();
    return _hexDigest!;
  }

  static int _rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;

  void _compress(Uint8List block) {
    final view = ByteData.sublistView(block);
    final w = _schedule;
    for (var i = 0; i < 16; i++) {
      w[i] = view.getUint32(i * 4, Endian.big);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = _h[0];
    var b = _h[1];
    var c = _h[2];
    var d = _h[3];
    var e = _h[4];
    var f = _h[5];
    var g = _h[6];
    var h = _h[7];

    for (var i = 0; i < 64; i++) {
      final sum1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final t1 = (h + sum1 + ch + _sha256RoundK[i] + w[i]) & 0xffffffff;
      final sum0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (sum0 + maj) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }

    _h[0] = (_h[0] + a) & 0xffffffff;
    _h[1] = (_h[1] + b) & 0xffffffff;
    _h[2] = (_h[2] + c) & 0xffffffff;
    _h[3] = (_h[3] + d) & 0xffffffff;
    _h[4] = (_h[4] + e) & 0xffffffff;
    _h[5] = (_h[5] + f) & 0xffffffff;
    _h[6] = (_h[6] + g) & 0xffffffff;
    _h[7] = (_h[7] + h) & 0xffffffff;
  }
}

/// Computes the lowercase SHA-256 hex digest of [bytes].
String sha256Bytes(List<int> bytes) {
  final sink = Sha256Sink()..add(bytes);
  return sink.close();
}

/// Streams [file] and returns its lowercase SHA-256 hex digest.
Future<String> sha256File(File file) async {
  final sink = Sha256Sink();
  await for (final chunk in file.openRead()) {
    sink.add(chunk);
  }
  return sink.close();
}

Future<String> _sha256FileInIsolate(String path) =>
    Isolate.run(() => sha256File(File(path)));

// ---------------------------------------------------------------------------
// Models & Exceptions
// ---------------------------------------------------------------------------

/// How the running copy of Repultion was installed on this machine.
enum AppInstallKind {
  windowsInstaller,
  windowsPortable,
  linuxAppImage,
  linuxDeb,
  linuxRpm,
  linuxPacman,
  linuxPortable,
  linuxReadOnly,
  unsupported;

  String get displayLabel => switch (this) {
    AppInstallKind.windowsInstaller => 'Windows Installer',
    AppInstallKind.windowsPortable => 'Windows Portable',
    AppInstallKind.linuxAppImage => 'Linux AppImage',
    AppInstallKind.linuxDeb => 'Debian Package',
    AppInstallKind.linuxRpm => 'RPM Package',
    AppInstallKind.linuxPacman => 'Arch Package',
    AppInstallKind.linuxPortable => 'Linux Portable',
    AppInstallKind.linuxReadOnly => 'Read-Only / Nix',
    AppInstallKind.unsupported => 'Manual Download',
  };

  bool get supportsInAppInstall => switch (this) {
    AppInstallKind.windowsInstaller ||
    AppInstallKind.windowsPortable ||
    AppInstallKind.linuxAppImage ||
    AppInstallKind.linuxDeb ||
    AppInstallKind.linuxRpm ||
    AppInstallKind.linuxPortable => true,
    AppInstallKind.linuxPacman ||
    AppInstallKind.linuxReadOnly ||
    AppInstallKind.unsupported => false,
  };
}

/// Downloadable asset attached to a GitHub Release.
class AppUpdateAsset {
  const AppUpdateAsset({
    required this.name,
    required this.downloadUrl,
    required this.size,
  });

  final String name;
  final String downloadUrl;
  final int size;

  String get formattedSize => formatByteSize(size);

  factory AppUpdateAsset.fromJson(Map<String, dynamic> json) => AppUpdateAsset(
    name: json['name']?.toString().trim() ?? '',
    downloadUrl: json['browser_download_url']?.toString().trim() ?? '',
    size: (json['size'] as num?)?.toInt() ?? 0,
  );
}

/// Parsed stable GitHub Release for Repultion.
class AppUpdateRelease {
  const AppUpdateRelease({
    required this.tagName,
    required this.version,
    this.name = '',
    this.releaseNotes = '',
    this.htmlUrl = kRepultionReleasesPageUrl,
    this.publishedAt,
    this.assets = const [],
    this.sumsAsset,
  });

  final String tagName;
  final String version;
  final String name;
  final String releaseNotes;
  final String htmlUrl;
  final DateTime? publishedAt;
  final List<AppUpdateAsset> assets;
  final AppUpdateAsset? sumsAsset;

  factory AppUpdateRelease.fromJson(Map<String, dynamic> json) {
    final tag = json['tag_name']?.toString().trim() ?? '';
    final rawAssets = json['assets'] as List<dynamic>? ?? const [];
    final parsedAssets = <AppUpdateAsset>[];
    AppUpdateAsset? sums;
    for (final entry in rawAssets) {
      if (entry is! Map<String, dynamic>) continue;
      final asset = AppUpdateAsset.fromJson(entry);
      if (asset.name.isEmpty || asset.downloadUrl.isEmpty) continue;
      parsedAssets.add(asset);
      final lower = asset.name.toLowerCase();
      if (lower == 'sha256sums' || lower == 'sha256sums.txt') {
        sums ??= asset;
      }
    }
    final html = json['html_url']?.toString().trim() ?? '';
    return AppUpdateRelease(
      tagName: tag,
      version: normalizeReleaseVersion(tag),
      name: json['name']?.toString().trim() ?? '',
      releaseNotes: json['body']?.toString() ?? '',
      htmlUrl: html.isNotEmpty ? html : kRepultionReleasesPageUrl,
      publishedAt: DateTime.tryParse(json['published_at']?.toString() ?? ''),
      assets: List.unmodifiable(parsedAssets),
      sumsAsset: sums,
    );
  }
}

/// Result of comparing the running app against the latest stable release.
class AppUpdateCheckResult {
  const AppUpdateCheckResult({
    required this.currentVersion,
    required this.installKind,
    required this.updateAvailable,
    required this.openInBrowser,
    required this.checkedAt,
    this.release,
    this.asset,
    this.isSkipped = false,
  });

  final String currentVersion;
  final AppUpdateRelease? release;
  final AppUpdateAsset? asset;
  final AppInstallKind installKind;
  final bool updateAvailable;
  final bool openInBrowser;
  final bool isSkipped;
  final DateTime checkedAt;

  String get latestVersion => release?.version ?? '';
  String get releaseNotes => release?.releaseNotes ?? '';
  String get releaseUrl => release?.htmlUrl ?? kRepultionReleasesPageUrl;
  String get downloadUrl =>
      openInBrowser ? releaseUrl : (asset?.downloadUrl ?? releaseUrl);
  String get formattedSize => asset?.formattedSize ?? '';
}

/// Lifecycle phase of the in-app OTA update state machine.
enum AppUpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  verifying,
  applying,
  error,
}

/// Immutable UI-facing snapshot exposed by [AppUpdateController].
class AppUpdateState {
  const AppUpdateState({
    this.phase = AppUpdatePhase.idle,
    this.currentVersion = kRepultionAppVersion,
    this.result,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.stageMessage = '',
    this.errorMessage,
    this.skippedVersion,
    this.lastCheckedAt,
    this.lastAutoPromptAt,
    this.bannerDismissed = false,
  });

  final AppUpdatePhase phase;
  final String currentVersion;
  final AppUpdateCheckResult? result;
  final int receivedBytes;
  final int totalBytes;
  final String stageMessage;
  final String? errorMessage;
  final String? skippedVersion;
  final DateTime? lastCheckedAt;
  final DateTime? lastAutoPromptAt;
  final bool bannerDismissed;

  bool get isChecking => phase == AppUpdatePhase.checking;
  bool get isDownloading => phase == AppUpdatePhase.downloading;
  bool get isVerifying => phase == AppUpdatePhase.verifying;
  bool get isApplying => phase == AppUpdatePhase.applying;
  bool get isBusy => isDownloading || isVerifying || isApplying;
  bool get hasUpdate => result != null && result!.updateAvailable;

  bool get isSkipped =>
      hasUpdate &&
      skippedVersion != null &&
      skippedVersion!.isNotEmpty &&
      compareSemver(skippedVersion!, result!.latestVersion) == 0;

  bool get showBanner => hasUpdate && !bannerDismissed && !isSkipped && !isBusy;

  double? get progress =>
      totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.0, 1.0) : null;

  AppUpdateState copyWith({
    AppUpdatePhase? phase,
    String? currentVersion,
    AppUpdateCheckResult? result,
    bool clearResult = false,
    int? receivedBytes,
    int? totalBytes,
    String? stageMessage,
    String? errorMessage,
    bool clearError = false,
    String? skippedVersion,
    bool clearSkippedVersion = false,
    DateTime? lastCheckedAt,
    DateTime? lastAutoPromptAt,
    bool? bannerDismissed,
  }) => AppUpdateState(
    phase: phase ?? this.phase,
    currentVersion: currentVersion ?? this.currentVersion,
    result: clearResult ? null : (result ?? this.result),
    receivedBytes: receivedBytes ?? this.receivedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    stageMessage: stageMessage ?? this.stageMessage,
    errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    skippedVersion: clearSkippedVersion
        ? null
        : (skippedVersion ?? this.skippedVersion),
    lastCheckedAt: lastCheckedAt ?? this.lastCheckedAt,
    lastAutoPromptAt: lastAutoPromptAt ?? this.lastAutoPromptAt,
    bannerDismissed: bannerDismissed ?? this.bannerDismissed,
  );
}

/// Thrown when the user cancels an active update download.
class AppUpdateCancelledException implements Exception {
  const AppUpdateCancelledException();

  @override
  String toString() => 'Update download cancelled.';
}

/// Thrown when `SHA256SUMS` verification fails for a downloaded asset.
class AppUpdateIntegrityException implements Exception {
  const AppUpdateIntegrityException(this.message);

  final String message;

  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// Pure parsing, matching, and platform utility helpers
// ---------------------------------------------------------------------------

final RegExp _kStableTagPattern = RegExp(r'^v?\d+(?:\.\d+)+$');
final RegExp _kGnuSumsLine = RegExp(r'^\s*([a-fA-F0-9]{64})\s+\*?(.+?)\s*$');
final RegExp _kBsdSumsLine = RegExp(
  r'^\s*SHA256\s*\((.+?)\)\s*=\s*([a-fA-F0-9]{64})\s*$',
  caseSensitive: false,
);
final RegExp _kUnsafeUrlChars = RegExp(r'''[\x00-\x1f\x7f\s&|<>^"'`%]''');

/// Strips leading `v`/`V` and surrounding whitespace from a release tag.
String normalizeReleaseVersion(String raw) {
  var cleaned = raw.trim();
  if ((cleaned.startsWith('v') || cleaned.startsWith('V')) &&
      cleaned.length > 1 &&
      cleaned.codeUnitAt(1) >= 48 &&
      cleaned.codeUnitAt(1) <= 57) {
    cleaned = cleaned.substring(1);
  }
  return cleaned;
}

/// Returns true only for stable numeric release tags (e.g. `v0.2`, `v0.2.1`).
bool isStableReleaseTag(String tag) => _kStableTagPattern.hasMatch(tag.trim());

/// Formats a byte count into a readable string (`B`, `KB`, or `MB`).
String formatByteSize(int bytes) {
  if (bytes <= 0) return '';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// Parses GitHub's `/releases` array into stable releases sorted newest-first.
List<AppUpdateRelease> parseGitHubReleases(Object? payload) {
  if (payload is! List) {
    throw const FormatException('Unexpected GitHub releases API response.');
  }
  final parsed = <AppUpdateRelease>[];
  for (final item in payload) {
    if (item is! Map<String, dynamic>) continue;
    if (item['draft'] == true || item['prerelease'] == true) continue;
    final tag = item['tag_name']?.toString().trim() ?? '';
    if (!isStableReleaseTag(tag)) continue;
    final release = AppUpdateRelease.fromJson(item);
    if (release.version.isEmpty) continue;
    parsed.add(release);
  }
  parsed.sort((a, b) {
    final cmp = compareSemver(b.version, a.version);
    if (cmp != 0) return cmp;
    final da = a.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    final db = b.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    return db.compareTo(da);
  });
  return parsed;
}

/// Selects the release asset matching [kind], supporting both unversioned
/// (`Repultion-windows-x64-setup.exe`) and versioned (`Repultion-windows-x64-0.2.2-setup.exe`)
/// asset filenames.
AppUpdateAsset? selectReleaseAsset(
  List<AppUpdateAsset> assets,
  AppInstallKind kind,
) {
  if (assets.isEmpty) return null;

  AppUpdateAsset? firstMatch(bool Function(String lowerName) predicate) {
    for (final asset in assets) {
      if (predicate(asset.name.toLowerCase())) return asset;
    }
    return null;
  }

  AppUpdateAsset? matchWindowsSetup() =>
      firstMatch(
        (n) =>
            n.endsWith('-setup.exe') &&
            n.contains('windows') &&
            n.contains('x64'),
      ) ??
      firstMatch((n) => n.endsWith('-setup.exe'));

  AppUpdateAsset? matchWindowsZip() =>
      firstMatch(
        (n) => n.endsWith('.zip') && n.contains('windows') && n.contains('x64'),
      ) ??
      firstMatch((n) => n.endsWith('.zip') && n.contains('windows')) ??
      firstMatch((n) => n.endsWith('.zip'));

  AppUpdateAsset? matchLinuxTarball() =>
      firstMatch(
        (n) =>
            n.endsWith('.tar.gz') && n.contains('linux') && n.contains('x64'),
      ) ??
      firstMatch((n) => n.endsWith('.tar.gz') && n.contains('linux')) ??
      firstMatch((n) => n.endsWith('.tar.gz'));

  return switch (kind) {
    AppInstallKind.windowsInstaller => matchWindowsSetup() ?? matchWindowsZip(),
    AppInstallKind.windowsPortable => matchWindowsZip(),
    AppInstallKind.linuxAppImage =>
      firstMatch((n) => n.endsWith('-x86_64.appimage')) ??
          firstMatch((n) => n.endsWith('.appimage')),
    AppInstallKind.linuxDeb =>
      firstMatch((n) => n.endsWith('_amd64.deb')) ??
          firstMatch((n) => n.endsWith('.deb')),
    AppInstallKind.linuxRpm =>
      firstMatch((n) => n.endsWith('.x86_64.rpm')) ??
          firstMatch((n) => n.endsWith('.rpm')),
    AppInstallKind.linuxPortable ||
    AppInstallKind.linuxPacman ||
    AppInstallKind.linuxReadOnly => matchLinuxTarball(),
    AppInstallKind.unsupported => null,
  };
}

/// Parses an exact-filename SHA-256 entry from a `SHA256SUMS` manifest.
///
/// Matches exact filenames case-insensitively (stripping optional leading `./`)
/// and never uses substring matching.
String? parseSha256SumsLine(String manifest, String assetName) {
  final wanted = assetName.trim().toLowerCase();
  if (wanted.isEmpty) return null;

  for (final line in const LineSplitter().convert(manifest)) {
    final gnu = _kGnuSumsLine.firstMatch(line);
    if (gnu != null) {
      var candidate = gnu.group(2)!.trim();
      if (candidate.startsWith('./')) candidate = candidate.substring(2);
      if (candidate.toLowerCase() == wanted) {
        return gnu.group(1)!.toLowerCase();
      }
      continue;
    }
    final bsd = _kBsdSumsLine.firstMatch(line);
    if (bsd != null) {
      var candidate = bsd.group(1)!.trim();
      if (candidate.startsWith('./')) candidate = candidate.substring(2);
      if (candidate.toLowerCase() == wanted) {
        return bsd.group(2)!.toLowerCase();
      }
    }
  }
  return null;
}

/// Normalizes and compares two Windows directory paths case-insensitively,
/// ignoring trailing slashes.
bool isSameWindowsInstallDir(String? registered, String executableDir) {
  if (registered == null || registered.trim().isEmpty) return false;
  if (executableDir.trim().isEmpty) return false;
  String norm(String value) {
    var normalized = p.windows.normalize(value.trim()).toLowerCase();
    while (normalized.length > 3 && normalized.endsWith(r'\')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  return norm(registered) == norm(executableDir);
}

/// Validates that [url] is a clean HTTPS URL without shell metacharacters.
bool isSafeHttpsUpdateUrl(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty || _kUnsafeUrlChars.hasMatch(trimmed)) return false;
  final uri = Uri.tryParse(trimmed);
  return uri != null &&
      uri.scheme == 'https' &&
      uri.hasAuthority &&
      uri.host.isNotEmpty;
}

/// Resolves the directory where `app_update_state.json` is persisted,
/// matching Repultion's `AgyClient` config directory layout.
Directory resolveDefaultAppUpdateDataDir({
  String? dataDirOverride,
  String? operatingSystem,
  Map<String, String>? environment,
}) {
  final override = dataDirOverride?.trim() ?? '';
  if (override.isNotEmpty) return Directory(override);

  final os = operatingSystem ?? Platform.operatingSystem;
  final env = environment ?? Platform.environment;
  final home = env[os == 'windows' ? 'USERPROFILE' : 'HOME'] ?? '';
  final roaming = env['APPDATA'] ?? '';
  final xdg = env['XDG_CONFIG_HOME'] ?? '';

  final pathStr = switch (os) {
    'windows' when roaming.isNotEmpty => p.windows.join(
      roaming,
      'gitveu',
      'AgyClient',
      'config',
    ),
    'macos' when home.isNotEmpty => p.posix.join(
      home,
      'Library',
      'Application Support',
      'dev.gitveu.AgyClient',
    ),
    'linux' when home.isNotEmpty => p.posix.join(
      xdg.isNotEmpty && p.posix.isAbsolute(xdg)
          ? xdg
          : p.posix.join(home, '.config'),
      'agyclient',
    ),
    _ => p.join(home.isNotEmpty ? home : Directory.systemTemp.path, '.agy_client'),
  };
  return Directory(pathStr);
}

/// Finds the extracted bundle directory containing [executableName], handling
/// both flat archives (binary at root) and single-folder archives.
String? findExtractedPayloadRoot(Directory root, String executableName) {
  final direct = File(p.join(root.path, executableName));
  if (direct.existsSync()) return root.path;

  final subdirs = root
      .listSync(followLinks: false)
      .whereType<Directory>()
      .where((d) => !p.basename(d.path).startsWith('.'))
      .toList();
  for (final dir in subdirs) {
    if (File(p.join(dir.path, executableName)).existsSync()) {
      return dir.path;
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Install-Kind Detection
// ---------------------------------------------------------------------------

typedef ProcessRunnerFn = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  Encoding? stdoutEncoding,
});

typedef ProcessStarterFn = Future<Process> Function(
  String executable,
  List<String> arguments, {
  ProcessStartMode mode,
});

const List<String> _kWindowsUninstallKeys = [
  r'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\'
      '${kRepultionInnoAppId}_is1',
  r'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\'
      '${kRepultionInnoAppId}_is1',
  r'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\'
      '${kRepultionInnoAppId}_is1',
];

/// Classifies a Windows installation as Inno Setup installed or portable ZIP.
Future<AppInstallKind> detectWindowsInstallKind({
  String? executablePath,
  Future<bool> Function(String path)? fileExists,
  Future<List<String>> Function()? lookupRegisteredLocations,
}) async {
  final exe = executablePath ?? Platform.resolvedExecutable;
  final dir = p.windows.dirname(exe);
  final checkFile =
      fileExists ?? (String path) => File(path).exists();

  if (await checkFile(p.windows.join(dir, 'unins000.exe'))) {
    return AppInstallKind.windowsInstaller;
  }

  final locations = await (lookupRegisteredLocations ??
      _queryWindowsInnoInstallLocations)();
  for (final location in locations) {
    if (isSameWindowsInstallDir(location, dir)) {
      return AppInstallKind.windowsInstaller;
    }
  }
  return AppInstallKind.windowsPortable;
}

Future<List<String>> _queryWindowsInnoInstallLocations({
  ProcessRunnerFn runProcess = Process.run,
}) async {
  final keyLiterals = _kWindowsUninstallKeys.map((k) => "'$k'").join(', ');
  final cmd =
      '[Console]::OutputEncoding = [Text.Encoding]::UTF8; '
      "foreach (\$k in @($keyLiterals)) { "
      'try { '
      '\$loc = (Get-ItemProperty -LiteralPath \$k -ErrorAction Stop).InstallLocation; '
      'if (\$loc) { Write-Output \$loc } '
      '} catch {} '
      '}';
  try {
    final result = await runProcess(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-Command', cmd],
      stdoutEncoding: utf8,
    );
    if (result.exitCode != 0) return const [];
    return const LineSplitter()
        .convert('${result.stdout}')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
  } catch (e, st) {
    reportCaughtError('APP_UPDATER_REG', e, st, 'DEBUG');
    return const [];
  }
}

/// Classifies a Linux installation to pick the matching update mechanism.
Future<AppInstallKind> detectLinuxInstallKind({
  String? appImageEnv,
  String? executablePath,
  Future<bool> Function(String path)? fileExists,
  Future<bool> Function(String tool, List<String> args)? ownsPackage,
  Future<bool> Function(String dir)? isWritableDir,
}) async {
  final exe = executablePath ?? Platform.resolvedExecutable;
  final checkFile = fileExists ?? (String path) => File(path).exists();
  final appImage = (appImageEnv ?? Platform.environment['APPIMAGE'] ?? '').trim();
  if (appImage.isNotEmpty && await checkFile(appImage)) {
    return AppInstallKind.linuxAppImage;
  }

  final checkOwner = ownsPackage ?? _defaultLinuxPackageOwner;
  if (await checkOwner('dpkg-query', ['-S', exe])) {
    return AppInstallKind.linuxDeb;
  }
  if (await checkOwner('rpm', ['-qf', exe])) {
    return AppInstallKind.linuxRpm;
  }
  if (await checkOwner('pacman', ['-Qo', exe])) {
    return AppInstallKind.linuxPacman;
  }

  if (exe.startsWith('/nix/store/')) {
    return AppInstallKind.linuxReadOnly;
  }

  final checkWritable = isWritableDir ?? _probeWritableDir;
  final dir = p.posix.dirname(exe);
  return await checkWritable(dir)
      ? AppInstallKind.linuxPortable
      : AppInstallKind.linuxReadOnly;
}

Future<bool> _defaultLinuxPackageOwner(String tool, List<String> args) async {
  try {
    final result = await Process.run(tool, args);
    return result.exitCode == 0;
  } catch (e, st) {
    reportCaughtError('APP_UPDATER_PKG', e, st, 'DEBUG');
    return false;
  }
}

Future<bool> _probeWritableDir(String dirPath) async {
  final probe = File(p.join(dirPath, '.repultion_ota_probe_$pid'));
  try {
    await probe.writeAsString('', flush: true);
    await probe.delete();
    return true;
  } catch (e, st) {
    reportCaughtError('APP_UPDATER_PROBE', e, st, 'DEBUG');
    return false;
  }
}

// ---------------------------------------------------------------------------
// Platform Handoff Scripts (Windows & Linux)
// ---------------------------------------------------------------------------

/// Builds the PowerShell helper script that waits for Repultion to exit,
/// runs the Inno Setup installer silently, relaunches Repultion, and cleans up.
String buildWindowsSetupUpdaterScript() => r'''
param(
  [Parameter(Mandatory = $true)][string]$InstallerPath,
  [Parameter(Mandatory = $true)][string]$InstallDir,
  [Parameter(Mandatory = $true)][string]$AppExecutable,
  [Parameter(Mandatory = $true)][int]$ParentPid,
  [Parameter(Mandatory = $true)][string]$CleanupDir
)

$ErrorActionPreference = 'Continue'
$logFile = Join-Path $env:TEMP 'repultion_ota_update.log'
function Write-Log([string]$msg) {
  try { "$(Get-Date -Format o) $msg" | Out-File -FilePath $logFile -Append -Encoding utf8 } catch {}
}

Write-Log "Begin Windows setup update: installer=$InstallerPath dir=$InstallDir pid=$ParentPid"

for ($tick = 0; $tick -lt 120; $tick++) {
  if (-not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Seconds 1
}
Start-Sleep -Seconds 1

# Close any additional Repultion windows strictly inside this install folder.
$installPrefix = $InstallDir.TrimEnd('\', '/') + '\'
Get-Process -Name 'repultion' -ErrorAction SilentlyContinue | Where-Object {
  try {
    $_.Path -and $_.Path.StartsWith($installPrefix, [System.StringComparison]::OrdinalIgnoreCase)
  } catch { $false }
} | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 500

$innoLog = Join-Path $env:TEMP 'repultion_setup_install.log'
$exitCode = -1
try {
  $proc = Start-Process -FilePath $InstallerPath -PassThru -Wait -ArgumentList @(
    '/SP-', '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$innoLog`""
  )
  $exitCode = $proc.ExitCode
} catch {
  Write-Log "Installer invocation failed: $_"
}
Write-Log "Installer exit code: $exitCode"

try {
  Start-Process -FilePath $AppExecutable -WorkingDirectory $InstallDir
  Write-Log "Relaunched $AppExecutable"
} catch {
  Write-Log "Relaunch failed: $_"
}

Remove-Item -LiteralPath $InstallerPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $CleanupDir -Recurse -Force -ErrorAction SilentlyContinue
''';

/// Builds a parameterized PowerShell script that extracts a Windows ZIP archive
/// without shell string interpolation.
String buildWindowsExtractZipScript() => r'''
param(
  [Parameter(Mandatory = $true)][string]$ZipPath,
  [Parameter(Mandatory = $true)][string]$DestinationPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Expand-Archive -LiteralPath $ZipPath -DestinationPath $DestinationPath -Force
''';

/// Builds the PowerShell helper script that replaces a portable Windows bundle
/// after the running app exits, verifies key binaries, and relaunches.
String buildWindowsPortableUpdaterScript() => r'''
param(
  [Parameter(Mandatory = $true)][string]$StagedDir,
  [Parameter(Mandatory = $true)][string]$InstallDir,
  [Parameter(Mandatory = $true)][string]$AppExecutable,
  [Parameter(Mandatory = $true)][int]$ParentPid,
  [Parameter(Mandatory = $true)][string]$WorkDir
)

$ErrorActionPreference = 'Continue'
$logFile = Join-Path $env:TEMP 'repultion_ota_update.log'
function Write-Log([string]$msg) {
  try { "$(Get-Date -Format o) $msg" | Out-File -FilePath $logFile -Append -Encoding utf8 } catch {}
}

function Format-CliArg([string]$raw) {
  '"' + (($raw -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Trim-TrailingSep([string]$pathVal) {
  if ($pathVal.Length -gt 3) { return $pathVal.TrimEnd('\', '/') }
  return $pathVal
}

Write-Log "Begin Windows portable update: staged=$StagedDir dir=$InstallDir pid=$ParentPid"

for ($tick = 0; $tick -lt 120; $tick++) {
  if (-not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Seconds 1
}
Start-Sleep -Seconds 2

$installPrefix = $InstallDir.TrimEnd('\', '/') + '\'
foreach ($procName in @('repultion', 'language_server')) {
  Get-Process -Name $procName -ErrorAction SilentlyContinue | Where-Object {
    try {
      $_.Path -and $_.Path.StartsWith($installPrefix, [System.StringComparison]::OrdinalIgnoreCase)
    } catch { $false }
  } | Stop-Process -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Seconds 1

$canWrite = $false
try {
  $probePath = Join-Path $InstallDir ('.repultion_ota_' + [System.Guid]::NewGuid().ToString('N'))
  [System.IO.File]::WriteAllText($probePath, 'ok')
  Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
  $canWrite = $true
} catch {
  $canWrite = $false
}

$elevated = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator
)

$skipCopy = $false
if (-not $canWrite -and -not $elevated) {
  Write-Log "Install directory is not writable; requesting UAC elevation."
  try {
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
      '-File', (Format-CliArg $PSCommandPath),
      '-StagedDir', (Format-CliArg $StagedDir),
      '-InstallDir', (Format-CliArg $InstallDir),
      '-AppExecutable', (Format-CliArg $AppExecutable),
      '-ParentPid', "$ParentPid",
      '-WorkDir', (Format-CliArg $WorkDir)
    )
    exit 0
  } catch {
    Write-Log "Elevation cancelled or failed: $_"
    $skipCopy = $true
  }
}

$roboSrc = Trim-TrailingSep $StagedDir
$roboDst = Trim-TrailingSep $InstallDir
$criticalRelative = @('repultion.exe', 'agy_core.dll', 'data\app.so')
$success = $false
if (-not $skipCopy) {
  for ($tryNum = 1; $tryNum -le 8; $tryNum++) {
    $null = & robocopy $roboSrc $roboDst /E /IS /IT /IM /R:5 /W:3 /NFL /NDL /NJH /NJS /NP 2>&1
    $rc = $LASTEXITCODE
    Write-Log "robocopy pass $tryNum exited with $rc"

    $verified = $true
    foreach ($rel in $criticalRelative) {
      $srcPath = Join-Path $StagedDir $rel
      if (-not (Test-Path -LiteralPath $srcPath)) { continue }
      $dstPath = Join-Path $InstallDir $rel
      $matched = $false
      if (Test-Path -LiteralPath $dstPath) {
        $hSrc = (Get-FileHash -LiteralPath $srcPath -Algorithm SHA256).Hash
        $hDst = (Get-FileHash -LiteralPath $dstPath -Algorithm SHA256).Hash
        $matched = ($hSrc -eq $hDst)
      }
      if (-not $matched) {
        Write-Log "Retrying direct copy for $rel"
        try {
          $parentDir = Split-Path -Parent $dstPath
          if (-not (Test-Path -LiteralPath $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
          }
          Copy-Item -LiteralPath $srcPath -Destination $dstPath -Force
          $hSrc2 = (Get-FileHash -LiteralPath $srcPath -Algorithm SHA256).Hash
          $hDst2 = (Get-FileHash -LiteralPath $dstPath -Algorithm SHA256).Hash
          $matched = ($hSrc2 -eq $hDst2)
        } catch {
          Write-Log "Direct copy failed for ${rel}: $_"
          $matched = $false
        }
      }
      if (-not $matched) { $verified = $false }
    }

    if ($rc -lt 8 -and $verified) {
      $success = $true
      break
    }
    Start-Sleep -Seconds 2
  }
}

if (-not $success) {
  Write-Log "Portable copy skipped or did not verify; relaunching existing installation."
}

try {
  Start-Process -FilePath $AppExecutable -WorkingDirectory $InstallDir
  Write-Log "Relaunched $AppExecutable"
} catch {
  Write-Log "Relaunch failed: $_"
}

Start-Sleep -Seconds 2
Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
''';

const String _kPosixWaitPreamble = r'''
#!/bin/sh
SCRIPT_SELF="$0"
trap 'rm -f "$SCRIPT_SELF" 2>/dev/null; rmdir "$(dirname "$SCRIPT_SELF")" 2>/dev/null' EXIT
PARENT_PID="$1"
shift
LOG_FILE="${TMPDIR:-/tmp}/repultion_ota_update.log"
log_msg() {
  printf '%s %s\n' "$(date -Is 2>/dev/null || echo now)" "$1" >>"$LOG_FILE" 2>/dev/null || true
}
relaunch_detached() {
  if command -v setsid >/dev/null 2>&1; then
    setsid "$1" >/dev/null 2>&1 < /dev/null &
  else
    nohup "$1" >/dev/null 2>&1 < /dev/null &
  fi
}
elapsed=0
while [ "$elapsed" -lt 120 ]; do
  kill -0 "$PARENT_PID" 2>/dev/null || break
  sleep 1
  elapsed=$((elapsed + 1))
done
sleep 1
''';

/// Builds the POSIX shell script for replacing a portable Linux bundle.
String buildLinuxPortableUpdaterScript() =>
    '$_kPosixWaitPreamble'
    r'''
SRC_DIR="$1"
DST_DIR="$2"
APP_EXE="$3"
STAGING_DIR="$4"
DOWNLOAD_DIR="$5"
log_msg "Applying Linux portable update: $SRC_DIR -> $DST_DIR"
if cp -a --remove-destination "$SRC_DIR/." "$DST_DIR/" 2>>"$LOG_FILE"; then
  log_msg "Bundle replaced successfully"
else
  log_msg "Bundle copy failed"
fi
rm -rf "$STAGING_DIR" "$DOWNLOAD_DIR" 2>/dev/null || true
relaunch_detached "$APP_EXE"
''';

/// Builds the POSIX shell script for replacing an AppImage in place.
String buildLinuxAppImageUpdaterScript() =>
    '$_kPosixWaitPreamble'
    r'''
NEW_IMAGE="$1"
TARGET_IMAGE="$2"
DOWNLOAD_DIR="$3"
log_msg "Applying Linux AppImage update: $NEW_IMAGE -> $TARGET_IMAGE"
chmod +x "$NEW_IMAGE" 2>/dev/null || true
if ! mv -f "$NEW_IMAGE" "$TARGET_IMAGE" 2>>"$LOG_FILE"; then
  cp -f "$NEW_IMAGE" "$TARGET_IMAGE" 2>>"$LOG_FILE" || log_msg "AppImage replace failed"
  rm -f "$NEW_IMAGE" 2>/dev/null || true
fi
rm -rf "$DOWNLOAD_DIR" 2>/dev/null || true
chmod +x "$TARGET_IMAGE" 2>/dev/null || true
relaunch_detached "$TARGET_IMAGE"
''';

/// Builds the POSIX shell script that relaunches Repultion after package upgrade.
String buildLinuxRelaunchScript() =>
    '$_kPosixWaitPreamble'
    r'''
APP_EXE="$1"
log_msg "Relaunching after package update: $APP_EXE"
relaunch_detached "$APP_EXE"
''';

// ---------------------------------------------------------------------------
// AppUpdateController
// ---------------------------------------------------------------------------

/// Self-contained controller for Repultion in-app OTA update checks, verified
/// downloads, persistence, and platform-native installer handoff.
class AppUpdateController extends ChangeNotifier {
  AppUpdateController({
    String currentVersion = kRepultionAppVersion,
    String? operatingSystem,
    this._executablePath,
    this._environment,
    HttpClient Function()? httpClientFactory,
    this._installKindDetector,
    this._dataDirResolver,
    this._tempDirResolver,
    ProcessRunnerFn? processRunner,
    ProcessStarterFn? processStarter,
    Future<bool> Function(Uri uri)? openUrl,
    this._beforeRestart,
    Future<void> Function()? exitProcess,
    DateTime Function()? now,
    Future<String> Function(String path)? fileSha256,
    bool Function()? isOstreeSystem,
    this._autoCheckThrottle = kAppUpdateAutoThrottle,
    this._autoCheckInterval = kAppUpdateAutoInterval,
    this._releasesApiUrl = kRepultionReleasesApiUrl,
  }) : _operatingSystem = operatingSystem ?? Platform.operatingSystem,
       _httpClientFactory = httpClientFactory ?? HttpClient.new,
       _processRunner = processRunner ?? Process.run,
       _processStarter = processStarter ?? _defaultProcessStart,
       _openUrl = openUrl ?? _defaultOpenUrl,
       _exitProcess = exitProcess ?? _defaultExitProcess,
       _now = now ?? DateTime.now,
       _fileSha256 = fileSha256 ?? _sha256FileInIsolate,
       _isOstreeSystem = isOstreeSystem ?? _defaultIsOstreeSystem,
       _state = AppUpdateState(
         currentVersion: normalizeReleaseVersion(currentVersion),
       );

  final String _operatingSystem;
  final String? _executablePath;
  final Map<String, String>? _environment;
  final HttpClient Function() _httpClientFactory;
  final Future<AppInstallKind> Function()? _installKindDetector;
  final Future<Directory> Function()? _dataDirResolver;
  final Future<Directory> Function()? _tempDirResolver;
  final ProcessRunnerFn _processRunner;
  final ProcessStarterFn _processStarter;
  final Future<bool> Function(Uri uri) _openUrl;
  final Future<void> Function()? _beforeRestart;
  final Future<void> Function() _exitProcess;
  final DateTime Function() _now;
  final Future<String> Function(String path) _fileSha256;
  final bool Function() _isOstreeSystem;
  final Duration _autoCheckThrottle;
  final Duration _autoCheckInterval;
  final String _releasesApiUrl;

  AppUpdateState _state;
  AppUpdateState get state => _state;
  bool get shouldShowBanner => _state.showBanner;

  bool _disposed = false;
  bool _persistedLoaded = false;
  bool _autoChecksEnabled = false;
  Timer? _autoCheckTimer;
  Future<AppUpdateCheckResult?>? _inFlightCheck;
  bool _inFlightCheckForced = false;
  int _checkGeneration = 0;

  HttpClient? _activeDownloadClient;
  bool _downloadCancelled = false;
  int _downloadGeneration = 0;

  static Future<Process> _defaultProcessStart(
    String executable,
    List<String> arguments, {
    ProcessStartMode mode = ProcessStartMode.normal,
  }) => Process.start(executable, arguments, mode: mode);

  static Future<bool> _defaultOpenUrl(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);

  static Future<void> _defaultExitProcess() async {
    exit(0);
  }

  static bool _defaultIsOstreeSystem() =>
      File('/run/ostree-booted').existsSync();

  String get _effectiveExecutablePath =>
      _executablePath ?? Platform.resolvedExecutable;

  Map<String, String> get _effectiveEnvironment =>
      _environment ?? Platform.environment;

  void _emit(AppUpdateState next) {
    if (_disposed) return;
    _state = next;
    notifyListeners();
  }

  Future<File> _stateFile() async {
    final dir = _dataDirResolver != null
        ? await _dataDirResolver()
        : resolveDefaultAppUpdateDataDir(
            operatingSystem: _operatingSystem,
            environment: _effectiveEnvironment,
          );
    return File(p.join(dir.path, 'app_update_state.json'));
  }

  Future<Directory> _tempDir() async {
    if (_tempDirResolver != null) return _tempDirResolver();
    return Directory.systemTemp;
  }

  /// Loads `skippedVersion` and `lastAutoPromptAt` asynchronously from disk.
  Future<void> loadPersistedState() async {
    if (_persistedLoaded || _disposed) return;
    _persistedLoaded = true;
    try {
      final file = await _stateFile();
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final skipped = decoded['skippedVersion']?.toString().trim();
      final prompted = DateTime.tryParse(
        decoded['lastAutoPromptAt']?.toString() ?? '',
      );
      if (_disposed) return;
      _emit(
        _state.copyWith(
          skippedVersion: (skipped != null && skipped.isNotEmpty)
              ? normalizeReleaseVersion(skipped)
              : null,
          clearSkippedVersion: skipped == null || skipped.isEmpty,
          lastAutoPromptAt: prompted,
        ),
      );
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_LOAD', e, st, 'DEBUG');
    }
  }

  Future<void> _persistState() async {
    try {
      final file = await _stateFile();
      await file.parent.create(recursive: true);
      final payload = jsonEncode({
        if (_state.skippedVersion != null && _state.skippedVersion!.isNotEmpty)
          'skippedVersion': _state.skippedVersion,
        if (_state.lastAutoPromptAt != null)
          'lastAutoPromptAt': _state.lastAutoPromptAt!.toUtc().toIso8601String(),
      });
      final tmp = File(
        '${file.path}.tmp.${DateTime.now().microsecondsSinceEpoch}',
      );
      await tmp.writeAsString(payload, flush: true);
      try {
        await tmp.rename(file.path);
      } catch (e, st) {
        reportCaughtError('APP_UPDATER_RENAME', e, st, 'DEBUG');
        await file.writeAsString(payload, flush: true);
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (cleanupErr, cleanupSt) {
          reportCaughtError('APP_UPDATER_CLEANUP', cleanupErr, cleanupSt, 'DEBUG');
        }
      }
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_SAVE', e, st, 'DEBUG');
    }
  }

  /// Returns true when an automatic update dialog prompt is due.
  bool shouldAutoPrompt({Duration interval = const Duration(days: 3)}) {
    if (!_state.hasUpdate || _state.isSkipped || _state.isBusy) return false;
    final last = _state.lastAutoPromptAt;
    if (last == null) return true;
    final elapsed = _now().difference(last);
    return elapsed.isNegative || elapsed >= interval;
  }

  /// Records that the automatic update prompt was displayed now.
  Future<void> markAutoPrompted() async {
    _emit(_state.copyWith(lastAutoPromptAt: _now()));
    await _persistState();
  }

  /// Suppresses banners and auto-prompts for [version] (manual checks still show it).
  Future<void> skipVersion(String version) async {
    final normalized = normalizeReleaseVersion(version);
    if (normalized.isEmpty) return;
    final currentResult = _state.result;
    final updatedResult = currentResult == null
        ? null
        : AppUpdateCheckResult(
            currentVersion: currentResult.currentVersion,
            release: currentResult.release,
            asset: currentResult.asset,
            installKind: currentResult.installKind,
            updateAvailable: currentResult.updateAvailable,
            openInBrowser: currentResult.openInBrowser,
            checkedAt: currentResult.checkedAt,
            isSkipped:
                compareSemver(normalized, currentResult.latestVersion) == 0,
          );
    _emit(
      _state.copyWith(
        skippedVersion: normalized,
        result: updatedResult,
        bannerDismissed: true,
      ),
    );
    await _persistState();
  }

  /// Skips the currently discovered latest version, if any.
  Future<void> skipCurrentVersion() async {
    final latest = _state.result?.latestVersion ?? '';
    if (latest.isEmpty) return;
    await skipVersion(latest);
  }

  /// Dismisses the top shell update banner for this session.
  void dismissBanner() {
    if (_state.bannerDismissed) return;
    _emit(_state.copyWith(bannerDismissed: true));
  }

  /// Enables periodic background update checks (never armed in constructor).
  void startAutoChecks({bool checkImmediately = false}) {
    if (_disposed) return;
    _autoChecksEnabled = true;
    _armAutoCheckTimer();
    if (checkImmediately) {
      unawaited(checkForUpdates(force: false));
    }
  }

  /// Pauses periodic background update checks (e.g. while minimized to tray).
  void pauseAutoChecks() {
    _autoChecksEnabled = false;
    _autoCheckTimer?.cancel();
    _autoCheckTimer = null;
  }

  /// Triggers an auto-check on app resume if the interval has elapsed.
  void onAppResumed() {
    if (_disposed || !_autoChecksEnabled) return;
    final last = _state.lastCheckedAt;
    if (last == null || _now().difference(last) >= _autoCheckInterval) {
      unawaited(checkForUpdates(force: false));
    }
  }

  void _armAutoCheckTimer() {
    _autoCheckTimer?.cancel();
    if (_disposed || !_autoChecksEnabled) return;
    _autoCheckTimer = Timer(_autoCheckInterval, () {
      if (_disposed || !_autoChecksEnabled) return;
      unawaited(
        checkForUpdates(force: false).whenComplete(() {
          if (!_disposed && _autoChecksEnabled) {
            _armAutoCheckTimer();
          }
        }),
      );
    });
  }

  Future<AppInstallKind> detectInstallKind() async {
    if (_installKindDetector != null) return _installKindDetector();
    if (_operatingSystem == 'windows') {
      return detectWindowsInstallKind(executablePath: _effectiveExecutablePath);
    }
    if (_operatingSystem == 'linux') {
      return detectLinuxInstallKind(
        appImageEnv: _effectiveEnvironment['APPIMAGE'],
        executablePath: _effectiveExecutablePath,
      );
    }
    return AppInstallKind.unsupported;
  }

  /// Checks GitHub Releases for a newer stable Repultion version.
  ///
  /// When [force] is `false`, respects [_autoCheckThrottle] and coalesces
  /// duplicate in-flight checks. When [force] is `true`, bypasses throttle and
  /// surfaces any network/API error to the UI state.
  Future<AppUpdateCheckResult?> checkForUpdates({bool force = false}) async {
    if (_disposed) return null;
    if (_state.isBusy) return _state.result;

    await loadPersistedState();
    if (_disposed || _state.isBusy) return _state.result;

    if (!force) {
      final last = _state.lastCheckedAt;
      if (last != null) {
        final elapsed = _now().difference(last);
        if (!elapsed.isNegative && elapsed < _autoCheckThrottle) {
          return _state.result;
        }
      }
      final existing = _inFlightCheck;
      if (existing != null) return existing;
    } else if (_inFlightCheck != null && _inFlightCheckForced) {
      return _inFlightCheck;
    }

    _inFlightCheckForced = force;
    final future = _runCheck(force: force);
    _inFlightCheck = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightCheck, future)) {
        _inFlightCheck = null;
        _inFlightCheckForced = false;
      }
    }
  }

  Future<AppUpdateCheckResult?> _runCheck({required bool force}) async {
    final checkGen = ++_checkGeneration;
    bool isStale() => _disposed || _state.isBusy || checkGen != _checkGeneration;

    final prevResult = _state.result;
    _emit(
      _state.copyWith(
        phase: AppUpdatePhase.checking,
        stageMessage: 'Checking for Repultion updates…',
        clearError: true,
      ),
    );

    try {
      final installKind = await detectInstallKind();
      if (isStale()) return _state.result;
      final body = await _httpGetTextWithRetry(_releasesApiUrl);
      if (isStale()) return _state.result;
      final releases = parseGitHubReleases(jsonDecode(body));
      final now = _now();

      if (releases.isEmpty) {
        final result = AppUpdateCheckResult(
          currentVersion: _state.currentVersion,
          installKind: installKind,
          updateAvailable: false,
          openInBrowser: false,
          checkedAt: now,
        );
        if (isStale()) return _state.result;
        _emit(
          _state.copyWith(
            phase: AppUpdatePhase.upToDate,
            result: result,
            lastCheckedAt: now,
            stageMessage: '',
            clearError: true,
          ),
        );
        return result;
      }

      final latest = releases.first;
      final isNewer = compareSemver(latest.version, _state.currentVersion) > 0;
      final asset = isNewer
          ? selectReleaseAsset(latest.assets, installKind)
          : null;
      final openInBrowser =
          isNewer && (!installKind.supportsInAppInstall || asset == null);
      final skipped =
          isNewer &&
          _state.skippedVersion != null &&
          compareSemver(_state.skippedVersion!, latest.version) == 0;

      final result = AppUpdateCheckResult(
        currentVersion: _state.currentVersion,
        release: latest,
        asset: asset,
        installKind: installKind,
        updateAvailable: isNewer,
        openInBrowser: openInBrowser,
        isSkipped: skipped,
        checkedAt: now,
      );

      final bannerReset =
          force ||
          (isNewer &&
              (prevResult == null ||
                  prevResult.latestVersion != latest.version));

      if (isStale()) return _state.result;
      _emit(
        _state.copyWith(
          phase: isNewer ? AppUpdatePhase.available : AppUpdatePhase.upToDate,
          result: result,
          lastCheckedAt: now,
          stageMessage: '',
          clearError: true,
          bannerDismissed: bannerReset ? false : _state.bannerDismissed,
        ),
      );
      return result;
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_CHECK', e, st, force ? 'WARN' : 'DEBUG');
      if (isStale()) return _state.result;
      if (!force && prevResult != null) {
        // Keep previous known result on silent transient failures.
        _emit(
          _state.copyWith(
            phase: prevResult.updateAvailable
                ? AppUpdatePhase.available
                : AppUpdatePhase.upToDate,
            stageMessage: '',
            clearError: true,
          ),
        );
        return prevResult;
      }
      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.error,
          stageMessage: '',
          errorMessage: _formatError(e),
        ),
      );
      return null;
    }
  }

  /// Opens the release page in the user's browser (used for Nix/Arch/read-only).
  Future<bool> openReleasePage() async {
    final url = _state.result?.releaseUrl ?? kRepultionReleasesPageUrl;
    if (!isSafeHttpsUpdateUrl(url)) {
      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.error,
          errorMessage: 'Refusing to open an invalid release URL.',
        ),
      );
      return false;
    }
    try {
      return await _openUrl(Uri.parse(url));
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_OPEN_URL', e, st);
      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.error,
          errorMessage: 'Could not open release page: ${_formatError(e)}',
        ),
      );
      return false;
    }
  }

  /// Cancels an active download and cleans up any partial file.
  void cancelDownload() {
    if (!_state.isDownloading) return;
    _downloadCancelled = true;
    _downloadGeneration++;
    final client = _activeDownloadClient;
    _activeDownloadClient = null;
    if (client != null) {
      try {
        client.close(force: true);
      } catch (e, st) {
        reportCaughtError('APP_UPDATER_CANCEL', e, st, 'DEBUG');
      }
    }
    _emit(
      _state.copyWith(
        phase: _state.hasUpdate ? AppUpdatePhase.available : AppUpdatePhase.idle,
        receivedBytes: 0,
        totalBytes: 0,
        stageMessage: '',
        clearError: true,
      ),
    );
  }

  /// Downloads, SHA-256 verifies, and applies the discovered update.
  ///
  /// Returns `true` when the app handed off to an installer/updater script and
  /// initiated shutdown/restart; returns `false` when opened in browser,
  /// cancelled, or aborted before restart.
  Future<bool> downloadAndInstall() async {
    if (_disposed || _state.isBusy) return false;
    final check = _state.result;
    if (check == null || !check.updateAvailable || check.release == null) {
      return false;
    }
    if (check.openInBrowser || check.asset == null) {
      await openReleasePage();
      return false;
    }

    final release = check.release!;
    final asset = check.asset!;
    if (!isSafeHttpsUpdateUrl(asset.downloadUrl)) {
      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.error,
          errorMessage: 'Refusing to download from an invalid asset URL.',
        ),
      );
      return false;
    }
    if (release.sumsAsset == null ||
        !isSafeHttpsUpdateUrl(release.sumsAsset!.downloadUrl)) {
      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.error,
          errorMessage:
              'Release ${release.tagName} does not include SHA256SUMS; refusing unverified update.',
        ),
      );
      return false;
    }

    // Invalidate any in-flight release checks so they cannot clobber download state.
    _checkGeneration++;
    final gen = ++_downloadGeneration;
    _downloadCancelled = false;
    Directory? downloadDir;

    try {
      final tempRoot = await _tempDir();
      await sweepLeftovers(directory: tempRoot, now: _now());
      if (_isCancelled(gen)) throw const AppUpdateCancelledException();

      downloadDir = await tempRoot.createTemp(kRepultionOtaTempPrefix);
      final safeName = sanitizeUpdateFilename(asset.name);
      final downloadedFile = File(p.join(downloadDir.path, safeName));

      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.downloading,
          receivedBytes: 0,
          totalBytes: asset.size,
          stageMessage: 'Downloading Repultion v${release.version}…',
          clearError: true,
        ),
      );

      await _downloadFile(
        asset.downloadUrl,
        downloadedFile,
        expectedSize: asset.size,
        generation: gen,
      );
      if (_isCancelled(gen)) throw const AppUpdateCancelledException();

      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.verifying,
          stageMessage: 'Verifying SHA-256 checksum…',
          clearError: true,
        ),
      );

      final sumsManifest = await _httpGetTextWithRetry(
        release.sumsAsset!.downloadUrl,
        generation: gen,
      );
      if (_isCancelled(gen)) throw const AppUpdateCancelledException();

      final expectedHash = parseSha256SumsLine(sumsManifest, asset.name);
      if (expectedHash == null) {
        throw AppUpdateIntegrityException(
          'SHA256SUMS does not contain an entry for ${asset.name}.',
        );
      }

      final actualHash = await _fileSha256(downloadedFile.path);
      if (_isCancelled(gen)) throw const AppUpdateCancelledException();
      if (actualHash.toLowerCase() != expectedHash.toLowerCase()) {
        throw AppUpdateIntegrityException(
          'Checksum mismatch for ${asset.name} '
          '(expected $expectedHash, got $actualHash).',
        );
      }

      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.applying,
          stageMessage: 'Preparing update installation…',
          clearError: true,
        ),
      );

      final restarted = await _applyVerifiedAsset(
        downloadedFile,
        downloadDir: downloadDir,
        asset: asset,
        installKind: check.installKind,
      );
      if (!restarted) {
        await _deleteDirectoryQuietly(downloadDir);
        if (!_disposed && gen == _downloadGeneration) {
          _emit(
            _state.copyWith(
              phase: AppUpdatePhase.available,
              receivedBytes: 0,
              totalBytes: 0,
              stageMessage: '',
              clearError: true,
            ),
          );
        }
      }
      return restarted;
    } on AppUpdateCancelledException {
      await _deleteDirectoryQuietly(downloadDir);
      if (!_disposed && gen == _downloadGeneration) {
        _emit(
          _state.copyWith(
            phase: AppUpdatePhase.available,
            receivedBytes: 0,
            totalBytes: 0,
            stageMessage: '',
            clearError: true,
          ),
        );
      }
      return false;
    } catch (e, st) {
      await _deleteDirectoryQuietly(downloadDir);
      if (_isCancelled(gen)) {
        if (!_disposed && gen == _downloadGeneration) {
          _emit(
            _state.copyWith(
              phase: AppUpdatePhase.available,
              receivedBytes: 0,
              totalBytes: 0,
              stageMessage: '',
              clearError: true,
            ),
          );
        }
        return false;
      }
      reportCaughtError('APP_UPDATER_INSTALL', e, st);
      if (!_disposed && gen == _downloadGeneration) {
        _emit(
          _state.copyWith(
            phase: AppUpdatePhase.error,
            stageMessage: '',
            errorMessage: _formatError(e),
          ),
        );
      }
      return false;
    } finally {
      if (gen == _downloadGeneration) {
        _activeDownloadClient = null;
      }
    }
  }

  /// Removes stale temporary OTA files/folders older than [_kLeftoverRetention].
  Future<void> sweepLeftovers({Directory? directory, DateTime? now}) async {
    try {
      final root = directory ?? await _tempDir();
      if (!await root.exists()) return;
      final cutoff = (now ?? _now()).subtract(_kLeftoverRetention);
      await for (final entity in root.list(followLinks: false)) {
        if (!p.basename(entity.path).startsWith(kRepultionOtaTempPrefix)) {
          continue;
        }
        try {
          final stat = await entity.stat();
          if (stat.modified.isAfter(cutoff)) continue;
          await entity.delete(recursive: true);
        } catch (e, st) {
          reportCaughtError('APP_UPDATER_SWEEP_ITEM', e, st, 'DEBUG');
        }
      }
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_SWEEP', e, st, 'DEBUG');
    }
  }

  bool _isCancelled(int generation) =>
      _disposed || _downloadCancelled || generation != _downloadGeneration;

  /// Sanitizes an untrusted asset filename, stripping any path segments or
  /// traversal markers (`..`) and non-filename characters.
  static String sanitizeUpdateFilename(String name) {
    final normalized = name.replaceAll('\\', '/');
    final base = p.posix.basename(normalized).trim();
    final cleaned = base.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
      return 'repultion-update';
    }
    return cleaned;
  }

  Future<void> _deleteQuietly(File? file) async {
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_DELETE', e, st, 'DEBUG');
    }
  }

  Future<void> _deleteDirectoryQuietly(Directory? dir) async {
    if (dir == null) return;
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_DELETE_DIR', e, st, 'DEBUG');
    }
  }

  Future<String> _httpGetTextWithRetry(String url, {int? generation}) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await _httpGetText(url, generation: generation);
      } catch (e) {
        if (generation != null && _isCancelled(generation)) {
          throw const AppUpdateCancelledException();
        }
        final retryable =
            e is SocketException ||
            (e is HttpException &&
                !e.message.startsWith('HTTP ') &&
                !e.message.contains('exceeds'));
        if (attempt > 0 || !retryable) rethrow;
      }
    }
  }

  Future<String> _httpGetText(String url, {int? generation}) async {
    final uri = Uri.parse(url);
    final client = _httpClientFactory()..connectionTimeout = _kMetadataTimeout;
    if (generation != null) _activeDownloadClient = client;
    final elapsed = Stopwatch()..start();
    try {
      final request = await client.getUrl(uri).timeout(_kMetadataTimeout);
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'Repultion/${_state.currentVersion}',
      );
      if (uri.host == 'api.github.com') {
        request.headers.set(
          HttpHeaders.acceptHeader,
          'application/vnd.github+json',
        );
      }
      final response = await request
          .close()
          .timeout(_remaining(_kMetadataTimeout, elapsed));
      if (response.statusCode == 403 || response.statusCode == 429) {
        throw HttpException(
          'GitHub API rate limit reached (HTTP ${response.statusCode}). Try again in a few minutes.',
          uri: uri,
        );
      }
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${response.statusCode}', uri: uri);
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in _streamBounded(
        response,
        uri: uri,
        maxBytes: _kMaxMetadataBytes,
        elapsed: elapsed,
        deadline: _kMetadataTimeout,
        idleTimeout: _kMetadataTimeout,
        generation: generation,
      )) {
        bytes.add(chunk);
      }
      return utf8.decode(bytes.takeBytes());
    } finally {
      if (generation != null && identical(_activeDownloadClient, client)) {
        _activeDownloadClient = null;
      }
      client.close(force: true);
    }
  }

  Future<void> _downloadFile(
    String url,
    File target, {
    required int expectedSize,
    required int generation,
  }) async {
    final uri = Uri.parse(url);
    final client = _httpClientFactory()
      ..autoUncompress = false
      ..connectionTimeout = _kDownloadIdleTimeout;
    _activeDownloadClient = client;
    final elapsed = Stopwatch()..start();
    RandomAccessFile? sink;
    try {
      final request = await client.getUrl(uri).timeout(_kDownloadIdleTimeout);
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'Repultion/${_state.currentVersion}',
      );
      final response = await request.close().timeout(_kDownloadIdleTimeout);
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'Download failed (HTTP ${response.statusCode}).',
          uri: uri,
        );
      }

      final total = response.contentLength > 0
          ? response.contentLength
          : expectedSize;
      var received = 0;
      var lastEmitMs = 0;

      sink = await target.open(mode: FileMode.write);
      await for (final chunk in _streamBounded(
        response,
        uri: uri,
        maxBytes: _kMaxAssetBytes,
        elapsed: elapsed,
        deadline: _kDownloadDeadline,
        idleTimeout: _kDownloadIdleTimeout,
        generation: generation,
      )) {
        await sink.writeFrom(chunk);
        received += chunk.length;
        final nowMs = elapsed.elapsedMilliseconds;
        if (nowMs - lastEmitMs >= 50 || (total > 0 && received >= total)) {
          lastEmitMs = nowMs;
          _emit(
            _state.copyWith(
              receivedBytes: received,
              totalBytes: total,
            ),
          );
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;

      if (received == 0 ||
          (response.contentLength > 0 && received != response.contentLength)) {
        throw const FormatException('Downloaded update file is incomplete.');
      }
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (e, st) {
          reportCaughtError('APP_UPDATER_CLOSE', e, st, 'DEBUG');
        }
      }
      if (identical(_activeDownloadClient, client)) {
        _activeDownloadClient = null;
      }
      client.close(force: true);
    }
  }

  Stream<List<int>> _streamBounded(
    HttpClientResponse response, {
    required Uri uri,
    required int maxBytes,
    required Stopwatch elapsed,
    required Duration deadline,
    required Duration idleTimeout,
    int? generation,
  }) async* {
    if (response.contentLength > maxBytes) {
      throw HttpException('Download exceeds $maxBytes bytes', uri: uri);
    }
    final iter = StreamIterator<List<int>>(response);
    var total = 0;
    try {
      while (true) {
        if (generation != null && _isCancelled(generation)) {
          throw const AppUpdateCancelledException();
        }
        final rem = _remaining(deadline, elapsed);
        final stepTimeout = rem < idleTimeout ? rem : idleTimeout;
        if (!await iter.moveNext().timeout(stepTimeout)) {
          return;
        }
        if (generation != null && _isCancelled(generation)) {
          throw const AppUpdateCancelledException();
        }
        final chunk = iter.current;
        total += chunk.length;
        if (total > maxBytes) {
          throw HttpException('Download exceeds $maxBytes bytes', uri: uri);
        }
        yield chunk;
      }
    } finally {
      await iter.cancel();
    }
  }

  static Duration _remaining(Duration deadline, Stopwatch elapsed) {
    final rem = deadline - elapsed.elapsed;
    if (rem <= Duration.zero) {
      throw TimeoutException('Update request timed out.', deadline);
    }
    return rem;
  }

  // -------------------------------------------------------------------------
  // Platform-Specific Application & Restart
  // -------------------------------------------------------------------------

  Future<bool> _applyVerifiedAsset(
    File assetFile, {
    required Directory downloadDir,
    required AppUpdateAsset asset,
    required AppInstallKind installKind,
  }) async {
    final lowerName = asset.name.toLowerCase();

    if (_operatingSystem == 'windows') {
      if (lowerName.endsWith('-setup.exe') || lowerName.endsWith('.exe')) {
        return _applyWindowsSetup(assetFile, downloadDir: downloadDir);
      }
      if (lowerName.endsWith('.zip')) {
        return _applyWindowsPortableZip(assetFile, downloadDir: downloadDir);
      }
      throw StateError('Unsupported Windows update asset: ${asset.name}');
    }

    if (_operatingSystem == 'linux') {
      if (lowerName.endsWith('.appimage')) {
        return _applyLinuxAppImage(
          assetFile,
          asset.name,
          downloadDir: downloadDir,
        );
      }
      if (lowerName.endsWith('.deb') || lowerName.endsWith('.rpm')) {
        return _applyLinuxPackage(
          assetFile,
          asset.name,
          downloadDir: downloadDir,
        );
      }
      if (lowerName.endsWith('.tar.gz')) {
        return _applyLinuxPortableTarball(assetFile, downloadDir: downloadDir);
      }
      throw StateError('Unsupported Linux update asset: ${asset.name}');
    }

    await openReleasePage();
    return false;
  }

  Future<bool> _applyWindowsSetup(
    File setupFile, {
    required Directory downloadDir,
  }) async {
    final exePath = _effectiveExecutablePath;
    final installDir = p.windows.dirname(exePath);
    final scriptFile = File(p.join(downloadDir.path, 'setup_update.ps1'));
    // UTF-8 BOM ensures Windows PowerShell 5.1 reads non-ASCII paths properly.
    await scriptFile.writeAsString(
      '\u{FEFF}${buildWindowsSetupUpdaterScript()}',
      flush: true,
    );

    await _beforeRestart?.call();
    // ProcessStartMode.normal ensures Windows PowerShell actually executes
    // (detached mode breaks script execution in Windows Sandbox environments).
    final proc = await _processStarter(
      'powershell.exe',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        scriptFile.path,
        '-InstallerPath',
        setupFile.path,
        '-InstallDir',
        installDir,
        '-AppExecutable',
        exePath,
        '-ParentPid',
        '$pid',
        '-CleanupDir',
        downloadDir.path,
      ],
      mode: ProcessStartMode.normal,
    );
    _drainProcessStreams(proc);
    await _exitProcess();
    return true;
  }

  Future<bool> _applyWindowsPortableZip(
    File zipFile, {
    required Directory downloadDir,
  }) async {
    final exePath = _effectiveExecutablePath;
    final installDir = p.windows.dirname(exePath);
    final extractDir = Directory(p.join(downloadDir.path, 'extracted'));
    await extractDir.create(recursive: true);

    final extractScript = File(p.join(downloadDir.path, 'extract_archive.ps1'));
    await extractScript.writeAsString(
      '\u{FEFF}${buildWindowsExtractZipScript()}',
      flush: true,
    );

    final res = await _processRunner('powershell.exe', [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      extractScript.path,
      '-ZipPath',
      zipFile.path,
      '-DestinationPath',
      extractDir.path,
    ]);
    if (res.exitCode != 0) {
      final msg = '${res.stderr}'.trim();
      throw StateError(
        msg.isEmpty ? 'Failed to extract Windows update archive.' : msg,
      );
    }

    final payloadRoot = findExtractedPayloadRoot(extractDir, 'repultion.exe');
    if (payloadRoot == null) {
      throw StateError('Update archive does not contain repultion.exe.');
    }

    final scriptFile = File(p.join(downloadDir.path, 'apply_portable.ps1'));
    await scriptFile.writeAsString(
      '\u{FEFF}${buildWindowsPortableUpdaterScript()}',
      flush: true,
    );

    await _beforeRestart?.call();
    final proc = await _processStarter(
      'powershell.exe',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        scriptFile.path,
        '-StagedDir',
        payloadRoot,
        '-InstallDir',
        installDir,
        '-AppExecutable',
        exePath,
        '-ParentPid',
        '$pid',
        '-WorkDir',
        downloadDir.path,
      ],
      mode: ProcessStartMode.normal,
    );
    _drainProcessStreams(proc);
    await _exitProcess();
    return true;
  }

  Future<bool> _applyLinuxPortableTarball(
    File archiveFile, {
    required Directory downloadDir,
  }) async {
    final exePath = _effectiveExecutablePath;
    final installDir = p.posix.dirname(exePath);
    final stagingDir = await (await _tempDir()).createTemp(
      '${kRepultionOtaTempPrefix}linux_',
    );
    File? scriptFile;
    try {
      final res = await _processRunner('tar', [
        '-xzf',
        archiveFile.path,
        '-C',
        stagingDir.path,
      ]);
      if (res.exitCode != 0) {
        final msg = '${res.stderr}'.trim();
        throw StateError(
          msg.isEmpty ? 'Failed to extract Linux update archive.' : msg,
        );
      }

      final payloadRoot = findExtractedPayloadRoot(stagingDir, 'repultion');
      if (payloadRoot == null) {
        throw StateError('Update archive does not contain repultion.');
      }

      scriptFile = await _writePosixUpdaterScript(
        buildLinuxPortableUpdaterScript(),
      );
      await _beforeRestart?.call();
      await _startPosixUpdaterScript(scriptFile, [
        payloadRoot,
        installDir,
        exePath,
        stagingDir.path,
        downloadDir.path,
      ]);
      await _exitProcess();
      return true;
    } catch (_) {
      await _deleteDirectoryQuietly(stagingDir);
      await _deleteDirectoryQuietly(scriptFile?.parent);
      rethrow;
    }
  }

  Future<bool> _applyLinuxAppImage(
    File newImage,
    String assetName, {
    required Directory downloadDir,
  }) async {
    final target = (_effectiveEnvironment['APPIMAGE'] ?? '').trim();
    if (target.isNotEmpty &&
        await File(target).exists() &&
        await _probeWritableDir(p.posix.dirname(target))) {
      File? scriptFile;
      try {
        scriptFile = await _writePosixUpdaterScript(
          buildLinuxAppImageUpdaterScript(),
        );
        await _beforeRestart?.call();
        await _startPosixUpdaterScript(scriptFile, [
          newImage.path,
          target,
          downloadDir.path,
        ]);
        await _exitProcess();
        return true;
      } catch (_) {
        await _deleteDirectoryQuietly(scriptFile?.parent);
        rethrow;
      }
    }

    final saved = await _saveToLinuxDownloads(
      newImage,
      assetName,
      executable: true,
    );
    throw StateError(
      'Current AppImage path is not writable. Saved new AppImage to $saved.',
    );
  }

  Future<bool> _applyLinuxPackage(
    File packageFile,
    String assetName, {
    required Directory downloadDir,
  }) async {
    final isRpm = assetName.toLowerCase().endsWith('.rpm');
    if (isRpm && _isOstreeSystem()) {
      final saved = await _saveToLinuxDownloads(packageFile, assetName);
      throw StateError(
        'This immutable ostree system installs packages with rpm-ostree. '
        'Saved package to $saved.',
      );
    }

    final args = isRpm
        ? ['rpm', '-U', '--nosignature', packageFile.path]
        : ['apt-get', 'install', '-y', packageFile.path];
    final ProcessResult res;
    try {
      res = await _processRunner('pkexec', args);
    } on ProcessException {
      final saved = await _saveToLinuxDownloads(packageFile, assetName);
      throw StateError('pkexec is not available. Saved package to $saved.');
    }

    if (res.exitCode == 126) {
      // Polkit authentication cancelled by user.
      return false;
    }
    if (res.exitCode != 0) {
      final detail = '${res.stderr}'.trim();
      throw StateError(
        detail.isEmpty
            ? 'Package installation failed (exit ${res.exitCode}).'
            : detail,
      );
    }

    await _deleteDirectoryQuietly(downloadDir);
    File? scriptFile;
    try {
      scriptFile = await _writePosixUpdaterScript(buildLinuxRelaunchScript());
      await _beforeRestart?.call();
      await _startPosixUpdaterScript(scriptFile, [_effectiveExecutablePath]);
      await _exitProcess();
      return true;
    } catch (_) {
      await _deleteDirectoryQuietly(scriptFile?.parent);
      rethrow;
    }
  }

  Future<String> _saveToLinuxDownloads(
    File source,
    String fileName, {
    bool executable = false,
  }) async {
    var targetDir = _effectiveEnvironment['HOME'] ?? (await _tempDir()).path;
    try {
      final res = await _processRunner('xdg-user-dir', ['DOWNLOAD']);
      final resolved = '${res.stdout}'.trim();
      if (res.exitCode == 0 &&
          resolved.isNotEmpty &&
          await Directory(resolved).exists()) {
        targetDir = resolved;
      }
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_XDG', e, st, 'DEBUG');
    }
    final safeName = sanitizeUpdateFilename(
      fileName.trim().isEmpty ? p.basename(source.path) : fileName,
    );
    final destPath = p.join(targetDir, safeName);
    await source.copy(destPath);
    await _deleteQuietly(source);
    if (executable) {
      try {
        await _processRunner('chmod', ['+x', destPath]);
      } catch (e, st) {
        reportCaughtError('APP_UPDATER_CHMOD', e, st, 'DEBUG');
      }
    }
    return destPath;
  }

  Future<File> _writePosixUpdaterScript(String scriptContent) async {
    final dir = await (await _tempDir()).createTemp(
      '${kRepultionOtaTempPrefix}sh_',
    );
    final scriptFile = File(p.join(dir.path, 'apply.sh'));
    await scriptFile.writeAsString(scriptContent, flush: true);
    return scriptFile;
  }

  Future<void> _startPosixUpdaterScript(
    File scriptFile,
    List<String> args,
  ) async {
    final shArgs = [scriptFile.path, '$pid', ...args];
    try {
      await _processStarter(
        'setsid',
        ['sh', ...shArgs],
        mode: ProcessStartMode.detached,
      );
    } on ProcessException catch (e, st) {
      reportCaughtError('APP_UPDATER_SETSID', e, st, 'DEBUG');
      await _processStarter('sh', shArgs, mode: ProcessStartMode.detached);
    }
  }

  void _drainProcessStreams(Process proc) {
    unawaited(
      proc.stdout.drain<void>().catchError((Object e, StackTrace st) {
        reportCaughtError('APP_UPDATER_STDOUT', e, st, 'DEBUG');
      }),
    );
    unawaited(
      proc.stderr.drain<void>().catchError((Object e, StackTrace st) {
        reportCaughtError('APP_UPDATER_STDERR', e, st, 'DEBUG');
      }),
    );
  }

  static String _formatError(Object error) {
    if (error is HttpException) return error.message;
    if (error is StateError) return error.message;
    if (error is FormatException) return error.message;
    if (error is AppUpdateIntegrityException) return error.message;
    return error.toString();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _autoChecksEnabled = false;
    _autoCheckTimer?.cancel();
    _autoCheckTimer = null;
    _downloadCancelled = true;
    _downloadGeneration++;
    final client = _activeDownloadClient;
    _activeDownloadClient = null;
    if (client != null) {
      try {
        client.close(force: true);
      } catch (e, st) {
        reportCaughtError('APP_UPDATER_DISPOSE', e, st, 'DEBUG');
      }
    }
    super.dispose();
  }
}
