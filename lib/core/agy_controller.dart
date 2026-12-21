import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'account_harness.dart';
import 'agy_ffi.dart';
import 'app_updater.dart';
import 'diag_reporter.dart';
import 'models.dart';

import 'session.dart';
import 'controllers/terminal.dart';
import 'controllers/workspace.dart';
import 'services/git.dart';
import 'services/review.dart';
import 'services/desktop.dart';
import 'controllers/settings.dart';
import 'updates/backend.dart';
import 'controllers/account.dart';
import 'services/quota.dart';
import 'cluster/workers.dart';
import 'controllers/plugin.dart';
import 'chat/state.dart';
import 'chat/drafts.dart';
import 'chat/queue.dart';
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
        isSafeWslDistroName,
        buildWslTerminalCommand;

class AgyController extends ChangeNotifier implements ClusterHost {
  late final MessageQueue _queue = MessageQueue(
    readActiveAccount: () => activeAccount,
    session: _session,
    state: _state,
    drafts: _drafts,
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
  );

  late final ChatDrafts _drafts = ChatDrafts(
    readActiveAccount: () => activeAccount,
    state: _state,
    session: _session,
    notify: _notify,
    readActiveCascadeId: () => activeCascadeId,
    callSetDraftAttachments: setDraftAttachments,
    callCaptureChatDraft: captureChatDraft,
  );

  late final ConversationState _state = ConversationState(
    readActiveAccount: () => activeAccount,
    readSelectedModelOption: () => selectedModelOption,
    readSplitSteps: () => splitSteps,
    readActiveSteps: () => activeSteps,
    readSettings: () => settings,
    readIsKnowledgeLayout: () => isKnowledgeLayout,
    readActiveConversationSummary: () => activeConversationSummary,
    readActiveRunStatus: () => activeRunStatus,
    readIsCloudMode: () => isCloudMode,
  );

  late final PluginController _plugin = PluginController(
    session: _session,
    rpc: rpc,
    notify: _notify,
    reportCaught: _reportCaught,
    callRefreshMcpServers: refreshMcpServers,
    desktop: _desktop,
    watch: _watch,
    readActivePluginTheme: () => activePluginTheme,
    callSetActivePluginTheme: setActivePluginTheme,
    settings: _settings,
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
  );

  late final WorkerPool _workers = WorkerPool(
    readPrimaryProfileId: () => _primaryProfileId,
    session: _session,
    clearPendingRpcs: _clearPendingRpcs,
    scheduleQuotaRefreshTimer: _scheduleQuotaRefreshTimer,
    cancelWorkerQuota: _cancelWorkerQuota,
    readAccounts: () => accounts,
    readCanScheduleQuotaAutoRefresh: () => _quota.canScheduleQuotaAutoRefresh,
    cancelQuotaRefreshTimer: _cancelQuotaRefreshTimer,
    readActiveAccount: () => activeAccount,
    callPoolWorkerStatusFor: poolWorkerStatusFor,
    startServer: startServer,
    backend: _backend,
    reportCaught: _reportCaught,
    harness: harness,
  );

  late final QuotaService _quota = QuotaService(
    session: _session,
    quotaNow: _quotaNow,
    workers: _workers,
    readInTray: () => _inTray,
    quotaRefreshInterval: _quotaRefreshInterval,
    backend: _backend,
    readLoginInProgress: () => _account.currentLoginInProgress,
    harness: harness,
    callRefreshAccountQuotas: refreshAccountQuotas,
    poolRpc: poolRpc,
    readActiveAccount: () => activeAccount,
    readAccounts: () => accounts,
    notify: _notify,
    reportCaught: _reportCaught,
    poolWorkerStatusFor: poolWorkerStatusFor,
    readAuthStatus: () => _account.currentAuthStatus,
    readPrimaryProfileId: () => _primaryProfileId,
    scheduleNextPoll: _scheduleNextPoll,
    callQuotaForAccount: quotaForAccount,
  );

  late final AccountController _account = AccountController(
    session: _session,
    readAccounts: () => accounts,
    readActiveAccount: () => activeAccount,
    rpc: rpc,
    quota: _quota,
    notify: _notify,
    callStartLogin: startLogin,
    refreshQuota: refreshQuota,
    reportCaught: _reportCaught,
    saveClientSettings: _saveClientSettings,
    advanceServerContext: _advanceServerContext,
    clearPendingRpcs: _clearPendingRpcs,
    readPrimaryProfileId: () => _primaryProfileId,
    refreshConversations: refreshConversations,
    logDiag: logDiag,
    recordBreadcrumb: _recordBreadcrumb,
    resetProfileState: _resetProfileState,
    startServer: _startServer,
    stopServer: stopServer,
    drafts: _drafts,
    readProAccounts: () => proAccounts,
    callSwitchAccount: switchAccount,
    callAddAccount: addAccount,
    workers: _workers,
    stopPoolWorker: stopPoolWorker,
    state: _state,
    queue: _queue,
    callRefreshAuthAndProfile: refreshAuthAndProfile,
    callRefreshModels: refreshModels,
    launchExternalUrl: _launchExternalUrl,
  );

  late final BackendUpdates _updates = BackendUpdates(
    session: _session,
    notify: _notify,
    readManagedBackendsOverrideDir: () => managedBackendsOverrideDir,
    readActiveBackendBinaryPath: () => activeBackendBinaryPath,
    callRefreshAlphaGateState: refreshAlphaGateState,
    backend: _backend,
    setInAppNotice: _setInAppNotice,
    updateClientSettings: updateClientSettings,
    saveClientSettings: _saveClientSettings,
    startServer: startServer,
    callInstallAndSwitchBackendVersion: installAndSwitchBackendVersion,
    launchExternalUrl: _launchExternalUrl,
  );

  late final SettingsController _settings = SettingsController(
    geminiConfigOverride: _geminiConfigOverride,
    session: _session,
    reportCaught: _reportCaught,
    notify: _notify,
    backend: _backend,
    readManagedBackendsOverrideDir: () => managedBackendsOverrideDir,
    updates: _updates,
    readActiveAccount: () => activeAccount,
    refreshAlphaGateState: refreshAlphaGateState,
    quota: _quota,
  );

  late final DesktopService _desktop = DesktopService(
    backend: _backend,
    session: _session,
    notify: _notify,
    settings: _settings,
    reportCaught: _reportCaught,
    reportUserError: _reportUserError,
  );

  late final ReviewService _review = ReviewService(
    git: _git,
    readActiveConversationSummary: () => activeConversationSummary,
    workspace: _workspace,
    session: _session,
    state: _state,
    isFileDirty: isFileDirty,
    notify: _notify,
    refreshActiveDiffs: refreshActiveDiffs,
  );

  late final GitService _git = GitService(
    callGitStageResult: gitStageResult,
    callGitUnstageResult: gitUnstageResult,
    session: _session,
    workspace: _workspace,
    notify: _notify,
    isCurrentVcsSnapshot: isCurrentVcsSnapshot,
    rpc: rpc,
    reportCaught: _reportCaught,
    refreshActiveDiffs: refreshActiveDiffs,
    callGitShowHeadBytes: gitShowHeadBytes,
  );

  late final WorkspaceController _workspace = WorkspaceController(
    callIsFileDirty: isFileDirty,
    readCanNavigateFileBack: () => canNavigateFileBack,
    callOpenFile: openFile,
    readCanNavigateFileForward: () => canNavigateFileForward,
    session: _session,
    rpc: rpc,
    refreshSlashCommands: refreshSlashCommands,
    notify: _notify,
    reportCaught: _reportCaught,
    stopWatch: _stopWatch,
    releaseInactiveCaches: releaseInactiveCaches,
    updateClientSettings: updateClientSettings,
    watchPlugins: _watchPlugins,
    refreshPlugins: refreshPlugins,
    callLoadDirectory: loadDirectory,
    watch: _watch,
    recordBreadcrumb: _recordBreadcrumb,
  );

  late final TerminalController _terminal = TerminalController(
    session: _session,
    rpc: rpc,
    notify: _notify,
    reportCaught: _reportCaught,
    backend: _backend,
    state: _state,
    callCanSendTerminalInput: canSendTerminalInput,
  );

  late final ServerSession _session = ServerSession();

  static const Duration quotaAutoRefreshInterval = Duration(minutes: 5);

  AgyController({
    AgyCoreBackend? backend,
    File? geminiConfigFile,
    DateTime Function()? quotaNow,
    Duration? quotaRefreshInterval,
    AppUpdateController? appUpdater,
  }) : _backend = backend ?? AgyCoreFfi.loadOrMock(),
       _quotaNow = quotaNow ?? DateTime.now,
       _quotaRefreshInterval = quotaRefreshInterval ?? quotaAutoRefreshInterval,
       _geminiConfigOverride = geminiConfigFile,
       _ownsAppUpdater = appUpdater == null {
    _appUpdater =
        appUpdater ??
        AppUpdateController(
          dataDirResolver: () async =>
              _settings.clientSettingsFile(_initializedDataDir).parent,
          beforeRestart: _prepareForAppRestart,
          exitProcess: _exitForAppRestart,
        );
  }

  final AgyCoreBackend _backend;

  late final DiagLogSink _diagSink = logDiag;

  final DateTime Function() _quotaNow;

  final Duration _quotaRefreshInterval;

  final File? _geminiConfigOverride;

  late final AppUpdateController _appUpdater;

  final bool _ownsAppUpdater;

  String? _initializedDataDir;

  AppUpdateController get appUpdater => _appUpdater;

  bool get _shouldRunAppAutoChecks =>
      _backend.isNativeLoaded && (_backend is AgyCoreFfi || !_ownsAppUpdater);

  Future<void> _prepareForAppRestart() async {
    if (_session.disposed) return;
    logDiag(
      'INFO',
      'APP_UPDATER',
      'Shutting down backend before app update restart',
    );
    _pollTimer?.cancel();
    _heartbeatTimer?.cancel();
    _cloudSyncTimer?.cancel();
    _quota.cancelQuotaRefreshTimer();
    _appUpdater.pauseAutoChecks();
    try {
      _backend.shutdown();
    } catch (e, st) {
      _reportCaught('APP_UPDATER_SHUTDOWN', e, st);
    }
  }

  Future<void> _exitForAppRestart() async {
    if (Platform.isWindows) {
      await quitApp();
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
    exit(0);
  }

  Timer? _pollTimer;

  bool _pollInFlight = false;

  bool _pollQueued = false;

  Timer? _heartbeatTimer;

  bool _heartbeatReady = false;

  String _lastBreadcrumb = 'init';

  Timer? _followupTimer;

  final _watches = <String, void Function()>{};

  final _streamGenerations = <String, int>{};

  int _nextStreamGeneration = 0;

  final _reconnectTimers = <String, Timer>{};

  final _retryDelays = <String, int>{};

  Timer? _cloudSyncTimer;

  ({int context, int selection})? _activeSync;

  @visibleForTesting
  Stream<FileSystemEvent> Function(Directory)? get debugSettingsWatcher =>
      _settings.debugSettingsWatcher;
  @visibleForTesting
  set debugSettingsWatcher(
    Stream<FileSystemEvent> Function(Directory)? value,
  ) => _settings.debugSettingsWatcher = value;

  @visibleForTesting
  Future<ClientSettings> Function(ClientSettings, ClientSettings)?
  get debugPersistClientSettings => _settings.debugPersistClientSettings;
  @visibleForTesting
  set debugPersistClientSettings(
    Future<ClientSettings> Function(ClientSettings, ClientSettings)? value,
  ) => _settings.debugPersistClientSettings = value;

  final _trayMode = ValueNotifier(false);

  bool get _inTray => _trayMode.value;

  final _dirtyWhileInTray = <ChangeSlice>{};

  static const MethodChannel _trayChannel = MethodChannel('agy_client/tray');

  static AgyController? _trayOwner;

  int _rpcSeq = 0;

  final Map<
    String,
    ({
      Completer<Map<String, dynamic>> completer,
      Timer timer,
      ({String profileId, int? serverContext}) owner,
    })
  >
  _pendingRpcs = {};

  final Map<
    String,
    ({
      void Function(Map<String, dynamic> payload) onMessage,
      void Function(String? error)? onClose,
    })
  >
  _customStreamListeners = {};

  late final AccountHarnessOrchestrator harness = AccountHarnessOrchestrator(
    this,
  );

  final List<String> _logs = [];

  String _globalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';

  Map<String, dynamic> _permissionSettingsRaw = const {};

  RemoteControlInfo _remoteControlInfo = const RemoteControlInfo();

  String? _cloudUnavailableReason;

  final ChangeNotifier _shellChanges = ChangeNotifier();

  final ChangeNotifier cacheEvictionSignal = ChangeNotifier();

  final _sliceChanges = {
    for (final slice in ChangeSlice.values) slice: ChangeNotifier(),
  };

  String? _notifiedError;

  Listenable get serverChanges => _sliceChanges[ChangeSlice.server]!;

  Listenable get settingsChanges => _sliceChanges[ChangeSlice.settings]!;

  Listenable get conversationChanges =>
      _sliceChanges[ChangeSlice.conversation]!;

  Listenable get mainConversationChanges =>
      _sliceChanges[ChangeSlice.mainConversation]!;

  Listenable get splitConversationChanges =>
      _sliceChanges[ChangeSlice.splitConversation]!;

  Listenable get workspaceChanges => _sliceChanges[ChangeSlice.workspace]!;

  Listenable get terminalChanges => _sliceChanges[ChangeSlice.terminal]!;

  Listenable get extensionsChanges => _sliceChanges[ChangeSlice.extensions]!;

  Listenable get sidebarChanges => _sliceChanges[ChangeSlice.sidebar]!;

  Listenable get shellChanges => _shellChanges;

  List<SlashCommandItem> _slashCommands = const [];

  @visibleForTesting
  Future<({bool ok, String output})> Function(List<String>, String)?
  get debugGitRunner => _git.debugGitRunner;
  @visibleForTesting
  set debugGitRunner(
    Future<({bool ok, String output})> Function(List<String>, String)? value,
  ) => _git.debugGitRunner = value;

  @visibleForTesting
  Future<ProcessResult> Function(String)? get debugGitRootRunner =>
      _git.debugGitRootRunner;
  @visibleForTesting
  set debugGitRootRunner(Future<ProcessResult> Function(String)? value) =>
      _git.debugGitRootRunner = value;

  bool get isNativeLoaded => _backend.isNativeLoaded;

  String? get nativeLoadError => _backend.loadError;

  ServerStatus get serverStatus => _session.serverStatus;

  @override
  ClientSettings get settings => _session.settings;

  String? get discoveredBinaryPath => _session.discoveredBinaryPath;

  List<String> get logs => List.unmodifiable(_logs);

  AuthStatus get authStatus => _account.authStatus;

  bool get authChecked => _account.authChecked;

  String? get loginUrl => _account.loginUrl;

  bool get loginInProgress => _account.loginInProgress;

  @override
  List<AccountProfile> get accounts => _account.accounts;

  @override
  AccountProfile get activeAccount => _account.activeAccount;

  List<AccountProfile> get sortedAccounts => _account.sortedAccounts;

  List<AccountProfile> get proAccounts => _account.proAccounts;

  List<ModelOption> get models => _account.models;

  List<ModelModeOption> get modelModes => _account.modelModes;

  @override
  String get plannerMode => _session.settings.plannerMode;

  String get executionMode => _session.settings.executionMode;

  bool get isCloudMode => _session.settings.executionMode == 'cloud';

  bool get isKnowledgeLayout =>
      _session.settings.interfaceLayout == 'knowledge';

  bool get cloudAvailable => true;

  List<CloudEnvironmentInfo> get cloudEnvironments =>
      _session.cloudEnvironments;

  String? get cloudUnavailableReason => _cloudUnavailableReason;

  GeminiUserSettings get geminiUserSettings => _settings.geminiUserSettings;

  RemoteControlInfo get remoteControlInfo => _remoteControlInfo;

  List<String> get wslDistros => _desktop.wslDistros;

  BackendUpdateStatus get backendUpdateStatus => _updates.backendUpdateStatus;

  bool get showBackendUpdateBanner => _updates.showBackendUpdateBanner;

  bool get checkingBackendUpdates => _updates.checkingBackendUpdates;

  bool get applyingBackendUpdate => _updates.applyingBackendUpdate;

  String? get installingBackendVersion => _updates.installingBackendVersion;

  String get backendInstallStage => _updates.backendInstallStage;

  double? get backendInstallProgress => _updates.backendInstallProgress;

  String get alphaGateState => _updates.alphaGateState;

  bool get alphaGateCanRestore => _updates.alphaGateCanRestore;

  bool get effectiveAlphaOverride => _updates.effectiveAlphaOverride;

  String? get activeBackendBinaryPath => _updates.activeBackendBinaryPath;

  String? get inAppNotice => _desktop.inAppNotice;

  ProjectItem? get draftProject => _state.draftProject;

  String get globalPermissionPreset => _globalPermissionPreset;

  @override
  String get effectivePermissionPreset =>
      _state.localPermissionPreset ?? _globalPermissionPreset;

  Map<String, dynamic> get quotaRaw => _quota.quotaRaw;

  List<QuotaSummaryGroup> get quotaGroups => _quota.quotaGroups;

  bool get refreshingQuota => _quota.refreshingQuota;

  bool get refreshingAccountQuotas => _quota.refreshingAccountQuotas;

  AccountQuotaSnapshot? quotaForAccount(AccountProfile account) =>
      _quota.quotaForAccount(account);

  Map<String, dynamic> get userSettingsRaw =>
      _settings.currentGeminiUserSettings.toJsonPatch();

  Map<String, dynamic> get permissionSettingsRaw => _permissionSettingsRaw;

  List<ProjectItem> get projects => _state.projects;

  List<ProjectItem> get visibleProjects => _state.visibleProjects;

  List<ConversationSummary> get conversations => _state.conversations;

  String? get activeCascadeId => _state.activeCascadeId;

  String? get splitCascadeId => _state.splitCascadeId;

  bool get splitIsSideQuestion => _state.splitIsSideQuestion;

  bool get splitIsRunning => _queue.splitIsRunning;

  ModelOption? get splitSelectedModel => _state.splitSelectedModel;

  List<({String cascadeId, String title})> get sideQuestions =>
      _state.sideQuestions;

  List<ChatStep> get splitSteps => _state.splitSteps;

  List<ChatStep> get splitVisibleSteps => _state.splitVisibleSteps;

  void selectSplitModel(ModelOption model) {
    _state.currentSplitSelectedModel = model;
    _notify({ChangeSlice.splitConversation});
  }

  bool get loadingConversation => _state.loadingConversation;

  List<QueuedChatMessage> get queuedMessages => _queue.queuedMessages;

  List<QueuedChatMessage> get splitQueuedMessages => _queue.splitQueuedMessages;

  bool get creatingConversation => _queue.creatingConversation;

  List<ChatStep> get activeSteps => _state.activeSteps;

  List<ChatStep> get activeVisibleSteps => _state.activeVisibleSteps;

  @override
  void notifyListeners() => _notify(ChangeSlice.values.toSet());

  void _notify(Set<ChangeSlice> slices, {bool shellVisible = false}) {
    if (_session.disposed) return;
    if (slices.contains(ChangeSlice.mainConversation) ||
        slices.contains(ChangeSlice.splitConversation)) {
      slices.add(ChangeSlice.conversation);
    }
    if (slices.contains(ChangeSlice.sidebar)) {
      _state.visibleProjectsCache = null;
    }
    // Errors can surface during an operation that also changes a pane.
    final errorChanged = _notifiedError != _session.lastError;
    _notifiedError = _session.lastError;
    final notifyShell =
        shellVisible ||
        errorChanged ||
        slices.contains(ChangeSlice.server) ||
        slices.contains(ChangeSlice.settings) ||
        slices.contains(ChangeSlice.sidebar);
    for (final slice in slices) {
      _sliceChanges[slice]!.notifyListeners();
    }
    if (notifyShell) _shellChanges.notifyListeners();
    if (notifyShell ||
        slices.any(
          (slice) => switch (slice) {
            ChangeSlice.conversation ||
            ChangeSlice.mainConversation ||
            ChangeSlice.splitConversation => false,
            _ => true,
          },
        )) {
      super.notifyListeners();
    }
  }

  String get activeRunStatus => _state.activeRunStatus;

  ConversationSummary? get activeConversationSummary =>
      _state.activeConversationSummary;

  int get activeBackgroundTaskCount => _state.activeBackgroundTaskCount;

  bool get activeHasRunningSubagents => _state.activeHasRunningSubagents;

  /// True while the foreground turn is running or waiting for the user.
  bool get activeGenerating => _queue.activeGenerating;

  /// True when the conversation is busy (generating, running background tasks, or subagents).
  bool get activeIsRunning => _queue.activeIsRunning;

  bool get activeIsCloud => _state.activeIsCloud;

  bool get activeOpenElsewhere => _state.activeOpenElsewhere;

  bool get showOpenElsewhereBanner => _state.showOpenElsewhereBanner;

  ContextUsage? get activeContextUsage => _state.activeContextUsage;

  /// Resolves `AgentStateUpdate.open_elsewhere` (proto3 omits `false` booleans
  /// on full state updates that include `status`, while incremental step updates
  /// without `status` should preserve the last known value).
  static bool parseOpenElsewhereUpdate(
    Map<String, dynamic> update, {
    required bool current,
  }) => ConversationState.parseOpenElsewhereUpdate(update, current: current);

  StepTokenUsage? tokenUsageForStep(int stepIndex) =>
      _state.tokenUsageForStep(stepIndex);

  /// Aggregates token usage across all LLM calls in the current turn
  /// (from the preceding `userInput` step up to [stepIndex] inclusive).
  StepTokenUsage? turnTokenUsageForStep(int stepIndex) =>
      _state.turnTokenUsageForStep(stepIndex);

  bool get isInTray => _inTray;

  ValueListenable<bool> get trayMode => _trayMode;

  @visibleForTesting
  int get debugSessionCloudConversationCount =>
      _state.debugSessionCloudConversationCount;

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
    logDiag(level, scope, stack != null ? '$error\n$stack' : '$error');
  }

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

  void _recordBreadcrumb(String name) {
    _lastBreadcrumb = name;
    if (_heartbeatReady && !_session.disposed && !_inTray) {
      _backend.uiHeartbeat(name);
    }
  }

  void _startHeartbeatTimer() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    if (!_heartbeatReady || _session.disposed) return;
    _backend.uiHeartbeat(_lastBreadcrumb, paused: _inTray);
    if (_inTray) return;
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_session.disposed) return;
      _backend.uiHeartbeat(_lastBreadcrumb);
    });
  }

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
    bool supportsEventWakeup = false,
  }) {
    if (supportsEventWakeup) return Duration(seconds: inTray ? 15 : 5);
    if (inTray) {
      return Duration(
        milliseconds: (activeIsRunning || hasPendingRpcs) ? 350 : 1500,
      );
    }
    final needsFastPoll =
        activeIsRunning ||
        hasPendingRpcs ||
        isStarting ||
        loadingConversation ||
        (hasTerminals && hasTerminalOutput);
    return Duration(milliseconds: needsFastPoll ? 33 : 200);
  }

  void releaseInactiveCaches({bool includeLiveImages = false}) {
    if (_session.disposed) return;
    clearBase64DecodeCache();
    _plugin.marketplaceItemCache.clear();
    try {
      final imageCache = PaintingBinding.instance.imageCache;
      imageCache.clear();
      if (includeLiveImages) imageCache.clearLiveImages();
    } catch (e) {
      _reportCaught('IMAGE_CACHE', e, null, 'DEBUG');
    }
    cacheEvictionSignal.notifyListeners();
  }

  void handleMemoryPressure() => releaseInactiveCaches(includeLiveImages: true);

  void setInTray(bool inTray) {
    if (_session.disposed || _inTray == inTray) return;
    _pollTimer?.cancel();
    _trayMode.value = inTray;
    logDiag('INFO', 'TRAY', 'inTray=$inTray');
    _lastBreadcrumb = inTray ? 'in_tray' : 'restored_from_tray';
    _startHeartbeatTimer();
    if (_inTray) {
      _cloudSyncTimer?.cancel();
      _quota.cancelQuotaRefreshTimer();
      _appUpdater.pauseAutoChecks();
      releaseInactiveCaches(includeLiveImages: true);
    } else {
      if (activeIsCloud && _state.currentActiveCascadeId != null) {
        _ensureCloudSyncTimer(_state.currentActiveCascadeId!);
      }
      final lastQuota = _quota.lastQuotaRefreshAt;
      if (_quota.canScheduleQuotaAutoRefresh &&
          !_quota.quotaAutoRefreshBlocked &&
          lastQuota != null &&
          _quotaNow().difference(lastQuota) >= _quotaRefreshInterval) {
        unawaited(refreshAccountQuotas(force: true, probeSleeping: true));
      } else {
        _quota.scheduleQuotaRefreshTimer();
      }
      if (_shouldRunAppAutoChecks) {
        _appUpdater.startAutoChecks();
        _appUpdater.onAppResumed();
      }
      final pending = Set<ChangeSlice>.of(_dirtyWhileInTray);
      _dirtyWhileInTray.clear();
      _notify(pending, shellVisible: true);
      if (pending.isNotEmpty && _state.currentActiveCascadeId != null) {
        unawaited(refreshActiveDiffs());
      }
    }
    _scheduleNextPoll();
  }

  Future<void> hideToTray() async {
    if (!Platform.isWindows) return;
    try {
      await _trayChannel.invokeMethod<void>('hideToTray');
    } catch (e) {
      _reportCaught('TRAY', e, null, 'DEBUG');
    }
  }

  Future<void> quitApp() async {
    if (!Platform.isWindows) return;
    try {
      await _trayChannel.invokeMethod<void>('quitApp');
    } catch (e) {
      _reportCaught('TRAY', e, null, 'DEBUG');
    }
  }

  int get newDraftRevision => _drafts.newDraftRevision;

  Listenable get draftChanges => _drafts.draftChanges;

  String getDraftText(String? cascadeId, {bool split = false}) =>
      _drafts.getDraftText(cascadeId, split: split);

  void setDraftText(String? cascadeId, String text, {bool split = false}) =>
      _drafts.setDraftText(cascadeId, text, split: split);

  List<PendingAttachment> getDraftAttachments(String? cascadeId) =>
      _drafts.getDraftAttachments(cascadeId);

  void setDraftAttachments(String? cascadeId, List<PendingAttachment> items) =>
      _drafts.setDraftAttachments(cascadeId, items);

  void clearDraft(String? cascadeId, {bool split = false}) =>
      _drafts.clearDraft(cascadeId, split: split);

  ChatDraftTarget captureChatDraft() => _drafts.captureChatDraft();

  void addChatDraftAttachments(
    ChatDraftTarget target,
    List<PendingAttachment> items,
  ) => _drafts.addChatDraftAttachments(target, items);

  bool appendToChatDraft(String snippet, {ChatDraftTarget? target}) =>
      _drafts.appendToChatDraft(snippet, target: target);

  String get activeExecutionStatus => _state.activeExecutionStatus;

  @override
  List<FileDiffItem> get activeDiffs => _state.activeDiffs;

  List<SlashCommandItem> get slashCommands => _slashCommands;

  List<String> get trackedWorkspaces => _workspace.trackedWorkspaces;

  String? get currentDirUri => _workspace.currentDirUri;

  @override
  List<WorkspaceEntry> get dirEntries => _workspace.dirEntries;

  int get workspaceGeneration => _workspace.workspaceGeneration;

  @override
  String? get openedFileUri => _workspace.openedFileUri;

  String get openedFileContent => _workspace.openedFileContent;

  bool isFileDirty(String uri) => _workspace.isFileDirty(uri);

  bool get openedFileDirty => _workspace.openedFileDirty;

  bool get savingOpenedFile => _workspace.savingOpenedFile;

  ({List<int>? disk, String target, bool remote})? get openedFileConflict =>
      _workspace.openedFileConflict;

  FilePreviewKind get openedFileKind => _workspace.openedFileKind;

  int? get openedFileSizeBytes => _workspace.openedFileSizeBytes;

  int? get openedFileHighlightStart => _workspace.openedFileHighlightStart;

  int? get openedFileHighlightEnd => _workspace.openedFileHighlightEnd;

  bool get canNavigateFileBack => _workspace.canNavigateFileBack;

  bool get canNavigateFileForward => _workspace.canNavigateFileForward;

  Future<void> navigateFileBack() => _workspace.navigateFileBack();

  Future<void> navigateFileForward() => _workspace.navigateFileForward();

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

  List<String> get searchResults => _workspace.searchResults;

  @override
  VcsState get vcsState => _workspace.vcsState;

  List<TerminalSession> get terminals => _terminal.terminals;

  String? get activeTerminalId => _terminal.activeTerminalId;

  TerminalSession? get activeTerminal => _terminal.activeTerminal;

  int get terminalGeneration => _terminal.terminalGeneration;

  String terminalDraft(String terminalId) =>
      _terminal.terminalDraft(terminalId);

  void setTerminalDraft(String terminalId, String text) =>
      _terminal.setTerminalDraft(terminalId, text);

  List<McpServerItem> get mcpServers => _plugin.mcpServers;

  List<McpServerItem> get mcpServersNeedingAuth =>
      _plugin.mcpServersNeedingAuth;

  List<CustomizationItem> get skills => _plugin.skills;

  List<CustomizationItem> get rules => _plugin.rules;

  List<CustomizationItem> get workflows => _plugin.workflows;

  CustomizationTokenBase get customizationTokenBase =>
      _plugin.customizationTokenBase;

  List<PluginItem> get plugins => _plugin.plugins;

  List<Map<String, dynamic>> get triggers => _plugin.triggers;

  List<Map<String, dynamic>> get sidecars => _plugin.sidecars;

  List<SidecarStatusItem> get sidecarItems => _plugin.sidecarItems;

  List<MarketplaceFeaturedCard> get marketplaceFeaturedCards =>
      _plugin.marketplaceFeaturedCards;

  List<MarketplaceItem> get marketplaceItems => _plugin.marketplaceItems;

  List<MarketplaceShelfGroup> get marketplaceShelves =>
      _plugin.marketplaceShelves;

  List<MarketplaceBundleInfo> get marketplaceBundles =>
      _plugin.marketplaceBundles;

  bool get marketplaceLoading => _plugin.marketplaceLoading;

  String? get marketplaceError => _plugin.marketplaceError;

  List<MarketplacePluginUpdateInfo> get pluginUpdates => _plugin.pluginUpdates;

  Set<String> get installingCatalogIds => _plugin.installingCatalogIds;

  bool isInstallingCatalogId(String catalogId) =>
      _plugin.isInstallingCatalogId(catalogId);

  List<PluginAuthProviderInfo> pluginAuthProvidersFor(String pluginName) =>
      _plugin.pluginAuthProvidersFor(pluginName);

  List<PluginPermissionGrantInfo> pluginPermissionGrantsFor(
    String pluginName,
  ) => _plugin.pluginPermissionGrantsFor(pluginName);

  String? get lastError => _session.lastError;

  bool get busy => _state.busy;

  @override
  ModelOption? get selectedModelOption => _account.selectedModelOption;

  Map<String, dynamic> readClipboardMediaSync() =>
      _desktop.readClipboardMediaSync();

  void dismissBackendUpdateBanner() => _updates.dismissBackendUpdateBanner();

  Directory? get managedBackendsOverrideDir =>
      _updates.managedBackendsOverrideDir;

  String get effectiveBackendsFolderPath =>
      _updates.effectiveBackendsFolderPath;

  void refreshAlphaGateState() => _updates.refreshAlphaGateState();

  void setAlphaChannelOverride(bool next) =>
      _updates.setAlphaChannelOverride(next);

  Future<void> checkBackendUpdates({bool silent = false}) =>
      _updates.checkBackendUpdates(silent: silent);

  Future<void> switchBackendBinary(String binaryPath) =>
      _updates.switchBackendBinary(binaryPath);

  Future<void> installAndSwitchBackendVersion(HubReleaseInfo release) =>
      _updates.installAndSwitchBackendVersion(release);

  Future<void> applyBackendUpdate() => _updates.applyBackendUpdate();

  void _setInAppNotice(String message) => _desktop.setInAppNotice(message);

  Future<void> openBackendChangelog() => _updates.openBackendChangelog();

  void clearError() {
    _session.lastError = null;
    _notify({});
  }

  void clearInAppNotice() => _desktop.clearInAppNotice();

  void triggerTestNotification() => _desktop.triggerTestNotification();

  Future<void> loadGeminiUserSettings() => _settings.loadGeminiUserSettings();

  Future<void> updateGeminiUserSettings(GeminiUserSettings next) =>
      _settings.updateGeminiUserSettings(next);

  Future<void> refreshWslDistros() => _desktop.refreshWslDistros();

  Future<void> openWslTerminal(String distro) =>
      _desktop.openWslTerminal(distro);

  Future<void> openWslFiles(String distro) => _desktop.openWslFiles(distro);

  Future<void> openSystemNotificationSettings() =>
      _desktop.openSystemNotificationSettings();

  Future<void> initialize({String? dataDir}) async {
    if (_session.disposed) return;
    _initializedDataDir = dataDir;
    if (defaultTargetPlatform == TargetPlatform.windows) {
      try {
        _trayChannel.setMethodCallHandler((call) async {
          if (call.method == 'onTrayStateChanged') {
            setInTray(call.arguments == true);
          }
        });
        _trayOwner = this;
      } catch (e) {
        _reportCaught('TRAY', e, null, 'DEBUG');
      }
    }
    try {
      _session.settings = _backend.init(dataDir: dataDir);
      _heartbeatReady = _backend.isNativeLoaded;
      if (_backend.supportsEventWakeup) {
        _backend.setEventWakeup(_onBackendEventWakeup);
      }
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
      _updates.refreshLocalBackendsState();
    } catch (e, stack) {
      _session.lastError = e.toString();
      reportCaughtError('CORE_INIT', e, stack, 'ERROR');
    }
    registerDiagLogSink(_diagSink);

    unawaited(loadGeminiUserSettings());
    unawaited(refreshWslDistros());

    _scheduleNextPoll();
    _quota.scheduleQuotaRefreshTimer();
    if (_backend.isNativeLoaded) {
      _startHeartbeatTimer();
      for (final stop in _settings.stopSettingsWatches) {
        stop();
      }
      _settings.stopSettingsWatches.clear();
      _settings.watchSettingsFile(
        _settings.clientSettingsFile(dataDir),
        _settings.reloadClientSettings,
      );
      final geminiConfig = _settings.geminiConfigFile();
      if (geminiConfig != null) {
        _settings.watchSettingsFile(
          geminiConfig,
          () => unawaited(loadGeminiUserSettings()),
        );
      }
    }
    _notify({ChangeSlice.server, ChangeSlice.settings});

    if (_backend.isNativeLoaded &&
        _session.settings.autoStartServer &&
        !_session.serverStatus.isRunning) {
      final hasLocalBinary =
          activeBackendBinaryPath != null &&
          File(activeBackendBinaryPath!).existsSync();
      if (hasLocalBinary) {
        startServer();
      }
    } else if (_session.serverStatus.isRunning) {
      unawaited(_bootstrapAfterConnect());
    }

    if (_backend.isNativeLoaded) {
      unawaited(checkBackendUpdates(silent: true));
    }
    if (_shouldRunAppAutoChecks && !_session.disposed) {
      _appUpdater.startAutoChecks(checkImmediately: true);
    }
  }

  static ConversationSummary _idleConversationSummary(ConversationSummary s) {
    if (!s.notFullyIdle &&
        !s.isRunning &&
        !s.isWaitingForUser &&
        s.backgroundTaskCount == 0 &&
        !s.hasRunningSubagents) {
      return s;
    }
    return ConversationSummary(
      cascadeId: s.cascadeId,
      trajectoryId: s.trajectoryId,
      title: s.title,
      snippet: s.snippet,
      workspaceName: s.workspaceName,
      stepCount: s.stepCount,
      status: (s.isRunning || s.isWaitingForUser)
          ? 'CASCADE_RUN_STATUS_IDLE'
          : s.status,
      lastModifiedTime: s.lastModifiedTime,
      createdTime: s.createdTime,
      workspaceUris: s.workspaceUris,
      notFullyIdle: false,
      waitingStepCount: 0,
      backgroundTaskCount: 0,
      hasRunningSubagents: false,
      pinned: s.pinned,
      starred: s.starred,
      archived: s.archived,
      isCloud: s.isCloud,
      projectId: s.projectId,
    );
  }

  void _clearTransientRunState() {
    _followupTimer?.cancel();
    _followupTimer = null;
    _account.modelsRetryTimer?.cancel();
    _account.modelsRetryTimer = null;
    _account.modelsRetryAttempts = 0;
    _cloudSyncTimer?.cancel();
    _cloudSyncTimer = null;
    _state.conversationRunStates.clear();
    _state.currentActiveExecutionStatus = '';
    _state.currentActiveOpenElsewhere = false;
    _state.openElsewhereDismissed = false;
    _state.currentLoadingConversation = false;
    _state.currentBusy = false;
    final id =
        _session.serverProfileId ??
        _session.startingProfileId ??
        activeAccount.id;
    _quota.quotaRequests.removeWhere((key, _) => key.id == id);
    _workspace.gitWorkingTreeOp++;
    _workspace.currentGitWorkingTreeBusy = false;
    for (final entry in _state.streamedSummaries.entries.toList()) {
      _state.streamedSummaries[entry.key] = _idleConversationSummary(
        entry.value,
      );
    }
    if (_state.currentConversations.isNotEmpty) {
      _state.currentConversations = [
        for (final conv in _state.currentConversations)
          _idleConversationSummary(conv),
      ];
    }
    for (final entry in _queue.messageQueues.entries.toList()) {
      final queue = entry.value;
      queue.pendingTurns.clear();
      queue.ready = false;
      if (queue.inFlight == 0 && queue.messages.isEmpty) {
        _queue.messageQueues.remove(entry.key);
      }
    }
  }

  void startServer({String? binaryPath}) {
    if (_session.disposed || _session.switchingProfile) return;
    _startServer(binaryPath: binaryPath);
  }

  void _startServer({String? binaryPath, int? profileSwitchRequest}) {
    _session.lastError = null;
    final slices = {ChangeSlice.server};
    final active = activeAccount;
    try {
      _backend.startServerAsync(
        binaryPath: binaryPath ?? _session.settings.languageServerPath,
        appDataDir: 'antigravity',
        profileId: active.id,
        isolated: active.isolated,
      );
      // The native service retires the worker when it becomes the primary.
      _workers.removePoolWorker(active.id);
      _advanceServerContext();
      _clearWatches();
      _account.loginAttempt++;
      _account.currentLoginInProgress = false;
      _account.currentLoginUrl = null;
      _account.currentAuthChecked = false;
      _updates.invalidateBackendUpdateCheck();
      _session.startingProfileId = active.id;
      _session.serverProfileId = null;
      if (profileSwitchRequest == _account.profileSwitchRequest) {
        _session.switchingProfile = false;
      }
      _clearTransientRunState();
      _clearPendingRpcs('Server restarted');
      _terminal.resetTerminals();
      slices.addAll({
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
        ChangeSlice.terminal,
        ChangeSlice.extensions,
      });
      _applyServerStatus(_backend.getServerStatus(), slices);
      _scheduleNextPoll();
    } catch (e) {
      _updates.switchingBackendPath = null;
      _session.lastError = e.toString();
    }
    _notify(slices);
  }

  void stopServer() {
    if (_session.disposed) return;
    final slices = {ChangeSlice.server};
    try {
      final status = _backend.stopServerAsync();
      _advanceServerContext();
      _clearWatches();
      _account.loginAttempt++;
      _account.currentLoginInProgress = false;
      _account.currentLoginUrl = null;
      _account.currentAuthChecked = false;
      _updates.invalidateBackendUpdateCheck();
      _session.startingProfileId = null;
      _session.serverProfileId = null;
      _clearTransientRunState();
      _terminal.resetTerminals();
      _clearPendingRpcs('Server stopped');
      slices.addAll({
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
        ChangeSlice.terminal,
        ChangeSlice.extensions,
      });
      _applyServerStatus(status, slices);
      _scheduleNextPoll();
    } catch (e) {
      _session.lastError = e.toString();
    }
    _notify(slices);
  }

  void _applyServerStatus(ServerStatus status, Set<ChangeSlice> slices) {
    if (status.state != _session.serverStatus.state ||
        status.port != _session.serverStatus.port ||
        status.lastError != _session.serverStatus.lastError) {
      logDiag(
        status.state == 'error' ? 'ERROR' : 'INFO',
        'UI_SERVER',
        'state=${status.state} port=${status.port} pid=${status.pid} err=${status.lastError ?? ""}',
      );
      _recordBreadcrumb('server:${status.state}');
    }
    slices.add(ChangeSlice.server);
    final previous = _session.serverStatus;
    final serverChanged =
        previous.isRunning &&
        (!status.isRunning ||
            previous.pid != status.pid ||
            previous.port != status.port);
    final startupFailed = !status.isRunning && previous.isStarting;
    if (serverChanged || startupFailed) {
      _advanceServerContext();
      _account.loginAttempt++;
      _account.currentLoginInProgress = false;
      _account.currentLoginUrl = null;
      _account.currentAuthChecked = false;
      _clearWatches();
      _terminal.resetTerminals();
      _workspace.resetWorkspaceWatch();
      _clearTransientRunState();
      slices.addAll({
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
        ChangeSlice.terminal,
        ChangeSlice.extensions,
      });
      _clearPendingRpcs(
        status.lastError?.isNotEmpty == true
            ? status.lastError!
            : (status.isRunning ? 'Server restarted' : 'Server stopped'),
      );
    } else if (!status.isRunning) {
      _clearTransientRunState();
      slices.addAll({
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
      });
    }
    final newlyRunning =
        status.isRunning &&
        (!previous.isRunning ||
            serverChanged ||
            _session.serverProfileId == null ||
            previous.binaryPath != status.binaryPath);
    _session.serverStatus = status;
    if (status.isRunning) {
      _session.serverProfileId =
          _session.startingProfileId ?? _session.serverProfileId;
      _session.startingProfileId = null;
    } else {
      _session.serverProfileId = null;
      if (!status.isStarting) _session.startingProfileId = null;
    }
    if (status.lastError?.isNotEmpty == true) {
      _session.lastError = status.lastError;
    }
    if (!status.isStarting &&
        (_updates.switchingBackendPath != null ||
            previous.binaryPath != status.binaryPath ||
            previous.state != status.state)) {
      _updates.invalidateBackendUpdateCheck();
      _updates.refreshLocalBackendsState();
    }
    if (!status.isStarting && _updates.switchingBackendPath != null) {
      final requested = _updates.switchingBackendPath!;
      _updates.switchingBackendPath = null;
      final path = activeBackendBinaryPath;
      if (status.isRunning &&
          path != null &&
          p.equals(p.absolute(requested), p.absolute(path))) {
        _updates.backendUpdateBannerDismissed =
            !_updates.currentBackendUpdateStatus.updateAvailable;
        final version = _updates.currentBackendUpdateStatus.currentVersion;
        _desktop.setInAppNotice(
          version.isEmpty
              ? 'Switched language_server binary.'
              : 'Switched language_server to v$version.',
        );
      }
    }
    if (serverChanged ||
        previous.isRunning != status.isRunning ||
        previous.isStarting != status.isStarting) {
      _scheduleNextPoll();
      _quota.scheduleQuotaRefreshTimer();
    }
    if (newlyRunning) unawaited(_bootstrapAfterConnect());
  }

  void updateClientSettings(ClientSettings next) =>
      _settings.updateClientSettings(next);

  Future<bool> _saveClientSettings(ClientSettings next, {bool notify = true}) =>
      _settings.saveClientSettings(next, notify: notify);

  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) {
    return _submitRpc(method, body, service, timeout);
  }

  String get _primaryProfileId =>
      _session.serverProfileId ??
      _session.startingProfileId ??
      activeAccount.id;

  Future<Map<String, dynamic>> _submitRpc(
    String method,
    Map<String, dynamic> body,
    String service,
    Duration timeout, {
    String? workerId,
  }) {
    if (_session.disposed) {
      return Future.error(StateError('Controller disposed'));
    }
    if (workerId == null &&
        (_session.switchingProfile || _primaryProfileId != activeAccount.id)) {
      return Future.error(StateError('Switching account'));
    }
    final rid = '${workerId == null ? 'req' : 'pool_req'}_${++_rpcSeq}';
    final completer = Completer<Map<String, dynamic>>();
    final timer = Timer(timeout, () {
      final pending = _pendingRpcs.remove(rid);
      if (pending != null && !pending.completer.isCompleted) {
        _cancelBackendRpc(rid);
        pending.completer.completeError(
          TimeoutException('RPC $method timed out', timeout),
        );
      }
    });
    _pendingRpcs[rid] = (
      completer: completer,
      timer: timer,
      owner: (
        profileId: workerId ?? _primaryProfileId,
        serverContext: workerId == null ? _session.serverContext : null,
      ),
    );

    try {
      if (workerId == null) {
        _backend.rpcAsync(rid, service, method, body);
      } else {
        _backend.poolRpcAsync(rid, workerId, service, method, body);
      }
      if (_pendingRpcs.length == 1 && !_backend.supportsEventWakeup) {
        _scheduleNextPoll(onlyIfFaster: true);
      }
    } catch (e) {
      _pendingRpcs.remove(rid);
      timer.cancel();
      completer.completeError(e);
    }

    return completer.future;
  }

  void _cancelBackendRpc(String requestId) {
    try {
      _backend.cancelRpc(requestId);
    } catch (e) {
      _reportCaught('CANCEL_RPC', e);
    }
  }

  @override
  Map<String, ServerStatus> get poolWorkerStatuses =>
      _workers.poolWorkerStatuses;

  @override
  ServerStatus poolWorkerStatusFor(String profileId) =>
      _workers.poolWorkerStatusFor(profileId);

  @override
  bool isQuotaProbeWorker(String profileId) =>
      _workers.isQuotaProbeWorker(profileId);

  @override
  ServerStatus startPoolWorker(String profileId) =>
      _workers.startPoolWorker(profileId);

  @override
  void stopPoolWorker(String profileId) => _workers.stopPoolWorker(profileId);

  @override
  void stopAllPoolWorkers() => _workers.stopAllPoolWorkers();

  @override
  Future<Map<String, dynamic>> poolRpc(
    String profileId,
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) {
    final trimmed = profileId.trim();
    return _submitRpc(
      method,
      body,
      service,
      timeout,
      workerId: trimmed.isEmpty || trimmed == _primaryProfileId
          ? null
          : trimmed,
    );
  }

  @override
  void startPoolStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
    void Function(Map<String, dynamic> payload) onMessage, {
    void Function(String? error)? onClose,
  }) {
    if (_session.disposed) return;
    _streamGenerations[streamId] = ++_nextStreamGeneration;
    _customStreamListeners[streamId] = (onMessage: onMessage, onClose: onClose);
    final trimmed = profileId.trim();
    try {
      if (trimmed.isEmpty || trimmed == _primaryProfileId) {
        _backend.startStream(streamId, service, method, body);
      } else {
        _backend.poolStartStream(streamId, trimmed, service, method, body);
      }
    } catch (e) {
      _customStreamListeners.remove(streamId);
      _reportCaught('POOL_STREAM', e);
      onClose?.call(e.toString());
    }
  }

  @override
  void stopPoolStream(String streamId) {
    _customStreamListeners.remove(streamId);
    _streamGenerations[streamId] = ++_nextStreamGeneration;
    try {
      _backend.stopStream(streamId);
    } catch (e) {
      _reportCaught('STOP_POOL_STREAM', e);
    }
  }

  Duration? _pollTimerInterval;

  void _scheduleNextPoll({bool onlyIfFaster = false}) {
    if (_session.disposed || _pollInFlight || _pollQueued) return;
    final supportsEventWakeup = _backend.supportsEventWakeup;
    if (supportsEventWakeup && _pollTimer?.isActive == true) return;
    final interval = computePollInterval(
      inTray: _inTray,
      activeIsRunning: activeIsRunning || harness.isRunning,
      hasPendingRpcs: _pendingRpcs.isNotEmpty,
      isStarting:
          _session.serverStatus.isStarting ||
          _workers.poolWorkers.values.any((worker) => worker.status.isStarting),
      loadingConversation: _state.currentLoadingConversation,
      hasTerminals: _terminal.currentTerminals.isNotEmpty,
      hasTerminalOutput: _session.receivedTerminalOutput,
      supportsEventWakeup: supportsEventWakeup,
    );
    if (onlyIfFaster &&
        _pollTimer?.isActive == true &&
        _pollTimerInterval != null &&
        interval >= _pollTimerInterval!) {
      return;
    }
    _pollTimer?.cancel();
    _pollTimerInterval = interval;
    _pollTimer = Timer(interval, () => unawaited(_pollEvents()));
  }

  void _appendLog(String line) {
    if (_logs.length >= 600) _logs.removeAt(0);
    _logs.add(line);
  }

  void _watch(
    String id,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    _reconnectTimers.remove(id)?.cancel();
    _retryDelays.remove(id);
    void subscribe() {
      _streamGenerations[id] = ++_nextStreamGeneration;
      _backend.startStream(id, service, method, body);
    }

    _watches[id] = subscribe;
    try {
      subscribe();
    } catch (error) {
      _appendLog('[stream] $id failed: $error');
      _retryWatch(id);
    }
  }

  void _watchConversation(String id, {bool split = false}) {
    _watch(
      split ? 'agent_state_split' : 'agent_state',
      kLanguageServerService,
      'StreamAgentStateUpdates',
      {
        'conversationId': id,
        'subscriberId': split
            ? 'agy_client_flutter_split'
            : 'agy_client_flutter',
      },
    );
  }

  void _stopWatch(String id) {
    _streamGenerations[id] = ++_nextStreamGeneration;
    _reconnectTimers.remove(id)?.cancel();
    _retryDelays.remove(id);
    _watches.remove(id);
    _backend.stopStream(id);
  }

  void _clearWatches() {
    _streamGenerations.clear();
    for (final timer in _reconnectTimers.values) {
      timer.cancel();
    }
    _reconnectTimers.clear();
    _retryDelays.clear();
    _watches.clear();
  }

  void _retryWatch(String id) {
    final subscribe = _watches[id];
    if (subscribe == null || _reconnectTimers.containsKey(id)) return;
    final context = _session.serverContext;
    final delay = _retryDelays[id] ?? 1500;
    _retryDelays[id] = (delay * 2).clamp(1500, 30000);
    _reconnectTimers[id] = Timer(Duration(milliseconds: delay), () {
      _reconnectTimers.remove(id);
      if (_session.disposed ||
          context != _session.serverContext ||
          !_session.serverStatus.isRunning ||
          _watches[id] != subscribe) {
        return;
      }
      try {
        subscribe();
        final cid = _state.currentActiveCascadeId;
        if (id == 'agent_state' && cid != null) {
          unawaited(_syncActiveTrajectory(cid));
        }
        final splitId = _state.currentSplitCascadeId;
        if (id == 'agent_state_split' && splitId != null) {
          unawaited(_syncSplitTrajectory(splitId));
        }
      } catch (error) {
        _appendLog('[stream] $id reconnect failed: $error');
        _retryWatch(id);
      }
    });
  }

  void _onBackendEventWakeup() {
    if (_session.disposed || _pollQueued || !_backend.hasPendingEvents()) {
      return;
    }
    _pollQueued = true;
    if (!_pollInFlight) scheduleMicrotask(() => unawaited(_pollEvents()));
  }

  Future<void> _pollEvents() async {
    if (_session.disposed || _pollInFlight) return;
    _pollTimer?.cancel();
    _pollInFlight = true;
    try {
      do {
        _pollQueued = false;
        final context = _session.serverContext;
        final streamGenerations = Map<String, int>.of(_streamGenerations);
        _session.receivedTerminalOutput = false;
        final events = await _backend.pollEventsAsync();
        if (_session.disposed) return;
        if (context == _session.serverContext) {
          _applyPolledEvents(events, streamGenerations);
        } else {
          final ownerEvents = events.where(
            (event) =>
                event.type == 'rpcResult' || event.type == 'poolWorkerStatus',
          );
          _applyPolledEvents(ownerEvents.toList(), streamGenerations);
        }
        if (_session.disposed ||
            !_backend.supportsEventWakeup ||
            !_backend.hasPendingEvents()) {
          break;
        }
        // Give the UI event loop a turn during a sustained burst.
        await Future<void>.delayed(Duration.zero);
      } while (!_session.disposed);
    } catch (e, stack) {
      _reportCaught('POLL_EVENTS', e, stack);
    } finally {
      _pollQueued = false;
      _pollInFlight = false;
      _scheduleNextPoll();
    }
  }

  void _applyPolledEvents(
    List<CoreEvent> events,
    Map<String, int> streamGenerations,
  ) {
    if (events.isEmpty) return;
    _lastBreadcrumb = 'poll_events(${events.length})';

    final slices = <ChangeSlice>{};
    for (final ev in events) {
      switch (ev.type) {
        case 'serverStatus':
          final rawStatus =
              ev.raw['status'] as Map<String, dynamic>? ?? const {};
          _applyServerStatus(ServerStatus.fromJson(rawStatus), slices);
          harness.onWorkerStatusChanged();

        case 'poolWorkerStatus':
          final profileId = ev.raw['profileId']?.toString() ?? '';
          final rawStatus =
              ev.raw['status'] as Map<String, dynamic>? ?? const {};
          if (profileId != _primaryProfileId &&
              accounts.any((account) => account.id == profileId)) {
            final next = ServerStatus.fromJson(rawStatus);
            _workers.updatePoolWorker(profileId, next);
            harness.onWorkerStatusChanged();
          }

        case 'rpcResult':
          _completeRpc(ev);

        case 'streamMessage':
          final streamId = ev.raw['streamId']?.toString() ?? '';
          if (streamGenerations[streamId] != _streamGenerations[streamId]) {
            break;
          }
          final payload = ev.raw['payload'];
          if (payload is Map<String, dynamic>) {
            final custom = _customStreamListeners[streamId];
            if (custom != null) {
              custom.onMessage(payload);
            } else {
              _retryDelays.remove(streamId);
              _handleStreamMessage(streamId, payload, slices);
            }
          }

        case 'streamClosed':
          final streamId = ev.raw['streamId']?.toString() ?? '';
          if (streamGenerations[streamId] != _streamGenerations[streamId]) {
            break;
          }
          final err = ev.raw['error']?.toString();
          final custom = _customStreamListeners.remove(streamId);
          if (custom != null) {
            custom.onClose?.call(err);
          } else if (streamId.startsWith('term_')) {
            _terminal.onTerminalClosed(streamId);
          } else {
            _retryWatch(streamId);
          }
          if (err != null && err.isNotEmpty) {
            _appendLog('[stream] $streamId closed: $err');
            slices.add(ChangeSlice.server);
          }

        case 'openExternalUrl':
          final url = ev.raw['url']?.toString() ?? '';
          if (_account.currentLoginInProgress &&
              url.isNotEmpty &&
              _account.currentLoginUrl == null) {
            _account.currentLoginUrl = url;
            slices.add(ChangeSlice.server);
          }

        case 'logLine':
          final line = ev.raw['line']?.toString() ?? '';
          if (line.isNotEmpty) _appendLog(line);
      }
    }

    if (_inTray) {
      _dirtyWhileInTray.addAll(slices);
    } else if (slices.isNotEmpty) {
      _notify(slices);
    }
  }

  Future<void> _launchExternalUrl(String rawUrl) =>
      _desktop.launchExternalUrl(rawUrl);

  Future<void> _bootstrapAfterConnect() async {
    final context = _session.serverContext;
    final workspaceGeneration = _workspace.currentWorkspaceGeneration;
    _state.currentBusy = true;
    _notify({ChangeSlice.server});
    try {
      unawaited(refreshPluginUpdates());
      await Future.wait([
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
      if (_session.disposed ||
          context != _session.serverContext ||
          !_session.serverStatus.isRunning) {
        return;
      }

      // A server restart invalidates native subscriptions without closing
      // either pane. The user may already have selected another chat during bootstrap.
      final active = _state.currentActiveCascadeId;
      if (active != null && !_watches.containsKey('agent_state')) {
        _watchConversation(active);
        unawaited(_syncActiveTrajectory(active));
        if (activeIsCloud) _ensureCloudSyncTimer(active);
      }
      final split = _state.currentSplitCascadeId;
      if (split != null && !_watches.containsKey('agent_state_split')) {
        _watchConversation(split, split: true);
        unawaited(_syncSplitTrajectory(split));
      }

      // Start live subscriptions for summaries (local + Cloud), MCP, and plugins.
      _watch(
        'summaries_local',
        kLanguageServerService,
        'JetboxSubscribeToSummaries',
        const {},
      );
      _watch(
        'summaries_cloud',
        kLanguageServerService,
        'JetboxSubscribeToSummaries',
        const {'backend': 'BACKEND_TYPE_REMOTE_AICODE'},
      );
      _watch(
        'mcp_states',
        kLanguageServerService,
        'SubscribeToMcpServerStates',
        {},
      );
      _plugin.watchPlugins();
      _watch(
        'sidecars',
        kLanguageServerService,
        'SubscribeToSidecars',
        const {},
      );

      if (_session.disposed) return;
      // Follow-up refresh after cold-start background hydration in language_server.
      _followupTimer?.cancel();
      _followupTimer = Timer(const Duration(seconds: 3), () {
        if (!_session.disposed &&
            context == _session.serverContext &&
            _session.serverStatus.isRunning) {
          unawaited(refreshAuthAndProfile());
          if (_account.currentModels.isEmpty) unawaited(refreshModels());
          unawaited(refreshConversations());
          unawaited(refreshMcpServers());
          unawaited(refreshCustomizations());
          unawaited(refreshPlugins());
          unawaited(checkBackendUpdates(silent: true));
        }
      });

      // Open active workspace if available.
      final ws =
          _session.settings.activeWorkspaceUri ??
          (_workspace.currentTrackedWorkspaces.isNotEmpty
              ? _workspace.currentTrackedWorkspaces.first
              : null);
      if (workspaceGeneration == _workspace.currentWorkspaceGeneration &&
          ws != null &&
          ws.isNotEmpty &&
          (_workspace.currentCurrentDirUri == null ||
              WorkspaceController.fileKey(_workspace.currentCurrentDirUri!) !=
                  WorkspaceController.fileKey(pathToFileUri(ws)))) {
        unawaited(openWorkspace(ws));
      }
    } catch (e) {
      _reportCaught('BOOTSTRAP', e);
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = e.toString();
      }
    } finally {
      if (!_session.disposed && context == _session.serverContext) {
        _state.currentBusy = false;
        _notify({ChangeSlice.server});
      }
    }
  }

  /// Fetches fresh model quota limits directly via `RetrieveUserQuotaSummary`.
  /// Passes `forceRefresh: true` so `language_server` bypasses its in-memory cache.
  Future<void> refreshQuota({bool forceRefresh = true}) =>
      _quota.fetchAccountQuota(activeAccount, forceRefresh: forceRefresh);

  void _cancelQuotaRefreshTimer() => _quota.cancelQuotaRefreshTimer();

  void _scheduleQuotaRefreshTimer({bool reset = false}) =>
      _quota.scheduleQuotaRefreshTimer(reset: reset);

  /// Reuse the cluster's existing read even if the worker goes to sleep before
  /// the account menu opens. Preflight still gets the original RPC response.
  @override
  Future<Map<String, dynamic>> readPreflightQuota(String id) =>
      _quota.readPreflightQuota(id);

  /// Refreshes account quotas.
  ///
  /// By default (`force: false, probeSleeping: false`), queries only already-running
  /// servers outside the 1-minute cooldown without spawning sleeping profiles.
  /// Passing `force: true` bypasses the cooldown; passing `probeSleeping: true`
  /// additionally probes sleeping profiles via ephemeral lightweight pool workers.
  Future<void> refreshAccountQuotas({
    bool force = false,
    bool probeSleeping = false,
  }) => _quota.refreshAccountQuotas(force: force, probeSleeping: probeSleeping);

  Future<void> refreshAuthAndProfile() => _account.refreshAuthAndProfile();

  /// Locally switches to a saved account profile without reopening the browser
  /// (each non-default profile stores its own isolated OAuth token file via
  /// `--gemini_dir` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`).
  Future<void> switchAccount(String accountId) =>
      _account.switchAccount(accountId);

  void _advanceServerContext() {
    _session.serverContext++;
    _plugin.clearPluginSession();
  }

  void _resetProfileState(String previousActiveId) {
    _followupTimer?.cancel();
    _followupTimer = null;
    _account.modelsRetryTimer?.cancel();
    _account.modelsRetryTimer = null;
    _account.modelsRetryAttempts = 0;
    _stopWatch('agent_state');
    _cloudSyncTimer?.cancel();
    _cloudSyncTimer = null;
    _stopWatch('summaries_local');
    _stopWatch('summaries_cloud');
    _stopWatch('mcp_states');
    _stopWatch('plugins');
    _stopWatch('sidecars');
    _workspace.resetWorkspaceWatch();

    _account.currentAuthStatus = const AuthStatus();
    _account.currentAuthChecked = false;
    _account.currentLoginUrl = null;
    _account.currentLoginInProgress = false;
    _account.currentModels = const [];
    _account.currentModelModes = const [];
    _quota.quotaRequests.removeWhere((key, _) => key.id == previousActiveId);
    _globalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';
    _state.localPermissionPreset = null;
    _permissionSettingsRaw = const {};
    _remoteControlInfo = const RemoteControlInfo();
    _session.cloudEnvironments = const [];
    _cloudUnavailableReason = null;
    _resetConversationState();
    _slashCommands = const [];
    _workspace.currentTrackedWorkspaces = const [];
    _plugin.resetPlugins();
  }

  /// Creates a new isolated local account profile and opens Google OAuth once
  /// so future switches to/from this account happen locally in 1 click.
  Future<void> addAccount({String label = ''}) =>
      _account.addAccount(label: label);

  Future<void> switchToProAccount() => _account.switchToProAccount();

  Future<void> removeAccount(String accountId) =>
      _account.removeAccount(accountId);

  Future<void> startLogin({String? loginHintEmail}) =>
      _account.startLogin(loginHintEmail: loginHintEmail);

  Future<void> reopenLoginUrl() => _account.reopenLoginUrl();

  Future<void> cancelLogin() => _account.cancelLogin();

  Future<void> submitAuthCode(String code) => _account.submitAuthCode(code);

  Future<void> logout() => _account.logout();

  Future<void> refreshModels() => _account.refreshModels();

  void setPlannerMode(String mode) {
    if (mode != 'planning' && mode != 'fast') return;
    updateClientSettings(_session.settings.copyWith(plannerMode: mode));
    _notify({ChangeSlice.mainConversation});
  }

  void setExecutionMode(String mode) {
    if (mode != 'local' && mode != 'cloud') return;
    updateClientSettings(_session.settings.copyWith(executionMode: mode));
  }

  void setDraftProject(ProjectItem? proj) {
    if (_state.currentDraftProject?.id != proj?.id) {
      _drafts.currentNewDraftRevision++;
      if (_state.currentActiveCascadeId == null) {
        _state.activeSelectionRevision++;
      }
    }
    _state.currentDraftProject = proj;
    if (proj != null && proj.workspaceUris.isNotEmpty) {
      unawaited(openWorkspace(proj.workspaceUris.first));
    }
    _notify({ChangeSlice.mainConversation}, shellVisible: true);
  }

  Future<void> createProjectFromFolder(
    String folderPathOrUri, {
    String? name,
  }) async {
    await createProject(folderPathsOrUris: [folderPathOrUri], name: name);
  }

  static String _generateUuidV4() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int start, int end) => bytes
        .sublist(start, end)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
  }

  Future<({bool ok, ProjectItem? project, String? error})> createProject({
    List<String> folderPathsOrUris = const [],
    String? name,
    bool isRemote = false,
  }) async {
    if (!_session.serverStatus.isRunning) {
      return (
        ok: false,
        project: null,
        error: 'Language server is not running.',
      );
    }
    final context = _session.serverContext;
    final request = ++_state.projectSelectionRequest;
    final selection = _state.activeSelectionRevision;
    var workspace = _workspace.currentWorkspaceGeneration;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _state.projectSelectionRequest &&
        selection == _state.activeSelectionRevision &&
        workspace == _workspace.currentWorkspaceGeneration;

    final uris = <String>[];
    for (final raw in folderPathsOrUris) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final normalized = trimmed.startsWith('file://')
          ? trimmed
          : pathToFileUri(trimmed);
      if (!uris.any((u) => _state.sameWorkspace(u, normalized))) {
        uris.add(normalized);
      }
    }

    final derivedName = uris.isNotEmpty
        ? (fileUriToPath(uris.first)
                  .replaceAll('\\', '/')
                  .split('/')
                  .where((s) => s.isNotEmpty)
                  .lastOrNull ??
              'Project')
        : 'Untitled Project';
    final projectName = (name != null && name.trim().isNotEmpty)
        ? name.trim()
        : derivedName;

    final generatedId = _generateUuidV4();
    final projectPayload = <String, dynamic>{
      'id': generatedId,
      'name': projectName,
      'permissionGrants': const {'v2Migrated': true},
      'settings': const <String, dynamic>{},
      'isWorkspaceOnly': false,
      if (!isRemote && uris.isNotEmpty)
        'projectResources': {
          'resources': [
            for (final u in uris) {'folderUri': u},
          ],
        },
      if (isRemote) 'backendType': 'BACKEND_TYPE_REMOTE_AICODE',
    };
    final requestBody = <String, dynamic>{
      'project': projectPayload,
      if (isRemote) 'backend': 'BACKEND_TYPE_REMOTE_AICODE',
    };

    String createdId = generatedId;
    try {
      final response = await rpc('CreateProject', requestBody);
      final respProject = response['project'];
      final responseId =
          (response['id'] ??
                  response['projectId'] ??
                  (respProject is Map<String, dynamic>
                      ? respProject['id']
                      : null))
              ?.toString();
      if (responseId != null && responseId.isNotEmpty) {
        createdId = responseId;
      }
    } catch (e) {
      logDiag(
        'ERROR',
        'PROJECT',
        'CreateProject failed name=$projectName remote=$isRemote folders=${uris.length} err=$e',
      );
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = 'Failed to create project: $e';
        _notify({ChangeSlice.server}, shellVisible: true);
      }
      return (ok: false, project: null, error: e.toString());
    }

    if (!current()) return (ok: true, project: null, error: null);
    if (!isRemote && uris.isNotEmpty) {
      workspace++;
      await openWorkspace(uris.first);
      if (!current()) return (ok: true, project: null, error: null);
    }
    await refreshConversations();
    if (!current()) return (ok: true, project: null, error: null);

    ProjectItem? created = visibleProjects
        .where(
          (project) => project.id == createdId && project.isCloud == isRemote,
        )
        .firstOrNull;
    if (created == null && !isRemote && uris.isNotEmpty) {
      final exact = visibleProjects.where(
        (project) =>
            !project.isCloud &&
            project.workspaceUris.any(
              (u) => _state.sameWorkspace(u, uris.first),
            ),
      );
      created = exact.where((project) => project.id == createdId).firstOrNull;
    }
    if (created == null) {
      try {
        final response = await rpc('ReadProjects', {
          'ids': [createdId],
          if (isRemote) 'backend': 'BACKEND_TYPE_REMOTE_AICODE',
        });
        if (!current()) return (ok: true, project: null, error: null);
        final raw = response['projects'] as List<dynamic>? ?? const [];
        created = raw
            .whereType<Map<String, dynamic>>()
            .map(ProjectItem.fromJson)
            .where(
              (project) =>
                  project.id == createdId &&
                  !project.archived &&
                  !project.isInternalProject,
            )
            .firstOrNull;
        if (created != null) {
          _state.currentProjects = [
            created,
            ..._state.currentProjects.where(
              (project) => project.id != createdId,
            ),
          ];
          _notify({ChangeSlice.sidebar});
        }
      } catch (e) {
        _reportCaught('PROJECT', e);
      }
    }
    if (!current()) return (ok: true, project: null, error: null);
    if (created == null) {
      created = ProjectItem(
        id: createdId,
        name: projectName,
        workspaceUris: isRemote ? const [] : uris,
        isCloud: isRemote,
        updatedAt: DateTime.now(),
      );
      _state.currentProjects = [
        created,
        ..._state.currentProjects.where((project) => project.id != createdId),
      ];
      _notify({ChangeSlice.sidebar});
    }
    setExecutionMode(isRemote ? 'cloud' : 'local');
    startNewDraft(project: created, preserveDraft: true);
    return (ok: true, project: created, error: null);
  }

  Future<void> deleteProject(String projectId) async {
    if (!_session.serverStatus.isRunning || projectId.isEmpty) return;
    final context = _session.serverContext;
    try {
      await rpc('DeleteProject', {'id': projectId});
      if (_session.disposed || context != _session.serverContext) return;
      _state.conversationRefreshRequest++;
      _state.currentProjects = _state.currentProjects
          .where((project) => project.id != projectId)
          .toList();
      if (_state.currentDraftProject?.id == projectId) {
        _state.currentDraftProject = null;
      }
      _notify({ChangeSlice.sidebar, ChangeSlice.mainConversation});
      await refreshConversations();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> setPermissionPreset(
    String preset, {
    bool saveAsGlobal = false,
  }) async {
    _state.localPermissionPreset = preset;
    if (saveAsGlobal) {
      _globalPermissionPreset = preset;
    }
    _notify({
      ChangeSlice.mainConversation,
      if (saveAsGlobal) ChangeSlice.settings,
    });
    if (saveAsGlobal && _session.serverStatus.isRunning) {
      final context = _session.serverContext;
      try {
        await rpc('UpdatePermissionSettings', {'preset': preset});
        if (_session.disposed || context != _session.serverContext) return;
        await refreshServerSettings();
      } catch (e) {
        if (_session.disposed || context != _session.serverContext) return;
        _session.lastError = e.toString();
        _notify({});
      }
    }
  }

  void startNewConversationInProject(ProjectItem proj) {
    setExecutionMode(proj.isCloud ? 'cloud' : 'local');
    if (!proj.isCloud && proj.workspaceUris.isNotEmpty) {
      unawaited(openWorkspace(proj.workspaceUris.first));
    }
    startNewDraft(project: proj, preserveDraft: true);
  }

  void selectModel(ModelOption option) {
    updateClientSettings(_session.settings.copyWith(selectedModel: option.id));
  }

  Future<void> refreshConversations() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final request = ++_state.conversationRefreshRequest;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _state.conversationRefreshRequest;
    try {
      final resp = await rpc('GetAllCascadeTrajectories', {
        'excludeSubtrajectories': true,
      });
      if (!current()) return;
      final summaries = resp['trajectorySummaries'];
      final byId = <String, ConversationSummary>{
        for (final entry in _state.streamedSummaries.entries)
          if (!entry.value.isHiddenFromSidebar) entry.key: entry.value,
      };
      final summaryUpdates =
          <
            String,
            ({
              ConversationSummary summary,
              ({String status, bool idle})? state,
              int prevStepCount,
            })
          >{};
      if (summaries is Map<String, dynamic>) {
        summaries.forEach((id, val) {
          if (val is Map<String, dynamic>) {
            final parsed = ConversationSummary.fromMapEntry(id, val);
            if (parsed.isCloud) _state.sessionCloudConversations.remove(id);
            if (parsed.isHiddenFromSidebar) {
              byId.remove(id);
              return;
            }
            if (_queue.messageQueues.containsKey(id)) {
              final notIdle = val['notFullyIdle'];
              final state = ConversationState.runState(
                val.containsKey('status') ? parsed.status : null,
                notIdle is bool ? !notIdle : null,
              );
              summaryUpdates[id] = (
                summary: parsed,
                state: state,
                prevStepCount: _state.summaryFor(id)?.stepCount ?? 0,
              );
            }
            final prev = byId[id];
            byId[id] = prev != null && prev.isCloud && !parsed.isCloud
                ? ConversationSummary(
                    cascadeId: parsed.cascadeId,
                    trajectoryId: parsed.trajectoryId,
                    title: parsed.title,
                    snippet: parsed.snippet,
                    workspaceName: parsed.workspaceName,
                    stepCount: parsed.stepCount,
                    status: parsed.status,
                    lastModifiedTime: parsed.lastModifiedTime,
                    createdTime: parsed.createdTime,
                    workspaceUris: parsed.workspaceUris,
                    notFullyIdle: parsed.notFullyIdle,
                    waitingStepCount: parsed.waitingStepCount,
                    backgroundTaskCount: parsed.backgroundTaskCount,
                    hasRunningSubagents: parsed.hasRunningSubagents,
                    pinned: parsed.pinned,
                    starred: parsed.starred,
                    archived: parsed.archived,
                    isCloud: true,
                    projectId: parsed.projectId.isNotEmpty
                        ? parsed.projectId
                        : prev.projectId,
                  )
                : parsed;
          }
        });
      }

      // Load full conversation index (all historical on-disk conversations + workspaceName).
      try {
        final searchResp = await rpc('SearchConversations', {
          'query': '',
          'limit': 200,
        });
        if (!current()) return;
        final results = searchResp['results'] as List<dynamic>? ?? const [];
        for (final r in results.whereType<Map<String, dynamic>>()) {
          final item = ConversationSummary.fromSearchResult(r);
          if (item.cascadeId.isEmpty) continue;
          final existing = byId[item.cascadeId];
          if (existing == null) {
            byId[item.cascadeId] = item;
          } else if ((!existing.isCloud && item.isCloud) ||
              (existing.workspaceName.isEmpty &&
                  item.workspaceName.isNotEmpty)) {
            byId[item.cascadeId] = ConversationSummary(
              cascadeId: existing.cascadeId,
              trajectoryId: existing.trajectoryId,
              title: existing.title != 'New Conversation'
                  ? existing.title
                  : item.title,
              snippet: item.snippet.isNotEmpty
                  ? item.snippet
                  : existing.snippet,
              workspaceName: existing.workspaceName.isNotEmpty
                  ? existing.workspaceName
                  : item.workspaceName,
              stepCount: existing.stepCount,
              status: existing.status,
              lastModifiedTime:
                  existing.lastModifiedTime ?? item.lastModifiedTime,
              createdTime: existing.createdTime,
              workspaceUris: existing.workspaceUris,
              notFullyIdle: existing.notFullyIdle,
              waitingStepCount: existing.waitingStepCount,
              backgroundTaskCount: existing.backgroundTaskCount,
              hasRunningSubagents: existing.hasRunningSubagents,
              pinned: existing.pinned,
              starred: existing.starred,
              archived: existing.archived,
              isCloud: existing.isCloud || item.isCloud,
              projectId: existing.projectId.isNotEmpty
                  ? existing.projectId
                  : item.projectId,
              parentConversationId: existing.parentConversationId,
              isSubagent: existing.isSubagent,
              trajectoryType: existing.trajectoryType,
            );
          }
        }
      } catch (e) {
        _reportCaught('CLOUD_SUMMARIES', e, null, 'DEBUG');
      }

      // Also load projects from Antigravity 2.0 Hub (both local and Cloud)
      // and link conversations by project ID or exact workspace.
      if (!current()) return;
      try {
        final localIds = <String>{};
        final cloudIds = <String>{};
        var localListed = false;
        var cloudListed = false;
        try {
          final listResp = await rpc('ListProjects');
          if (!current()) return;
          for (final e
              in (listResp['projectIds'] as List<dynamic>? ?? const [])) {
            final s = e.toString();
            if (s.isNotEmpty) localIds.add(s);
          }
          localListed = true;
        } catch (e) {
          _reportCaught('PROJECTS', e);
        }
        try {
          final cloudListResp = await rpc(
            'ListProjects',
            {'backend': 'BACKEND_TYPE_REMOTE_AICODE'},
            kLanguageServerService,
            const Duration(seconds: 8),
          );
          if (!current()) return;
          for (final e
              in (cloudListResp['projectIds'] as List<dynamic>? ?? const [])) {
            final s = e.toString();
            if (s.isNotEmpty) cloudIds.add(s);
          }
          cloudListed = true;
        } catch (e) {
          _reportCaught('CLOUD_PROJECTS', e, null, 'DEBUG');
        }

        final ids = {...localIds, ...cloudIds}.toList();
        if (!current()) return;
        if (localListed || cloudListed) {
          final readResp = ids.isEmpty
              ? const <String, dynamic>{}
              : await rpc('ReadProjects', {'ids': ids});
          if (!current()) return;
          final rawProjects =
              readResp['projects'] as List<dynamic>? ?? const [];
          final fetched = rawProjects
              .whereType<Map<String, dynamic>>()
              .map(ProjectItem.fromJson)
              .where((project) => ids.contains(project.id))
              .toList();
          final parsedProjects = [
            for (final project in _state.currentProjects)
              if (!ids.contains(project.id) &&
                  (project.isCloud ? !cloudListed : !localListed))
                project,
          ];
          bool isCloud(ProjectItem project) =>
              project.isCloud ||
              (cloudIds.contains(project.id) && !localIds.contains(project.id));
          final projectNames = <String, Set<String>>{};
          for (final project in [...fetched, ...parsedProjects]) {
            if (isCloud(project) || project.archived) continue;
            final keys = {
              project.name.toLowerCase(),
              for (final uri in project.workspaceUris)
                p.basename(p.normalize(fileUriToPath(uri))).toLowerCase(),
            };
            for (final key in keys) {
              if (key.isNotEmpty) (projectNames[key] ??= {}).add(project.id);
            }
          }
          for (final proj in fetched) {
            final isCloudProj = isCloud(proj);
            if (isCloudProj) {
              for (final cid in proj.conversationIds) {
                if (cid.isEmpty) continue;
                final ex = byId[cid];
                if (ex == null) {
                  byId[cid] = ConversationSummary(
                    cascadeId: cid,
                    trajectoryId: cid,
                    title: 'Cloud Conversation',
                    lastModifiedTime: proj.updatedAt,
                    isCloud: true,
                    projectId: proj.id,
                  );
                } else if (!ex.isCloud || ex.projectId.isEmpty) {
                  byId[cid] = ConversationSummary(
                    cascadeId: ex.cascadeId,
                    trajectoryId: ex.trajectoryId,
                    title: ex.title,
                    snippet: ex.snippet,
                    workspaceName: ex.workspaceName,
                    stepCount: ex.stepCount,
                    status: ex.status,
                    lastModifiedTime: ex.lastModifiedTime,
                    createdTime: ex.createdTime,
                    workspaceUris: ex.workspaceUris,
                    notFullyIdle: ex.notFullyIdle,
                    waitingStepCount: ex.waitingStepCount,
                    backgroundTaskCount: ex.backgroundTaskCount,
                    hasRunningSubagents: ex.hasRunningSubagents,
                    pinned: ex.pinned,
                    starred: ex.starred,
                    archived: ex.archived,
                    isCloud: true,
                    projectId: ex.projectId.isNotEmpty ? ex.projectId : proj.id,
                  );
                }
              }
            }
            if (proj.archived) continue;
            final matchedIds = <String>[...proj.conversationIds];
            for (final conv in byId.values) {
              final matchesByProject =
                  conv.projectId.isNotEmpty && conv.projectId == proj.id;
              final matchesByWorkspace =
                  conv.projectId.isEmpty &&
                  !isCloudProj &&
                  (conv.workspaceUris.any(
                        (uri) => proj.workspaceUris.any(
                          (workspace) => _state.sameWorkspace(uri, workspace),
                        ),
                      ) ||
                      (conv.workspaceUris.isEmpty &&
                          projectNames[conv.workspaceName.toLowerCase()]
                                  ?.singleOrNull ==
                              proj.id));
              if ((matchesByProject || matchesByWorkspace) &&
                  !matchedIds.contains(conv.cascadeId)) {
                matchedIds.add(conv.cascadeId);
              }
            }
            // Sort conversations within each project by recency.
            matchedIds.sort((a, b) {
              final ta = byId[a]?.lastModifiedTime ?? DateTime(1970);
              final tb = byId[b]?.lastModifiedTime ?? DateTime(1970);
              return tb.compareTo(ta);
            });
            parsedProjects.add(
              ProjectItem(
                id: proj.id,
                name: proj.name,
                conversationIds: matchedIds,
                workspaceUris: proj.workspaceUris,
                archived: proj.archived,
                isCloud: isCloudProj,
                updatedAt: matchedIds.isNotEmpty
                    ? (byId[matchedIds.first]?.lastModifiedTime ??
                          proj.updatedAt)
                    : proj.updatedAt,
              ),
            );
          }
          parsedProjects.sort((a, b) {
            final ta = a.updatedAt ?? DateTime(1970);
            final tb = b.updatedAt ?? DateTime(1970);
            return tb.compareTo(ta);
          });
          _state.currentProjects = parsedProjects;
        }
      } catch (e) {
        _reportCaught('PROJECTS', e);
      }
      if (!current()) return;

      // Keep cloud conversations created in this session visible with the cloud badge
      // even if the remote backend has not indexed them yet or ended in an error.
      _state.sessionCloudConversations.removeWhere(
        (id, _) => byId[id]?.isCloud == true,
      );
      for (final entry in _state.sessionCloudConversations.entries) {
        final existing = byId[entry.key];
        if (existing == null) {
          byId[entry.key] = entry.value;
        } else if (!existing.isCloud) {
          byId[entry.key] = ConversationSummary(
            cascadeId: existing.cascadeId,
            trajectoryId: existing.trajectoryId,
            title: existing.title != 'New Conversation'
                ? existing.title
                : entry.value.title,
            snippet: existing.snippet,
            workspaceName: existing.workspaceName,
            stepCount: existing.stepCount,
            status: existing.status,
            lastModifiedTime:
                existing.lastModifiedTime ?? entry.value.lastModifiedTime,
            createdTime: existing.createdTime ?? entry.value.createdTime,
            workspaceUris: existing.workspaceUris,
            notFullyIdle: existing.notFullyIdle,
            waitingStepCount: existing.waitingStepCount,
            backgroundTaskCount: existing.backgroundTaskCount,
            hasRunningSubagents: existing.hasRunningSubagents,
            pinned: existing.pinned,
            starred: existing.starred,
            archived: existing.archived,
            isCloud: true,
          );
        }
      }

      final parsed = byId.values.toList()
        ..sort((a, b) {
          final ta = a.lastModifiedTime ?? a.createdTime ?? DateTime(1970);
          final tb = b.lastModifiedTime ?? b.createdTime ?? DateTime(1970);
          return tb.compareTo(ta);
        });
      final previousActive = activeConversationSummary;
      final previousListedActive = _state.listedSummary(
        _state.currentActiveCascadeId,
      );
      final previousSplit = _state.splitSummaryState;
      _state.currentConversations = parsed;
      for (final entry in summaryUpdates.entries) {
        final id = entry.key;
        if (id == _state.currentActiveCascadeId ||
            id == _state.currentSplitCascadeId) {
          continue;
        }
        final queue = _queue.messageQueues[id];
        if (queue == null) continue;
        final info = entry.value;
        final streamedStepCount = _state.streamedSummaries[id]?.stepCount ?? 0;
        final knownStepCount = _queue.knownSteps[id]?.stepCount ?? 0;
        final minFreshStepCount = streamedStepCount > knownStepCount
            ? streamedStepCount
            : knownStepCount;
        if (info.summary.stepCount < minFreshStepCount) continue;
        final newStep = queue.pendingTurns.isNotEmpty
            ? _queue.hasObservedSummaryStepCount(id, info.summary.stepCount)
            : info.summary.stepCount > info.prevStepCount;
        final state = info.state;
        if (state != null || newStep) {
          if (state != null) _state.conversationRunStates[id] = state;
          _queue.updateQueueReadiness(
            id,
            ready: state?.idle == true,
            turnObserved: state?.idle == false || newStep,
          );
        }
      }
      _notify({
        ChangeSlice.sidebar,
        ChangeSlice.conversation,
        ..._state.summaryPaneChanges(
          previousActive,
          previousListedActive,
          previousSplit,
        ),
      });
    } catch (e) {
      if (!current()) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  void _ensureCloudSyncTimer(String cascadeId) {
    if (_session.disposed ||
        _inTray ||
        !_session.serverStatus.isRunning ||
        _state.currentActiveCascadeId != cascadeId ||
        _cloudSyncTimer?.isActive == true) {
      return;
    }
    final context = _session.serverContext;
    _cloudSyncTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (_session.disposed ||
          _inTray ||
          context != _session.serverContext ||
          _state.currentActiveCascadeId != cascadeId ||
          !_session.serverStatus.isRunning) {
        timer.cancel();
        return;
      }
      if (!activeIsCloud) {
        timer.cancel();
        return;
      }
      if (_activeSync != null || !activeIsRunning) return;
      unawaited(_syncActiveTrajectory(cascadeId));
    });
  }

  Future<void> _syncActiveTrajectory(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.currentActiveCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _state.activeSelectionRevision;
    final sync = (context: context, selection: revision);
    if (_activeSync == sync) return;
    _activeSync = sync;
    final previous = Map<int, ChatStep>.of(_state.currentActiveSteps);
    try {
      final stepsResp = await rpc(
        'GetCascadeTrajectorySteps',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeSelectionRevision != revision) {
        return;
      }
      final rawSteps = stepsResp['steps'] as List<dynamic>? ?? const [];
      var stepsChanged = false;
      var newUserStep = false;
      for (var i = 0; i < rawSteps.length; i++) {
        final item = rawSteps[i];
        if (item is Map<String, dynamic> &&
            identical(_state.currentActiveSteps[i], previous[i]) &&
            !jsonEquals(previous[i]?.raw, item)) {
          var step = ChatStep.fromJson(i, item);
          if (step.kind == ChatStepKind.userInput &&
              _state.currentActiveSteps[i]?.kind != ChatStepKind.userInput) {
            newUserStep = true;
            step = _queue.confirmUserStep(step);
          }
          _state.currentActiveSteps[i] = step;
          stepsChanged = true;
        }
      }
      if (stepsChanged) {
        _state.invalidateSteps(split: false);
      }
      if (stepsChanged ||
          (rawSteps.isEmpty && !_queue.knownSteps.containsKey(cascadeId))) {
        _queue.recordKnownSteps(cascadeId, _state.currentActiveSteps);
      }
      final previousRun = _state.stateFor(cascadeId);
      final previousExecutionStatus = _state.currentActiveExecutionStatus;
      final hadPendingTurns =
          _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      final turnObserved =
          _queue.hasObservedPendingTurn(
            cascadeId,
            _state.currentActiveSteps.values,
          ) ||
          (newUserStep && previous.isNotEmpty);
      // Reconcile stuck running/resuming state against streamed summary metadata.
      final summary =
          _state.streamedSummaries[cascadeId] ??
          _state.currentConversations
              .where((c) => c.cascadeId == cascadeId)
              .firstOrNull;
      final lastStep = _state.currentActiveSteps.isNotEmpty
          ? _state.currentActiveSteps[_state.currentActiveSteps.keys.reduce(
              (a, b) => a > b ? a : b,
            )]
          : null;
      final summaryCoversLastStep =
          lastStep?.kind != ChatStepKind.userInput ||
          (summary != null &&
              summary.stepCount >= _state.currentActiveSteps.length);
      if (summary != null &&
          !summary.notFullyIdle &&
          !summary.isRunning &&
          !summary.isWaitingForUser &&
          summaryCoversLastStep &&
          (activeIsRunning ||
              _queue.messageQueues[cascadeId]?.ready == false) &&
          lastStep?.isRunning != true &&
          lastStep?.waitingForInteraction != true) {
        _state.conversationRunStates[cascadeId] = (
          status: summary.status,
          idle: true,
        );
        _state.currentActiveExecutionStatus = '';
        _queue.updateQueueReadiness(
          cascadeId,
          ready: true,
          turnObserved: turnObserved,
        );
      } else if (turnObserved) {
        _queue.updateQueueReadiness(
          cascadeId,
          ready: false,
          turnObserved: true,
        );
      }
      final statusChanged =
          previousRun != _state.stateFor(cascadeId) ||
          hadPendingTurns !=
              (_queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty ==
                  true);
      if (stepsChanged ||
          statusChanged ||
          previousExecutionStatus != _state.currentActiveExecutionStatus) {
        _notify({
          ChangeSlice.mainConversation,
          if (statusChanged && _state.currentSplitCascadeId == cascadeId)
            ChangeSlice.splitConversation,
        });
      }
      if (stepsChanged) {
        await _loadGeneratorMetadata(cascadeId);
      }
    } catch (e) {
      _reportCaught('SYNC_TRAJECTORY', e);
    } finally {
      if (_activeSync == sync) _activeSync = null;
    }
  }

  Future<void> _syncSplitTrajectory(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.currentSplitCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _state.splitSelectionRevision;
    final previous = Map<int, ChatStep>.of(_state.currentSplitSteps);
    try {
      final stepsResp = await rpc(
        'GetCascadeTrajectorySteps',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.splitSelectionRevision != revision) {
        return;
      }
      final rawSteps = stepsResp['steps'] as List<dynamic>? ?? const [];
      var changed = false;
      var newUserStep = false;
      for (var i = 0; i < rawSteps.length; i++) {
        final item = rawSteps[i];
        if (item is Map<String, dynamic> &&
            identical(_state.currentSplitSteps[i], previous[i]) &&
            !jsonEquals(previous[i]?.raw, item)) {
          var step = ChatStep.fromJson(i, item);
          if (step.kind == ChatStepKind.userInput &&
              _state.currentSplitSteps[i]?.kind != ChatStepKind.userInput) {
            newUserStep = true;
            step = _queue.confirmUserStep(step, split: true);
          }
          _state.currentSplitSteps[i] = step;
          changed = true;
        }
      }
      if (changed) {
        _state.invalidateSteps(split: true);
      }
      if (changed ||
          (rawSteps.isEmpty && !_queue.knownSteps.containsKey(cascadeId))) {
        _queue.recordKnownSteps(cascadeId, _state.currentSplitSteps);
      }
      final hadPendingTurns =
          _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      final turnObserved =
          _queue.hasObservedPendingTurn(
            cascadeId,
            _state.currentSplitSteps.values,
          ) ||
          (newUserStep && previous.isNotEmpty);
      if (_state.currentActiveCascadeId != cascadeId) {
        final summary =
            _state.streamedSummaries[cascadeId] ??
            _state.currentConversations
                .where((c) => c.cascadeId == cascadeId)
                .firstOrNull;
        final lastStep = _state.currentSplitSteps.isNotEmpty
            ? _state.currentSplitSteps[_state.currentSplitSteps.keys.reduce(
                (a, b) => a > b ? a : b,
              )]
            : null;
        final summaryCoversLastStep =
            lastStep?.kind != ChatStepKind.userInput ||
            (summary != null &&
                summary.stepCount >= _state.currentSplitSteps.length);
        if (summary != null &&
            !summary.notFullyIdle &&
            !summary.isRunning &&
            !summary.isWaitingForUser &&
            summaryCoversLastStep &&
            (_queue.isConversationGenerating(cascadeId) ||
                _queue.messageQueues[cascadeId]?.ready == false) &&
            lastStep?.isRunning != true &&
            lastStep?.waitingForInteraction != true) {
          _state.conversationRunStates[cascadeId] = (
            status: summary.status,
            idle: true,
          );
          _queue.updateQueueReadiness(
            cascadeId,
            ready: true,
            turnObserved: turnObserved,
          );
          changed = true;
        } else if (turnObserved) {
          _queue.updateQueueReadiness(
            cascadeId,
            ready: false,
            turnObserved: true,
          );
        }
      } else if (turnObserved) {
        _queue.updateQueueReadiness(
          cascadeId,
          ready: false,
          turnObserved: true,
        );
      }
      final pendingChanged =
          hadPendingTurns !=
          (_queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true);
      if (changed || pendingChanged) {
        _notify({
          ChangeSlice.splitConversation,
          if (pendingChanged && _state.currentActiveCascadeId == cascadeId)
            ChangeSlice.mainConversation,
        });
      }
    } catch (e) {
      _reportCaught('SYNC_SPLIT', e);
    }
  }

  Future<void> openSplitConversation(
    String cascadeId, {
    bool isSideQuestion = false,
  }) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final revision = ++_state.splitSelectionRevision;
    final switching = _state.currentSplitCascadeId != cascadeId;
    _state.optimisticSplitStep = null;
    _state.currentSplitCascadeId = cascadeId;
    _state.currentSplitIsSideQuestion = isSideQuestion;
    _state.currentSplitSteps.clear();
    _state.invalidateSteps(split: true);
    if (switching) releaseInactiveCaches();
    _notify({ChangeSlice.splitConversation}, shellVisible: true);

    final startEpoch = _queue.agentStateEpochFor(cascadeId);
    _watchConversation(cascadeId, split: true);

    try {
      final rawSteps = await _readTrajectoryHistory(
        cascadeId,
        isCurrent: () =>
            !_session.disposed &&
            context == _session.serverContext &&
            _state.splitSelectionRevision == revision,
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.splitSelectionRevision != revision) {
        return;
      }
      final observedTurn = _mergeTrajectoryHistory(
        _state.currentSplitSteps,
        rawSteps,
        cascadeId: cascadeId,
      );
      if (observedTurn) {
        final lastStep = _state.currentSplitSteps.isNotEmpty
            ? _state.currentSplitSteps[_state.currentSplitSteps.keys.last]
            : null;
        final receivedIdleDuringLoad =
            _state.currentActiveCascadeId != cascadeId &&
            _queue.hasObservedIdleAfterPendingTurns(cascadeId, startEpoch) &&
            lastStep?.isRunning != true &&
            lastStep?.waitingForInteraction != true &&
            lastStep?.kind != ChatStepKind.userInput;
        _queue.updateQueueReadiness(
          cascadeId,
          ready: receivedIdleDuringLoad,
          turnObserved: true,
        );
      }
      _notify({
        ChangeSlice.splitConversation,
        if (observedTurn && _state.currentActiveCascadeId == cascadeId)
          ChangeSlice.mainConversation,
      });
    } catch (e) {
      _reportCaught('OPEN_SPLIT', e);
    }
  }

  void closeSplitConversation({bool notify = true}) {
    _state.splitSelectionRevision++;
    _state.optimisticSplitStep = null;
    _stopWatch('agent_state_split');
    final closing = _state.currentSplitCascadeId != null;
    _state.currentSplitCascadeId = null;
    _state.currentSplitIsSideQuestion = false;
    _state.currentSplitSteps.clear();
    _state.invalidateSteps(split: true);
    if (notify) {
      if (closing) releaseInactiveCaches();
      _notify({ChangeSlice.splitConversation}, shellVisible: true);
    }
  }

  Future<void> cancelSplitRun() async {
    final cid = _state.currentSplitCascadeId;
    if (cid == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await rpc('CancelCascadeInvocation', {'cascadeId': cid});
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Map<String, dynamic> _buildMessageRequest({
    required bool isCloud,
    required ModelOption? model,
  }) {
    final plannerConfig = <String, dynamic>{
      if (model != null) 'requestedModel': model.toModelOrAliasJson(),
      'supportsLatexRendering': true,
      'conversational': {
        'plannerMode': 'CONVERSATIONAL_PLANNER_MODE_DEFAULT',
        'agenticMode': plannerMode != 'fast',
      },
      if (!isCloud)
        'toolConfig': {
          'permissionConfig': {
            'effectivePermissionPreset': effectivePermissionPreset,
          },
        },
    };
    return {
      'deliveryStrategy': 'MESSAGE_DELIVERY_STRATEGY_NEXT_INVOCATION',
      'cascadeConfig': {'plannerConfig': plannerConfig},
    };
  }

  Future<void> sendSplitMessage(
    String text, {
    bool forceImmediate = false,
  }) async {
    final cid = _state.currentSplitCascadeId;
    if (cid == null) return;
    await _queue.sendSplitMessageForId(
      cid,
      text.trim(),
      splitSelectedModel,
      forceImmediate: forceImmediate,
    );
  }

  /// Runs a `/btw` side question without changing the address of the send
  /// if the user picks a different split conversation during hydration.
  Future<bool> askSideQuestion(String question) async {
    final trimmed = question.trim();
    if (!_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    final selection = _state.splitSelectionRevision;
    final account = _state.conversationAccountRevision;
    try {
      final selModel = splitSelectedModel;
      final resp = await rpc('StartCascade', {
        'source': 'CORTEX_TRAJECTORY_SOURCE_CASCADE_CLIENT',
        'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION',
        if (selModel?.modelEnum != null) 'requestedModel': selModel!.modelEnum,
        if (_session.settings.activeWorkspaceUri != null &&
            _session.settings.activeWorkspaceUri!.isNotEmpty)
          'workspaceUris': [_session.settings.activeWorkspaceUri!],
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.conversationAccountRevision != account) {
        return false;
      }
      final newId = resp['cascadeId']?.toString();
      if (newId == null || newId.isEmpty) {
        throw StateError('No side question was created');
      }
      final label = trimmed.isNotEmpty
          ? (trimmed.length > 48 ? '${trimmed.substring(0, 48)}…' : trimmed)
          : 'Side Question';
      _state.currentSideQuestions.removeWhere((e) => e.cascadeId == newId);
      _state.currentSideQuestions.insert(0, (cascadeId: newId, title: label));
      if (_state.splitSelectionRevision == selection) {
        await openSplitConversation(newId, isSideQuestion: true);
      } else {
        _notify({ChangeSlice.splitConversation});
      }
      if (!_session.disposed &&
          context == _session.serverContext &&
          _state.conversationAccountRevision == account &&
          _state.currentSideQuestions.any((e) => e.cascadeId == newId)) {
        await _queue.sendSplitMessageForId(newId, trimmed, selModel);
      }
      return true;
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.conversationAccountRevision != account) {
        return false;
      }
      _session.lastError = e.toString();
      _notify({});
      return false;
    }
  }

  Future<List<dynamic>> _readTrajectoryHistory(
    String cascadeId, {
    required bool Function() isCurrent,
  }) async {
    final params = {'cascadeId': cascadeId};
    var response = await rpc('GetCascadeTrajectorySteps', params);
    var steps = response['steps'] as List<dynamic>? ?? const [];
    if (steps.isEmpty && isCurrent()) {
      try {
        await rpc('LoadTrajectory', params);
        if (!isCurrent()) return const [];
        response = await rpc('GetCascadeTrajectorySteps', params);
        steps = response['steps'] as List<dynamic>? ?? const [];
      } catch (e) {
        _reportCaught('LOAD_TRAJECTORY', e);
      }
    }
    return steps;
  }

  bool _mergeTrajectoryHistory(
    SplayTreeMap<int, ChatStep> steps,
    List<dynamic> rawSteps, {
    String? cascadeId,
  }) {
    assert(
      identical(steps, _state.currentActiveSteps) ||
          identical(steps, _state.currentSplitSteps),
    );
    final previousLength = steps.length;
    for (var index = 0; index < rawSteps.length; index++) {
      final item = rawSteps[index];
      if (item is Map<String, dynamic>) {
        steps.putIfAbsent(index, () => ChatStep.fromJson(index, item));
      }
    }
    if (steps.length != previousLength) {
      _state.invalidateSteps(split: identical(steps, _state.currentSplitSteps));
    }
    if (cascadeId == null) return false;
    _queue.recordKnownSteps(cascadeId, steps);
    return _queue.hasObservedPendingTurn(cascadeId, steps.values);
  }

  Future<void> selectConversation(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return;
    _recordBreadcrumb('select_conversation:$cascadeId');
    _cloudSyncTimer?.cancel();
    final revision = ++_state.activeSelectionRevision;
    final switching = _state.currentActiveCascadeId != cascadeId;
    _state.currentActiveCascadeId = cascadeId;
    _state.currentLoadingConversation = true;
    _state.currentActiveSteps.clear();
    _state.invalidateSteps(split: false);
    _state.optimisticUserStep = null;
    _state.stepTokenUsage.clear();
    _state.genCallUsage.clear();
    _state.diffRequest++;
    _state.currentActiveDiffs = const [];
    _state.currentActiveOpenElsewhere = false;
    _state.openElsewhereDismissed = false;
    _state.currentActiveContextUsage = null;
    _state.currentActiveExecutionStatus = '';
    _state.lastWaitingStepIndex = -1;
    if (switching) releaseInactiveCaches();
    _notify({ChangeSlice.mainConversation}, shellVisible: true);
    _scheduleNextPoll();

    // Subscribe to live agent state stream.
    final context = _session.serverContext;
    final startEpoch = _queue.agentStateEpochFor(cascadeId);
    _watchConversation(cascadeId);

    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        _state.activeSelectionRevision == revision;
    var observedTurn = false;
    try {
      final rawSteps = await _readTrajectoryHistory(
        cascadeId,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      observedTurn = _mergeTrajectoryHistory(
        _state.currentActiveSteps,
        rawSteps,
        cascadeId: cascadeId,
      );
    } catch (e) {
      _reportCaught('SELECT_CONVERSATION', e);
    } finally {
      if (isCurrent()) _state.currentLoadingConversation = false;
    }

    if (!isCurrent()) return;
    if (observedTurn) {
      final lastStep = _state.currentActiveSteps.isNotEmpty
          ? _state.currentActiveSteps[_state.currentActiveSteps.keys.last]
          : null;
      final receivedIdleDuringLoad =
          _queue.hasObservedIdleAfterPendingTurns(cascadeId, startEpoch) &&
          lastStep?.isRunning != true &&
          lastStep?.waitingForInteraction != true &&
          lastStep?.kind != ChatStepKind.userInput;
      _queue.updateQueueReadiness(
        cascadeId,
        ready: receivedIdleDuringLoad,
        turnObserved: true,
      );
    }
    unawaited(refreshActiveDiffs());
    unawaited(_loadGeneratorMetadata(cascadeId));
    if (activeIsCloud) {
      _ensureCloudSyncTimer(cascadeId);
    }
    _notify({
      ChangeSlice.mainConversation,
      if (observedTurn && _state.currentSplitCascadeId == cascadeId)
        ChangeSlice.splitConversation,
    });
  }

  Future<void> _loadGeneratorMetadata(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.currentActiveCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _state.activeSelectionRevision;
    try {
      final resp = await rpc(
        'GetCascadeTrajectoryGeneratorMetadata',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeSelectionRevision != revision) {
        return;
      }
      final list = resp['generatorMetadata'] as List<dynamic>? ?? const [];
      _ingestGeneratorMetadatas(list);
      _notify({ChangeSlice.mainConversation});
    } catch (e) {
      _reportCaught('GEN_METADATA', e, null, 'DEBUG');
    }
  }

  void _ingestGeneratorMetadatas(List<dynamic> list) {
    final fallbackMaxStep = _state.currentActiveSteps.isNotEmpty
        ? _state.currentActiveSteps.keys.reduce((a, b) => a > b ? a : b)
        : -1;
    for (var i = 0; i < list.length; i++) {
      final item = list[i];
      if (item is! Map<String, dynamic>) continue;
      final chatModel = item['chatModel'] as Map<String, dynamic>?;
      final usageMap = chatModel?['usage'] as Map<String, dynamic>?;
      if (usageMap == null) continue;
      final usage = StepTokenUsage.fromUsageJson(usageMap);
      if (!usage.hasData) continue;
      final indices = item['stepIndices'] as List<dynamic>? ?? const [];
      var maxIdx = -1;
      for (final rawIdx in indices) {
        final idx = rawIdx is num
            ? rawIdx.toInt()
            : int.tryParse(rawIdx.toString());
        if (idx != null) {
          _state.stepTokenUsage[idx] = usage;
          if (idx > maxIdx) maxIdx = idx;
        }
      }
      if (maxIdx < 0) {
        maxIdx = fallbackMaxStep;
      }
      if (maxIdx >= 0) {
        final execId = item['executionId']?.toString() ?? '';
        final msgId = usageMap['messageId']?.toString() ?? '';
        final key = execId.isNotEmpty
            ? execId
            : (msgId.isNotEmpty ? msgId : 'call_${i}_step_$maxIdx');
        _state.genCallUsage[key] = (maxStep: maxIdx, usage: usage);
      }
    }
  }

  void dismissQueuedMessage(QueuedChatMessage message) =>
      _queue.dismissQueuedMessage(message);

  void retryQueuedMessage(QueuedChatMessage message) =>
      _queue.retryQueuedMessage(message);

  void dismissOpenElsewhereBanner() {
    if (_state.openElsewhereDismissed) return;
    _state.openElsewhereDismissed = true;
    _notify({ChangeSlice.mainConversation});
  }

  Future<void> reloadActiveConversation() async {
    final cid = _state.currentActiveCascadeId;
    if (cid == null || !_session.serverStatus.isRunning) return;
    await selectConversation(cid);
  }

  void startNewDraft({ProjectItem? project, bool preserveDraft = false}) {
    _stopWatch('agent_state');
    _cloudSyncTimer?.cancel();
    final currentKey = _drafts.draftKey(null);
    final hasUnsentDraft =
        _drafts.draftTexts.containsKey(currentKey) ||
        _drafts.draftAttachments.containsKey(currentKey) ||
        _state.startingConversations.contains(currentKey);
    _state.activeSelectionRevision++;
    _drafts.currentNewDraftRevision++;
    final switching = _state.currentActiveCascadeId != null;
    _state.currentActiveCascadeId = null;
    _state.currentLoadingConversation = false;
    _state.currentDraftProject =
        project ??
        (preserveDraft && hasUnsentDraft ? _state.currentDraftProject : null);
    _state.localPermissionPreset = null;
    _state.currentActiveSteps.clear();
    _state.invalidateSteps(split: false);
    _state.optimisticUserStep = null;
    _state.stepTokenUsage.clear();
    _state.genCallUsage.clear();
    _state.diffRequest++;
    _state.currentActiveDiffs = const [];
    _state.currentActiveOpenElsewhere = false;
    _state.openElsewhereDismissed = false;
    _state.currentActiveContextUsage = null;
    _state.currentActiveExecutionStatus = '';
    _state.lastWaitingStepIndex = -1;
    if (switching) releaseInactiveCaches();
    if (!preserveDraft) clearDraft(null);
    _notify({ChangeSlice.mainConversation}, shellVisible: true);
  }

  Future<String?> createNewConversation({String? workspaceUri}) async {
    if (!_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    final selection = _state.activeSelectionRevision;
    final account = _state.conversationAccountRevision;
    try {
      final isCloud = _session.settings.executionMode == 'cloud';
      final CloudEnvironmentInfo? selectedCapsule =
          isCloud && _session.cloudEnvironments.isNotEmpty
          ? _session.cloudEnvironments.firstWhere(
              (e) => e.isDefault,
              orElse: () => _session.cloudEnvironments.first,
            )
          : null;

      final proj = _state.currentDraftProject;
      final ws =
          workspaceUri ??
          (proj != null && proj.workspaceUris.isNotEmpty
              ? proj.workspaceUris.first
              : null);
      final selModel = selectedModelOption;
      final body = <String, dynamic>{
        'source': 'CORTEX_TRAJECTORY_SOURCE_CASCADE_CLIENT',
        'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_CASCADE',
        if (selModel?.modelEnum != null) 'requestedModel': selModel!.modelEnum,
        if (!isCloud && ws != null && ws.isNotEmpty) 'workspaceUris': [ws],
        if (proj != null &&
            proj.id.isNotEmpty &&
            proj.id != 'outside-of-project' &&
            proj.isCloud == isCloud)
          'projectEnvConfig': {'projectId': proj.id},
        if (isCloud) ...{
          'backend': 'BACKEND_TYPE_REMOTE_AICODE',
          if (selectedCapsule != null)
            'cloudOptions': {
              'environmentType': 'ENVIRONMENT_TYPE_CAPSULE',
              'capsuleId': selectedCapsule.capsuleId,
            },
        },
      };
      final resp = await rpc('StartCascade', body);
      if (_session.disposed ||
          context != _session.serverContext ||
          account != _state.conversationAccountRevision) {
        return null;
      }
      final id = resp['cascadeId']?.toString();
      if (id != null && id.isNotEmpty) {
        if (isCloud) {
          final now = DateTime.now();
          _state.sessionCloudConversations[id] = ConversationSummary(
            cascadeId: id,
            trajectoryId: id,
            title: 'Cloud Conversation',
            lastModifiedTime: now,
            createdTime: now,
            isCloud: true,
          );
          unawaited(
            rpc('WarmUpEnvironment', {'cascadeId': id}).catchError((Object e) {
              _reportCaught('WARMUP_ENV', e, null, 'DEBUG');
              return const <String, dynamic>{};
            }),
          );
        }
        await refreshConversations();
        if (_session.disposed ||
            context != _session.serverContext ||
            account != _state.conversationAccountRevision) {
          return null;
        }
        if (_state.activeSelectionRevision == selection) {
          unawaited(selectConversation(id));
        }
      }
      return id;
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          account != _state.conversationAccountRevision) {
        return null;
      }
      _session.lastError = e.toString();
      _notify({});
      return null;
    }
  }

  Future<void> sendMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) => _queue.sendMessage(
    text,
    attachments: attachments,
    forceImmediate: forceImmediate,
  );

  Future<bool> revertToStep(
    int stepIndex, {
    bool conversationOnly = false,
  }) async {
    final id = _state.currentActiveCascadeId;
    if (id == null || !_session.serverStatus.isRunning || stepIndex < 0) {
      return false;
    }
    final context = _session.serverContext;
    final selection = _state.activeSelectionRevision;
    try {
      await rpc('RevertToCascadeStep', {
        'cascadeId': id,
        'stepIndex': stepIndex,
        'conversationOnly': conversationOnly,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeSelectionRevision != selection) {
        return false;
      }
      final reloads = <Future<void>>[selectConversation(id)];
      if (_state.currentSplitCascadeId == id) {
        reloads.add(
          openSplitConversation(
            id,
            isSideQuestion: _state.currentSplitIsSideQuestion,
          ),
        );
      }
      await Future.wait(reloads);
      return !_session.disposed &&
          context == _session.serverContext &&
          _state.activeSelectionRevision == selection + 1;
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeSelectionRevision != selection) {
        return false;
      }
      _session.lastError = e.toString();
      _notify({});
      return false;
    }
  }

  Future<void> sendFeedback(String messageId, {required bool positive}) async {
    if (messageId.isEmpty || !_session.serverStatus.isRunning) return;
    try {
      await rpc('RecordChatFeedback', {
        'messageId': messageId,
        'feedback': positive
            ? 'CHAT_FEEDBACK_TYPE_ACCEPT'
            : 'CHAT_FEEDBACK_TYPE_REJECT',
      });
    } catch (e) {
      _reportCaught('CHAT_FEEDBACK', e);
    }
  }

  Future<void> updateConversationAnnotations(
    String cascadeId, {
    String? title,
    bool? pinned,
    bool? starred,
    bool? archived,
  }) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await rpc('UpdateConversationAnnotations', {
        'cascadeId': cascadeId,
        'mergeAnnotations': true,
        'annotations': {
          'title': ?title,
          'pinned': ?pinned,
          'starred': ?starred,
          'archived': ?archived,
        },
      });
      if (_session.disposed || context != _session.serverContext) return;
      await refreshConversations();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> submitAskQuestion(
    int stepIndex,
    List<Map<String, dynamic>> responses, {
    bool cancelled = false,
    String? cascadeId,
  }) async {
    await respondToInteraction(
      cascadeId: cascadeId,
      stepIndex: stepIndex,
      interactionPayload: {
        'askQuestion': {'responses': responses, 'cancelled': cancelled},
      },
    );
  }

  Future<void> cancelActiveCascade() async {
    final id = _state.currentActiveCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await rpc('CancelCascadeInvocation', {'cascadeId': id});
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> deleteConversation(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final account = _state.conversationAccountRevision;
    try {
      await rpc('DeleteCascadeTrajectory', {'cascadeId': cascadeId});
      if (_session.disposed ||
          context != _session.serverContext ||
          account != _state.conversationAccountRevision) {
        return;
      }
      _state.streamedSummaries.remove(cascadeId);
      _state.sessionCloudConversations.remove(cascadeId);
      _queue.messageQueues.remove(cascadeId);
      _queue.knownSteps.remove(cascadeId);
      _queue.agentStateEpochs.remove(cascadeId);
      _state.conversationRunStates.remove(cascadeId);
      clearDraft(cascadeId);
      clearDraft(cascadeId, split: true);
      _state.currentSideQuestions.removeWhere((q) => q.cascadeId == cascadeId);
      _state.currentConversations = _state.currentConversations
          .where((c) => c.cascadeId != cascadeId)
          .toList();
      if (_state.currentSplitCascadeId == cascadeId) closeSplitConversation();
      if (_state.currentActiveCascadeId == cascadeId) {
        startNewDraft(preserveDraft: true);
      }
      _notify({ChangeSlice.sidebar, ChangeSlice.conversation});
      await refreshConversations();
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          account != _state.conversationAccountRevision) {
        return;
      }
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> forkActiveConversation() async {
    final id = _state.currentActiveCascadeId;
    if (id == null) return;
    await forkConversation(id);
  }

  Future<void> forkConversation(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final selection = _state.activeSelectionRevision;
    final account = _state.conversationAccountRevision;
    try {
      final resp = await rpc('ForkConversation', {'cascadeId': cascadeId});
      final newId =
          resp['cascadeId']?.toString() ?? resp['newCascadeId']?.toString();
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.conversationAccountRevision != account) {
        return;
      }
      await refreshConversations();
      if (!_session.disposed &&
          context == _session.serverContext &&
          _state.activeSelectionRevision == selection &&
          newId != null &&
          newId.isNotEmpty) {
        await selectConversation(newId);
      }
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.conversationAccountRevision != account) {
        return;
      }
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<String?> exportActiveMarkdown() async {
    final id = _state.currentActiveCascadeId;
    if (id == null) return null;
    return exportConversationMarkdown(id);
  }

  Future<String?> exportConversationMarkdown(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await rpc('ConvertTrajectoryToMarkdown', {
        'cascadeId': cascadeId,
      });
      if (_session.disposed || context != _session.serverContext) return null;
      return resp['markdown']?.toString();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return null;
      _session.lastError = e.toString();
      _notify({});
      return null;
    }
  }

  Future<void> respondToInteraction({
    required int stepIndex,
    required Map<String, dynamic> interactionPayload,
    String? cascadeId,
  }) async {
    final id = cascadeId ?? _state.currentActiveCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await rpc('HandleCascadeUserInteraction', {
        'cascadeId': id,
        'interaction': {
          'trajectoryId': id,
          'stepIndex': stepIndex,
          ...interactionPayload,
        },
      });
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  @override
  Future<void> refreshActiveDiffs() async {
    final id = _state.currentActiveCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final request = ++_state.diffRequest;
      final resp = await rpc('GetTrajectoryFileDiffs', {'conversationId': id});
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.currentActiveCascadeId != id ||
          request != _state.diffRequest) {
        return;
      }
      final raw = resp['diffs'] as List<dynamic>? ?? const [];
      _state.currentActiveDiffs = raw
          .whereType<Map<String, dynamic>>()
          .map(FileDiffItem.fromJson)
          .where((d) => !d.isNoop)
          .toList();
      _notify({ChangeSlice.workspace});
    } catch (e) {
      _reportCaught('DIFFS', e);
    }
  }

  bool beginQueuedMessageEdit(QueuedChatMessage message) =>
      _queue.beginQueuedMessageEdit(message);

  void finishQueuedMessageEdit(QueuedChatMessage message, String? newText) =>
      _queue.finishQueuedMessageEdit(message, newText);

  /// Launches a new independent AgyClient window, optionally opening [workspaceUri].
  Future<void> openNewWindow({String? workspaceUri}) =>
      _desktop.openNewWindow(workspaceUri: workspaceUri);

  bool get gitWorkingTreeBusy => _workspace.gitWorkingTreeBusy;

  Future<bool> revertFileDiff(FileDiffItem diff, {String? patched}) =>
      _review.revertFileDiff(diff, patched: patched);

  @visibleForTesting
  static void commitReviewChangeSync(
    String uri,
    List<String> roots,
    List<int> expected,
    ({File? pin, File? staged}) change,
  ) => ReviewService.commitReviewChangeSync(uri, roots, expected, change);

  Future<void> refreshWorkspaces() => _workspace.refreshWorkspaces();

  Future<void> refreshSlashCommands() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final cmds = await rpc('GetSlashCommands');
      if (_session.disposed || context != _session.serverContext) return;
      _slashCommands = PluginController.rpcItems(
        cmds['commands'],
        SlashCommandItem.fromJson,
      ).where((command) => command.name.length > 1).toList();
    } catch (e) {
      _reportCaught('SLASH_COMMANDS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    _notify({ChangeSlice.mainConversation});
  }

  Future<void> openWorkspace(String fsPathOrUri) =>
      _workspace.openWorkspace(fsPathOrUri);

  Future<void> loadDirectory(String dirUri) => _workspace.loadDirectory(dirUri);

  Future<void> openFile(String fileUri, {bool recordHistory = true}) =>
      _workspace.openFile(fileUri, recordHistory: recordHistory);

  void updateOpenedFileContent(String next) =>
      _workspace.updateOpenedFileContent(next);

  Future<void> saveOpenedFile() => _workspace.saveOpenedFile();

  void keepOpenedFileEditsAfterComparison(
    String uri,
    ({List<int>? disk, String target, bool remote}) comparison,
  ) => _workspace.keepOpenedFileEditsAfterComparison(uri, comparison);

  Future<void> searchFilesInWorkspace(String query) =>
      _workspace.searchFilesInWorkspace(query);

  bool isCurrentVcsSnapshot(VcsState snapshot) =>
      _workspace.isCurrentVcsSnapshot(snapshot);

  Future<bool> gitStage(String path, {VcsState? snapshot}) =>
      _git.gitStage(path, snapshot: snapshot);

  Future<bool> gitUnstage(String path, {VcsState? snapshot}) =>
      _git.gitUnstage(path, snapshot: snapshot);

  Future<({bool ok, String output})> gitStageResult(
    String path, {
    VcsState? snapshot,
  }) => _git.gitStageResult(path, snapshot: snapshot);

  Future<({bool ok, String output})> gitUnstageResult(
    String path, {
    VcsState? snapshot,
  }) => _git.gitUnstageResult(path, snapshot: snapshot);

  Future<bool> gitCommit(String message) => _git.gitCommit(message);

  Future<String?> generateCommitMessage() => _git.generateCommitMessage();

  Future<({bool ok, String output})> gitFetch() => _git.gitFetch();

  Future<({bool ok, String output})> gitPull() => _git.gitPull();

  Future<({bool ok, String output})> gitPush() => _git.gitPush();

  Future<List<({String name, bool isCurrent})>> gitListBranches() =>
      _git.gitListBranches();

  Future<({bool ok, String output})> gitCheckoutBranch(String name) =>
      _git.gitCheckoutBranch(name);

  Future<({bool ok, String output})> gitCreateBranch(String name) =>
      _git.gitCreateBranch(name);

  Future<({bool ok, String output})> gitDeleteBranch(String name) =>
      _git.gitDeleteBranch(name);

  Future<({bool ok, String output})> gitDiscardFile(
    String relPath, {
    VcsState? snapshot,
    Future<bool> Function()? confirmDelete,
    @visibleForTesting FutureOr<void> Function()? debugBeforeIndexCheck,
  }) => _git.gitDiscardFile(
    relPath,
    snapshot: snapshot,
    confirmDelete: confirmDelete,
    debugBeforeIndexCheck: debugBeforeIndexCheck,
  );

  Future<String> gitShowHeadFile(String relPath) =>
      _git.gitShowHeadFile(relPath);

  Future<Uint8List?> gitShowHeadBytes(String relPath) =>
      _git.gitShowHeadBytes(relPath);

  Future<({List<int>? original, List<int>? modified})?> gitChangeDiff(
    VcsState snapshot,
    VcsChangeItem change,
  ) => _git.gitChangeDiff(snapshot, change);

  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) => _git.gitLog(limit: limit);

  Future<({bool ok, String output})> gitStashPush([String message = '']) =>
      _git.gitStashPush(message);

  Future<({bool ok, String output})> gitStashPop() => _git.gitStashPop();

  Future<List<String>> gitStashList() => _git.gitStashList();

  Future<void> refreshTerminals() => _terminal.refreshTerminals();

  Future<void> createTerminal() => _terminal.createTerminal();

  void selectTerminal(String terminalId) =>
      _terminal.selectTerminal(terminalId);

  Future<void> sendTerminalInput(String terminalId, String input) =>
      _terminal.sendTerminalInput(terminalId, input);

  bool canSendTerminalInput(String terminalId) =>
      _terminal.canSendTerminalInput(terminalId);

  Future<void> closeTerminal(String terminalId) =>
      _terminal.closeTerminal(terminalId);

  Future<void> refreshMcpServers() => _plugin.refreshMcpServers();

  Future<void> reloadMcpServers() => _plugin.reloadMcpServers();

  Future<void> startMcpOAuthSignIn(McpServerItem server) =>
      _plugin.startMcpOAuthSignIn(server);

  Future<void> toggleMcpServer(String serverName, bool enable) =>
      _plugin.toggleMcpServer(serverName, enable);

  Future<void> refreshCustomizations() => _plugin.refreshCustomizations();

  void _watchPlugins() => _plugin.watchPlugins();

  Future<void> refreshPlugins() => _plugin.refreshPlugins();

  Future<void> refreshTriggersAndSidecars() =>
      _plugin.refreshTriggersAndSidecars();

  Future<bool> togglePluginEnabled(PluginItem plugin, bool enabled) =>
      _plugin.togglePluginEnabled(plugin, enabled);

  Future<bool> savePluginMcpVariables(
    PluginItem plugin,
    String serverName,
    Map<String, String> variables, {
    String? liveServerName,
  }) => _plugin.savePluginMcpVariables(
    plugin,
    serverName,
    variables,
    liveServerName: liveServerName,
  );

  Future<bool> uninstallPlugin(PluginItem plugin) =>
      _plugin.uninstallPlugin(plugin);

  Future<PluginItem?> fetchPluginDetails(String pluginId) =>
      _plugin.fetchPluginDetails(pluginId);

  Future<void> refreshPluginUpdates() => _plugin.refreshPluginUpdates();

  Future<void> dismissPluginUpdates(List<String> ids) =>
      _plugin.dismissPluginUpdates(ids);

  Future<void> loadMarketplace({
    String query = '',
    String groupId = '',
    String sort = 'MARKETPLACE_SORT_MOST_INSTALLED',
    bool force = false,
  }) => _plugin.loadMarketplace(
    query: query,
    groupId: groupId,
    sort: sort,
    force: force,
  );

  Future<({MarketplaceItem? item, PluginItem? previewPlugin})>
  lookupMarketplaceCustomization(
    String catalogId, {
    bool includePreview = false,
  }) => _plugin.lookupMarketplaceCustomization(
    catalogId,
    includePreview: includePreview,
  );

  Future<bool> installMarketplaceCustomization(
    String catalogId, {
    String? bundleId,
    bool isUpgrade = false,
  }) => _plugin.installMarketplaceCustomization(
    catalogId,
    bundleId: bundleId,
    isUpgrade: isUpgrade,
  );

  Future<List<PluginAuthProviderInfo>> refreshPluginAuthProviders(
    String pluginName,
  ) => _plugin.refreshPluginAuthProviders(pluginName);

  Future<String?> startPluginAuthSignIn({
    required String plugin,
    required String provider,
    String? accountId,
    bool addAccount = false,
  }) => _plugin.startPluginAuthSignIn(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
    addAccount: addAccount,
  );

  Future<bool> signInPluginAuthWithSecret({
    required String plugin,
    required String provider,
    required String secret,
    String? accountId,
    bool addAccount = false,
  }) => _plugin.signInPluginAuthWithSecret(
    plugin: plugin,
    provider: provider,
    secret: secret,
    accountId: accountId,
    addAccount: addAccount,
  );

  Future<bool> signOutPluginAuthProvider({
    required String plugin,
    required String provider,
    required String accountId,
  }) => _plugin.signOutPluginAuthProvider(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
  );

  Future<bool> setDefaultPluginAuthAccount({
    required String plugin,
    required String provider,
    required String accountId,
  }) => _plugin.setDefaultPluginAuthAccount(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
  );

  Future<bool> setPluginAuthAccountLabel({
    required String plugin,
    required String provider,
    required String accountId,
    required String label,
  }) => _plugin.setPluginAuthAccountLabel(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
    label: label,
  );

  Future<List<PluginPermissionGrantInfo>> refreshPluginPermissionGrants(
    String pluginName,
  ) => _plugin.refreshPluginPermissionGrants(pluginName);

  Future<bool> revokePluginPermissionGrant(PluginPermissionGrantInfo grant) =>
      _plugin.revokePluginPermissionGrant(grant);

  Future<bool> manageSidecar(String sidecarId, String action) =>
      _plugin.manageSidecar(sidecarId, action);

  Future<String> fetchSidecarLogs(String sidecarId, {int tailLines = 200}) =>
      _plugin.fetchSidecarLogs(sidecarId, tailLines: tailLines);

  Future<({String html, String mimeType, String metaJson})?>
  fetchMcpAppResource(String serverName, String uri) =>
      _plugin.fetchMcpAppResource(serverName, uri);

  Future<Map<String, dynamic>?> launchMcpApp(
    String serverName,
    String toolName, {
    String argumentsJson = '{}',
    String? cascadeId,
  }) => _plugin.launchMcpApp(
    serverName,
    toolName,
    argumentsJson: argumentsJson,
    cascadeId: cascadeId,
  );

  Future<Map<String, dynamic>?> callMcpAppTool(
    String serverName,
    String toolName,
    String argumentsJson, {
    String? appResourceUri,
    String? cascadeId,
  }) => _plugin.callMcpAppTool(
    serverName,
    toolName,
    argumentsJson,
    appResourceUri: appResourceUri,
    cascadeId: cascadeId,
  );

  PluginItem? findPluginByKey(String key) => _plugin.findPluginByKey(key);

  PluginItem? installedPluginForCatalogId(String catalogId) =>
      _plugin.installedPluginForCatalogId(catalogId);

  MarketplacePluginUpdateInfo? pluginUpdateFor(PluginItem plugin) =>
      _plugin.pluginUpdateFor(plugin);

  PluginItem? findPluginForMcpServer(String serverName) =>
      _plugin.findPluginForMcpServer(serverName);

  PluginThemeInfo? get activePluginTheme => _plugin.activePluginTheme;

  Future<void> setActivePluginTheme(String? themeId) =>
      _plugin.setActivePluginTheme(themeId);

  Future<void> openExternalPluginUrl(String url) =>
      _plugin.openExternalPluginUrl(url);

  Future<void> refreshCloudEnvironments() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final resp = await rpc(
        'ListEnvironments',
        {'backend': 'BACKEND_TYPE_REMOTE_AICODE'},
        kLanguageServerService,
        const Duration(seconds: 10),
      );
      if (_session.disposed || context != _session.serverContext) return;
      final list = (resp['environments'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(CloudEnvironmentInfo.fromJson)
          .where((e) => e.capsuleId.isNotEmpty)
          .toList();
      _session.cloudEnvironments = list;
      _cloudUnavailableReason = list.isEmpty
          ? 'No active Cloud sandbox (Capsule) environments returned for this account.'
          : null;
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.cloudEnvironments = const [];
      final msg = e.toString().toLowerCase();
      if (msg.contains('unimplemented')) {
        _cloudUnavailableReason = 'Cloud sandboxes are not supported by standalone local language_server (local backend only).';
      } else {
        _cloudUnavailableReason = 'Cloud environments unavailable: $e';
      }
    }
    _notify({ChangeSlice.server});
  }

  Future<void> refreshServerSettings() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    unawaited(loadGeminiUserSettings());
    try {
      final ps = await rpc('GetPermissionSettings');
      if (_session.disposed || context != _session.serverContext) return;
      _permissionSettingsRaw = ps;
      final gp = _permissionSettingsRaw['globalPreset']?.toString() ?? '';
      if (gp.isNotEmpty && gp != 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
        _globalPermissionPreset = gp;
      }
    } catch (e) {
      _reportCaught('PERMISSIONS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    try {
      final rc = await rpc(
        'GetRemoteControlInfo',
        const {},
        kLanguageServerService,
        const Duration(seconds: 8),
      );
      if (_session.disposed || context != _session.serverContext) return;
      _remoteControlInfo = RemoteControlInfo.fromJson(rc);
    } catch (e) {
      _reportCaught('REMOTE_CONTROL', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    unawaited(refreshCloudEnvironments());
    _notify({ChangeSlice.settings});
  }

  void _handleStreamMessage(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    _applySplitEvent(streamId, payload, slices);

    _applyMainEvent(streamId, payload, slices);

    _applySummaries(streamId, payload, slices);

    _workspace.applyVcsEvent(streamId, payload, slices);

    _plugin.applyPluginEvent(streamId, payload, slices);

    _terminal.applyTerminalEvent(streamId, payload, slices);
  }

  void _mergeStreamedSummariesIntoState(Set<String> removedIds) {
    final byId = <String, ConversationSummary>{
      for (final c in _state.currentConversations)
        if (!removedIds.contains(c.cascadeId)) c.cascadeId: c,
    };
    for (final entry in _state.streamedSummaries.entries) {
      final prev = byId[entry.key];
      final next = entry.value;
      if (prev != null &&
          prev.workspaceName.isNotEmpty &&
          next.workspaceName.isEmpty) {
        byId[entry.key] = ConversationSummary(
          cascadeId: next.cascadeId,
          trajectoryId: next.trajectoryId,
          title: next.title != 'New Conversation' ? next.title : prev.title,
          snippet: next.snippet.isNotEmpty ? next.snippet : prev.snippet,
          workspaceName: prev.workspaceName,
          stepCount: next.stepCount,
          status: next.status,
          lastModifiedTime: next.lastModifiedTime ?? prev.lastModifiedTime,
          createdTime: next.createdTime ?? prev.createdTime,
          workspaceUris: next.workspaceUris.isNotEmpty
              ? next.workspaceUris
              : prev.workspaceUris,
          notFullyIdle: next.notFullyIdle,
          waitingStepCount: next.waitingStepCount,
          backgroundTaskCount: next.backgroundTaskCount,
          hasRunningSubagents: next.hasRunningSubagents,
          pinned: next.pinned,
          starred: next.starred,
          archived: next.archived,
          isCloud: next.isCloud || prev.isCloud,
          projectId: next.projectId.isNotEmpty
              ? next.projectId
              : prev.projectId,
        );
      } else {
        byId[entry.key] = next;
      }
    }

    // Re-link newly arrived cloud/local conversations into existing projects by projectId.
    if (_state.currentProjects.isNotEmpty) {
      final updatedProjects = <ProjectItem>[];
      for (final proj in _state.currentProjects) {
        final matched = [
          for (final id in proj.conversationIds)
            if (!removedIds.contains(id)) id,
        ];
        for (final conv in byId.values) {
          if (conv.projectId.isNotEmpty &&
              conv.projectId == proj.id &&
              !matched.contains(conv.cascadeId)) {
            matched.add(conv.cascadeId);
          }
        }
        matched.sort((a, b) {
          final ta = byId[a]?.lastModifiedTime ?? DateTime(1970);
          final tb = byId[b]?.lastModifiedTime ?? DateTime(1970);
          return tb.compareTo(ta);
        });
        updatedProjects.add(
          ProjectItem(
            id: proj.id,
            name: proj.name,
            conversationIds: matched,
            workspaceUris: proj.workspaceUris,
            archived: proj.archived,
            isCloud: proj.isCloud,
            updatedAt: matched.isNotEmpty
                ? (byId[matched.first]?.lastModifiedTime ?? proj.updatedAt)
                : proj.updatedAt,
          ),
        );
      }
      _state.currentProjects = updatedProjects;
    }

    _state.currentConversations = byId.values.toList()
      ..sort((a, b) {
        final ta = a.lastModifiedTime ?? a.createdTime ?? DateTime(1970);
        final tb = b.lastModifiedTime ?? b.createdTime ?? DateTime(1970);
        return tb.compareTo(ta);
      });
  }

  void _clearPendingRpcs(String reason, {String? workerId}) {
    _pendingRpcs.removeWhere((requestId, pending) {
      final owner = pending.owner;
      final matches = workerId == null
          ? owner.serverContext != null
          : owner.serverContext == null && owner.profileId == workerId;
      if (!_session.disposed && !matches) return false;
      pending.timer.cancel();
      _cancelBackendRpc(requestId);
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(StateError(reason));
      }
      return true;
    });
  }

  @override
  void dispose() {
    if (_session.disposed) return;
    _session.disposed = true;
    if (identical(_trayOwner, this)) {
      _trayChannel.setMethodCallHandler(null);
      _trayOwner = null;
    }
    if (_backend.supportsEventWakeup) _backend.setEventWakeup(null);
    _clearWatches();
    _pollTimer?.cancel();
    _heartbeatTimer?.cancel();
    _plugin.cancelAuthPollTimers();
    for (final stop in _settings.stopSettingsWatches) {
      stop();
    }
    _settings.stopSettingsWatches.clear();
    _followupTimer?.cancel();
    _account.modelsRetryTimer?.cancel();
    _cloudSyncTimer?.cancel();
    _quota.cancelQuotaRefreshTimer();
    if (_ownsAppUpdater) {
      _appUpdater.dispose();
    } else {
      _appUpdater.pauseAutoChecks();
    }
    _desktop.noticeTimer?.cancel();
    _workers.quotaProbeWorkers.clear();
    for (final waiter in _workers.poolWorkerReadyWaiters.values) {
      if (!waiter.isCompleted) {
        waiter.complete(const ServerStatus(state: 'stopped'));
      }
    }
    _workers.poolWorkerReadyWaiters.clear();
    _drafts.dispose();
    _shellChanges.dispose();
    _trayMode.dispose();
    cacheEvictionSignal.dispose();
    for (final notifier in _sliceChanges.values) {
      notifier.dispose();
    }
    _clearPendingRpcs('Controller disposed');
    _customStreamListeners.clear();
    harness.dispose();
    unregisterDiagLogSink(_diagSink);
    _backend.shutdown();
    super.dispose();
  }

  void _applySplitEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == 'agent_state_split') {
      final update = payload['update'] as Map<String, dynamic>?;
      final splitId = _state.currentSplitCascadeId;
      if (update == null || splitId == null) return;
      final cid = update['conversationId']?.toString();
      if (cid != null && cid != splitId) return;
      final previousRun = _state.stateFor(splitId);
      final mainUpd = update['mainTrajectoryUpdate'] as Map<String, dynamic>?;
      final runStatus = (mainUpd?['status'] ?? update['status'])?.toString();
      final fullyIdle = mainUpd?['fullyIdle'] ?? update['fullyIdle'];
      final stepsUpd = mainUpd?['stepsUpdate'] as Map<String, dynamic>?;
      var newUserStep = false;
      var waitingStep = false;
      if (stepsUpd != null) {
        final indices = stepsUpd['indices'] as List<dynamic>? ?? const [];
        final steps = stepsUpd['steps'] as List<dynamic>? ?? const [];
        for (var i = 0; i < steps.length; i++) {
          final stepMap = steps[i];
          if (stepMap is! Map<String, dynamic>) continue;
          final stepIdx = i < indices.length ? (indices[i] as num).toInt() : i;
          final previousStep = _state.currentSplitSteps[stepIdx];
          if (previousStep != null && jsonEquals(previousStep.raw, stepMap)) {
            waitingStep |= previousStep.waitingForInteraction;
            continue;
          }
          var step = ChatStep.fromJson(stepIdx, stepMap);
          final alreadyKnownUser =
              _queue.knownSteps[splitId]?.userInputs[stepIdx] ==
              step.text.trim();
          if (step.kind == ChatStepKind.userInput &&
              _state.currentSplitSteps[stepIdx]?.kind !=
                  ChatStepKind.userInput) {
            if (!alreadyKnownUser) newUserStep = true;
            step = _queue.confirmUserStep(step, split: true);
          }
          _state.currentSplitSteps[stepIdx] = step;
          _state.invalidateSteps(split: true);
          _queue.recordKnownStepUpdate(splitId, stepIdx, step);
          waitingStep |= step.waitingForInteraction;
        }
      }
      final state = ConversationState.runState(
        runStatus,
        fullyIdle,
        waitingStep: waitingStep,
      );
      if (state != null) _queue.bumpAgentStateEpoch(splitId);
      if (_state.currentActiveCascadeId != splitId &&
          (state != null || newUserStep)) {
        if (state != null) _state.conversationRunStates[splitId] = state;
        _queue.updateQueueReadiness(
          splitId,
          ready: state?.idle == true,
          turnObserved:
              newUserStep ||
              state?.idle == false ||
              _queue.hasObservedPendingTurn(
                splitId,
                _state.currentSplitSteps.values,
              ),
        );
      }
      slices.add(ChangeSlice.splitConversation);
      if (previousRun != _state.stateFor(splitId)) {
        slices.add(ChangeSlice.sidebar);
      }
      return;
    }
  }

  void _applyMainEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == 'agent_state') {
      final update = payload['update'] as Map<String, dynamic>?;
      if (update == null) return;
      final cid = update['conversationId']?.toString();
      final activeId = _state.currentActiveCascadeId;
      if (activeId == null || (cid != null && cid != activeId)) {
        return;
      }
      final previousRun = _state.stateFor(activeId);
      final hadPendingTurns =
          _queue.messageQueues[activeId]?.pendingTurns.isNotEmpty == true;
      final mainUpd = update['mainTrajectoryUpdate'] as Map<String, dynamic>?;
      final fullyIdle = mainUpd?['fullyIdle'] ?? update['fullyIdle'];
      final runStatus = (mainUpd?['status'] ?? update['status'])?.toString();
      final nextOpenElsewhere = ConversationState.parseOpenElsewhereUpdate(
        update,
        current: _state.currentActiveOpenElsewhere,
      );
      if (nextOpenElsewhere != _state.currentActiveOpenElsewhere) {
        _state.currentActiveOpenElsewhere = nextOpenElsewhere;
        if (!nextOpenElsewhere) {
          _state.openElsewhereDismissed = false;
        }
      }
      if (update['contextWindowUsage'] is Map<String, dynamic>) {
        _state.currentActiveContextUsage = ContextUsage.fromJson(
          update['contextWindowUsage'] as Map<String, dynamic>,
        );
      }
      if (update['executionStatus'] is Map<String, dynamic>) {
        final es = update['executionStatus'] as Map<String, dynamic>;
        final initText = es['initialization']?.toString().trim() ?? '';
        if (initText.isNotEmpty) {
          _state.currentActiveExecutionStatus = initText;
        } else if (es['modelRequest'] != null) {
          _state.currentActiveExecutionStatus = 'Generating response…';
        } else if (es['toolExecution'] != null) {
          _state.currentActiveExecutionStatus = 'Running tool…';
        } else {
          _state.currentActiveExecutionStatus = '';
        }
      } else if (_state.activeFullyIdle) {
        _state.currentActiveExecutionStatus = '';
      }

      var newUserStep = false;
      var waitingStep = false;
      if (mainUpd != null) {
        final stepsUpd = mainUpd['stepsUpdate'] as Map<String, dynamic>?;
        if (stepsUpd != null) {
          final indices = (stepsUpd['indices'] as List<dynamic>? ?? const [])
              .map((e) => (e as num).toInt())
              .toList();
          final steps = stepsUpd['steps'] as List<dynamic>? ?? const [];
          for (var i = 0; i < steps.length; i++) {
            final stepMap = steps[i];
            if (stepMap is Map<String, dynamic>) {
              final stepIdx = i < indices.length ? indices[i] : i;
              final previousStep = _state.currentActiveSteps[stepIdx];
              if (previousStep != null &&
                  jsonEquals(previousStep.raw, stepMap)) {
                waitingStep |= previousStep.waitingForInteraction;
                continue;
              }
              var parsedStep = ChatStep.fromJson(stepIdx, stepMap);
              final alreadyKnownUser =
                  _queue.knownSteps[activeId]?.userInputs[stepIdx] ==
                  parsedStep.text.trim();
              if (parsedStep.kind == ChatStepKind.userInput &&
                  _state.currentActiveSteps[stepIdx]?.kind !=
                      ChatStepKind.userInput) {
                if (!alreadyKnownUser) newUserStep = true;
                parsedStep = _queue.confirmUserStep(parsedStep);
              }
              _state.currentActiveSteps[stepIdx] = parsedStep;
              _state.invalidateSteps(split: false);
              _queue.recordKnownStepUpdate(activeId, stepIdx, parsedStep);
              waitingStep |= parsedStep.waitingForInteraction;
              if (_state.currentLoadingConversation) {
                _state.currentLoadingConversation = false;
              }
              if (_state.currentActiveExecutionStatus.toLowerCase().contains(
                    'resuming',
                  ) &&
                  parsedStep.kind != ChatStepKind.userInput) {
                _state.currentActiveExecutionStatus = '';
              }
              if (parsedStep.waitingForInteraction &&
                  stepIdx > _state.lastWaitingStepIndex) {
                _state.lastWaitingStepIndex = stepIdx;
                _desktop.triggerNotification(
                  isPermission: true,
                  message: 'Agent is waiting for your confirmation',
                );
              }
            }
          }
        }
        final genUpd =
            mainUpd['generatorMetadatasUpdate'] as Map<String, dynamic>?;
        if (genUpd != null && genUpd['generatorMetadatas'] is List) {
          _ingestGeneratorMetadatas(
            genUpd['generatorMetadatas'] as List<dynamic>,
          );
        }
      }

      final diffsUpd =
          update['trajectoryFileDiffsUpdate'] as Map<String, dynamic>?;
      if (_state.currentActiveCascadeId != null &&
          diffsUpd != null &&
          diffsUpd['diffs'] is List) {
        _state.diffRequest++;
        _state.currentActiveDiffs = (diffsUpd['diffs'] as List<dynamic>)
            .whereType<Map<String, dynamic>>()
            .map(FileDiffItem.fromJson)
            .where((d) => !d.isNoop)
            .toList();
      }
      final state = ConversationState.runState(
        runStatus,
        fullyIdle,
        waitingStep: waitingStep,
      );
      if (state != null) {
        _queue.bumpAgentStateEpoch(activeId);
        final wasBusy =
            !_state.activeFullyIdle ||
            _queue.messageQueues[activeId]?.pendingTurns.isNotEmpty == true;
        _state.conversationRunStates[activeId] = state;
        if (state.idle) {
          _state.currentActiveExecutionStatus = '';
          if (wasBusy &&
              !(_queue.messageQueues[activeId]?.pendingTurns.isNotEmpty ==
                  true)) {
            unawaited(refreshConversations());
            _desktop.triggerNotification(
              isPermission: false,
              message: 'Agent completed response',
            );
          }
        }
      }
      if (state != null || newUserStep) {
        _queue.updateQueueReadiness(
          activeId,
          ready: state?.idle == true,
          turnObserved:
              newUserStep ||
              state?.idle == false ||
              _queue.hasObservedPendingTurn(
                activeId,
                _state.currentActiveSteps.values,
              ),
        );
      }
      slices.add(ChangeSlice.mainConversation);
      final runChanged = previousRun != _state.stateFor(activeId);
      if (runChanged) slices.add(ChangeSlice.sidebar);
      if (activeId == _state.currentSplitCascadeId &&
          (runChanged ||
              hadPendingTurns !=
                  (_queue.messageQueues[activeId]?.pendingTurns.isNotEmpty ==
                      true))) {
        slices.add(ChangeSlice.splitConversation);
      }
      return;
    }
  }

  void _applySummaries(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == 'summaries_local' || streamId == 'summaries_cloud') {
      final isCloudStream = streamId == 'summaries_cloud';
      final updates = payload['updates'];
      final deletes = payload['deletes'] as List<dynamic>? ?? const [];
      final previousActive = activeConversationSummary;
      final previousListedActive = _state.listedSummary(
        _state.currentActiveCascadeId,
      );
      final previousSplit = _state.splitSummaryState;
      final removedIds = <String>{};
      var changed = false;

      if (updates is Map<String, dynamic>) {
        updates.forEach((id, val) {
          if (val is Map<String, dynamic>) {
            final parsed = ConversationSummary.fromMapEntry(id, val);
            if (isCloudStream || parsed.isCloud) {
              if (_state.sessionCloudConversations.remove(id) != null &&
                  id == _state.currentActiveCascadeId) {
                slices.add(ChangeSlice.mainConversation);
              }
            }
            if (id != _state.currentActiveCascadeId &&
                id != _state.currentSplitCascadeId) {
              final notIdle = val['notFullyIdle'];
              final state = ConversationState.runState(
                val.containsKey('status') ? parsed.status : null,
                notIdle is bool ? !notIdle : null,
              );
              if (state != null) _state.conversationRunStates[id] = state;
              final queue = _queue.messageQueues[id];
              final newStep = queue != null && queue.pendingTurns.isNotEmpty
                  ? _queue.hasObservedSummaryStepCount(id, parsed.stepCount)
                  : parsed.stepCount > (_state.summaryFor(id)?.stepCount ?? 0);
              if (state != null || newStep) {
                _queue.updateQueueReadiness(
                  id,
                  ready: state?.idle == true,
                  turnObserved: state?.idle == false || newStep,
                );
              }
            }
            if (parsed.isHiddenFromSidebar) {
              if (_state.streamedSummaries.remove(id) != null ||
                  _state.listedSummary(id) != null) {
                removedIds.add(id);
              }
              return;
            }
            final next = isCloudStream && !parsed.isCloud
                ? ConversationSummary(
                    cascadeId: parsed.cascadeId,
                    trajectoryId: parsed.trajectoryId,
                    title: parsed.title,
                    snippet: parsed.snippet,
                    workspaceName: parsed.workspaceName,
                    stepCount: parsed.stepCount,
                    status: parsed.status,
                    lastModifiedTime: parsed.lastModifiedTime,
                    createdTime: parsed.createdTime,
                    workspaceUris: parsed.workspaceUris,
                    notFullyIdle: parsed.notFullyIdle,
                    waitingStepCount: parsed.waitingStepCount,
                    backgroundTaskCount: parsed.backgroundTaskCount,
                    hasRunningSubagents: parsed.hasRunningSubagents,
                    pinned: parsed.pinned,
                    starred: parsed.starred,
                    archived: parsed.archived,
                    isCloud: true,
                    projectId: parsed.projectId,
                  )
                : parsed;
            if (!sameSummary(_state.streamedSummaries[id], next)) {
              _state.streamedSummaries[id] = next;
              changed = true;
            }
          }
        });
      }

      for (final d in deletes) {
        final id = d.toString();
        if (_state.streamedSummaries.remove(id) != null ||
            _state.listedSummary(id) != null) {
          removedIds.add(id);
        }
        if (_state.sessionCloudConversations.remove(id) != null &&
            id == _state.currentActiveCascadeId) {
          slices.add(ChangeSlice.mainConversation);
        }
      }

      if (changed || removedIds.isNotEmpty) {
        final previousConversations = _state.currentConversations;
        final previousProjects = _state.currentProjects;
        _mergeStreamedSummariesIntoState(removedIds);
        final sidebarChanged =
            previousConversations.length !=
                _state.currentConversations.length ||
            Iterable<int>.generate(_state.currentConversations.length).any(
              (i) => !sameSidebarSummary(
                previousConversations[i],
                _state.currentConversations[i],
              ),
            ) ||
            Iterable<int>.generate(_state.currentProjects.length).any(
              (i) =>
                  previousProjects[i].updatedAt !=
                      _state.currentProjects[i].updatedAt ||
                  !listEquals(
                    previousProjects[i].conversationIds,
                    _state.currentProjects[i].conversationIds,
                  ),
            );
        if (sidebarChanged) slices.add(ChangeSlice.sidebar);
        slices.add(ChangeSlice.conversation);
        slices.addAll(
          _state.summaryPaneChanges(
            previousActive,
            previousListedActive,
            previousSplit,
          ),
        );
      }
      return;
    }
  }

  void _completeRpc(CoreEvent ev) {
    final rid = ev.raw['requestId']?.toString() ?? '';
    final pending = _pendingRpcs.remove(rid);
    if (pending != null) {
      pending.timer.cancel();
      final completer = pending.completer;
      if (!completer.isCompleted) {
        final owner = pending.owner;
        if (owner.serverContext != null &&
            (owner.serverContext != _session.serverContext ||
                owner.profileId != _primaryProfileId)) {
          completer.completeError(StateError('Server changed during RPC'));
        } else if (ev.raw['ok'] == true) {
          final data = ev.raw['data'];
          completer.complete(
            data is Map<String, dynamic>
                ? data
                : <String, dynamic>{'value': data},
          );
        } else {
          completer.completeError(
            StateError(ev.raw['error']?.toString() ?? 'RPC failed'),
          );
        }
      }
    }
  }

  void _resetConversationState() {
    _state.currentProjects = const [];
    _state.conversationRefreshRequest++;
    _state.projectSelectionRequest++;
    _state.currentConversations = const [];
    _state.streamedSummaries.clear();
    _state.sessionCloudConversations.clear();
    _state.conversationAccountRevision++;
    _state.activeSelectionRevision++;
    _state.optimisticSplitStep = null;
    _state.currentSplitSelectedModel = null;
    _queue.knownSteps.clear();
    _queue.agentStateEpochs.clear();
    _drafts.currentNewDraftRevision++;
    _state.currentActiveCascadeId = null;
    _state.conversationRunStates.clear();
    _state.currentLoadingConversation = false;
    _state.currentBusy = false;
    _state.currentSideQuestions.clear();
    closeSplitConversation(notify: false);
    _state.currentActiveOpenElsewhere = false;
    _state.openElsewhereDismissed = false;
    _state.currentActiveSteps.clear();
    _state.invalidateSteps(split: false);
    _state.optimisticUserStep = null;
    _state.stepTokenUsage.clear();
    _state.genCallUsage.clear();
    _state.diffRequest++;
    _state.currentActiveDiffs = const [];
    _state.currentActiveContextUsage = null;
    _state.currentActiveExecutionStatus = '';
    _state.lastWaitingStepIndex = -1;
  }

  void _cancelWorkerQuota(String id) => _quota.cancelWorkerQuota(id);
}
