import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import '../agy_ffi.dart';
import '../diag_reporter.dart';
import '../models.dart';
import '../session.dart';
import '../update_checker.dart';

typedef LocalBackends = ({
  String version,
  List<InstalledBackendVersion> installed,
});

typedef LocalBackendsReader = Future<LocalBackends> Function(
  String? activePath,
  String? discoveredPath,
  Directory? managedRoot,
);

typedef AlphaGateContext = ({
  int serverContext,
  int installationGeneration,
  int? pid,
  int port,
  String state,
  String? activePath,
  String? discoveredPath,
  String? configuredPath,
  String? managedPath,
  bool enabled,
});

typedef AlphaGateRead = ({AlphaGateContext context, int sequence});

LocalBackends readLocalBackendFiles(
  String? activePath,
  String? discoveredPath,
  Directory? managedRoot,
) => (
  version: detectInstalledAntigravityVersion(activePath),
  installed: scanInstalledBackends(
    activeBinaryPath: activePath,
    discoveredBinaryPath: discoveredPath,
    managedRootOverride: managedRoot,
  ),
);

Future<LocalBackends> _readLocalBackendsInIsolate(
  String? activePath,
  String? discoveredPath,
  Directory? managedRoot,
) => Isolate.run(
  () => readLocalBackendFiles(activePath, discoveredPath, managedRoot),
);

Future<Map<String, dynamic>> _readAlphaGateInIsolate() => Isolate.run(() {
  final backend = AgyCoreFfi.loadOrMock();
  if (backend is! AgyCoreFfi) {
    throw StateError(backend.loadError ?? 'Native core unavailable');
  }
  return backend.getAlphaGateState();
});

class BackendUpdates {
  BackendUpdates({
    required this._session,
    required this._notify,
    required this._readManagedBackendsOverrideDir,
    required this._readActiveBackendBinaryPath,
    Future<Map<String, dynamic>> Function()? readAlphaGateState,
    LocalBackendsReader? readLocalBackends,
    required this._backend,
    required this._setInAppNotice,
    required this._updateClientSettings,
    required this._saveClientSettings,
    required this._startServer,
    required this._callInstallAndSwitchBackendVersion,
    required this._launchExternalUrl,
  }) : _readAlphaGateState = readAlphaGateState ?? _readAlphaGateInIsolate,
       _readLocalBackends = readLocalBackends ?? _readLocalBackendsInIsolate;

  final ServerSession _session;
  final NotifyChanges _notify;
  final Directory? Function() _readManagedBackendsOverrideDir;
  final String? Function() _readActiveBackendBinaryPath;
  final Future<Map<String, dynamic>> Function() _readAlphaGateState;
  final LocalBackendsReader _readLocalBackends;
  final AgyCoreBackend _backend;
  final void Function(String) _setInAppNotice;
  final void Function(ClientSettings) _updateClientSettings;
  final Future<bool> Function(ClientSettings, {bool notify})
  _saveClientSettings;
  final void Function({String? binaryPath}) _startServer;
  final Future<void> Function(HubReleaseInfo)
  _callInstallAndSwitchBackendVersion;
  final Future<void> Function(String) _launchExternalUrl;
  int _backendSwitchRequest = 0;

  BackendUpdateStatus backendUpdateStatus = const BackendUpdateStatus();

  bool backendUpdateBannerDismissed = false;
  bool _checkingBackendUpdates = false;
  int _backendUpdateRequest = 0;
  String? switchingBackendPath;
  bool _applyingBackendUpdate = false;
  String? _installingBackendVersion;
  String _backendInstallStage = '';
  double? _backendInstallProgress;
  String _alphaGateState = 'unknown';
  bool _alphaGateCanRestore = false;
  final Set<String> _failedManagedVerification = {};
  Future<void> Function(String path)? debugVerifyInstalledBackend;
  SignatureCommandRunner? debugSignatureCommandRunner;
  String? _alphaGateBinaryPath;
  int _alphaReadSequence = 0;
  int _alphaInstallationGeneration = 0;
  int _lastAppliedAlphaRead = 0;
  AlphaGateContext? _requestedAlphaContext;
  AlphaGateContext? _lastAlphaContext;
  Future<void>? _alphaRefresh;
  int _localReadSequence = 0;
  Future<void>? _localRefresh;

  Future<void>? get localRefresh => _localRefresh;

  bool get showBackendUpdateBanner =>
      backendUpdateStatus.updateAvailable && !backendUpdateBannerDismissed;

  bool get checkingBackendUpdates => _checkingBackendUpdates;

  bool get applyingBackendUpdate => _applyingBackendUpdate;

  String? get installingBackendVersion => _installingBackendVersion;

  String get backendInstallStage => _backendInstallStage;

  double? get backendInstallProgress => _backendInstallProgress;

  String get alphaGateState => _alphaGateState;

  bool get alphaGateCanRestore => _alphaGateCanRestore;

  bool get effectiveAlphaOverride =>
      (_alphaGateState == 'patched' && !_alphaGateCanRestore)
      ? true
      : _session.settings.alphaChannelOverride;

  String? get activeBackendBinaryPath =>
      _session.serverStatus.binaryPath ??
      _session.settings.languageServerPath ??
      _session.discoveredBinaryPath;

  void dismissBackendUpdateBanner() {
    backendUpdateBannerDismissed = true;
    _notify({ChangeSlice.server});
  }

  Directory? get managedBackendsOverrideDir {
    final raw = _session.settings.managedBackendsDir?.trim() ?? '';
    return raw.isEmpty ? null : Directory(raw);
  }

  String get effectiveBackendsFolderPath =>
      _readManagedBackendsOverrideDir()?.path ?? managedBackendsRootDir().path;

  Future<void> refreshLocalBackendsState() {
    unawaited(refreshAlphaGateState());
    return _localRefresh = _refreshLocalBackendsState();
  }

  Future<void> _refreshLocalBackendsState() async {
    final activePath = _readActiveBackendBinaryPath();
    final discoveredPath = _session.discoveredBinaryPath;
    final managedRoot = _readManagedBackendsOverrideDir();
    final isError = _session.serverStatus.isError;
    final sequence = ++_localReadSequence;
    try {
      final local = await _readLocalBackends(
        activePath,
        discoveredPath,
        managedRoot,
      );
      if (_session.disposed ||
          sequence != _localReadSequence ||
          activePath != _readActiveBackendBinaryPath() ||
          discoveredPath != _session.discoveredBinaryPath ||
          isError != _session.serverStatus.isError ||
          managedRoot?.path != _readManagedBackendsOverrideDir()?.path) {
        return;
      }
      applyLocalBackends(isError ? '' : local.version, local.installed);
      _notify({ChangeSlice.server});
    } catch (e, stack) {
      reportCaughtError('UPDATE_LOCAL_BACKENDS', e, stack, 'DEBUG');
    }
  }

  void applyLocalBackends(
    String currentVersion,
    List<InstalledBackendVersion> installed,
  ) {
    final latest = backendUpdateStatus.latestVersion;
    final updateAvailable =
        currentVersion.isNotEmpty &&
        latest.isNotEmpty &&
        compareSemver(latest, currentVersion) > 0;
    backendUpdateStatus = backendUpdateStatus.copyWith(
      currentVersion: currentVersion,
      updateAvailable: updateAvailable,
      installedBackends: installed,
    );
  }

  AlphaGateContext get _alphaContext => (
    serverContext: _session.serverContext,
    installationGeneration: _alphaInstallationGeneration,
    pid: _session.serverStatus.pid,
    port: _session.serverStatus.port,
    state: _session.serverStatus.state,
    activePath: _readActiveBackendBinaryPath(),
    discoveredPath: _session.discoveredBinaryPath,
    configuredPath: _session.settings.languageServerPath,
    managedPath: _readManagedBackendsOverrideDir()?.path,
    enabled: _session.settings.alphaChannelOverride,
  );

  AlphaGateRead captureAlphaGateRead() =>
      (context: _alphaContext, sequence: ++_alphaReadSequence);

  Future<void> refreshAlphaGateState() {
    if (!_backend.isNativeLoaded || _session.disposed) return Future.value();
    _requestedAlphaContext = _alphaContext;
    return _alphaRefresh ??= Future<void>.microtask(_drainAlphaRefreshes);
  }

  Future<void> _drainAlphaRefreshes() async {
    try {
      do {
        final read = captureAlphaGateRead();
        try {
          final info = await _readAlphaGateState();
          if (applyAlphaGateState(info, read)) _notify({ChangeSlice.server});
        } catch (e, stack) {
          reportCaughtError('UPDATE_ALPHA_STATUS', e, stack, 'DEBUG');
        }
        if (_requestedAlphaContext == read.context ||
            _requestedAlphaContext != _alphaContext) {
          return;
        }
      } while (!_session.disposed);
    } finally {
      _alphaRefresh = null;
    }
  }

  bool _isCurrentAlphaGateRead(AlphaGateRead read) =>
      !_session.disposed &&
      read.sequence >= _lastAppliedAlphaRead &&
      read.context == _alphaContext;

  void applySettingsBackendSnapshot(
    AlphaGateRead read, {
    required String? discoveredPath,
    required LocalBackends backends,
    required Map<String, dynamic> alpha,
    required bool notifySettings,
  }) {
    if (_session.disposed || read.context != _alphaContext) return;

    _session.discoveredBinaryPath = discoveredPath;
    applyLocalBackends(backends.version, backends.installed);
    final context = _alphaContext;
    final activePath = context.activePath;
    final lastAlphaPath = _alphaGateBinaryPath;
    // Keep a newer alpha result if discovery leaves its binary selected.
    final keepLatestAlpha =
        read.sequence < _lastAppliedAlphaRead &&
        (activePath == read.context.activePath ||
            (activePath != null &&
                lastAlphaPath != null &&
                sameBackendPath(activePath, lastAlphaPath)));
    final bool alphaChanged;
    if (keepLatestAlpha) {
      alphaChanged = _lastAlphaContext != context;
      _lastAlphaContext = context;
    } else {
      alphaChanged = _adoptAlphaGateState(alpha, (
        context: context,
        sequence: read.sequence,
      ));
    }
    if (notifySettings) {
      _notify({ChangeSlice.settings, ChangeSlice.server});
    } else if (alphaChanged) {
      _notify({ChangeSlice.server});
    }
  }

  bool applyAlphaGateState(Map<String, dynamic> info, AlphaGateRead read) =>
      _isCurrentAlphaGateRead(read) && _adoptAlphaGateState(info, read);

  bool _adoptAlphaGateState(Map<String, dynamic> info, AlphaGateRead read) {
    _lastAppliedAlphaRead = read.sequence;
    final contextChanged = _lastAlphaContext != read.context;
    _lastAlphaContext = read.context;
    final state = info['state']?.toString() ?? 'unknown';
    final canRestore = info['canRestore'] == true;
    final binaryPath =
        info['binaryPath']?.toString() ?? read.context.activePath;
    final changed =
        contextChanged ||
        _alphaGateState != state ||
        _alphaGateCanRestore != canRestore ||
        _alphaGateBinaryPath != binaryPath;
    _alphaGateState = state;
    _alphaGateCanRestore = canRestore;
    _alphaGateBinaryPath = binaryPath;
    return changed;
  }

  void setAlphaChannelOverride(bool next) {
    if (_alphaGateState == 'patched' && !_alphaGateCanRestore && !next) {
      _setInAppNotice(
        'Backend was patched externally without backup; switch to a clean version to revert to 0.',
      );
      return;
    }
    _updateClientSettings(
      _session.settings.copyWith(alphaChannelOverride: next),
    );
  }

  Future<void> checkBackendUpdates({bool silent = false}) async {
    if (_checkingBackendUpdates || _session.serverStatus.isStarting) return;
    final request = ++_backendUpdateRequest;
    _checkingBackendUpdates = true;
    _notify({ChangeSlice.server});
    final binaryPath = _session.serverStatus.isError
        ? null
        : _readActiveBackendBinaryPath();
    try {
      final status = await checkAntigravityBackendUpdates(
        binaryPath: binaryPath,
        discoveredBinaryPath: _session.discoveredBinaryPath,
        managedRootOverride: _readManagedBackendsOverrideDir(),
      );
      if (_session.disposed || request != _backendUpdateRequest) return;
      backendUpdateStatus = status;
      if (backendUpdateStatus.updateAvailable) {
        backendUpdateBannerDismissed = false;
      }
    } catch (e) {
      if (_session.disposed || request != _backendUpdateRequest) return;
      if (!silent) {
        LocalBackends? local;
        try {
          local = await _readLocalBackends(
            binaryPath,
            _session.discoveredBinaryPath,
            _readManagedBackendsOverrideDir(),
          );
        } catch (error, stack) {
          reportCaughtError('UPDATE_LOCAL_BACKENDS', error, stack, 'DEBUG');
        }
        if (_session.disposed || request != _backendUpdateRequest) return;
        backendUpdateStatus = backendUpdateStatus.copyWith(
          currentVersion: local?.version,
          installedBackends: local?.installed,
          checked: false,
          hasError: true,
          message: 'Could not reach antigravity.google/api/releases.json ($e)',
        );
      }
    } finally {
      if (!_session.disposed && request == _backendUpdateRequest) {
        _checkingBackendUpdates = false;
        _notify({ChangeSlice.server});
      }
    }
  }

  void invalidateBackendUpdateCheck() {
    _backendUpdateRequest++;
    _checkingBackendUpdates = false;
  }

  Directory get _managedRoot =>
      _readManagedBackendsOverrideDir() ?? managedBackendsRootDir();

  String? _managedPath(InstalledBackendVersion installed) {
    if (installed.source != 'managed') return null;
    final expected = managedBackendBinaryPath(_managedRoot, installed.version);
    return expected != null && sameBackendPath(expected, installed.binaryPath)
        ? expected
        : null;
  }

  bool backendNeedsReinstall(InstalledBackendVersion installed) =>
      _reinstallPath(installed) != null;

  String? _reinstallPath(InstalledBackendVersion installed) {
    final path = _managedPath(installed);
    if (path == null) return null;
    final alphaPath = _alphaGateBinaryPath;
    final needsReinstall =
        _failedManagedVerification.contains(path) ||
        (_alphaGateState == 'patched' &&
            !_alphaGateCanRestore &&
            alphaPath != null &&
            sameBackendPath(path, alphaPath) &&
            _lastAlphaContext == _alphaContext);
    return needsReinstall ? path : null;
  }

  Future<void> switchBackendBinary(String binaryPath) async {
    await _switchBackendBinary(binaryPath, verify: _backend is AgyCoreFfi);
  }

  Future<bool> _switchBackendBinary(
    String binaryPath, {
    required bool verify,
  }) async {
    final trimmed = binaryPath.trim();
    if (trimmed.isEmpty || _session.disposed) return false;
    final managedPath = backendUpdateStatus.installedBackends
        .where((installed) => sameBackendPath(installed.binaryPath, trimmed))
        .map(_managedPath)
        .nonNulls
        .firstOrNull;
    final request = ++_backendSwitchRequest;
    try {
      final testVerifier = _backend is AgyCoreFfi
          ? null
          : debugVerifyInstalledBackend;
      final testCommand = _backend is AgyCoreFfi
          ? null
          : debugSignatureCommandRunner;
      if (testVerifier != null) {
        await testVerifier(trimmed);
      } else if (verify || testCommand != null) {
        await verifyInstalledLanguageServer(
          trimmed,
          runCommand: testCommand ?? Process.run,
        );
      }
    } catch (e) {
      if (!_session.disposed && request == _backendSwitchRequest) {
        if (managedPath != null) _failedManagedVerification.add(managedPath);
        _session.lastError = 'Failed to verify language_server: $e';
        _notify({ChangeSlice.server});
      }
      return false;
    }
    if (_session.disposed || request != _backendSwitchRequest) return false;
    if (managedPath != null) _failedManagedVerification.remove(managedPath);
    final saved = await _saveClientSettings(
      _session.settings.copyWith(languageServerPath: trimmed),
    );
    if (!saved ||
        _session.disposed ||
        request != _backendSwitchRequest ||
        _session.settings.languageServerPath != trimmed) {
      return false;
    }
    final wasRunning =
        _session.serverStatus.isRunning || _session.serverStatus.isStarting;
    if (wasRunning && _backend.isNativeLoaded) {
      switchingBackendPath = trimmed;
      _startServer(binaryPath: trimmed);
      await _localRefresh;
    } else {
      _setInAppNotice('Updated language_server binary path.');
      await _localRefresh;
    }
    return !_session.disposed && request == _backendSwitchRequest;
  }

  Future<void> installAndSwitchBackendVersion(HubReleaseInfo release) =>
      _installBackendVersion(release);

  Future<void> reinstallBackendVersion(String version) async {
    if (_applyingBackendUpdate || _session.disposed) return;
    final path = backendUpdateStatus.installedBackends
        .where((installed) => installed.version == version)
        .map(_reinstallPath)
        .nonNulls
        .firstOrNull;
    final release = backendUpdateStatus.releaseByVersion(version);
    if (path == null) {
      _session.lastError =
          'Cannot reinstall v$version: managed installation unavailable.';
      _notify({ChangeSlice.server});
      return;
    }
    if (release == null || !release.canDirectInstall) {
      _session.lastError =
          'Cannot reinstall v$version: check updates to load the official package.';
      _notify({ChangeSlice.server});
      return;
    }
    await _installBackendVersion(release, reinstallPath: path);
  }

  Future<void> _installBackendVersion(
    HubReleaseInfo release, {
    String? reinstallPath,
  }) async {
    if (_applyingBackendUpdate || _session.disposed) return;
    final managedRoot = _readManagedBackendsOverrideDir();
    final existing = backendUpdateStatus.installedByVersion(release.version);
    final previousError = _session.lastError;
    _applyingBackendUpdate = true;
    _installingBackendVersion = release.version;
    _backendInstallStage = 'Preparing v${release.version}…';
    _backendInstallProgress = 0.0;
    _notify({ChangeSlice.server});
    try {
      if (existing != null && reinstallPath == null) {
        await _switchBackendBinary(existing.binaryPath, verify: true);
        return;
      }
      final progressClock = Stopwatch()..start();
      Duration? lastProgressNotify;
      int? lastProgressPercent;
      final installedPath = await installLanguageServerVersion(
        release,
        managedRootOverride: managedRoot,
        reinstallBinaryPath: reinstallPath,
        onProgress: (stage, progress) {
          if (_session.disposed) return;
          _backendInstallStage = stage;
          _backendInstallProgress = progress;
          final now = progressClock.elapsed;
          final percent = progress == null
              ? null
              : (progress.clamp(0.0, 1.0) * 100).floor();
          final isDownloadTick = stage.startsWith('Downloading v');
          final isBoundary =
              !isDownloadTick ||
              progress == 0.0 ||
              (progress != null && progress >= 1.0);
          if (!isBoundary &&
              lastProgressNotify != null &&
              (now - lastProgressNotify! < const Duration(milliseconds: 100) ||
                  (percent != null && percent == lastProgressPercent))) {
            return;
          }
          lastProgressNotify = now;
          lastProgressPercent = percent;
          _notify({ChangeSlice.server});
        },
      );
      if (_session.disposed) return;
      if (reinstallPath != null) {
        _failedManagedVerification.remove(reinstallPath);
        _alphaInstallationGeneration++;
        if (_session.lastError == previousError) _session.lastError = null;
        unawaited(refreshLocalBackendsState());
        _setInAppNotice(
          'Reinstalled standalone language_server v${release.version}.',
        );
        return;
      }
      if (!await _switchBackendBinary(installedPath, verify: true)) return;
      _setInAppNotice(
        'Installed standalone language_server v${release.version} (without Electron app).',
      );
    } catch (e) {
      if (!_session.disposed) {
        final action = reinstallPath == null ? 'install' : 'reinstall';
        _session.lastError =
            'Failed to $action language_server v${release.version}: $e';
        _notify({});
      }
    } finally {
      _applyingBackendUpdate = false;
      _installingBackendVersion = null;
      _backendInstallStage = '';
      _backendInstallProgress = null;
      if (!_session.disposed) {
        _notify({ChangeSlice.server});
      }
    }
  }

  Future<void> applyBackendUpdate() async {
    if (_applyingBackendUpdate) return;
    final latest = backendUpdateStatus.releaseByVersion(
      backendUpdateStatus.latestVersion,
    );
    if (latest != null && latest.canDirectInstall) {
      await _callInstallAndSwitchBackendVersion(latest);
      return;
    }

    _applyingBackendUpdate = true;
    _notify({ChangeSlice.server});
    try {
      final targetUrl = backendUpdateStatus.downloadUrl.isNotEmpty
          ? backendUpdateStatus.downloadUrl
          : antigravityDownloadUrlForPlatform();
      await _launchExternalUrl(targetUrl);
      backendUpdateBannerDismissed = true;
      _setInAppNotice(
        'Opened the official Antigravity download page. Install the update and restart the backend.',
      );
    } catch (e) {
      _session.lastError = 'Failed to open Antigravity download page: $e';
      _notify({});
    } finally {
      _applyingBackendUpdate = false;
      _notify({ChangeSlice.server});
    }
  }

  Future<void> openBackendChangelog() async {
    final url = backendUpdateStatus.changelogUrl;
    if (url.isEmpty) return;
    await _launchExternalUrl(url);
  }
}
