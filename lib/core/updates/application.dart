import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../diag_reporter.dart';
import 'version.dart' show compareSemver;

import 'installation.dart';
import 'integrity.dart';
import 'releases.dart';
import 'state.dart';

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
       _fileSha256 = fileSha256 ?? sha256FileInIsolate,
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

  // Platform-Specific Application & Restart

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
        await probeWritableDir(p.posix.dirname(target))) {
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
