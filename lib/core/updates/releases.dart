import 'version.dart' show compareSemver;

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

final RegExp _kStableTagPattern = RegExp(r'^v?\d+(?:\.\d+)+$');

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
