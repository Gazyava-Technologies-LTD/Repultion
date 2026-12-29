import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../agy_ffi.dart';
import '../diag_reporter.dart';
import '../models.dart';
import '../session.dart';
import '../update_checker.dart';
import 'releases.dart' show formatByteSize;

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

Future<int> _deleteManagedBackendInIsolate(String rootPath, String version) =>
    Isolate.run(() => deleteManagedBackendDir(Directory(rootPath), version));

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
  final Map<int, String> _pendingSwitchPaths = {};
  final Object _leaseOwner = Object();
  final Map<String, ({Directory root, String version})> _heldLeases = {};
  final Map<String, ({Directory root, String version, String binaryPath})>
  _primaryPinnedLeases = {};
  final Map<String, ({Directory root, String version, String binaryPath})>
  _workerPinnedLeases = {};
  ({Directory root, String version})? _heldExclusiveLock;
  bool _applyingBackendUpdate = false;
  String? _installingBackendVersion;
  String? _deletingBackendVersion;
  String? _deletingBackendPath;
  bool _deletingUnusedBackends = false;

  static String _leaseMapKey(Directory root, String version) {
    final normalized = p.normalize(p.absolute(root.path));
    final canonRoot = Platform.isWindows || Platform.isMacOS
        ? normalized.toLowerCase()
        : normalized;
    return '$canonRoot\x00${version.trim()}';
  }

  void _pruneLostLeases() {
    for (final key in _heldLeases.keys.toList()) {
      final held = _heldLeases[key]!;
      if (!BackendVersionLockCoordinator.hasInProcessSharedLease(
        held.root,
        held.version,
        _leaseOwner,
      )) {
        _heldLeases.remove(key);
      }
    }
  }

  /// Ensures this controller holds a shared lease before starting, restarting,
  /// or switching to a managed backend binary. Returns `false` and records
  /// `_session.lastError` if another window or process holds an exclusive
  /// delete/install lock on that version.
  ///
  /// When [workerId] or [pinPrimary] is set, pins the exact `(root, version)`
  /// so subsequent primary switches or `managedBackendsDir` changes keep the
  /// lease held until that live process stops or native shutdown completes.
  bool acquireLeaseForBinaryPath(
    String? binaryPath, {
    String? workerId,
    bool pinPrimary = false,
  }) {
    if (_session.disposed) return false;
    _pruneLostLeases();
    final trimmed = binaryPath?.trim() ?? '';
    if (trimmed.isEmpty) return true;
    final root = _managedRoot;
    final ver = managedBackendVersionForPath(root, trimmed);
    if (ver == null) return true;
    final leaseKey = _leaseMapKey(root, ver);
    if (!_heldLeases.containsKey(leaseKey)) {
      if (!BackendVersionLockCoordinator.tryAcquireSharedLease(
        root,
        ver,
        _leaseOwner,
      )) {
        _session.lastError =
            'Cannot use language_server v$ver while another window is deleting or updating it.';
        return false;
      }
      _heldLeases[leaseKey] = (root: root, version: ver);
    }
    if (workerId != null && workerId.trim().isNotEmpty) {
      _workerPinnedLeases[workerId.trim()] = (
        root: root,
        version: ver,
        binaryPath: trimmed,
      );
    }
    if (pinPrimary) {
      _primaryPinnedLeases[leaseKey] = (
        root: root,
        version: ver,
        binaryPath: trimmed,
      );
    }
    return true;
  }

  /// Releases the pinned lease for a stopped pool worker [profileId] and
  /// reconciles held leases.
  void releaseWorkerLease(String profileId) {
    if (_workerPinnedLeases.remove(profileId.trim()) != null &&
        !_session.disposed) {
      syncHeldVersionLeases();
    }
  }

  /// Reconciles primary-server pinned leases when native status confirms the
  /// primary server stopped or switched to a different binary path.
  void onPrimaryServerStatus(ServerStatus status) {
    if (_session.disposed) return;
    if (!status.isRunning && !status.isStarting) {
      if (_primaryPinnedLeases.isNotEmpty) {
        _primaryPinnedLeases.clear();
        syncHeldVersionLeases();
      }
      return;
    }
    final livePath = status.binaryPath?.trim() ?? '';
    if (status.isRunning && livePath.isNotEmpty) {
      final before = _primaryPinnedLeases.length;
      _primaryPinnedLeases.removeWhere(
        (_, entry) => !sameBackendPath(entry.binaryPath, livePath),
      );
      if (_primaryPinnedLeases.length != before) {
        syncHeldVersionLeases();
      }
    }
  }

  bool syncHeldVersionLeases() {
    if (_session.disposed) return false;
    _pruneLostLeases();
    final root = _managedRoot;
    final desired = <String, ({Directory root, String version})>{};
    void addLease(Directory targetRoot, String version) {
      final trimmed = version.trim();
      if (trimmed.isEmpty) return;
      desired[_leaseMapKey(targetRoot, trimmed)] = (
        root: targetRoot,
        version: trimmed,
      );
    }

    void addPath(String? candidate, {bool pinIfPrimaryLive = false}) {
      if (candidate == null || candidate.trim().isEmpty) return;
      final ver = managedBackendVersionForPath(root, candidate);
      if (ver == null) return;
      addLease(root, ver);
      if (pinIfPrimaryLive &&
          (_session.serverStatus.isRunning ||
              _session.serverStatus.isStarting)) {
        _primaryPinnedLeases[_leaseMapKey(root, ver)] = (
          root: root,
          version: ver,
          binaryPath: candidate.trim(),
        );
      }
    }

    addPath(_readActiveBackendBinaryPath(), pinIfPrimaryLive: true);
    addPath(_session.settings.languageServerPath);
    addPath(switchingBackendPath);
    for (final path in _pendingSwitchPaths.values) {
      addPath(path);
    }
    final currentVer = backendUpdateStatus.currentVersion.trim();
    if (currentVer.isNotEmpty) {
      final hasManagedCurrent = backendUpdateStatus.installedBackends.any(
        (b) =>
            b.source == 'managed' &&
            b.version.isNotEmpty &&
            compareSemver(b.version, currentVer) == 0,
      );
      if (hasManagedCurrent) addLease(root, currentVer);
    }
    // Always preserve leases pinned by live primary servers and pool workers,
    // even across primary version switches and managedBackendsDir changes.
    for (final entry in _primaryPinnedLeases.values) {
      addLease(entry.root, entry.version);
    }
    for (final entry in _workerPinnedLeases.values) {
      addLease(entry.root, entry.version);
    }

    for (final key in _heldLeases.keys.toList()) {
      if (!desired.containsKey(key)) {
        final held = _heldLeases.remove(key)!;
        BackendVersionLockCoordinator.releaseSharedLease(
          held.root,
          held.version,
          _leaseOwner,
        );
      }
    }

    var allAcquired = true;
    for (final entry in desired.entries) {
      if (_heldLeases.containsKey(entry.key)) continue;
      if (BackendVersionLockCoordinator.tryAcquireSharedLease(
        entry.value.root,
        entry.value.version,
        _leaseOwner,
      )) {
        _heldLeases[entry.key] = entry.value;
      } else {
        allAcquired = false;
      }
    }
    return allAcquired;
  }

  void dispose() {
    _primaryPinnedLeases.clear();
    _workerPinnedLeases.clear();
    final exclusive = _heldExclusiveLock;
    if (exclusive != null) {
      _heldExclusiveLock = null;
      BackendVersionLockCoordinator.releaseExclusiveLock(
        exclusive.root,
        exclusive.version,
        _leaseOwner,
      );
    }
    for (final held in _heldLeases.values.toList()) {
      BackendVersionLockCoordinator.releaseSharedLease(
        held.root,
        held.version,
        _leaseOwner,
      );
    }
    _heldLeases.clear();
  }
  String _backendInstallStage = '';
  double? _backendInstallProgress;
  String _alphaGateState = 'unknown';
  bool _alphaGateCanRestore = false;
  final Set<String> _failedManagedVerification = {};
  Future<void> Function(String path)? debugVerifyInstalledBackend;
  SignatureCommandRunner? debugSignatureCommandRunner;
  Future<int> Function(Directory root, String version)?
  debugDeleteManagedBackend;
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

  String? get deletingBackendVersion => _deletingBackendVersion;

  bool get isDeletingBackend =>
      _deletingBackendVersion != null || _deletingUnusedBackends;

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
    syncHeldVersionLeases();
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

  bool _isBusySwitchingPath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return false;
    final switching = switchingBackendPath?.trim() ?? '';
    if (switching.isNotEmpty && sameBackendPath(switching, trimmed)) {
      return true;
    }
    return _pendingSwitchPaths.values.any((p) => sameBackendPath(p, trimmed));
  }

  bool _isDeletingTarget({String? version, String? path}) {
    if (_deletingUnusedBackends) return true;
    final delVer = _deletingBackendVersion?.trim() ?? '';
    final ver = version?.trim() ?? '';
    if (delVer.isNotEmpty && ver.isNotEmpty && compareSemver(ver, delVer) == 0) {
      return true;
    }
    final delPath = _deletingBackendPath?.trim() ?? '';
    final candidatePath = path?.trim() ?? '';
    if (delPath.isNotEmpty &&
        candidatePath.isNotEmpty &&
        sameBackendPath(delPath, candidatePath)) {
      return true;
    }
    return false;
  }

  bool canDeleteBackendVersion(InstalledBackendVersion installed) {
    final path = _managedPath(installed);
    if (path == null) return false;
    final active = _readActiveBackendBinaryPath()?.trim() ?? '';
    if (active.isNotEmpty && sameBackendPath(active, path)) return false;
    final configured = _session.settings.languageServerPath?.trim() ?? '';
    if (configured.isNotEmpty && sameBackendPath(configured, path)) {
      return false;
    }
    if (_isBusySwitchingPath(path)) return false;
    if (_installingBackendVersion == installed.version) return false;
    final currentVer = backendUpdateStatus.currentVersion.trim();
    if (currentVer.isNotEmpty &&
        installed.version.isNotEmpty &&
        compareSemver(installed.version, currentVer) == 0) {
      return false;
    }
    final leaseKey = _leaseMapKey(_managedRoot, installed.version);
    if (_primaryPinnedLeases.containsKey(leaseKey) ||
        _workerPinnedLeases.values.any(
          (w) => _leaseMapKey(w.root, w.version) == leaseKey,
        )) {
      return false;
    }
    if (BackendVersionLockCoordinator.isLeasedByAnother(
      _managedRoot,
      installed.version,
      _leaseOwner,
    )) {
      return false;
    }
    return true;
  }

  List<InstalledBackendVersion> get deletableManagedBackends =>
      backendUpdateStatus.installedBackends
          .where(canDeleteBackendVersion)
          .toList(growable: false);

  Future<bool> deleteManagedBackendVersion(String version) async {
    if (_applyingBackendUpdate || isDeletingBackend || _session.disposed) {
      return false;
    }
    final target = backendUpdateStatus.installedBackends
        .where((b) => b.version == version && canDeleteBackendVersion(b))
        .firstOrNull;
    if (target == null) {
      _session.lastError =
          'Cannot delete v$version: version is active or not a standalone installation.';
      _notify({ChangeSlice.server});
      return false;
    }
    final managedRoot = _managedRoot;
    final managedPath = _managedPath(target);
    if (!BackendVersionLockCoordinator.tryAcquireExclusiveLock(
      managedRoot,
      version,
      _leaseOwner,
      allowUpgradeFromOwnShared: false,
    )) {
      _session.lastError =
          'Cannot delete v$version: version is currently in use by another window.';
      _notify({ChangeSlice.server});
      return false;
    }
    _heldExclusiveLock = (root: managedRoot, version: version);
    _deletingBackendVersion = version;
    _deletingBackendPath = managedPath;
    _notify({ChangeSlice.server});
    try {
      final deleter = debugDeleteManagedBackend;
      final freedBytes = deleter != null
          ? await deleter(managedRoot, version)
          : await _deleteManagedBackendInIsolate(managedRoot.path, version);
      if (_session.disposed) return false;
      if (managedPath != null) _failedManagedVerification.remove(managedPath);
      await refreshLocalBackendsState();
      if (_session.disposed) return false;
      final sizeLabel = freedBytes > 0 ? ' (${formatByteSize(freedBytes)})' : '';
      _setInAppNotice(
        'Deleted standalone language_server v$version$sizeLabel.',
      );
      return true;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'Failed to delete language_server v$version: $e';
        await refreshLocalBackendsState();
        _notify({ChangeSlice.server});
      }
      return false;
    } finally {
      _heldExclusiveLock = null;
      BackendVersionLockCoordinator.releaseExclusiveLock(
        managedRoot,
        version,
        _leaseOwner,
      );
      _deletingBackendVersion = null;
      _deletingBackendPath = null;
      if (!_session.disposed) _notify({ChangeSlice.server});
    }
  }

  Future<int> deleteUnusedManagedBackends() async {
    if (_applyingBackendUpdate || isDeletingBackend || _session.disposed) {
      return 0;
    }
    final targets = deletableManagedBackends;
    if (targets.isEmpty) return 0;
    final managedRoot = _managedRoot;
    final deleter = debugDeleteManagedBackend;
    _deletingUnusedBackends = true;
    _notify({ChangeSlice.server});
    var deletedCount = 0;
    var freedBytes = 0;
    final failed = <String>[];
    try {
      for (final target in targets) {
        if (_session.disposed) break;
        if (!canDeleteBackendVersion(target)) continue;
        final managedPath = _managedPath(target);
        if (!BackendVersionLockCoordinator.tryAcquireExclusiveLock(
          managedRoot,
          target.version,
          _leaseOwner,
          allowUpgradeFromOwnShared: false,
        )) {
          continue;
        }
        _heldExclusiveLock = (root: managedRoot, version: target.version);
        _deletingBackendPath = managedPath;
        try {
          final freed = deleter != null
              ? await deleter(managedRoot, target.version)
              : await _deleteManagedBackendInIsolate(
                  managedRoot.path,
                  target.version,
                );
          deletedCount++;
          freedBytes += freed;
          if (managedPath != null) {
            _failedManagedVerification.remove(managedPath);
          }
        } catch (e, stack) {
          reportCaughtError('DELETE_BACKEND', e, stack);
          failed.add('v${target.version}');
        } finally {
          _heldExclusiveLock = null;
          BackendVersionLockCoordinator.releaseExclusiveLock(
            managedRoot,
            target.version,
            _leaseOwner,
          );
          _deletingBackendPath = null;
        }
      }
      if (!_session.disposed) {
        await refreshLocalBackendsState();
        if (failed.isNotEmpty) {
          _session.lastError =
              'Failed to delete language_server ${failed.join(", ")}.';
        }
        if (deletedCount > 0) {
          final sizeLabel = freedBytes > 0
              ? ' (${formatByteSize(freedBytes)})'
              : '';
          _setInAppNotice(
            'Deleted $deletedCount unused standalone backend ${deletedCount == 1 ? 'version' : 'versions'}$sizeLabel.',
          );
        }
      }
      return deletedCount;
    } finally {
      _deletingUnusedBackends = false;
      if (!_session.disposed) _notify({ChangeSlice.server});
    }
  }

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
    final matchedInstalled = backendUpdateStatus.installedBackends
        .where((installed) => sameBackendPath(installed.binaryPath, trimmed))
        .firstOrNull;
    final managedPath = matchedInstalled == null
        ? null
        : _managedPath(matchedInstalled);
    if (_isDeletingTarget(
      version: matchedInstalled?.version,
      path: managedPath ?? trimmed,
    )) {
      _session.lastError =
          'Cannot switch to language_server while it is being deleted.';
      _notify({ChangeSlice.server});
      return false;
    }
    final request = ++_backendSwitchRequest;
    _pendingSwitchPaths[request] = trimmed;
    if (!acquireLeaseForBinaryPath(trimmed)) {
      _pendingSwitchPaths.remove(request);
      _notify({ChangeSlice.server});
      return false;
    }
    _notify({ChangeSlice.server});
    try {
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
          _session.lastError = Platform.isLinux
              ? 'language_server format check failed: $e'
              : 'Failed to verify language_server: $e';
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
    } finally {
      _pendingSwitchPaths.remove(request);
      syncHeldVersionLeases();
      if (!_session.disposed) _notify({ChangeSlice.server});
    }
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
    if (_isDeletingTarget(version: version, path: path) ||
        (path != null && _isBusySwitchingPath(path))) {
      _session.lastError =
          'Cannot reinstall v$version while another operation is in progress.';
      _notify({ChangeSlice.server});
      return;
    }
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
    final targetPath = reinstallPath ?? existing?.binaryPath;
    if (_isDeletingTarget(version: release.version, path: targetPath) ||
        (targetPath != null && _isBusySwitchingPath(targetPath))) {
      _session.lastError =
          'Cannot install v${release.version} while another operation is in progress.';
      _notify({ChangeSlice.server});
      return;
    }
    final previousError = _session.lastError;
    final needsExclusiveMutation = existing == null || reinstallPath != null;
    final lockRoot = _managedRoot;
    if (needsExclusiveMutation &&
        !BackendVersionLockCoordinator.tryAcquireExclusiveLock(
          lockRoot,
          release.version,
          _leaseOwner,
          allowUpgradeFromOwnShared: reinstallPath != null,
        )) {
      _pruneLostLeases();
      _session.lastError =
          'Cannot ${reinstallPath == null ? 'install' : 'reinstall'} v${release.version}: version is currently in use or locked by another window.';
      _notify({ChangeSlice.server});
      return;
    }
    if (needsExclusiveMutation) {
      _heldExclusiveLock = (root: lockRoot, version: release.version);
    }
    _applyingBackendUpdate = true;
    _installingBackendVersion = release.version;
    _backendInstallStage = 'Preparing v${release.version}…';
    _backendInstallProgress = 0.0;
    _notify({ChangeSlice.server});
    var releasedExclusive = !needsExclusiveMutation;
    void releaseInstallLock() {
      if (releasedExclusive) return;
      releasedExclusive = true;
      _heldExclusiveLock = null;
      BackendVersionLockCoordinator.releaseExclusiveLock(
        lockRoot,
        release.version,
        _leaseOwner,
      );
      _pruneLostLeases();
    }

    try {
      if (existing != null && reinstallPath == null) {
        await _switchBackendBinary(existing.binaryPath, verify: true);
        return;
      }
      final installedPath = await installLanguageServerVersion(
        release,
        managedRootOverride: managedRoot,
        reinstallBinaryPath: reinstallPath,
        onProgress: (stage, progress) {
          if (_session.disposed) return;
          _backendInstallStage = stage;
          _backendInstallProgress = progress;
          _notify({ChangeSlice.server});
        },
      );
      if (_session.disposed) return;
      releaseInstallLock();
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
      releaseInstallLock();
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
