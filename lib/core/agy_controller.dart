import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;

import 'account_harness.dart';
import 'agy_ffi.dart';
import 'api/account.dart';
import 'api/chat.dart';
import 'api/plugin.dart';
import 'api/settings.dart';
import 'api/voice.dart';
import 'api/workspace.dart';
import 'app_updater.dart';
import 'chat/drafts.dart';
import 'chat/history.dart';
import 'chat/queue.dart';
import 'chat/split.dart';
import 'chat/state.dart';
import 'chat/trajectory.dart';
import 'cluster/workers.dart';
import 'controllers/account.dart';
import 'controllers/chat.dart';
import 'controllers/plugin.dart';
import 'controllers/preferences.dart';
import 'controllers/remote.dart';
import 'controllers/server.dart';
import 'controllers/settings.dart';
import 'controllers/terminal.dart';
import 'controllers/voice.dart';
import 'controllers/workspace.dart';
import 'diag_reporter.dart';
import 'memrova.dart';
import 'models.dart';
import 'notifications.dart';
import 'services/desktop.dart';
import 'services/events.dart';
import 'services/git.dart';
import 'services/quota.dart';
import 'services/review.dart';
import 'services/rpc.dart';
import 'services/stream.dart';
import 'services/tray.dart';
import 'session.dart';
import 'update_checker.dart' show sweepStaleBackendLeftovers;
import 'updates/backend.dart';

export 'controllers/workspace.dart' show FilePreviewKind;
export 'chat/drafts.dart' show ChatDraftTarget;
export 'chat/queue.dart' show QueuedChatMessage;
export 'services/desktop.dart'
    show
        isSafeExternalUri,
        debugExternalUriLauncher,
        launchSafeExternalUri,
        buildExternalUrlFallbackCommand,
        buildExternalFileOpenCommand,
        buildRevealInFileManagerCommand,
        revealPathInFileManager,
        isSafeWslDistroName,
        buildWslTerminalCommand,
        kExecutableFileExtensions,
        isExecutableFilePath,
        debugExternalProcessStarter,
        startDetachedProcess;

/// Coordinates feature lifetimes and notifications. The API mixins delegate
/// public calls to the same instances used by the rest of the application.
class AgyController extends ControllerNotifications
    with ChatApi, WorkspaceApi, PluginApi, AccountApi, SettingsApi, VoiceApi
    implements ClusterHost {
  static const Duration quotaAutoRefreshInterval = Duration(minutes: 5);

  AgyController({
    required this._backend,
    String? geminiConfigFile,
    String? managedBackendsDir,
    this._watchSettings = true,
    File? quotaCacheFile,
    DateTime Function()? quotaNow,
    Duration? quotaRefreshInterval,
    DateTime Function()? interactionNow,
    Duration? interactionAnswerTimeout,
    AppUpdateController? appUpdater,
    this._readAlphaGateState,
    this._readLocalBackends,
  }) : _quotaNow = quotaNow ?? DateTime.now,
       _quotaRefreshInterval = quotaRefreshInterval ?? quotaAutoRefreshInterval,
       _interactionNow = interactionNow ?? DateTime.now,
       _interactionAnswerTimeout =
           interactionAnswerTimeout ?? const Duration(seconds: 30),
       _geminiConfigOverride = geminiConfigFile,
       _managedBackendsDir = managedBackendsDir == null
           ? null
           : Directory(managedBackendsDir),
       _quotaCacheOverride = quotaCacheFile,
       _ownsAppUpdater = appUpdater == null {
    _appUpdater =
        appUpdater ??
        AppUpdateController(
          dataDirResolver: () async =>
              settingsController.clientSettingsFile(_initializedDataDir).parent,
          beforeRestart: _prepareForAppRestart,
          exitProcess: _exitForAppRestart,
        );
  }

  final AgyCoreBackend _backend;
  late final DiagLogSink _diagSink = logDiag;
  final DateTime Function() _quotaNow;
  final Duration _quotaRefreshInterval;
  final DateTime Function() _interactionNow;
  final Duration _interactionAnswerTimeout;
  final String? _geminiConfigOverride;
  final Directory? _managedBackendsDir;
  final bool _watchSettings;
  final File? _quotaCacheOverride;
  final Future<Map<String, dynamic>> Function()? _readAlphaGateState;
  final LocalBackendsReader? _readLocalBackends;
  late final AppUpdateController _appUpdater;
  final bool _ownsAppUpdater;
  String? _initializedDataDir;

  AppUpdateController get appUpdater => _appUpdater;

  bool get _shouldRunAppAutoChecks =>
      _backend.isNativeLoaded && (_backend is AgyCoreFfi || !_ownsAppUpdater);

  File? _resolveQuotaCacheFile() {
    if (_quotaCacheOverride != null) return _quotaCacheOverride;
    if (_backend is! AgyCoreFfi) return null;
    final dir = settingsController
        .clientSettingsFile(_initializedDataDir)
        .parent;
    return File(p.join(dir.path, 'account_quotas_cache.json'));
  }

  final _session = ServerSession();

  late final AccountHarnessOrchestrator harness = AccountHarnessOrchestrator(
    this,
    isSwitchingProfile: () => _session.switchingProfile,
    onRunFinished: ({
      required prompt,
      required outcome,
      required slices,
      required boardMessages,
      required synthesizedOutput,
      workspaceUri,
    }) {
      if (!memrova.isConfigured || !settings.memrovaSwarmAutoHandoff) return;
      unawaited(
        memrova.recordSwarmHandoff(
          prompt: prompt,
          outcome: outcome,
          slices: slices,
          boardMessages: boardMessages,
          synthesizedOutput: synthesizedOutput,
          sourceWorkspaceUri: workspaceUri,
        ),
      );
    },
  );

  late final MemrovaController memrova = MemrovaController(
    readSettings: () => settings,
    updateSettings: updateClientSettings,
    readHomeDir: () => settingsController.geminiConfigHomeDir() ?? '',
    reloadMcpServers: ({String? serverName}) =>
        reloadMcpServers(serverName: serverName),
    readActiveProfileId: () => activeAccount.id,
    readActiveCascadeId: () => activeCascadeId,
    readActiveSteps: () => activeSteps,
    readActiveConversationTitle: () => activeConversationSummary?.title,
    readActiveModelLabel: () => accountController.selectedModelOption?.label,
  );

  final List<String> _logs = [];

  late final _tray = TrayLifecycle(_backend, _session, _reportCaught);

  Future<void>? _exitFuture;
  bool _coreShutdownCalled = false;

  Future<void> initialize({String? dataDir}) async {
    if (_session.disposed) return;
    _initializedDataDir = dataDir;
    _tray.attach(
      setInTray,
      onOpenWorkspace: (uri) => unawaited(openWorkspace(uri)),
      onQuitRequested: prepareForExit,
    );
    var initSucceeded = false;
    var wakeupAttempted = false;
    try {
      _session.settings = _backend.init(dataDir: dataDir);
      initSucceeded = true;
      quotaService.loadPersistedQuotas();
      settingsController.loadUiPreferences(dataDir);
      _tray.markReady();
      wakeupAttempted = true;
      _events.registerWakeup();
      _session.discoveredBinaryPath = _backend.discoverBinary();
      _session.serverStatus = _backend.getServerStatus();
      if (_session.serverStatus.isRunning) {
        _session.serverProfileId = activeAccount.id;
      }
      if (_session.serverStatus.isStarting) {
        _session.startingProfileId = activeAccount.id;
      }
      _logs.clear();
      _backend.getServerLogs().forEach(_appendLog);
      final localBackends = backendUpdates.refreshLocalBackendsState();
      await Future.wait([localBackends, refreshAlphaGateState()]);
    } catch (e, stack) {
      initSucceeded = false;
      _session.lastError = e.toString();
      reportCaughtError('CORE_INIT', e, stack, 'ERROR');
    }
    if (_session.disposed) return;
    if (!wakeupAttempted) _events.registerWakeup();
    registerDiagLogSink(_diagSink);

    unawaited(loadGeminiUserSettings());
    unawaited(refreshWslDistros());

    _events.scheduleNextPoll();
    quotaService.scheduleQuotaRefreshTimer();
    if (_backend.isNativeLoaded) {
      _tray.startHeartbeat();
      if (_watchSettings) {
        settingsController.startWatching(dataDir, loadGeminiUserSettings);
      }
    }
    _notify({ChangeSlice.server, ChangeSlice.settings});

    if (initSucceeded &&
        _backend.isNativeLoaded &&
        _session.settings.autoStartServer &&
        !_session.serverStatus.isRunning) {
      final binary = activeBackendBinaryPath;
      if (binary != null && File(binary).existsSync()) {
        startServer();
      }
    } else if (_session.serverStatus.isRunning) {
      unawaited(_server.bootstrapAfterConnect());
    }

    if (_shouldRunAppAutoChecks && !_session.disposed) {
      unawaited(
        sweepStaleBackendLeftovers(managedRoot: managedBackendsOverrideDir),
      );
      unawaited(checkBackendUpdates(silent: true));
      _appUpdater.startAutoChecks(checkImmediately: true);
    }
  }

  /// Flushes debounced quota cache and pending settings writes (bounded by
  /// [flushTimeout]) and shuts the native core down without disposing UI
  /// listenables while the widget tree may still be mounted.
  Future<void> prepareForExit({
    Duration flushTimeout = const Duration(seconds: 2),
  }) {
    if (_session.disposed) return Future.value();
    return _exitFuture ??= _runExitSequence(flushTimeout);
  }

  Future<void> _runExitSequence(Duration flushTimeout) async {
    _events.cancelPoll();
    _tray.stopHeartbeat();
    _streams.clearWatches();
    _trajectory.cancelCloudSync();
    settingsController.stopWatching();
    quotaService.cancelQuotaRefreshTimer();
    quotaService.flushPersistedQuotasSync();
    _appUpdater.pauseAutoChecks();
    desktopService.cancelNotice();
    try {
      await settingsController.flushPendingWrites().timeout(flushTimeout);
    } on TimeoutException catch (e, st) {
      _reportCaught('EXIT_FLUSH_TIMEOUT', e, st);
    } catch (e, st) {
      _reportCaught('EXIT_FLUSH', e, st);
    }
    quotaService.flushPersistedQuotasSync();
    _shutdownBackendOnce('EXIT_SHUTDOWN');
  }

  void _shutdownBackendOnce([String scope = 'CORE_SHUTDOWN']) {
    if (_coreShutdownCalled) return;
    _coreShutdownCalled = true;
    try {
      _backend.shutdown();
    } catch (e, st) {
      _reportCaught(scope, e, st);
    } finally {
      backendUpdates.dispose();
    }
  }

  @override
  void dispose() {
    if (_session.disposed) return;
    _session.disposed = true;
    _tray.dispose();
    _events.unregisterWakeup();
    _streams.clearWatches();
    _events.cancelPoll();
    pluginController.access.cancelAuthPollTimers();
    settingsController.stopWatching();
    _server.cancelFollowup();
    accountController.cancelModelsRetry();
    _trajectory.cancelCloudSync();
    _cancelLocalFocusHeartbeat();
    conversationState.clearInteractions();
    quotaService.cancelQuotaRefreshTimer();
    quotaService.flushPersistedQuotasSync();
    if (_ownsAppUpdater) {
      _appUpdater.dispose();
    } else {
      _appUpdater.pauseAutoChecks();
    }
    desktopService.cancelNotice();
    remoteController.cancelConnect();
    workerPool.dispose();
    chatDrafts.dispose();
    _rpc.clearPendingRpcs('Controller disposed');
    _streams.clearPoolListeners();
    harness.dispose();
    memrova.dispose();
    voiceController.dispose();
    unregisterDiagLogSink(_diagSink);
    _shutdownBackendOnce('CORE_SHUTDOWN');
    backendUpdates.dispose();
    super.dispose();
  }

  Future<void> _prepareForAppRestart() async {
    if (_session.disposed) return;
    logDiag(
      'INFO',
      'APP_UPDATER',
      'Shutting down backend before app update restart',
    );
    _events.cancelPoll();
    _tray.stopHeartbeat();
    _cancelLocalFocusHeartbeat();
    _trajectory.cancelCloudSync();
    quotaService.cancelQuotaRefreshTimer();
    quotaService.flushPersistedQuotasSync();
    _appUpdater.pauseAutoChecks();
    _shutdownBackendOnce('APP_UPDATER_SHUTDOWN');
  }

  Future<void> _exitForAppRestart() async {
    if (Platform.isWindows) {
      await quitApp();
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
    exit(0);
  }

  bool get isInTray => _tray.inTray;
  bool get isWindowFocused => _tray.windowFocused;
  ValueListenable<bool> get trayMode => _tray.mode;
  void setWindowFocused(bool focused) {
    if (_session.disposed) return;
    _tray.setWindowFocused(focused);
    unawaited(syncLocalFocusHeartbeat());
  }
  Future<void> hideToTray() => _tray.hideToTray();
  Future<void> quitApp() => _tray.quitApp();
  Future<void> setTrayMenuLanguage(String language) =>
      _tray.setMenuLanguage(language);
  Future<void> setTrayThemeMode(String mode) => _tray.setThemeMode(mode);

  void setInTray(bool inTray) {
    if (_session.disposed || _tray.inTray == inTray) return;
    _events.cancelPoll();
    _tray.setVisibility(inTray);
    logDiag('INFO', 'TRAY', 'inTray=$inTray');
    _tray.startHeartbeat();
    if (_tray.inTray) {
      _cancelLocalFocusHeartbeat();
      _trajectory.cancelCloudSync();
      quotaService.cancelQuotaRefreshTimer();
    quotaService.flushPersistedQuotasSync();
      _appUpdater.pauseAutoChecks();
      releaseInactiveCaches(includeLiveImages: true);
      unawaited(syncLocalFocusHeartbeat(force: true));
    } else {
      if (activeIsCloud && conversationState.activeCascadeId != null) {
        _trajectory.ensureCloudSyncTimer(conversationState.activeCascadeId!);
      }
      unawaited(syncLocalFocusHeartbeat(force: true));
      quotaService.resumeAutoRefresh();
      if (_shouldRunAppAutoChecks) {
        _appUpdater.startAutoChecks();
        _appUpdater.onAppResumed();
      }
      final pending = _events.takePendingChanges();
      _notify(pending, shellVisible: true);
      if (pending.isNotEmpty && conversationState.activeCascadeId != null) {
        unawaited(refreshActiveDiffs());
      }
    }
    _events.scheduleNextPoll();
  }

  bool _preserveBoundedRenderCaches = false;

  /// True during a lightweight `cacheEvictionSignal` notification (such as
  /// switching chats) so bounded global render caches (markdown blocks, syntax
  /// highlighting) stay warm while conversation-scoped caches clear.
  bool get preserveBoundedRenderCaches => _preserveBoundedRenderCaches;

  void releaseInactiveCaches({bool includeLiveImages = false}) {
    if (_session.disposed) return;
    if (includeLiveImages) {
      AgyCoreFfi.disposeEventDecodeWorker();
      clearBase64DecodeCache();
      pluginController.marketplace.clearCache();
      conversationState.conversationCache.clear();
      try {
        final imageCache = PaintingBinding.instance.imageCache;
        imageCache.clear();
        imageCache.clearLiveImages();
      } catch (e) {
        _reportCaught('IMAGE_CACHE', e, null, 'DEBUG');
      }
    }
    _preserveBoundedRenderCaches = !includeLiveImages;
    try {
      cacheEvictionSignal.notifyListeners();
    } finally {
      _preserveBoundedRenderCaches = false;
    }
  }

  void handleMemoryPressure() => releaseInactiveCaches(includeLiveImages: true);

  bool get isNativeLoaded => _backend.isNativeLoaded;
  String? get nativeLoadError => _backend.loadError;
  bool get wakeupRegistered => _events.wakeupRegistered;
  ServerStatus get serverStatus => _session.serverStatus;
  int get serverContext => _session.serverContext;

  @override
  ClientSettings get settings => _session.settings;

  String? get discoveredBinaryPath => _session.discoveredBinaryPath;
  List<String> get logs => List.unmodifiable(_logs);

  @override
  String get plannerMode => _session.settings.plannerMode;

  String get executionMode => _session.settings.executionMode;

  bool get isCloudMode => _session.settings.executionMode == 'cloud';

  List<ModelOption> get customModelOptions => [
    for (final c in customModels) c.toModelOption(baseModels: models),
  ];

  ConversationCapabilities get activeCapabilities => activeIsCloud
      ? ConversationCapabilities.cloud
      : ConversationCapabilities.local;

  ConversationCapabilities get splitCapabilities {
    final cid = splitCascadeId;
    final isRemote = cid != null && cid.isNotEmpty
        ? conversationState.isCloudConversation(cid)
        : activeIsCloud;
    return isRemote
        ? ConversationCapabilities.cloud
        : ConversationCapabilities.local;
  }

  /// Models available for the active main composer (uses the account's
  /// `remoteCascadeModelConfigOverride` when in Cloud mode or a Cloud chat,
  /// otherwise server models plus user-defined custom models).
  List<ModelOption> get activeModels {
    if (activeIsCloud) {
      final source = remoteModels.isNotEmpty ? remoteModels : models;
      final filtered = source.where((m) => !m.isOrchestrator).toList();
      return filtered.isNotEmpty ? filtered : source;
    }
    return [...models, ...customModelOptions];
  }

  /// Models available for the split / `/btw` composer.
  List<ModelOption> get splitModels {
    final cid = splitCascadeId;
    final isRemote = cid != null && cid.isNotEmpty
        ? conversationState.isCloudConversation(cid)
        : activeIsCloud;
    if (isRemote) {
      final source = remoteModels.isNotEmpty ? remoteModels : models;
      final filtered = source.where((m) => !m.isOrchestrator).toList();
      return filtered.isNotEmpty ? filtered : source;
    }
    return [...models, ...customModelOptions];
  }

  bool get uiPreferencesReadFailed =>
      settingsController.uiPreferencesReadFailed;

  Future<bool> resetCorruptedUiPreferences() =>
      settingsController.resetCorruptedUiPreferences();

  bool saveCustomModel(CustomModelConfig config, {String? oldLabel}) {
    final saved = settingsController.saveCustomModel(
      config,
      oldLabel: oldLabel,
    );
    if (!saved) return false;
    conversationState.handleCustomModelUpdated(
      config.toModelOption(baseModels: models),
      oldLabel: oldLabel,
    );
    chatController.notifyConversationSlices(split: false);
    return true;
  }

  void removeCustomModel(String label) {
    settingsController.removeCustomModel(label);
    conversationState.handleCustomModelRemoved(label);
    if (settings.selectedModel == 'custom:${label.trim()}' &&
        models.isNotEmpty) {
      selectDefaultModel(models.first);
    }
    chatController.notifyConversationSlices(split: false);
  }

  bool get activeBestOfNEnabled =>
      conversationState.isBestOfNEnabledFor(activeCascadeId);

  List<ModelOption> get activeBestOfNModels =>
      conversationState.bestOfNModelsFor(activeCascadeId);

  void setBestOfNEnabled(bool enabled) {
    conversationState.setBestOfNEnabled(activeCascadeId, enabled, activeModels);
    chatController.notifyConversationSlices(
      split: false,
      cascadeId: activeCascadeId,
    );
  }

  void toggleBestOfNModel(ModelOption model) {
    conversationState.toggleBestOfNModel(activeCascadeId, model);
    chatController.notifyConversationSlices(
      split: false,
      cascadeId: activeCascadeId,
    );
  }

  String? get activeModelModeId =>
      conversationState.activeModelModeIdFor(activeCascadeId, modelModes);

  String? get splitModelModeId =>
      conversationState.activeModelModeIdFor(splitCascadeId, modelModes);

  void selectModelMode(ModelModeOption mode, {bool split = false}) {
    final cid = split ? splitCascadeId : activeCascadeId;
    final scoped = split ? splitModels : activeModels;
    conversationState.conversationModelModes[(cid ?? '').trim()] = mode.id;
    ModelOption? matched;
    if (mode.defaultModelId.isNotEmpty) {
      for (final m in scoped) {
        if (!m.disabled &&
            (m.id == mode.defaultModelId ||
                m.modelEnum?.toString() == mode.defaultModelId ||
                m.label == mode.defaultModelId)) {
          matched = m;
          break;
        }
      }
    }
    if (matched != null) {
      if (split) {
        selectSplitModel(matched);
      } else {
        selectModel(matched);
      }
    } else {
      chatController.notifyConversationSlices(split: split, cascadeId: cid);
    }
  }

  bool get isKnowledgeLayout => false;

  bool get cloudAvailable => true;

  List<CloudEnvironmentInfo> get cloudEnvironments =>
      _session.cloudEnvironments;

  String? get lastError => _session.lastError;

  void clearError() {
    _session.lastError = null;
    _notify({});
  }

  void startServer({String? binaryPath}) =>
      _server.startServer(binaryPath: binaryPath);

  void stopServer() => _server.stopServer();

  /// Fetches fresh model quota limits directly via `RetrieveUserQuotaSummary`.
  /// Passes `forceRefresh: true` so `language_server` bypasses its in-memory cache.
  Future<void> refreshQuota({bool forceRefresh = true}) =>
      _server.refreshQuota(forceRefresh: forceRefresh);

  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) => _rpc.rpc(method, body, service, timeout);

  @override
  Future<Map<String, dynamic>> poolRpc(
    String profileId,
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) => _rpc.poolRpc(profileId, method, body, service, timeout);

  @override
  void Function() pinPoolRoute(String profileId) => _rpc.pinPoolRoute(profileId);

  @override
  void startPoolStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
    void Function(Map<String, dynamic> payload) onMessage, {
    void Function(String? error)? onClose,
  }) => _streams.startPoolStream(
    streamId,
    profileId,
    service,
    method,
    body,
    onMessage,
    onClose: onClose,
  );

  @override
  void stopPoolStream(String streamId) => _streams.stopPoolStream(streamId);

  Future<void> _refreshOnConnect() {
    unawaited(refreshPluginUpdates());
    unawaited(
      Future.sync(refreshRemotes).catchError((Object e, StackTrace st) {
        _reportCaught('REMOTES', e, st);
      }),
    );
    return Future.wait([
      refreshAuthAndProfile(),
      refreshModels(),
      refreshConversations(),
      refreshWorkspaces(),
      refreshMcpServers(),
      refreshCustomizations(),
      refreshPlugins(),
      refreshTerminals(),
      refreshTriggersAndSidecars(),
      refreshServerSettings(),
    ]);
  }

  void _refreshAfterStartup() {
    unawaited(refreshAuthAndProfile());
    if (accountController.models.isEmpty) unawaited(refreshModels());
    unawaited(refreshConversations());
    unawaited(refreshMcpServers());
    unawaited(refreshCustomizations());
    unawaited(refreshPlugins());
    unawaited(checkBackendUpdates(silent: true));
  }

  void _advanceServerContext() {
    _session.serverContext++;
    conversationState.clearTrajectoryIdCache();
    _streams.closeCustomStreamsForProfile(null, 'Server restarted');
    pluginController.clearPluginSession();
  }

  void _resetProfileState(String previousActiveId) {
    if (voiceController.isRecording ||
        voiceController.isTranscribing ||
        voiceController.isStartingRecording) {
      voiceController.cancelVoiceInput();
    }
    if (voiceController.isVoiceModeActive ||
        voiceController.isStartingVoiceMode) {
      voiceController.stopVoiceMode();
    }
    _server.cancelFollowup();
    accountController.cancelModelsRetry();
    _streams.stopProfileWatches();
    workspaceController.resetWorkspaceWatch(closePreview: true);
    memrova.invalidateScope();

    accountController.resetProfile();
    quotaService.cancelWorkerQuota(previousActiveId);
    serverPreferences.resetProfile();
    chatController.resetConversationState();

    workspaceController.trackedWorkspaces = const [];
    pluginController.resetPlugins();
    remoteController.resetState();
  }

  void _clearTransientRunState() {
    _server.cancelFollowup();
    accountController.cancelModelsRetry();
    _trajectory.cancelCloudSync();
    conversationState.resetRunState();
    final id =
        _session.serverProfileId ??
        _session.startingProfileId ??
        activeAccount.id;
    quotaService.cancelWorkerQuota(id);
    workspaceController.invalidateWorkingTreeOperation();
    conversationState.markConversationsIdle();
    messageQueue.resetPendingTurns();
  }

  void _handleStreamMessage(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    _trajectory.applySplitEvent(streamId, payload, slices);
    _trajectory.applyMainEvent(streamId, payload, slices);
    conversationHistory.applySummaries(streamId, payload, slices);
    workspaceController.applyVcsEvent(streamId, payload, slices);
    pluginController.applyPluginEvent(streamId, payload, slices);
    terminalController.applyTerminalEvent(streamId, payload, slices);
    serverPreferences.applyRemoteControlSessionsEvent(
      streamId,
      payload,
      slices,
    );
    voiceController.applyNarrationEvent(streamId, payload, slices);
  }

  @override
  void notifyListeners() => _notify(ChangeSlice.values.toSet());

  void _notify(Set<ChangeSlice> slices, {bool shellVisible = false}) {
    if (_session.disposed) return;

    if (slices.contains(ChangeSlice.sidebar)) {
      conversationState.visibleProjectsCache = null;
    }
    notifySlices(
      slices,
      shellVisible: shellVisible,
      lastError: _session.lastError,
    );
  }

  @override
  String? get logFilePath => _backend.getLogFilePath();

  @override
  void logDiag(String level, String tag, String message) {
    _backend.logDiag(level, tag, message);
  }

  void _reportCaught(
    String scope,
    Object error, [
    StackTrace? stack,
    String level = 'WARN',
  ]) {
    reportCaughtError(scope, error, stack, level);
  }

  @visibleForTesting
  void reportCaughtForTest(
    String scope,
    Object error, [
    StackTrace? stack,
    String level = 'WARN',
  ]) => _reportCaught(scope, error, stack, level);

  void _reportUserError(
    String scope,
    String userMessage,
    Object error, [
    StackTrace? stack,
  ]) {
    logDiag('ERROR', scope, stack != null ? '$error\n$stack' : '$error');
    if (!_session.disposed) {
      _session.lastError = '$userMessage: $error';
      _notify({ChangeSlice.server}, shellVisible: true);
    }
  }

  void _appendLog(String line) {
    if (_logs.length >= 600) _logs.removeAt(0);
    _logs.add(line);
  }

  /// Resolves `AgentStateUpdate.open_elsewhere` (proto3 omits `false` booleans
  /// on full state updates that include `status`, while incremental step updates
  /// without `status` should preserve the last known value).
  static bool parseOpenElsewhereUpdate(
    Map<String, dynamic> update, {
    required bool current,
  }) => ConversationState.parseOpenElsewhereUpdate(update, current: current);

  /// Computes the adaptive FFI event-poll interval (slowed down dramatically
  /// when hidden in the Windows system tray to keep idle CPU near 0%).
  static Duration computePollInterval({
    required bool inTray,
    required bool activeIsRunning,
    required bool hasPendingRpcs,
    required bool isStarting,
    required bool loadingConversation,
    required bool hasTerminals,
    bool hasTerminalOutput = false,
    bool hasActiveVoice = false,
    bool supportsEventWakeup = false,
  }) => EventPoller.computePollInterval(
    inTray: inTray,
    activeIsRunning: activeIsRunning,
    hasPendingRpcs: hasPendingRpcs,
    isStarting: isStarting,
    loadingConversation: loadingConversation,
    hasTerminals: hasTerminals,
    hasTerminalOutput: hasTerminalOutput,
    hasActiveVoice: hasActiveVoice,
    supportsEventWakeup: supportsEventWakeup,
  );

  /// Parses `#L123` or `#L123-L145` line fragments from a file URI/path.
  static ({String cleanUri, int? startLine, int? endLine})
  parseFileLineFragment(String rawUri) =>
      WorkspaceController.parseFileLineFragment(rawUri);

  static FilePreviewKind classifyFilePreviewKind(String pathOrUri) =>
      WorkspaceController.classifyFilePreviewKind(pathOrUri);

  /// Heuristic binary detector matching git/VS Code: any NUL byte or
  /// excessive non-whitespace control bytes in the prefix indicates binary.
  static bool isLikelyBinaryBytes(List<int> sample) =>
      WorkspaceController.isLikelyBinaryBytes(sample);

  @visibleForTesting
  static void commitReviewChangeSync(
    String uri,
    List<String> roots,
    List<int> expected,
    ({File? pin, File? staged}) change,
  ) => ReviewService.commitReviewChangeSync(uri, roots, expected, change);

  // Bind public methods here so subclasses can override cross-feature calls.
  late final ServerController _server = ServerController(
    session: _session,
    readActiveAccount: () => activeAccount,
    backend: _backend,
    workers: workerPool,
    advanceServerContext: _advanceServerContext,
    streams: _streams,
    updates: backendUpdates,
    account: accountController,
    clearTransientRunState: _clearTransientRunState,
    clearPendingRpcs: _rpc.clearPendingRpcs,
    terminal: terminalController,
    remote: remoteController,
    scheduleNextPoll: _events.scheduleNextPoll,
    notify: _notify,
    logDiag: logDiag,
    recordBreadcrumb: _tray.recordBreadcrumb,
    workspace: workspaceController,
    readActiveBackendBinaryPath: () => activeBackendBinaryPath,
    desktop: desktopService,
    quota: quotaService,
    state: conversationState,
    reportCaught: _reportCaught,
    readActiveIsCloud: () => activeIsCloud,
    watchPlugins: pluginController.watchPlugins,
    openWorkspace: openWorkspace,
    refreshOnConnect: _refreshOnConnect,
    refreshAfterStartup: _refreshAfterStartup,
  );

  late final EventPoller _events = EventPoller(
    session: _session,
    backend: _backend,
    readInTray: () => _tray.inTray,
    readActiveIsRunning: () => activeIsRunning,
    harness: harness,
    rpc: _rpc,
    workers: workerPool,
    state: conversationState,
    terminal: terminalController,
    streams: _streams,
    applyServerStatus: (status, slices) =>
        _server.applyServerStatus(status, slices),
    readAccounts: () => accounts,
    handleStreamMessage: _handleStreamMessage,
    handleLoginUrl: (url, slices) =>
        accountController.handleLoginUrl(url, slices),
    appendLog: _appendLog,
    recordBatch: _tray.recordBatch,
    notify: _notify,
    reportCaught: _reportCaught,
    readHasActiveVoice: () => voiceController.isActive,
    handleVoiceState: voiceController.handleVoiceStateEvent,
    handleVoiceModeState: voiceController.handleVoiceModeStateEvent,
    handleVoiceTranscript: voiceController.handleVoiceTranscriptEvent,
  );

  late final StreamSubscriptions _streams = StreamSubscriptions(
    session: _session,
    readPrimaryProfileId: () => _rpc.primaryProfileId,
    backend: _backend,
    reportCaught: _reportCaught,
    appendLog: _appendLog,
    state: conversationState,
    trajectory: _trajectory,
    isPoolRoutePrimary: _rpc.isPoolRoutePrimary,
  );

  late final RpcDispatcher _rpc = RpcDispatcher(
    session: _session,
    readActiveAccount: () => activeAccount,
    backend: _backend,
    scheduleNextPoll: _scheduleNextPoll,
    reportCaught: _reportCaught,
    readWakeupRegistered: () => _events.wakeupRegistered,
    onQuotaConsumingRpc: _markAccountQuotaDirtyById,
  );

  @override
  @protected
  late final SplitChatController splitChat = SplitChatController(
    notify: _notify,
    state: conversationState,
    session: _session,
    releaseInactiveCaches: releaseInactiveCaches,
    queue: messageQueue,
    watchConversation: _streams.watchConversation,
    history: conversationHistory,
    reportCaught: _reportCaught,
    stopWatch: _streams.stopWatch,
    rpc: rpc,
    readSplitSelectedModel: () => splitSelectedModel,
    callOpenSplitConversation: openSplitConversation,
    loadSplitGeneratorMetadata: _trajectory.loadSplitGeneratorMetadata,
  );

  @override
  @protected
  late final ChatController chatController = ChatController(
    state: conversationState,
    openWorkspace: openWorkspace,
    notify: _notify,
    drafts: chatDrafts,
    callCreateProject: createProject,
    session: _session,
    workspace: workspaceController,
    rpc: rpc,
    logDiag: logDiag,
    refreshConversations: refreshConversations,
    readVisibleProjects: () => visibleProjects,
    reportCaught: _reportCaught,
    setExecutionMode: setExecutionMode,
    callStartNewDraft: startNewDraft,
    readUseAiCredits: () => geminiUserSettings.useAiCredits,
    readEffectivePermissionPreset: () => effectivePermissionPreset,
    recordBreadcrumb: _tray.recordBreadcrumb,
    trajectory: _trajectory,
    releaseInactiveCaches: releaseInactiveCaches,
    scheduleNextPoll: _scheduleNextPoll,
    queue: messageQueue,
    watchConversation: _streams.watchConversation,
    history: conversationHistory,
    callRefreshActiveDiffs: refreshActiveDiffs,
    readActiveIsCloud: () => activeIsCloud,
    callSelectConversation: selectConversation,
    stopWatch: _streams.stopWatch,
    clearDraft: clearDraft,
    readSelectedModelOption: () => selectedModelOption,
    openSplitConversation: openSplitConversation,
    callRespondToInteraction: respondToInteraction,
    closeSplitConversation: closeSplitConversation,
    callForkConversation: forkConversation,
    callExportConversationMarkdown: exportConversationMarkdown,
    refreshSlashCommands: refreshSlashCommands,
    onActiveConversationChanged: (nextCascadeId) {
      voiceController.handleActiveConversationChanged(nextCascadeId);
      workspaceController.syncVcsWatchForConversation();
      unawaited(syncLocalFocusHeartbeat());
    },
    readDraftLocalPermissionPreset: () =>
        serverPreferences.draftLocalPermissionPreset,
    promoteDraftPermissionPreset:
        serverPreferences.promoteDraftPermissionPreset,
    interactionNow: _interactionNow,
    interactionAnswerTimeout: _interactionAnswerTimeout,
  );

  late final TrajectoryController _trajectory = TrajectoryController(
    session: _session,
    readInTray: () => _tray.inTray,
    state: conversationState,
    readActiveIsCloud: () => activeIsCloud,
    readActiveIsRunning: () => activeIsRunning,
    rpc: rpc,
    queue: messageQueue,
    notify: _notify,
    reportCaught: _reportCaught,
    desktop: desktopService,
    refreshConversations: refreshConversations,
    refreshSlashCommands: refreshSlashCommands,
    onTurnCompleted: (cascadeId, steps, title) {
      if (!memrova.isConfigured || !settings.memrovaAutoSync) return;
      unawaited(
        memrova.syncConversationSteps(
          cascadeId: cascadeId,
          steps: steps,
          title: title,
          model: accountController.selectedModelOption?.label,
        ),
      );
    },
  );

  @override
  @protected
  late final ConversationHistory conversationHistory = ConversationHistory(
    session: _session,
    state: conversationState,
    rpc: rpc,
    queue: messageQueue,
    reportCaught: _reportCaught,
    readActiveConversationSummary: () => activeConversationSummary,
    notify: _notify,
    desktop: desktopService,
  );

  @override
  @protected
  late final MessageQueue messageQueue = MessageQueue(
    readActiveAccount: () => activeAccount,
    session: _session,
    state: conversationState,
    drafts: chatDrafts,
    readActiveRunStatus: () => activeRunStatus,
    readActiveBackgroundTaskCount: () => activeBackgroundTaskCount,
    readActiveHasRunningSubagents: () => activeHasRunningSubagents,
    buildMessageRequest: _buildMessageRequest,
    notify: _notify,
    captureChatDraft: captureChatDraft,
    readActiveGenerating: () => activeGenerating,
    readActiveIsCloud: () => activeIsCloud,
    readSelectedModelOption: () => selectedModelOption,
    createNewConversation: createNewConversation,
    readAccounts: () => accounts,
    setDraftText: setDraftText,
    setDraftAttachments: setDraftAttachments,
    callRetryQueuedMessage: retryQueuedMessage,
    rpc: rpc,
    refreshConversations: refreshConversations,
    reportCaught: _reportCaught,
    ensureCloudSyncTimer: _ensureCloudSyncTimer,
    scheduleNextPoll: _scheduleNextPoll,
    ensureConversationPermissionSynced: (cascadeId) =>
        serverPreferences.ensureConversationPermissionSynced(cascadeId),
  );

  @override
  @protected
  late final ChatDrafts chatDrafts = ChatDrafts(
    readActiveAccount: () => activeAccount,
    state: conversationState,
    session: _session,
    notify: _notify,
    readActiveCascadeId: () => activeCascadeId,
    callSetDraftAttachments: setDraftAttachments,
    callCaptureChatDraft: captureChatDraft,
  );

  @override
  @protected
  late final ConversationState conversationState = ConversationState(
    readActiveAccount: () => activeAccount,
    readSelectedModelOption: () => accountController.selectedModelOption,
    readModels: () => [...models, ...customModelOptions],
    readScopedModels: ({required bool isRemote}) =>
        isRemote && remoteModels.isNotEmpty
            ? remoteModels
            : [...models, ...customModelOptions],
    readScopedDefaultModel: ({required bool isRemote}) =>
        accountController.selectedModelOptionForScope(isRemote: isRemote),
    readSplitSteps: () => splitSteps,
    readActiveSteps: () => activeSteps,
    readSettings: () => settings,
    readIsKnowledgeLayout: () => isKnowledgeLayout,
    readActiveConversationSummary: () => activeConversationSummary,
    readActiveRunStatus: () => activeRunStatus,
    readIsCloudMode: () => isCloudMode,
  );

  @override
  @protected
  late final ServerPreferences serverPreferences = ServerPreferences(
    session: _session,
    state: conversationState,
    notify: _notify,
    reportCaught: _reportCaught,
    rpc: rpc,
    updateClientSettings: updateClientSettings,
    loadGeminiUserSettings: loadGeminiUserSettings,
    readGeminiUserSettings: () => geminiUserSettings,
    refreshServerSettings: refreshServerSettings,
    refreshCloudEnvironments: refreshCloudEnvironments,
    refreshSlashCommands: refreshSlashCommands,
    readSelectedModelOption: () => selectedModelOption,
    hasRemoteModelOverride: () => accountController.remoteModels.isNotEmpty,
    selectRemoteDefaultModel: accountController.selectRemoteDefaultModel,
    clearDraftProject: () => setDraftProject(null),
    onCloudModeSelected: () => unawaited(chatController.prepareSpareEnvironment()),
  );

  @override
  @protected
  late final PluginController pluginController = PluginController(
    session: _session,
    rpc: rpc,
    notify: _notify,
    reportCaught: _reportCaught,
    callRefreshMcpServers: refreshMcpServers,
    desktop: desktopService,
    watch: _streams.watch,
    readActivePluginTheme: () => activePluginTheme,
    callSetActivePluginTheme: setActivePluginTheme,
    settings: settingsController,
    callRefreshPlugins: refreshPlugins,
    callRefreshCustomizations: refreshCustomizations,
    callRefreshTriggersAndSidecars: refreshTriggersAndSidecars,
    refreshSlashCommands: refreshSlashCommands,
    callRefreshPluginUpdates: refreshPluginUpdates,
    callInstalledPluginForCatalogId: installedPluginForCatalogId,
    callPluginAuthProvidersFor: pluginAuthProvidersFor,
    callRefreshPluginAuthProviders: refreshPluginAuthProviders,
    callPluginPermissionGrantsFor: pluginPermissionGrantsFor,
    callRefreshPluginPermissionGrants: refreshPluginPermissionGrants,
    updateClientSettings: updateClientSettings,
    callFindPluginForMcpServer: findPluginForMcpServer,
    readSelectedModelOption: () => selectedModelOption,
    buildSlashCommandRequest: (model) {
      final isCloud = activeIsCloud;
      final cascadeId = activeCascadeId?.trim() ?? '';
      final summary = activeConversationSummary;
      final draft = conversationState.draftProject;
      final rawProjectId = (summary?.projectId ?? '').trim().isNotEmpty
          ? summary!.projectId.trim()
          : (draft != null && draft.isCloud == isCloud ? draft.id.trim() : '');
      final projectId = rawProjectId == 'outside-of-project'
          ? ''
          : rawProjectId;
      final workspaceUris = <String>[
        if (summary != null)
          for (final uri in summary.workspaceUris)
            if (uri.trim().isNotEmpty) uri.trim(),
      ];
      final request = _buildMessageRequest(
        isCloud: isCloud,
        model: model,
        cascadeId: cascadeId.isEmpty ? null : cascadeId,
      );
      return {
        'cascadeConfig': Map<String, dynamic>.from(
          request['cascadeConfig'] as Map,
        ),
        'customAgentSpec': Map<String, dynamic>.from(
          request['customAgentSpec'] as Map,
        ),
        if (cascadeId.isNotEmpty) 'cascadeId': cascadeId,
        if (projectId.isNotEmpty) 'projectId': projectId,
        if (workspaceUris.isNotEmpty) 'workspaceUris': workspaceUris,
      };
    },
  );

  @override
  @protected
  late final WorkerPool workerPool = WorkerPool(
    readPrimaryProfileId: () => _rpc.primaryProfileId,
    session: _session,
    clearPendingRpcs: _rpc.clearPendingRpcs,
    scheduleQuotaRefreshTimer: _scheduleQuotaRefreshTimer,
    cancelWorkerQuota: _cancelWorkerQuota,
    readAccounts: () => accounts,
    readCanScheduleQuotaAutoRefresh: () =>
        quotaService.canScheduleQuotaAutoRefresh,
    cancelQuotaRefreshTimer: _cancelQuotaRefreshTimer,
    readActiveAccount: () => activeAccount,
    callPoolWorkerStatusFor: poolWorkerStatusFor,
    startServer: startServer,
    backend: _backend,
    reportCaught: _reportCaught,
    harness: harness,
    closeCustomStreamsForProfile: (profileId, reason) =>
        _streams.closeCustomStreamsForProfile(profileId, reason),
    acquireBackendLease: (binaryPath) =>
        backendUpdates.acquireLeaseForBinaryPath(
          binaryPath,
          pinUntilShutdown: true,
        ),
  );

  @override
  @protected
  late final QuotaService quotaService = QuotaService(
    session: _session,
    quotaNow: _quotaNow,
    workers: workerPool,
    readInTray: () => _tray.inTray,
    quotaRefreshInterval: _quotaRefreshInterval,
    backend: _backend,
    readLoginInProgress: () => accountController.loginInProgress,
    harness: harness,
    poolRpc: poolRpc,
    readActiveAccount: () => activeAccount,
    readAccounts: () => accounts,
    notify: _notify,
    reportCaught: _reportCaught,
    poolWorkerStatusFor: poolWorkerStatusFor,
    readAuthStatus: () => accountController.authStatus,
    readPrimaryProfileId: () => _rpc.primaryProfileId,
    scheduleNextPoll: _scheduleNextPoll,
    callQuotaForAccount: quotaForAccount,
    resolveCacheFile: _resolveQuotaCacheFile,
    readSharedQuotaSubscription: isSharedQuotaSubscriptionForId,
    readHasActiveLocalRun: (profileId) =>
        (profileId == activeAccount.id &&
            (activeIsRunning ||
                splitIsRunning ||
                conversationState.conversations.any((c) => c.isRunning))) ||
        harness.isProfileRunning(profileId),
  );

  @override
  @protected
  late final AccountController accountController = AccountController(
    session: _session,
    readAccounts: () => accounts,
    readActiveAccount: () => activeAccount,
    rpc: rpc,
    quota: quotaService,
    notify: _notify,
    callStartLogin: startLogin,
    refreshQuota: refreshQuota,
    reportCaught: _reportCaught,
    saveClientSettings: _saveClientSettings,
    advanceServerContext: _advanceServerContext,
    clearPendingRpcs: _rpc.clearPendingRpcs,
    readPrimaryProfileId: () => _rpc.primaryProfileId,
    refreshConversations: refreshConversations,
    logDiag: logDiag,
    recordBreadcrumb: _tray.recordBreadcrumb,
    resetProfileState: _resetProfileState,
    startServer: _startServer,
    stopServer: stopServer,
    drafts: chatDrafts,
    readProAccounts: () => proAccounts,
    callSwitchAccount: switchAccount,
    callAddAccount: addAccount,
    workers: workerPool,
    stopPoolWorker: stopPoolWorker,
    state: conversationState,
    queue: messageQueue,
    callRefreshAuthAndProfile: refreshAuthAndProfile,
    callRefreshModels: refreshModels,
    refreshSlashCommands: refreshSlashCommands,
    launchExternalUrl: _launchExternalUrl,
    refreshOnConnect: _refreshOnConnect,
    removeProfileDir: _removeProfileDir,
    refreshCloudEnvironments: refreshCloudEnvironments,
    hasCloudUnavailableReason: () => cloudUnavailableReason != null,
    isClusterRunActive: () =>
        harness.isRunning || harness.phase == HarnessPhase.awaitingPlanApproval,
    readCustomModelOptions: () => customModelOptions,
  );

  @override
  @protected
  late final BackendUpdates backendUpdates = BackendUpdates(
    session: _session,
    notify: _notify,
    readManagedBackendsOverrideDir: () =>
        managedBackendsOverrideDir ?? _managedBackendsDir,
    readActiveBackendBinaryPath: () => activeBackendBinaryPath,
    readAlphaGateState: _readAlphaGateState,
    readLocalBackends: _readLocalBackends,
    backend: _backend,
    setInAppNotice: _setInAppNotice,
    updateClientSettings: updateClientSettings,
    saveClientSettings: _saveClientSettings,
    startServer: startServer,
    callInstallAndSwitchBackendVersion: installAndSwitchBackendVersion,
    launchExternalUrl: _launchExternalUrl,
  );

  @override
  @protected
  late final SettingsController settingsController = SettingsController(
    geminiConfigOverride: _geminiConfigOverride,
    session: _session,
    reportCaught: _reportCaught,
    notify: _notify,
    backend: _backend,
    readManagedBackendsOverrideDir: () =>
        managedBackendsOverrideDir ?? _managedBackendsDir,
    updates: backendUpdates,
    readActiveAccount: () => activeAccount,
    quota: quotaService,
    refreshSlashCommands: refreshSlashCommands,
    onGeminiUserSettingsAdopted: (settings) =>
        serverPreferences.adoptLocalPermissionPresetFromConfig(settings),
  );

  @override
  @protected
  late final DesktopService desktopService = DesktopService(
    backend: _backend,
    session: _session,
    notify: _notify,
    settings: settingsController,
    reportCaught: _reportCaught,
    reportUserError: _reportUserError,
    readInTray: () => _tray.inTray,
    readWindowFocused: () => _tray.windowFocused,
    showTrayNotification: _tray.showNotification,
  );

  @protected
  String? get sshConfigHome =>
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];

  @override
  @protected
  late final RemoteController remoteController = RemoteController(
    session: _session,
    rpc: rpc,
    startPoolStream: startPoolStream,
    stopPoolStream: stopPoolStream,
    readPrimaryProfileId: () => _rpc.primaryProfileId,
    readSshConfigHome: () => sshConfigHome,
    notify: _notify,
    reportCaught: _reportCaught,
    onRemoteChanged: _onRemoteHostChanged,
    setExecutionMode: setExecutionMode,
  );

  Future<void> _onRemoteHostChanged() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    if (voiceController.isRecording ||
        voiceController.isTranscribing ||
        voiceController.isStartingRecording) {
      voiceController.cancelVoiceInput();
    }
    if (voiceController.isVoiceModeActive ||
        voiceController.isStartingVoiceMode) {
      voiceController.stopVoiceMode();
    }
    _advanceServerContext();
    _rpc.clearPendingRpcs('Remote host changed');
    _clearTransientRunState();
    _streams.stopProfileWatches();
    accountController.resetForRemoteSwitch();
    workspaceController.resetWorkspaceWatch(closePreview: true);
    chatController.resetConversationState();
    terminalController.resetTerminals();
    _streams.restoreSubscriptions(
      activeIsCloud: () => activeIsCloud,
      watchPlugins: pluginController.watchPlugins,
    );
    unawaited(refreshQuota(forceRefresh: false));
    await Future.wait([
      refreshAuthAndProfile(),
      refreshModels(),
      serverPreferences.syncPermissionsForRemoteHost(),
      refreshConversations(),
      refreshWorkspaces(),
      refreshTerminals(),
      refreshSlashCommands(),
      refreshPlugins(),
      refreshMcpServers(),
    ]);
  }

  @override
  @protected
  late final ReviewService reviewService = ReviewService(
    git: gitService,
    readActiveConversationSummary: () => activeConversationSummary,
    workspace: workspaceController,
    session: _session,
    state: conversationState,
    isFileDirty: isFileDirty,
    notify: _notify,
    refreshActiveDiffs: refreshActiveDiffs,
    rpc: rpc,
  );

  @protected
  Map<String, String>? get gitEnvironment => null;

  @override
  @protected
  late final GitService gitService = GitService(
    callGitStageResult: gitStageResult,
    callGitUnstageResult: gitUnstageResult,
    session: _session,
    workspace: workspaceController,
    notify: _notify,
    isCurrentVcsSnapshot: isCurrentVcsSnapshot,
    rpc: rpc,
    reportCaught: _reportCaught,
    refreshActiveDiffs: refreshActiveDiffs,
    environment: gitEnvironment,
  );

  @override
  @protected
  late final WorkspaceController workspaceController = WorkspaceController(
    callIsFileDirty: isFileDirty,
    readCanNavigateFileBack: () => canNavigateFileBack,
    callOpenFile: openFile,
    readCanNavigateFileForward: () => canNavigateFileForward,
    session: _session,
    rpc: rpc,
    refreshSlashCommands: refreshSlashCommands,
    notify: _notify,
    reportCaught: _reportCaught,
    stopWatch: _streams.stopWatch,
    releaseInactiveCaches: releaseInactiveCaches,
    updateClientSettings: updateClientSettings,
    watchPlugins: pluginController.watchPlugins,
    refreshPlugins: refreshPlugins,
    refreshCustomizations: refreshCustomizations,
    refreshTriggersAndSidecars: refreshTriggersAndSidecars,
    refreshMcpServers: refreshMcpServers,
    callLoadDirectory: loadDirectory,
    watch: _streams.watch,
    recordBreadcrumb: _tray.recordBreadcrumb,
    readActiveCascadeId: () => activeCascadeId,
    readActiveIsCloud: () => activeIsCloud,
    readActiveConversationSummary: () => activeConversationSummary,
    warmUpCloudEnvironment: (cascadeId, {force = false}) =>
        chatController.warmUpCloudEnvironment(cascadeId, force: force),
    readArtifactSnapshotUrl: (uri) =>
        conversationState.artifactSnapshotUrlFor(activeCascadeId, uri) ??
        conversationState.artifactSnapshotUrlFor(splitCascadeId, uri),
  );

  @override
  @protected
  late final TerminalController terminalController = TerminalController(
    session: _session,
    rpc: rpc,
    notify: _notify,
    reportCaught: _reportCaught,
    backend: _backend,
    state: conversationState,
    callCanSendTerminalInput: canSendTerminalInput,
  );

  @override
  @protected
  late final VoiceController voiceController = VoiceController(
    backend: _backend,
    session: _session,
    drafts: chatDrafts,
    notify: _notify,
    reportCaught: _reportCaught,
    readSplitCascadeId: () => splitCascadeId,
    scheduleNextPoll: _scheduleNextPoll,
    setInAppNotice: _setInAppNotice,
    readActiveCascadeId: () => activeCascadeId,
    readServerRunning: () => serverStatus.isRunning,
    createNewConversation: createNewConversation,
    readSettings: () => settings,
    updateClientSettings: updateClientSettings,
    rpc: rpc,
    startStream: _streams.watch,
    stopStream: _streams.stopWatch,
  );

  // These callbacks defer access to features that depend on each other.
  void _scheduleNextPoll({bool onlyIfFaster = false}) =>
      _events.scheduleNextPoll(onlyIfFaster: onlyIfFaster);

  void _startServer({String? binaryPath, int? profileSwitchRequest}) =>
      _server.startProfileServer(
        binaryPath: binaryPath,
        profileSwitchRequest: profileSwitchRequest,
      );

  Future<bool> _saveClientSettings(ClientSettings next, {bool notify = true}) =>
      settingsController.saveClientSettings(next, notify: notify);

  Future<bool> _removeProfileDir(String profileId) async {
    if (_backend is AgyCoreFfi) {
      return Isolate.run(() {
        final backend = AgyCoreFfi.loadOrMock();
        if (backend is! AgyCoreFfi) return false;
        return backend.removeProfileDir(profileId);
      });
    }
    return _backend.removeProfileDir(profileId);
  }

  void _setInAppNotice(String message) =>
      desktopService.setInAppNotice(message);

  Future<void> _launchExternalUrl(String rawUrl) =>
      desktopService.launchExternalUrl(rawUrl);

  @override
  Future<bool> openUrlArtifact(String fileUri, {String? knownUrl}) async {
    final url = await resolveUrlArtifact(fileUri, knownUrl: knownUrl);
    if (url == null) return false;
    await _launchExternalUrl(url);
    return true;
  }

  void _cancelQuotaRefreshTimer() => quotaService.cancelQuotaRefreshTimer();

  void _scheduleQuotaRefreshTimer({bool reset = false}) =>
      quotaService.scheduleQuotaRefreshTimer(reset: reset);

  void _cancelWorkerQuota(String id) => quotaService.cancelWorkerQuota(id);

  void _markAccountQuotaDirtyById(String id) =>
      quotaService.markAccountQuotaDirtyById(id);

  late final String _heartbeatClientId =
      'repultion-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-${identityHashCode(this).toRadixString(36)}';
  Timer? _localFocusHeartbeatTimer;
  String? _lastLocalFocusKey;
  bool _localFocusInFlight = false;
  bool _localFocusPendingResend = false;

  void _cancelLocalFocusHeartbeat() {
    _localFocusHeartbeatTimer?.cancel();
    _localFocusHeartbeatTimer = null;
  }

  /// Sends `Heartbeat` with `localFocus` (`clientId`, `cascadeIds`,
  /// `windowFocused`) matching `xQb` in `ref_ui/main.js`, keeping the 30s
  /// keepalive active while a conversation is open in a focused window.
  Future<void> syncLocalFocusHeartbeat({bool force = false}) async {
    if (_session.disposed || !_session.serverStatus.isRunning) {
      _cancelLocalFocusHeartbeat();
      return;
    }
    final ids = <String>{
      if (activeCascadeId != null && activeCascadeId!.trim().isNotEmpty)
        activeCascadeId!.trim(),
      if (splitCascadeId != null && splitCascadeId!.trim().isNotEmpty)
        splitCascadeId!.trim(),
    }.toList()..sort();
    final focused = ids.isNotEmpty && isWindowFocused && !isInTray;
    if (focused) {
      _localFocusHeartbeatTimer ??= Timer.periodic(
        const Duration(seconds: 30),
        (_) {
          if (_session.disposed || !_session.serverStatus.isRunning) {
            _cancelLocalFocusHeartbeat();
            return;
          }
          unawaited(syncLocalFocusHeartbeat(force: true));
        },
      );
    } else {
      _cancelLocalFocusHeartbeat();
    }
    if (ids.isEmpty && _lastLocalFocusKey == null) return;
    final key = '${ids.join('\x00')}|$focused';
    if (!force && key == _lastLocalFocusKey) return;
    if (_localFocusInFlight) {
      _localFocusPendingResend = true;
      return;
    }
    _localFocusInFlight = true;
    final context = _session.serverContext;
    try {
      await rpc(
        'Heartbeat',
        {
          'localFocus': {
            'clientId': _heartbeatClientId,
            'cascadeIds': ids,
            'windowFocused': focused,
          },
        },
        kLanguageServerService,
        const Duration(seconds: 5),
      );
      if (!_session.disposed && context == _session.serverContext) {
        _lastLocalFocusKey = ids.isEmpty ? null : key;
      }
    } catch (e) {
      _lastLocalFocusKey = null;
      _reportCaught('HEARTBEAT', e, null, 'DEBUG');
    } finally {
      _localFocusInFlight = false;
      if (_localFocusPendingResend && !_session.disposed) {
        _localFocusPendingResend = false;
        unawaited(syncLocalFocusHeartbeat());
      }
    }
  }

  void _ensureCloudSyncTimer(String cascadeId) =>
      _trajectory.ensureCloudSyncTimer(cascadeId);

  /// Creates a diagnostic archive on the language server via
  /// `CreateDebugBundle` and returns its `bundleUri`.
  Future<String?> createDebugBundle({
    List<String> extraFiles = const [],
    bool includeVoice = false,
    bool includeVoiceAudio = false,
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return null;
    try {
      final resp = await rpc(
        'CreateDebugBundle',
        {
          if (extraFiles.isNotEmpty) 'extraFiles': extraFiles,
          'includeVoice': includeVoice,
          'includeVoiceAudio': includeVoiceAudio,
        },
        kLanguageServerService,
        const Duration(seconds: 30),
      );
      final uri = (resp['bundleUri'] ?? resp['bundle_uri'] ?? '')
          .toString()
          .trim();
      return uri.isEmpty ? null : uri;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'CreateDebugBundle failed: $e';
        _notify({});
      }
      return null;
    }
  }

  Map<String, dynamic> _buildMessageRequest({
    required bool isCloud,
    required ModelOption? model,
    String? cascadeId,
    ModelOption? orchestratorExecutor,
    bool hasExplicitOrchestratorExecutor = false,
  }) => chatController.buildMessageRequest(
    isCloud: isCloud,
    model: model,
    cascadeId: cascadeId,
    orchestratorExecutor: orchestratorExecutor,
    hasExplicitOrchestratorExecutor: hasExplicitOrchestratorExecutor,
  );
}
