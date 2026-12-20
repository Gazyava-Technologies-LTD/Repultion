import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import 'diag_reporter.dart';
import 'models.dart';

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
const int _maxInstallerBytes = 1024 * 1024 * 1024;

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
  final arch = _normalizedCpuArch();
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

String _normalizedCpuArch() => switch (Abi.current()) {
  Abi.windowsArm64 || Abi.macosArm64 || Abi.linuxArm64 => 'arm64',
  Abi.windowsX64 || Abi.macosX64 || Abi.linuxX64 => 'x64',
  _ => throw UnsupportedError(
    'Standalone Antigravity packages are unavailable for ${Abi.current()}',
  ),
};

String languageServerBinaryName() =>
    Platform.isWindows ? 'language_server.exe' : 'language_server';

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

/// Compares two semantic version strings (e.g. "2.39.0" vs "2.41.1").
/// Returns negative if [a] < [b], 0 if equal, positive if [a] > [b].
int compareSemver(String a, String b) {
  final pa = _parseSemverParts(a);
  final pb = _parseSemverParts(b);
  final len = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < len; i++) {
    final va = i < pa.length ? pa[i] : 0;
    final vb = i < pb.length ? pb[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }
  return 0;
}

List<int> _parseSemverParts(String raw) {
  var cleaned = raw.trim();
  if (cleaned.startsWith('v') || cleaned.startsWith('V')) {
    cleaned = cleaned.substring(1);
  }
  final dash = cleaned.indexOf('-');
  if (dash >= 0) cleaned = cleaned.substring(0, dash);
  final plus = cleaned.indexOf('+');
  if (plus >= 0) cleaned = cleaned.substring(0, plus);
  if (cleaned.isEmpty) return const [0];
  return cleaned
      .split('.')
      .map((part) => int.tryParse(part.trim()) ?? 0)
      .toList(growable: false);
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
    if (trimmed.isEmpty) return;
    final file = File(trimmed);
    try {
      if (!file.existsSync() || file.lengthSync() == 0) return;
    } on FileSystemException {
      return;
    }
    final norm = p.normalize(file.path);
    if (p.isWithin(p.absolute(managedRoot.path), p.absolute(norm)) &&
        !_isManagedBackendReady(Directory(p.dirname(norm)))) {
      return;
    }
    final key = Platform.isWindows ? norm.toLowerCase() : norm;
    if (byPath.containsKey(key)) return;
    final version = detectInstalledAntigravityVersion(norm);
    byPath[key] = InstalledBackendVersion(
      version: version,
      binaryPath: norm,
      source: source,
    );
  }

  if (managedRoot.existsSync()) {
    try {
      final binName = languageServerBinaryName();
      for (final entity in managedRoot.listSync(followLinks: false)) {
        if (entity is Directory && _isManagedBackendReady(entity)) {
          addCandidate(p.join(entity.path, binName), 'managed');
        }
      }
    } catch (e) {
      reportCaughtError('SCAN_BACKENDS', e, null, 'DEBUG');
    }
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

bool _isManagedBackendReady(Directory dir) {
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

/// Parses `https://antigravity.google/api/releases.json` (`latest.hub` + `releases`)
/// merged with optional [executionIds] and [changelogNotes], and compares against
/// [currentVersion].
BackendUpdateStatus parseHubReleaseFromApi(
  Map<String, dynamic> json, {
  String currentVersion = '',
  String? downloadUrl,
  Map<String, String> executionIds = const {},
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
    releases.add(
      HubReleaseInfo(
        version: ver,
        executionId: entry.value,
        summary: notes?.summary ?? '',
        improvements: notes?.improvements ?? const [],
        fixes: notes?.fixes ?? const [],
        patches: notes?.patches ?? const [],
      ),
    );
  }
  releases.sort((a, b) => compareSemver(b.version, a.version));

  if (currentVersion.isEmpty) {
    return BackendUpdateStatus(
      currentVersion: '',
      latestVersion: latestVersion,
      releaseDate: releaseDate,
      changelogUrl: changelogUrl,
      downloadUrl: effectiveDownloadUrl,
      updateAvailable: false,
      checked: true,
      message: 'Local version could not be detected. Latest Antigravity release is $latestVersion'
          '${releaseDate.isNotEmpty ? ' ($releaseDate)' : ''}.',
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
  final client = HttpClient()..connectionTimeout = timeout;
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
    await for (final chunk in _boundedResponse(
      response, uri, _maxUpdateMetadataBytes, elapsed, timeout, timeout,
    )) {
      body.add(chunk);
    }
    return utf8.decode(body.takeBytes());
  } finally {
    client.close(force: true);
  }
}

Stream<List<int>> _boundedResponse(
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
        final list = decoded is List
            ? decoded
            : (decoded is Map<String, dynamic> && decoded['versions'] is List
                ? decoded['versions'] as List
                : const []);
        final map = <String, String>{};
        for (final item in list) {
          if (item is Map<String, dynamic>) {
            final v = item['version']?.toString().trim() ?? '';
            final id = item['execution_id']?.toString().trim() ?? '';
            if (v.isNotEmpty && id.isNotEmpty) {
              map[v] = id;
            }
          }
        }
        return map;
      })
      .catchError((Object e) {
        reportCaughtError('UPDATE_SHA256', e, null, 'DEBUG');
        return <String, String>{};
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

  final executionIds = await executionIdsFuture;
  final changelogNotes = await changelogFuture;

  return parseHubReleaseFromApi(
    decoded,
    currentVersion: currentVersion,
    executionIds: executionIds,
    changelogNotes: changelogNotes,
    installedBackends: installedBackends,
  );
}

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

typedef SignatureCommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  Map<String, String>? environment,
});

Future<void> _backendInstallCommit = Future.value();

Future<void> verifyInstalledLanguageServer(
  String path, {
  SignatureCommandRunner runCommand = Process.run,
}) async {
  final binary = File(path).absolute;
  if (await FileSystemEntity.type(binary.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw FileSystemException('Expected a regular language_server executable', path);
  }
  final resolved = await binary.resolveSymbolicLinks();
  final before = await binary.stat();
  if (!Platform.isWindows && (before.mode & 0x49) == 0) {
    throw FileSystemException('language_server is not executable', path);
  }
  await _validateExtractedBinary(binary);
  await verifyLanguageServerSignature(
    binary.path,
    operatingSystem: Platform.operatingSystem,
    runCommand: runCommand,
  );
  final after = await binary.stat();
  if (after.size != before.size || after.modified != before.modified ||
      after.changed != before.changed || after.mode != before.mode ||
      await FileSystemEntity.type(binary.path, followLinks: false) !=
          FileSystemEntityType.file ||
      !p.equals(resolved, await binary.resolveSymbolicLinks())) {
    throw FileSystemException('language_server changed during verification', path);
  }
}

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
    Isolate.run(() => _isManagedBackendReady(dir));

Future<void> _checkInstallTargets(Directory destDir, List<String> names) =>
    Isolate.run(() => _assertNoSymlinkedInstallTargets(destDir, names));

Future<void> _publishPreparedBackend(
  Directory prepared, Directory destDir, String binName, Directory root,
) => Isolate.run(() => commitPreparedBackend(
  prepared: prepared,
  destDir: destDir,
  binName: binName,
  backupParent: root,
));

/// Downloads the official Antigravity release archive for [release] and extracts
/// ONLY `language_server(.exe)` into AgyClient's managed backends directory,
/// without installing the Electron/React desktop application.
Future<String> installLanguageServerVersion(
  HubReleaseInfo release, {
  void Function(String stage, double? progress)? onProgress,
  Directory? managedRootOverride,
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
  final root = managedRootOverride ?? managedBackendsRootDir();
  final destDir = Directory(p.join(root.path, release.version));
  final binName = languageServerBinaryName();
  final finalBin = File(p.join(destDir.path, binName));
  final targetNames = <String>[binName, '.install-size', 'version.txt'];

  await _checkInstallTargets(destDir, targetNames);

  // Already extracted locally.
  if (await _isVerifiedManagedBackendReady(
    destDir,
    finalBin,
    signatureCommandRunner,
  )) {
    return finalBin.path;
  }

  final sevenZip = Platform.isWindows ? await Isolate.run(_findSevenZipWindows) : null;
  if (Platform.isWindows && sevenZip == null) {
    throw StateError(
      '7-Zip (7z.exe) is required on Windows to extract language_server.exe without running the Electron installer. '
      'Install it via "winget install 7zip.7zip" and retry.',
    );
  }

  final tmpDir = await Directory.systemTemp.createTemp('agy_ls_install_');
  final uri = Uri.parse(packageUrl);
  final archiveName = p.basename(uri.path);
  final archiveFile = File(p.join(tmpDir.path, archiveName));

  final client = HttpClient()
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
    var receivedBytes = 0;
    final archive = await archiveFile.open(mode: FileMode.write);
    try {
      await for (final chunk in _boundedResponse(
        resp, uri, _maxInstallerBytes, elapsed, deadline, idleTimeout,
      )) {
        await archive.writeFrom(chunk);
        receivedBytes += chunk.length;
        if (totalBytes > 0) {
          final mbDone = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
          final mbTotal = (totalBytes / (1024 * 1024)).toStringAsFixed(1);
          onProgress?.call(
            'Downloading v${release.version} ($mbDone / $mbTotal MB)…',
            (receivedBytes / totalBytes).clamp(0.0, 1.0),
          );
        } else {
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

    onProgress?.call('Extracting $binName only (skipping Electron app)…', null);
    await root.create(recursive: true);
    staging = await root.createTemp('.agy-backend-');
    final prepared = await Directory(p.join(staging.path, release.version)).create();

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

    final binary = File(p.join(prepared.path, binName));
    await verifyInstalledLanguageServer(binary.path, runCommand: signatureCommandRunner);
    await File(p.join(prepared.path, '.install-size'))
        .writeAsString('${await binary.length()}', flush: true);
    await File(p.join(prepared.path, 'version.txt'))
        .writeAsString(release.version, flush: true);

    // POSIX file locks are process-wide, so also serialize commits in this isolate.
    final previousCommit = _backendInstallCommit;
    final commitDone = Completer<void>();
    _backendInstallCommit = commitDone.future;
    await previousCommit;
    try {
      final lock = await File(p.join(root.path, '.agy-install.lock'))
          .open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.blockingExclusive);
        await _checkInstallTargets(destDir, targetNames);
        if (await _isVerifiedManagedBackendReady(
          destDir,
          finalBin,
          signatureCommandRunner,
        )) {
          return finalBin.path;
        }
        await _publishPreparedBackend(prepared, destDir, binName, root);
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

Future<void> _validateExtractedBinary(File file) async {
  final binary = await file.open();
  try {
    final bytes = await binary.read(64);
    final header = ByteData.sublistView(bytes);
    final arm = _normalizedCpuArch() == 'arm64';
    var valid = false;
    if (bytes.length == 64 &&
        Platform.isWindows &&
        header.getUint16(0) == 0x4d5a) {
      final offset = header.getUint32(60, Endian.little);
      if (offset >= 64 && offset + 24 <= await binary.length()) {
        await binary.setPosition(offset);
        final pe = ByteData.sublistView(await binary.read(24));
        valid =
            pe.lengthInBytes == 24 &&
            pe.getUint32(0) == 0x50450000 &&
            pe.getUint16(4, Endian.little) == (arm ? 0xaa64 : 0x8664);
      }
    } else if (bytes.length == 64 && Platform.isLinux) {
      // The unsigned Linux binary relies on HTTPS to
      // storage.googleapis.com/antigravity-public.
      final type = header.getUint16(16, Endian.little);
      valid =
          header.getUint32(0) == 0x7f454c46 &&
          bytes[4] == 2 &&
          bytes[5] == 1 &&
          (type == 2 || type == 3) &&
          header.getUint16(18, Endian.little) == (arm ? 183 : 62);
    } else if (bytes.length == 64 && Platform.isMacOS) {
      final cpu = arm ? 0x0100000c : 0x01000007;
      final magic = header.getUint32(0);
      if (magic == 0xcffaedfe) {
        valid =
            header.getUint32(4, Endian.little) == cpu &&
            header.getUint32(12, Endian.little) == 2; // MH_EXECUTE
      } else if (magic == 0xcafebabe || magic == 0xcafebabf) {
        final count = header.getUint32(4);
        final entrySize = magic == 0xcafebabf ? 32 : 20;
        if (count > 0 &&
            count <= 32 &&
            8 + count * entrySize < await binary.length()) {
          await binary.setPosition(8);
          final entries = ByteData.sublistView(
            await binary.read(count * entrySize),
          );
          for (var index = 0; index < entries.lengthInBytes ~/ entrySize; index++) {
            if (entries.getUint32(index * entrySize) == cpu) valid = true;
          }
        }
      }
    }
    if (!valid) {
      throw const FormatException(
        'Invalid language_server executable for this platform',
      );
    }
  } finally {
    await binary.close();
  }
}

@visibleForTesting
Future<void> verifyLanguageServerSignature(
  String path, {
  required String operatingSystem,
  SignatureCommandRunner runCommand = Process.run,
}) async {
  if (operatingSystem == 'windows') {
    final systemRoot = Platform.environment['SystemRoot'];
    final powershell = systemRoot == null
        ? 'powershell.exe'
        : p.windows.join(
            systemRoot,
            r'System32\WindowsPowerShell\v1.0\powershell.exe',
          );
    final ProcessResult result;
    try {
      result = await runCommand(
        powershell,
        const [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r'$ErrorActionPreference = "Stop"; '
              r'$s = Get-AuthenticodeSignature -LiteralPath $env:AGY_VERIFY_PATH; '
              r'@{status = $s.Status.ToString(); subject = $s.SignerCertificate.Subject} '
              r'| ConvertTo-Json -Compress',
        ],
        environment: {'AGY_VERIFY_PATH': path},
      );
    } on ProcessException {
      throw StateError(
        'Cannot verify the language_server signature. '
        'Make sure Windows PowerShell is available and retry.',
      );
    }

    if (result.exitCode != 0) {
      throw const FormatException(
        'Windows PowerShell could not verify the language_server signature',
      );
    }
    final Object? signature;
    try {
      signature = jsonDecode(result.stdout as String);
    } on FormatException {
      throw const FormatException(
        'Windows PowerShell returned an unreadable signature result',
      );
    }
    if (signature is! Map<String, dynamic> || signature['status'] != 'Valid') {
      throw const FormatException(
        'The language_server Authenticode signature is invalid',
      );
    }

    final subject = signature['subject'];
    if (subject is! String || !_hasGoogleOrganization(subject)) {
      throw const FormatException('The language_server signer must be Google LLC');
    }
  } else if (operatingSystem == 'macos') {
    const codesign = '/usr/bin/codesign';
    try {
      final verified = await runCommand(codesign, [
        '--verify',
        '--strict',
        '--deep',
        path,
      ]);
      if (verified.exitCode != 0) {
        throw const FormatException(
          'The language_server code signature is invalid',
        );
      }

      final details = await runCommand(codesign, ['-dv', '--verbose=2', path]);
      if (details.exitCode != 0) {
        throw const FormatException(
          'codesign could not inspect the language_server signer',
        );
      }
      final authority = const LineSplitter()
          .convert('${details.stdout}\n${details.stderr}')
          .where((line) => line.startsWith('Authority='))
          .firstOrNull;
      // TODO: Pin TeamIdentifier once confirmed from an official binary.
      if (authority == null ||
          !RegExp(
            r'^Authority=Developer ID Application: Google LLC(?: \([A-Z0-9]{10}\))?$',
          ).hasMatch(authority)) {
        throw const FormatException(
          'The language_server signer must be Google LLC',
        );
      }
    } on ProcessException {
      throw StateError(
        'Cannot verify the language_server signature. '
        'Make sure macOS codesign is available and retry.',
      );
    }
  }
}

bool _hasGoogleOrganization(String subject) {
  // Keep separators inside quoted or escaped values in the same RDN token.
  final token = RegExp(
    r'((?:[^,+"\\]|\\[\s\S]|"(?:[^"\\]|\\[\s\S])*")+)(?:[,+]|$)',
  );
  var end = 0;
  var isGoogle = false;
  for (final match in token.allMatches(subject)) {
    if (match.start != end) return false;
    end = match.end;
    final attribute = match.group(1)!.trim();
    if (RegExp(r'^O\s*=\s*(?:Google LLC|"Google LLC")$').hasMatch(attribute)) {
      isGoogle = true;
    }
  }
  return end == subject.length && isGoogle;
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

  final payloadName = _normalizedCpuArch() == 'arm64'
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
