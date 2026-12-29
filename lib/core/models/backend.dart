final RegExp _sha256HexPattern = RegExp(r'^[a-fA-F0-9]{64}$');

/// Returns true when [value] is a valid 64-character hexadecimal SHA-256 digest.
bool isValidSha256Hex(String value) => _sha256HexPattern.hasMatch(value.trim());

class HubReleaseInfo {
  const HubReleaseInfo({
    required this.version,
    this.date = '',
    this.description = '',
    this.executionId = '',
    this.changelogUrl = '',
    this.improvementsCount = 0,
    this.fixesCount = 0,
    this.patchesCount = 0,
    this.summary = '',
    this.improvements = const [],
    this.fixes = const [],
    this.patches = const [],
    this.packageSha256 = '',
    this.packageSize,
  });

  final String version;
  final String date;
  final String description;
  final String executionId;
  final String changelogUrl;
  final int improvementsCount;
  final int fixesCount;
  final int patchesCount;
  final String summary;
  final List<String> improvements;
  final List<String> fixes;
  final List<String> patches;
  final String packageSha256;
  final int? packageSize;

  bool get canDirectInstall => executionId.isNotEmpty;
  bool get hasPackageSha256 => isValidSha256Hex(packageSha256);
  bool get hasDetailedNotes =>
      summary.isNotEmpty ||
      improvements.isNotEmpty ||
      fixes.isNotEmpty ||
      patches.isNotEmpty;

  String get changesSummaryLabel {
    final parts = <String>[];
    final imp = improvements.isNotEmpty ? improvements.length : improvementsCount;
    final fix = fixes.isNotEmpty ? fixes.length : fixesCount;
    final pat = patches.isNotEmpty ? patches.length : patchesCount;
    if (imp > 0) parts.add('$imp improvement${imp == 1 ? '' : 's'}');
    if (fix > 0) parts.add('$fix fix${fix == 1 ? '' : 'es'}');
    if (pat > 0) parts.add('$pat patch${pat == 1 ? '' : 'es'}');
    return parts.join(' · ');
  }
}

class InstalledBackendVersion {
  const InstalledBackendVersion({
    required this.version,
    required this.binaryPath,
    required this.source, // managed | system | custom
    this.sizeBytes,
  });

  final String version;
  final String binaryPath;
  final String source;
  final int? sizeBytes;
}

class BackendUpdateStatus {
  const BackendUpdateStatus({
    this.currentVersion = '',
    this.latestVersion = '',
    this.releaseDate = '',
    this.changelogUrl = '',
    this.downloadUrl = '',
    this.updateAvailable = false,
    this.checked = false,
    this.hasError = false,
    this.message = '',
    this.releases = const [],
    this.installedBackends = const [],
  });

  final String currentVersion;
  final String latestVersion;
  final String releaseDate;
  final String changelogUrl;
  final String downloadUrl;
  final bool updateAvailable;
  final bool checked;
  final bool hasError;
  final String message;
  final List<HubReleaseInfo> releases;
  final List<InstalledBackendVersion> installedBackends;

  bool get isUpToDate =>
      checked && !hasError && !updateAvailable && currentVersion.isNotEmpty;

  HubReleaseInfo? releaseByVersion(String version) {
    final v = version.trim();
    if (v.isEmpty) return null;
    for (final r in releases) {
      if (r.version == v) return r;
    }
    return null;
  }

  InstalledBackendVersion? installedByVersion(String version) {
    final v = version.trim();
    if (v.isEmpty) return null;
    for (final b in installedBackends) {
      if (b.version == v) return b;
    }
    return null;
  }

  BackendUpdateStatus copyWith({
    String? currentVersion,
    String? latestVersion,
    String? releaseDate,
    String? changelogUrl,
    String? downloadUrl,
    bool? updateAvailable,
    bool? checked,
    bool? hasError,
    String? message,
    List<HubReleaseInfo>? releases,
    List<InstalledBackendVersion>? installedBackends,
  }) =>
      BackendUpdateStatus(
        currentVersion: currentVersion ?? this.currentVersion,
        latestVersion: latestVersion ?? this.latestVersion,
        releaseDate: releaseDate ?? this.releaseDate,
        changelogUrl: changelogUrl ?? this.changelogUrl,
        downloadUrl: downloadUrl ?? this.downloadUrl,
        updateAvailable: updateAvailable ?? this.updateAvailable,
        checked: checked ?? this.checked,
        hasError: hasError ?? this.hasError,
        message: message ?? this.message,
        releases: releases ?? this.releases,
        installedBackends: installedBackends ?? this.installedBackends,
      );

  factory BackendUpdateStatus.fromJson(Map<String, dynamic> json) {
    final st = (json['status'] as Map<String, dynamic>?) ?? json;
    final current = st['currentVersion']?.toString().trim() ?? '';
    final latest = st['latestVersion']?.toString().trim() ?? '';
    final available = st['updateAvailable'] == true;
    final hasData = current.isNotEmpty || latest.isNotEmpty || available;
    return BackendUpdateStatus(
      currentVersion: current,
      latestVersion: latest,
      releaseDate: st['releaseDate']?.toString().trim() ?? '',
      changelogUrl: st['changelogUrl']?.toString().trim() ?? '',
      downloadUrl: st['downloadUrl']?.toString().trim() ?? '',
      updateAvailable: available,
      checked: hasData,
    );
  }
}
