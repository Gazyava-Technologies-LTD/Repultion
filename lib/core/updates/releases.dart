import 'version.dart' show compareSemver, isSameMajorMinorVersion;

/// Build-time application version injected via `--dart-define=APP_VERSION=...`.
const String kRepultionAppVersion = String.fromEnvironment(
  'APP_VERSION',
  defaultValue: '0.3.0-dev',
);

/// Build-time Git commit SHA injected via `--dart-define=APP_GIT_REV=...` (e.g. Nix flakes).
const String kRepultionGitRev = String.fromEnvironment(
  'APP_GIT_REV',
  defaultValue: '',
);

/// Build-time commit Unix timestamp (UTC seconds) injected via
/// `--dart-define=APP_COMMIT_TIMESTAMP=...` (e.g. Nix `self.lastModified`).
const String kRepultionCommitTimestampRaw = String.fromEnvironment(
  'APP_COMMIT_TIMESTAMP',
  defaultValue: '',
);

/// Build-time minisign public key injected via
/// `--dart-define=APP_UPDATE_PUBLIC_KEY=...` (single-line base64 or 2-line `.pub`).
const String kRepultionUpdatePublicKey = String.fromEnvironment(
  'APP_UPDATE_PUBLIC_KEY',
  defaultValue: '',
);

/// First release version requiring a valid `SHA256SUMS.minisig` signature when
/// [kRepultionUpdatePublicKey] is configured.
const String kRepultionUpdateSignatureCutoverVersion = String.fromEnvironment(
  'APP_UPDATE_SIGNATURE_CUTOVER_VERSION',
  defaultValue: '0.2.10',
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
  macosBundle,
  linuxAppImage,
  linuxPacman,
  linuxPortable,
  linuxReadOnly,
  unsupported;

  String get displayLabel => switch (this) {
    AppInstallKind.windowsInstaller => 'Windows Installer',
    AppInstallKind.windowsPortable => 'Windows Portable',
    AppInstallKind.macosBundle => 'macOS App',
    AppInstallKind.linuxAppImage => 'Linux AppImage',
    AppInstallKind.linuxPacman => 'Arch Package',
    AppInstallKind.linuxPortable => 'Linux Portable',
    AppInstallKind.linuxReadOnly => 'Read-Only',
    AppInstallKind.unsupported => 'Manual Download',
  };

  bool get supportsInAppInstall => switch (this) {
    AppInstallKind.windowsInstaller ||
    AppInstallKind.windowsPortable ||
    AppInstallKind.macosBundle ||
    AppInstallKind.linuxAppImage ||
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
    this.createdAt,
    this.publishedAt,
    this.targetCommitish = '',
    this.assets = const [],
    this.sumsAsset,
    this.sumsSignatureAsset,
  });

  final String tagName;
  final String version;
  final String name;
  final String releaseNotes;
  final String htmlUrl;
  final DateTime? createdAt;
  final DateTime? publishedAt;
  final String targetCommitish;
  final List<AppUpdateAsset> assets;
  final AppUpdateAsset? sumsAsset;
  final AppUpdateAsset? sumsSignatureAsset;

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
    final expectedSigName = sums != null
        ? '${sums.name.toLowerCase()}.minisig'
        : null;
    AppUpdateAsset? sumsSig;
    AppUpdateAsset? fallbackSig;
    for (final asset in parsedAssets) {
      final lower = asset.name.toLowerCase();
      if (expectedSigName != null && lower == expectedSigName) {
        sumsSig ??= asset;
        break;
      }
      if (lower == 'sha256sums.minisig' || lower == 'sha256sums.txt.minisig') {
        fallbackSig ??= asset;
      }
    }
    sumsSig ??= fallbackSig;
    final html = json['html_url']?.toString().trim() ?? '';
    return AppUpdateRelease(
      tagName: tag,
      version: normalizeReleaseVersion(tag),
      name: json['name']?.toString().trim() ?? '',
      releaseNotes: json['body']?.toString() ?? '',
      htmlUrl: html.isNotEmpty ? html : kRepultionReleasesPageUrl,
      createdAt: DateTime.tryParse(json['created_at']?.toString() ?? ''),
      publishedAt: DateTime.tryParse(json['published_at']?.toString() ?? ''),
      targetCommitish: json['target_commitish']?.toString().trim() ?? '',
      assets: List.unmodifiable(parsedAssets),
      sumsAsset: sums,
      sumsSignatureAsset: sumsSig,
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
    this.isNixInstall = false,
    this.isSkipped = false,
  });

  final String currentVersion;
  final AppUpdateRelease? release;
  final AppUpdateAsset? asset;
  final AppInstallKind installKind;
  final bool updateAvailable;
  final bool openInBrowser;
  final bool isNixInstall;
  final bool isSkipped;
  final DateTime checkedAt;

  String get installKindLabel =>
      installKind == AppInstallKind.linuxReadOnly && isNixInstall
      ? 'Nix'
      : installKind.displayLabel;
  String get latestVersion => release?.version ?? '';
  String get releaseNotes => release?.releaseNotes ?? '';
  String get releaseUrl => release?.htmlUrl ?? kRepultionReleasesPageUrl;
  String get downloadUrl =>
      openInBrowser ? releaseUrl : (asset?.downloadUrl ?? releaseUrl);
  String get formattedSize => asset?.formattedSize ?? '';
}

final RegExp _kStableTagPattern = RegExp(r'^v?\d+(?:\.\d+)+$');

final RegExp _kGitCommitHashPattern = RegExp(r'^[0-9a-fA-F]{7,40}$');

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

/// Normalizes a 7-40 character hexadecimal Git commit hash to lowercase,
/// returning `''` for branch names, dirty labels, or malformed values.
String normalizeGitRev(String raw) {
  final trimmed = raw.trim();
  if (!_kGitCommitHashPattern.hasMatch(trimmed)) return '';
  return trimmed.toLowerCase();
}

/// Returns true when two valid Git commit hashes refer to the same commit,
/// allowing a 7+ character short prefix to match a full 40-character SHA.
bool matchesGitCommit(String a, String b) {
  final na = normalizeGitRev(a);
  final nb = normalizeGitRev(b);
  if (na.isEmpty || nb.isEmpty) return false;
  if (na == nb) return true;
  if (na.length == 40 && na.startsWith(nb)) return true;
  if (nb.length == 40 && nb.startsWith(na)) return true;
  return false;
}

/// Parses a build commit timestamp from positive Unix seconds or ISO-8601 text.
DateTime? parseBuildCommitTimestamp(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final seconds = int.tryParse(trimmed);
  if (seconds != null) {
    if (seconds <= 0 || seconds > 8640000000000) return null;
    return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
  }
  return DateTime.tryParse(trimmed)?.toUtc();
}

/// Effective installed Repultion version resolved against published releases.
class ResolvedInstalledBuild {
  const ResolvedInstalledBuild({
    required this.version,
    required this.updateAvailable,
    this.matchedRelease,
  });

  final String version;
  final bool updateAvailable;
  final AppUpdateRelease? matchedRelease;
}

/// Resolves the running build's effective version and whether a newer stable
/// release is available, using Git commit SHA and timestamp when provided
/// (e.g. Nix flake builds where `Cargo.toml` stays at the base series version).
///
/// Expects [releases] to be sorted newest-first (as returned by [parseGitHubReleases]).
ResolvedInstalledBuild resolveInstalledBuild({
  required String baseVersion,
  required List<AppUpdateRelease> releases,
  String gitRev = '',
  DateTime? commitTimestamp,
  String? cachedExactVersion,
}) {
  final normalizedBase = normalizeReleaseVersion(baseVersion);
  final normalizedRev = normalizeGitRev(gitRev);
  final commitUtc = commitTimestamp?.toUtc();
  final cached = cachedExactVersion != null
      ? normalizeReleaseVersion(cachedExactVersion)
      : '';
  final usableCached =
      cached.isNotEmpty && compareSemver(cached, normalizedBase) >= 0
      ? cached
      : '';

  if (releases.isEmpty) {
    return ResolvedInstalledBuild(
      version: usableCached.isNotEmpty ? usableCached : normalizedBase,
      updateAvailable: false,
    );
  }

  final latest = releases.first;

  if (normalizedRev.isNotEmpty) {
    for (final release in releases) {
      if (matchesGitCommit(normalizedRev, release.targetCommitish)) {
        return ResolvedInstalledBuild(
          version: release.version,
          updateAvailable: compareSemver(latest.version, release.version) > 0,
          matchedRelease: release,
        );
      }
    }
  }

  bool isCommitAtOrAfterRelease(DateTime ts, AppUpdateRelease rel) {
    final relTs = rel.createdAt?.toUtc() ?? rel.publishedAt?.toUtc();
    if (relTs == null) return false;
    // Exact SHA already failed above, so require strictly newer when both sides have commit SHAs.
    if (normalizeGitRev(rel.targetCommitish).isNotEmpty &&
        normalizedRev.isNotEmpty) {
      return ts.isAfter(relTs);
    }
    return !ts.isBefore(relTs);
  }

  if (normalizedRev.isNotEmpty &&
      commitUtc != null &&
      compareSemver(latest.version, normalizedBase) > 0) {
    final atOrAheadOfLatest =
        isSameMajorMinorVersion(latest.version, normalizedBase) &&
        isCommitAtOrAfterRelease(commitUtc, latest);
    AppUpdateRelease? anchor;
    for (final release in releases) {
      if (isSameMajorMinorVersion(release.version, normalizedBase) &&
          compareSemver(release.version, normalizedBase) > 0 &&
          isCommitAtOrAfterRelease(commitUtc, release)) {
        anchor = release;
        break;
      }
    }
    final shortHash = normalizedRev.substring(0, 7);
    if (anchor != null) {
      return ResolvedInstalledBuild(
        version: '${anchor.version}+$shortHash',
        updateAvailable: !atOrAheadOfLatest,
      );
    }
    if (atOrAheadOfLatest) {
      return ResolvedInstalledBuild(
        version: usableCached.isNotEmpty ? usableCached : normalizedBase,
        updateAvailable: false,
      );
    }
  }

  final fallbackVersion = usableCached.isNotEmpty
      ? usableCached
      : normalizedBase;
  return ResolvedInstalledBuild(
    version: fallbackVersion,
    updateAvailable: compareSemver(latest.version, fallbackVersion) > 0,
  );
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
  AppInstallKind kind, {
  bool? macosArm64,
}) {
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
      firstMatch(
        (n) =>
            n.endsWith('.zip') &&
            !n.contains('macos') &&
            !n.contains('darwin') &&
            n != 'repultion-gentoo.zip',
      );

  bool isArm64Name(String n) =>
      n.contains('arm64') || n.contains('aarch64') || n.contains('apple-silicon');
  bool isX64Name(String n) =>
      n.contains('x86_64') || n.contains('x64') || n.contains('intel');
  bool isUniversalName(String n) => n.contains('universal');

  AppUpdateAsset? matchMacosDmg() {
    final preferArm64 = macosArm64 ?? true;
    final dmgs = assets
        .where((a) => a.name.toLowerCase().endsWith('.dmg'))
        .toList();
    if (dmgs.isEmpty) return null;
    AppUpdateAsset? pick(bool Function(String lower) pred) {
      for (final a in dmgs) {
        if (pred(a.name.toLowerCase())) return a;
      }
      return null;
    }

    if (preferArm64) {
      return pick(isArm64Name) ??
          pick(isUniversalName) ??
          pick((n) => !isX64Name(n)) ??
          dmgs.first;
    }
    return pick(isX64Name) ??
        pick(isUniversalName) ??
        pick((n) => !isArm64Name(n)) ??
        dmgs.first;
  }

  AppUpdateAsset? matchLinuxAppImage() =>
      firstMatch(
        (n) =>
            n.endsWith('.appimage') &&
            (n.contains('x86_64') || n.contains('x64') || n.contains('amd64')),
      ) ??
      firstMatch((n) => n.endsWith('.appimage'));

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
    AppInstallKind.macosBundle => matchMacosDmg(),
    AppInstallKind.linuxAppImage => matchLinuxAppImage() ?? matchLinuxTarball(),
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
