import 'dart:async';
import 'dart:io';

import '../agy_ffi.dart';
import '../models.dart';
import '../update_checker.dart';

import '../session.dart';

class BackendUpdates {
  BackendUpdates({
    required this._session,
    required this._notify,
    required this._readManagedBackendsOverrideDir,
    required this._readActiveBackendBinaryPath,
    required this._callRefreshAlphaGateState,
    required this._backend,
    required this._setInAppNotice,
    required this._updateClientSettings,
    required this._saveClientSettings,
    required this._startServer,
    required this._callInstallAndSwitchBackendVersion,
    required this._launchExternalUrl,
  });

  final ServerSession _session;
  final void Function(Set<ChangeSlice>, {bool shellVisible}) _notify;
  final Directory? Function() _readManagedBackendsOverrideDir;
  final String? Function() _readActiveBackendBinaryPath;
  final void Function() _callRefreshAlphaGateState;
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

  BackendUpdateStatus currentBackendUpdateStatus = const BackendUpdateStatus();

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

  BackendUpdateStatus get backendUpdateStatus => currentBackendUpdateStatus;

  bool get showBackendUpdateBanner =>
      currentBackendUpdateStatus.updateAvailable &&
      !backendUpdateBannerDismissed;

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

  void refreshLocalBackendsState() {
    final activePath = _readActiveBackendBinaryPath();
    final installed = scanInstalledBackends(
      activeBinaryPath: activePath,
      discoveredBinaryPath: _session.discoveredBinaryPath,
      managedRootOverride: _readManagedBackendsOverrideDir(),
    );
    final currentVersion = _session.serverStatus.isError
        ? ''
        : detectInstalledAntigravityVersion(activePath);
    applyLocalBackends(currentVersion, installed);
    _callRefreshAlphaGateState();
  }

  void applyLocalBackends(
    String currentVersion,
    List<InstalledBackendVersion> installed,
  ) {
    final latest = currentBackendUpdateStatus.latestVersion;
    final updateAvailable =
        currentVersion.isNotEmpty &&
        latest.isNotEmpty &&
        compareSemver(latest, currentVersion) > 0;
    currentBackendUpdateStatus = currentBackendUpdateStatus.copyWith(
      currentVersion: currentVersion,
      updateAvailable: updateAvailable,
      installedBackends: installed,
    );
  }

  void refreshAlphaGateState() {
    if (!_backend.isNativeLoaded) return;
    applyAlphaGateState(_backend.getAlphaGateState());
  }

  void applyAlphaGateState(Map<String, dynamic> info) {
    _alphaGateState = info['state']?.toString() ?? 'unknown';
    _alphaGateCanRestore = info['canRestore'] == true;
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
      currentBackendUpdateStatus = status;
      if (currentBackendUpdateStatus.updateAvailable) {
        backendUpdateBannerDismissed = false;
      }
    } catch (e) {
      if (_session.disposed || request != _backendUpdateRequest) return;
      if (!silent) {
        final installed = scanInstalledBackends(
          activeBinaryPath: binaryPath,
          discoveredBinaryPath: _session.discoveredBinaryPath,
          managedRootOverride: _readManagedBackendsOverrideDir(),
        );
        currentBackendUpdateStatus = currentBackendUpdateStatus.copyWith(
          currentVersion: detectInstalledAntigravityVersion(binaryPath),
          checked: false,
          hasError: true,
          message: 'Could not reach antigravity.google/api/releases.json ($e)',
          installedBackends: installed,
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

  Future<void> switchBackendBinary(String binaryPath) async {
    await _switchBackendBinary(binaryPath, verify: _backend is AgyCoreFfi);
  }

  Future<bool> _switchBackendBinary(
    String binaryPath, {
    required bool verify,
  }) async {
    final trimmed = binaryPath.trim();
    if (trimmed.isEmpty || _session.disposed) return false;
    final request = ++_backendSwitchRequest;
    try {
      if (verify) await verifyInstalledLanguageServer(trimmed);
    } catch (e) {
      if (!_session.disposed && request == _backendSwitchRequest) {
        _session.lastError = 'Failed to verify language_server: $e';
        _notify({ChangeSlice.server});
      }
      return false;
    }
    if (_session.disposed || request != _backendSwitchRequest) return false;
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
    } else {
      _setInAppNotice('Updated language_server binary path.');
    }
    return true;
  }

  Future<void> installAndSwitchBackendVersion(HubReleaseInfo release) async {
    if (_applyingBackendUpdate) return;
    final existing = currentBackendUpdateStatus.installedByVersion(
      release.version,
    );
    _applyingBackendUpdate = true;
    _installingBackendVersion = release.version;
    _backendInstallStage = 'Preparing v${release.version}…';
    _backendInstallProgress = 0.0;
    _notify({ChangeSlice.server});
    try {
      if (existing != null) {
        await _switchBackendBinary(existing.binaryPath, verify: true);
        return;
      }
      final installedPath = await installLanguageServerVersion(
        release,
        managedRootOverride: _readManagedBackendsOverrideDir(),
        onProgress: (stage, progress) {
          if (_session.disposed) return;
          _backendInstallStage = stage;
          _backendInstallProgress = progress;
          _notify({ChangeSlice.server});
        },
      );
      if (!await _switchBackendBinary(installedPath, verify: true)) return;
      _setInAppNotice(
        'Installed standalone language_server v${release.version} (without Electron app).',
      );
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError =
            'Failed to install language_server v${release.version}: $e';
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
    final latest = currentBackendUpdateStatus.releaseByVersion(
      currentBackendUpdateStatus.latestVersion,
    );
    if (latest != null && latest.canDirectInstall) {
      await _callInstallAndSwitchBackendVersion(latest);
      return;
    }

    _applyingBackendUpdate = true;
    _notify({ChangeSlice.server});
    try {
      final targetUrl = currentBackendUpdateStatus.downloadUrl.isNotEmpty
          ? currentBackendUpdateStatus.downloadUrl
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
    final url = currentBackendUpdateStatus.changelogUrl;
    if (url.isEmpty) return;
    await _launchExternalUrl(url);
  }
}
