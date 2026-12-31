import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../diag_reporter.dart';
import 'handoff.dart';
import 'installation.dart';
import 'integrity.dart';
import 'releases.dart';
import 'state.dart';
import 'transfer.dart';
import 'verification.dart' show verifyMinisign;
import 'version.dart' show compareSemver;

/// Minimum gap between automatic (non-forced) release checks.
const Duration kAppUpdateAutoThrottle = Duration(minutes: 30);

/// Default interval between background release checks when enabled.
const Duration kAppUpdateAutoInterval = Duration(hours: 6);

const Duration _kLeftoverRetention = Duration(minutes: 10);

/// Returns true when [releaseVersion] requires a `SHA256SUMS.minisig`
/// signature for [cutoverVersion], failing closed on empty or non-semver tags.
@visibleForTesting
bool requiresUpdateSignature(String releaseVersion, String cutoverVersion) {
  final trimmed = releaseVersion.trim();
  return trimmed.isEmpty ||
      !isStableReleaseTag(trimmed) ||
      compareSemver(trimmed, cutoverVersion) >= 0;
}

/// Self-contained controller for Repultion in-app OTA update checks, verified
/// downloads, persistence, and platform-native installer handoff.
class AppUpdateController extends ChangeNotifier {
  AppUpdateController({
    String currentVersion = kRepultionAppVersion,
    String currentGitRev = kRepultionGitRev,
    DateTime? currentCommitTimestamp,
    String? operatingSystem,
    bool? macosArm64,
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
    this._autoCheckThrottle = kAppUpdateAutoThrottle,
    this._autoCheckInterval = kAppUpdateAutoInterval,
    this._helperStartTimeout = kAppUpdateHelperStartTimeout,
    this._releasesApiUrl = kRepultionReleasesApiUrl,
    this._updatePublicKey = kRepultionUpdatePublicKey,
    this._signatureCutoverVersion = kRepultionUpdateSignatureCutoverVersion,
  }) : _baseCurrentVersion = normalizeReleaseVersion(currentVersion),
       _currentGitRev = normalizeGitRev(currentGitRev),
       _currentCommitTimestamp =
           (currentCommitTimestamp ??
                   parseBuildCommitTimestamp(kRepultionCommitTimestampRaw))
               ?.toUtc(),
       _operatingSystem = operatingSystem ?? Platform.operatingSystem,
       _macosArm64Override = macosArm64,
       _httpClientFactory = httpClientFactory ?? createUpdateHttpClient,
       _processRunner = processRunner ?? Process.run,
       _processStarter = processStarter ?? _defaultProcessStart,
       _openUrl = openUrl ?? _defaultOpenUrl,
       _exitProcess = exitProcess ?? _defaultExitProcess,
       _now = now ?? DateTime.now,
       _fileSha256 = fileSha256 ?? sha256FileInIsolate,
       _state = AppUpdateState(
         currentVersion: normalizeReleaseVersion(currentVersion),
       );

  final String _baseCurrentVersion;
  final String _currentGitRev;
  final DateTime? _currentCommitTimestamp;
  final String _operatingSystem;
  final bool? _macosArm64Override;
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
  final Duration _autoCheckThrottle;
  final Duration _autoCheckInterval;
  final Duration _helperStartTimeout;
  final String _releasesApiUrl;
  final String _updatePublicKey;
  final String _signatureCutoverVersion;

  AppUpdateState _state;
  AppUpdateState get state => _state;
  bool get shouldShowBanner => _state.showBanner;

  /// Returns `true` when the update dialog should be prompted automatically
  /// according to the KeqDroid cadence (at most once per session and once per
  /// [AppUpdateState.promptIntervalDays] days, respecting [skippedVersion]).
  bool get shouldAutoPrompt {
    if (!_state.hasUpdate || _state.isSkipped || _state.isBusy) return false;
    final days = _state.promptIntervalDays;
    if (days <= 0) return false;
    final latest = _state.result?.latestVersion ?? '';
    if (latest.isEmpty) return false;
    if (_sessionAutoPromptedVersion != null &&
        compareSemver(_sessionAutoPromptedVersion!, latest) == 0) {
      return false;
    }
    final last = _state.lastAutoPromptedAt;
    if (last == null) return true;
    final since = _now().difference(last);
    return since.isNegative || since >= Duration(days: days);
  }

  bool _disposed = false;
  Future<void>? _persistedLoadFuture;
  Future<void> _persistQueue = Future<void>.value();
  bool _autoChecksEnabled = false;
  String? _persistedResolvedGitRev;
  String? _persistedResolvedVersion;
  bool _resolvedVersionSaved = false;
  String? _sessionAutoPromptedVersion;
  Timer? _autoCheckTimer;
  Future<AppUpdateCheckResult?>? _inFlightCheck;
  bool _inFlightCheckForced = false;
  int _checkGeneration = 0;

  late final _transfer = AppUpdateTransfer(
    httpClientFactory: _httpClientFactory,
    currentVersion: () => _state.currentVersion,
    isCancelled: _isCancelled,
  );

  late final _handoff = AppUpdateHandoff(
    operatingSystem: _operatingSystem,
    executablePath: _executablePath,
    environment: _environment,
    processRunner: _processRunner,
    processStarter: _processStarter,
    beforeRestart: _beforeRestart,
    exitProcess: _exitProcess,
    dataDir: _dataDir,
    tempDir: _tempDir,
    openReleasePage: openReleasePage,
    helperStartTimeout: _helperStartTimeout,
  );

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

  String get _effectiveExecutablePath =>
      _executablePath ?? Platform.resolvedExecutable;

  Map<String, String> get _effectiveEnvironment =>
      _environment ?? Platform.environment;

  void _emit(AppUpdateState next) {
    if (_disposed) return;
    _state = next;
    notifyListeners();
  }

  Future<Directory> _dataDir() async => _dataDirResolver != null
      ? await _dataDirResolver()
      : resolveDefaultAppUpdateDataDir(
          operatingSystem: _operatingSystem,
          environment: _effectiveEnvironment,
        );

  Future<File> _stateFile() async =>
      File(p.join((await _dataDir()).path, 'app_update_state.json'));

  Future<File> _lastResultFile() async =>
      File(p.join((await _dataDir()).path, kAppUpdateLastResultFileName));

  /// Reads and removes `<appDataDir>/last_update_result.json`, surfacing any
  /// failed update attempt in [state].
  Future<AppUpdateLastResult?> readLastUpdateResult() async {
    File file;
    try {
      file = await _lastResultFile();
      if (!await file.exists()) return null;
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_RESULT_LOCATE', e, st, 'DEBUG');
      return null;
    }

    AppUpdateLastResult? parsed;
    try {
      final raw = await file.readAsString();
      parsed = AppUpdateLastResult.fromJson(jsonDecode(raw));
      if (parsed == null) {
        reportCaughtError(
          'APP_UPDATER_RESULT_FORMAT',
          const FormatException('Invalid last_update_result.json payload.'),
          null,
          'WARN',
        );
      }
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_RESULT_READ', e, st, 'WARN');
    } finally {
      try {
        if (await file.exists()) await file.delete();
      } catch (e, st) {
        reportCaughtError('APP_UPDATER_RESULT_DELETE', e, st, 'DEBUG');
      }
    }

    if (parsed != null && !parsed.ok) {
      final detail = parsed.message.isNotEmpty
          ? parsed.message
          : 'Update failed (exit code ${parsed.code}).';
      final versionSuffix = parsed.version.isNotEmpty
          ? ' (v${parsed.version})'
          : '';
      final errorText = 'Previous update failed$versionSuffix: $detail';
      reportCaughtError('APP_UPDATER_RESULT', errorText, null, 'ERROR');
      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.error,
          stageMessage: '',
          errorMessage: errorText,
          bannerDismissed: false,
        ),
      );
    }
    return parsed;
  }

  Future<Directory> _tempDir() async {
    if (_tempDirResolver != null) return _tempDirResolver();
    return Directory.systemTemp;
  }

  /// Loads `skippedVersion` and commit-scoped resolved version from disk.
  Future<void> loadPersistedState() {
    if (_disposed) return Future<void>.value();
    final existing = _persistedLoadFuture;
    if (existing != null) return existing;
    final future = _readPersistedState();
    _persistedLoadFuture = future;
    return future;
  }

  Future<void> _readPersistedState() async {
    try {
      final file = await _stateFile();
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final skipped = decoded['skippedVersion']?.toString().trim();
      final savedGitRev = normalizeGitRev(
        decoded['resolvedGitRev']?.toString() ?? '',
      );
      final savedVersionRaw = decoded['resolvedVersion']?.toString().trim() ?? '';
      final savedVersion = savedVersionRaw.isNotEmpty
          ? normalizeReleaseVersion(savedVersionRaw)
          : '';
      final rawInterval = (decoded['promptIntervalDays'] as num?)?.toInt();
      final intervalDays =
          (rawInterval != null &&
              kAppUpdatePromptIntervals.contains(rawInterval))
          ? rawInterval
          : _state.promptIntervalDays;
      final lastPromptRaw = decoded['lastAutoPromptedAt']?.toString().trim();
      final lastPromptAt =
          (lastPromptRaw != null && lastPromptRaw.isNotEmpty)
          ? DateTime.tryParse(lastPromptRaw)
          : null;
      if (_disposed) return;
      String? resolvedCurrentVersion;
      if (_currentGitRev.isNotEmpty &&
          matchesGitCommit(_currentGitRev, savedGitRev) &&
          savedVersion.isNotEmpty &&
          compareSemver(savedVersion, _baseCurrentVersion) >= 0) {
        _persistedResolvedGitRev = _currentGitRev;
        _persistedResolvedVersion = savedVersion;
        _resolvedVersionSaved = true;
        resolvedCurrentVersion = savedVersion;
      }
      _emit(
        _state.copyWith(
          currentVersion: resolvedCurrentVersion,
          skippedVersion: (skipped != null && skipped.isNotEmpty)
              ? normalizeReleaseVersion(skipped)
              : null,
          clearSkippedVersion: skipped == null || skipped.isEmpty,
          promptIntervalDays: intervalDays,
          lastAutoPromptedAt: lastPromptAt,
        ),
      );
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_LOAD', e, st, 'DEBUG');
    }
  }

  Future<bool> _persistState() {
    final next = _persistQueue.then((_) => _writePersistedState());
    _persistQueue = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  Future<bool> _writePersistedState() async {
    try {
      final file = await _stateFile();
      await file.parent.create(recursive: true);
      final payload = jsonEncode({
        if (_state.skippedVersion != null && _state.skippedVersion!.isNotEmpty)
          'skippedVersion': _state.skippedVersion,
        'promptIntervalDays': _state.promptIntervalDays,
        if (_state.lastAutoPromptedAt != null)
          'lastAutoPromptedAt': _state.lastAutoPromptedAt!
              .toUtc()
              .toIso8601String(),
        if (_persistedResolvedGitRev != null &&
            _persistedResolvedGitRev!.isNotEmpty &&
            _persistedResolvedVersion != null &&
            _persistedResolvedVersion!.isNotEmpty) ...{
          'resolvedGitRev': _persistedResolvedGitRev,
          'resolvedVersion': _persistedResolvedVersion,
        },
      });
      final tmp = File(
        '${file.path}.tmp.${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        await tmp.writeAsString(payload, flush: true);
        try {
          await tmp.rename(file.path);
        } catch (e, st) {
          reportCaughtError('APP_UPDATER_RENAME', e, st, 'DEBUG');
          await file.writeAsString(payload, flush: true);
        }
      } finally {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (cleanupErr, cleanupSt) {
          reportCaughtError(
            'APP_UPDATER_CLEANUP',
            cleanupErr,
            cleanupSt,
            'DEBUG',
          );
        }
      }
      return true;
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_SAVE', e, st, 'DEBUG');
      return false;
    }
  }

  /// Suppresses banners for [version] (manual checks still show it).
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
            isNixInstall: currentResult.isNixInstall,
            checkedAt: currentResult.checkedAt,
            isSkipped:
                currentResult.latestVersion.isNotEmpty &&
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

  /// Updates how frequently automatic update dialogs may be shown (`1`, `3`, `7`, or `0` = off).
  Future<void> setPromptIntervalDays(int days) async {
    if (!kAppUpdatePromptIntervals.contains(days)) return;
    if (_state.promptIntervalDays == days) return;
    _emit(_state.copyWith(promptIntervalDays: days));
    await _persistState();
  }

  /// Records that an update dialog for [version] was shown so it is not
  /// auto-prompted again during this session or within [promptIntervalDays].
  Future<void> markAutoPromptShown(String version) async {
    final normalized = normalizeReleaseVersion(version);
    if (normalized.isEmpty) return;
    _sessionAutoPromptedVersion = normalized;
    _emit(_state.copyWith(lastAutoPromptedAt: _now()));
    await _persistState();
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
      unawaited(_startupCheck());
    } else {
      unawaited(readLastUpdateResult());
    }
  }

  Future<void> _startupCheck() async {
    await sweepLeftovers();
    if (_disposed) return;
    final lastResult = await readLastUpdateResult();
    if (_disposed) return;
    if (lastResult != null && !lastResult.ok) return;
    await checkForUpdates(force: false);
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
    if (_operatingSystem == 'macos') {
      return detectMacosInstallKind(executablePath: _effectiveExecutablePath);
    }
    if (_operatingSystem == 'linux') {
      return detectLinuxInstallKind(
        executablePath: _effectiveExecutablePath,
        environment: _effectiveEnvironment,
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
    bool isStale() =>
        _disposed || _state.isBusy || checkGen != _checkGeneration;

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
      final isNixInstall =
          installKind == AppInstallKind.linuxReadOnly &&
          _effectiveExecutablePath.startsWith('/nix/store/');
      if (isStale()) return _state.result;
      final body = await _transfer.getText(_releasesApiUrl);
      if (isStale()) return _state.result;
      final releases = parseGitHubReleases(jsonDecode(body));
      final now = _now();

      if (releases.isEmpty) {
        final result = AppUpdateCheckResult(
          currentVersion: _state.currentVersion,
          installKind: installKind,
          updateAvailable: false,
          openInBrowser: false,
          isNixInstall: isNixInstall,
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
      final resolved = resolveInstalledBuild(
        baseVersion: _baseCurrentVersion,
        releases: releases,
        gitRev: _currentGitRev,
        commitTimestamp: _currentCommitTimestamp,
        cachedExactVersion: _persistedResolvedVersion,
      );
      final effectiveCurrentVersion = resolved.version;
      final isNewer = resolved.updateAvailable;
      final asset = isNewer
          ? selectReleaseAsset(
              latest.assets,
              installKind,
              macosArm64:
                  _macosArm64Override ??
                  Platform.version.toLowerCase().contains('arm64'),
            )
          : null;
      final openInBrowser =
          isNewer && (!installKind.supportsInAppInstall || asset == null);
      final skipped =
          isNewer &&
          _state.skippedVersion != null &&
          compareSemver(_state.skippedVersion!, latest.version) == 0;

      final result = AppUpdateCheckResult(
        currentVersion: effectiveCurrentVersion,
        release: latest,
        asset: asset,
        installKind: installKind,
        updateAvailable: isNewer,
        openInBrowser: openInBrowser,
        isNixInstall: isNixInstall,
        isSkipped: skipped,
        checkedAt: now,
      );

      final bannerReset =
          force ||
          (isNewer &&
              (prevResult == null ||
                  prevResult.latestVersion != latest.version));

      if (isStale()) return _state.result;
      final shouldPersistResolved =
          resolved.matchedRelease != null &&
          _currentGitRev.isNotEmpty &&
          (!_resolvedVersionSaved ||
              _persistedResolvedGitRev != _currentGitRev ||
              _persistedResolvedVersion != effectiveCurrentVersion);
      if (shouldPersistResolved) {
        _persistedResolvedGitRev = _currentGitRev;
        _persistedResolvedVersion = effectiveCurrentVersion;
        _resolvedVersionSaved = false;
      }
      _emit(
        _state.copyWith(
          currentVersion: effectiveCurrentVersion,
          phase: isNewer ? AppUpdatePhase.available : AppUpdatePhase.upToDate,
          result: result,
          lastCheckedAt: now,
          stageMessage: '',
          clearError: true,
          bannerDismissed: bannerReset ? false : _state.bannerDismissed,
        ),
      );
      if (shouldPersistResolved && !_disposed) {
        final saved = await _persistState();
        if (saved &&
            !_disposed &&
            _persistedResolvedGitRev == _currentGitRev &&
            _persistedResolvedVersion == effectiveCurrentVersion) {
          _resolvedVersionSaved = true;
        }
      }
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
          bannerDismissed: !force,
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
          bannerDismissed: false,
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
          bannerDismissed: false,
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
    _transfer.cancel();
    _emit(
      _state.copyWith(
        phase: _state.hasUpdate
            ? AppUpdatePhase.available
            : AppUpdatePhase.idle,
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
          bannerDismissed: false,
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
          bannerDismissed: false,
        ),
      );
      return false;
    }
    final configuredPublicKey = _updatePublicKey.trim();
    if (configuredPublicKey.isNotEmpty) {
      final sumsSigAsset = release.sumsSignatureAsset;
      if (sumsSigAsset == null) {
        if (requiresUpdateSignature(
          release.version,
          _signatureCutoverVersion,
        )) {
          _emit(
            _state.copyWith(
              phase: AppUpdatePhase.error,
              errorMessage:
                  'Release ${release.tagName} does not include SHA256SUMS.minisig; refusing unsigned update.',
              bannerDismissed: false,
            ),
          );
          return false;
        }
      } else if (!isSafeHttpsUpdateUrl(sumsSigAsset.downloadUrl)) {
        _emit(
          _state.copyWith(
            phase: AppUpdatePhase.error,
            errorMessage:
                'Refusing to download SHA256SUMS.minisig from an invalid signature URL.',
            bannerDismissed: false,
          ),
        );
        return false;
      }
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

      final isPortableZip =
          check.installKind == AppInstallKind.windowsPortable &&
          asset.name.toLowerCase().endsWith('.zip');
      var usedDelta = false;
      if (isPortableZip) {
        final cacheFile = await _portableZipCacheFile();
        if (await cacheFile.exists()) {
          try {
            final delta = await _transfer.downloadDeltaZip(
              asset.downloadUrl,
              baseZip: cacheFile,
              target: downloadedFile,
              generation: gen,
              onProgress: (received, total) => _emit(
                _state.copyWith(receivedBytes: received, totalBytes: total),
              ),
            );
            if (delta != null) {
              usedDelta = true;
            }
          } on AppUpdateCancelledException {
            rethrow;
          } catch (e, st) {
            if (_isCancelled(gen)) throw const AppUpdateCancelledException();
            reportCaughtError('APP_UPDATER_DELTA_FALLBACK', e, st, 'DEBUG');
          }
        }
      }

      if (!usedDelta) {
        await _transfer.download(
          asset.downloadUrl,
          downloadedFile,
          expectedSize: asset.size,
          onProgress: (received, total) =>
              _emit(_state.copyWith(receivedBytes: received, totalBytes: total)),
          generation: gen,
        );
      }
      if (_isCancelled(gen)) throw const AppUpdateCancelledException();

      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.verifying,
          stageMessage: configuredPublicKey.isNotEmpty
              ? 'Verifying update signature and SHA-256 checksum…'
              : 'Verifying SHA-256 checksum…',
          clearError: true,
        ),
      );

      final sumsBytes = await _transfer.getBytes(
        release.sumsAsset!.downloadUrl,
        generation: gen,
      );
      if (_isCancelled(gen)) throw const AppUpdateCancelledException();

      if (configuredPublicKey.isNotEmpty) {
        final sumsSigAsset = release.sumsSignatureAsset;
        if (sumsSigAsset != null) {
          final String sigText;
          try {
            sigText = await _transfer.getText(
              sumsSigAsset.downloadUrl,
              generation: gen,
            );
          } on AppUpdateCancelledException {
            rethrow;
          } catch (e) {
            if (_isCancelled(gen)) throw const AppUpdateCancelledException();
            throw AppUpdateIntegrityException(
              'Failed to download or decode SHA256SUMS.minisig for ${release.tagName}: ${_formatError(e)}',
            );
          }
          if (_isCancelled(gen)) throw const AppUpdateCancelledException();
          final signatureValid = await verifyMinisign(
            sumsBytes,
            sigText,
            configuredPublicKey,
          );
          if (!signatureValid) {
            throw AppUpdateIntegrityException(
              'Invalid SHA256SUMS.minisig signature for ${release.tagName}.',
            );
          }
        } else {
          // Pre-cutover release: policy check above already blocked >= cutover.
          reportCaughtError(
            'APP_UPDATER_SIGNATURE_MISSING',
            'Release ${release.tagName} has no SHA256SUMS.minisig (below cutover $_signatureCutoverVersion); verifying SHA-256 only.',
            null,
            'WARN',
          );
        }
      } else {
        reportCaughtError(
          'APP_UPDATER_NO_PUBLIC_KEY',
          'Update public key is not configured; verifying ${release.tagName} with SHA-256 only.',
          null,
          'WARN',
        );
      }

      final sumsManifest = utf8.decode(sumsBytes);
      final expectedHash = parseSha256SumsLine(sumsManifest, asset.name);
      if (expectedHash == null) {
        throw AppUpdateIntegrityException(
          'SHA256SUMS does not contain an entry for ${asset.name}.',
        );
      }

      var actualHash = await _fileSha256(downloadedFile.path);
      if (_isCancelled(gen)) throw const AppUpdateCancelledException();
      if (actualHash.toLowerCase() != expectedHash.toLowerCase() && usedDelta) {
        reportCaughtError(
          'APP_UPDATER_DELTA_CHECKSUM',
          'Delta-assembled ${asset.name} failed SHA-256 check; retrying full download.',
          null,
          'WARN',
        );
        try {
          if (await downloadedFile.exists()) await downloadedFile.delete();
        } catch (e, st) {
          reportCaughtError('APP_UPDATER_DELTA_DELETE', e, st, 'DEBUG');
        }
        _emit(
          _state.copyWith(
            phase: AppUpdatePhase.downloading,
            receivedBytes: 0,
            totalBytes: asset.size,
            stageMessage: 'Downloading Repultion v${release.version}…',
            clearError: true,
          ),
        );
        await _transfer.download(
          asset.downloadUrl,
          downloadedFile,
          expectedSize: asset.size,
          onProgress: (received, total) =>
              _emit(_state.copyWith(receivedBytes: received, totalBytes: total)),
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
        actualHash = await _fileSha256(downloadedFile.path);
        if (_isCancelled(gen)) throw const AppUpdateCancelledException();
      }
      if (actualHash.toLowerCase() != expectedHash.toLowerCase()) {
        throw AppUpdateIntegrityException(
          'Checksum mismatch for ${asset.name} '
          '(expected $expectedHash, got $actualHash).',
        );
      }

      if (isPortableZip) {
        await _savePortableZipCache(downloadedFile);
      }

      _emit(
        _state.copyWith(
          phase: AppUpdatePhase.applying,
          stageMessage: 'Preparing update installation…',
          clearError: true,
        ),
      );

      final restarted = await _handoff.applyVerifiedAsset(
        downloadedFile,
        downloadDir: downloadDir,
        asset: asset,
        targetVersion: release.version,
      );
      if (!restarted) {
        await deleteUpdateDirectory(downloadDir);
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
      await deleteUpdateDirectory(downloadDir);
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
      await deleteUpdateDirectory(downloadDir);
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
            bannerDismissed: false,
          ),
        );
      }
      return false;
    }
  }

  /// Removes stale temporary OTA files/folders older than [_kLeftoverRetention]
  /// without following symlinks.
  Future<void> sweepLeftovers({Directory? directory, DateTime? now}) async {
    try {
      final root = directory ?? await _tempDir();
      final rootType = await FileSystemEntity.type(
        root.path,
        followLinks: false,
      );
      if (rootType != FileSystemEntityType.directory) return;
      final cutoff = (now ?? _now()).subtract(_kLeftoverRetention);
      await for (final entity in root.list(followLinks: false)) {
        if (!p.basename(entity.path).startsWith(kRepultionOtaTempPrefix)) {
          continue;
        }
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
          reportCaughtError('APP_UPDATER_SWEEP_ITEM', e, st, 'DEBUG');
        }
      }
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_SWEEP', e, st, 'DEBUG');
    }
  }

  Future<File> _portableZipCacheFile() async => File(
    p.join((await _dataDir()).path, 'portable-update', 'latest.zip'),
  );

  Future<void> _savePortableZipCache(File verifiedZip) async {
    try {
      final cacheFile = await _portableZipCacheFile();
      await cacheFile.parent.create(recursive: true);
      final tmp = File(
        '${cacheFile.path}.tmp.${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        await verifiedZip.copy(tmp.path);
        try {
          if (await cacheFile.exists()) await cacheFile.delete();
          await tmp.rename(cacheFile.path);
        } catch (e, st) {
          reportCaughtError('APP_UPDATER_CACHE_RENAME', e, st, 'DEBUG');
          await verifiedZip.copy(cacheFile.path);
        }
      } finally {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (e, st) {
          reportCaughtError('APP_UPDATER_CACHE_CLEANUP', e, st, 'DEBUG');
        }
      }
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_CACHE_SAVE', e, st, 'DEBUG');
    }
  }

  bool _isCancelled(int generation) =>
      _disposed || _downloadCancelled || generation != _downloadGeneration;

  /// Sanitizes an untrusted asset filename, stripping any path segments or
  /// traversal markers (`..`) and non-filename characters.
  static String sanitizeUpdateFilename(String name) =>
      AppUpdateHandoff.sanitizeUpdateFilename(name);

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
    _transfer.cancel(disposing: true);
    super.dispose();
  }
}
