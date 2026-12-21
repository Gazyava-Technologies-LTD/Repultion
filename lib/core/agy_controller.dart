import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import 'account_harness.dart';
import 'agy_ffi.dart';
import 'app_updater.dart';
import 'diag_reporter.dart';
import 'git_discard.dart';
import 'models.dart';
import 'update_checker.dart';

import 'session.dart';
import 'controllers/terminal.dart';

enum FilePreviewKind { text, markdown, notebook, image, binary }

const Set<String> _kImageExtensions = {
  '.png',
  '.jpg',
  '.jpeg',
  '.webp',
  '.gif',
  '.bmp',
};

const Set<String> _kBinaryExtensions = {
  '.pdf',
  '.docx',
  '.doc',
  '.xlsx',
  '.xls',
  '.pptx',
  '.ppt',
  '.zip',
  '.7z',
  '.rar',
  '.tar',
  '.gz',
  '.bz2',
  '.xz',
  '.exe',
  '.dll',
  '.so',
  '.dylib',
  '.msi',
  '.apk',
  '.ipa',
  '.mp4',
  '.mkv',
  '.avi',
  '.mov',
  '.webm',
  '.mp3',
  '.wav',
  '.flac',
  '.ogg',
  '.sqlite',
  '.db',
  '.pb',
  '.bin',
  '.wasm',
  '.ico',
  '.ttf',
  '.otf',
  '.woff',
  '.woff2',
};

typedef QuotaKey = ({String id, String email});

bool _sameSidebarSummary(ConversationSummary? a, ConversationSummary? b) =>
    identical(a, b) ||
    (a != null &&
        b != null &&
        a.cascadeId == b.cascadeId &&
        a.title == b.title &&
        a.lastModifiedTime == b.lastModifiedTime &&
        a.createdTime == b.createdTime &&
        a.isRunning == b.isRunning &&
        a.isWaitingForUser == b.isWaitingForUser &&
        a.pinned == b.pinned &&
        a.starred == b.starred &&
        a.archived == b.archived &&
        a.isCloud == b.isCloud &&
        a.workspaceName == b.workspaceName &&
        a.projectId == b.projectId &&
        a.backgroundTaskCount == b.backgroundTaskCount &&
        a.hasRunningSubagents == b.hasRunningSubagents &&
        listEquals(a.workspaceUris, b.workspaceUris));

bool _sameSummary(ConversationSummary? a, ConversationSummary? b) =>
    identical(a, b) ||
    (a != null &&
        b != null &&
        _sameSidebarSummary(a, b) &&
        a.trajectoryId == b.trajectoryId &&
        a.snippet == b.snippet &&
        a.stepCount == b.stepCount &&
        a.status == b.status &&
        a.notFullyIdle == b.notFullyIdle &&
        a.waitingStepCount == b.waitingStepCount);

class QueuedChatMessage {
  QueuedChatMessage._(
    this._cascadeId,
    this._text,
    this.attachments,
    this._request,
  );

  final String _cascadeId;
  String _text;
  final List<PendingAttachment> attachments;
  final Map<String, dynamic> _request;
  bool _sending = false;
  bool _editing = false;
  String? _error;
  PendingTurn? _unconfirmedTurn;

  String get text => _text;
  bool get sending => _sending;
  bool get editing => _editing;
  String? get error => _error;
}

typedef AttachmentIdentity = ({String mimeType, String data});

class PendingTurn {
  PendingTurn({
    required this.text,
    required this.attachments,
    required this.baselineMatchingUserInputs,
    required this.baselineSummaryStepCount,
    required this.createdAgentStateEpoch,
  });

  final String text;
  final List<AttachmentIdentity> attachments;
  final int baselineMatchingUserInputs;
  final int baselineSummaryStepCount;
  final int createdAgentStateEpoch;

  bool matchesStep(ChatStep step) => _matchesStep(step, text, attachments);

  static bool _matchesStep(
    ChatStep step,
    String text,
    List<AttachmentIdentity> attachments,
  ) =>
      step.kind == ChatStepKind.userInput &&
      step.text.trim() == text &&
      (text.isNotEmpty || attachments.isNotEmpty) &&
      listEquals(_stepAttachments(step), attachments);

  static List<AttachmentIdentity>? _stepAttachments(ChatStep step) {
    // Displayed steps can contain media copied from the optimistic message.
    final input = step.raw['userInput'];
    if (input is! Map) return null;
    final items = input['items'];
    if (items is List &&
        items.any(
          (item) => item is! Map || item.keys.any((key) => key != 'text'),
        )) {
      return null;
    }
    final media = <AttachmentIdentity>[];
    for (final fields in [input, step.raw]) {
      for (final key in ['media', 'images', 'attachments']) {
        final list = fields[key];
        if (list == null) continue;
        if (list is! List) return null;
        for (final item in list) {
          if (item is! Map) return null;
          final data = item['inlineData'] ?? item['base64Data'] ?? item['data'];
          final mime = item['mimeType'] ?? 'image/png';
          if (data is! String || data.isEmpty || mime is! String) return null;
          media.add((mimeType: mime.toLowerCase(), data: data));
        }
      }
    }
    return media;
  }

  bool isObservedInSteps(Iterable<ChatStep> steps) =>
      steps.where(matchesStep).length > baselineMatchingUserInputs;
}

class _KnownStepSnapshot {
  int stepCount = 0;
  final Map<int, String> userInputs = {};
}

class _ConversationMessageQueue {
  final List<QueuedChatMessage> messages = [];
  bool ready = false;
  final Set<PendingTurn> pendingTurns = {};
  bool readyBeforeSend = false;
  int inFlight = 0;
}

class ChatDraftTarget {
  const ChatDraftTarget._(
    this._cascadeId,
    this._key,
    this._revision,
    this._accountRevision,
  );

  final String? _cascadeId;
  final (String profileId, String name) _key;
  final int _revision;
  final int _accountRevision;
}

final RegExp _kControlCharRe = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _kSafeWslDistroRe = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

/// Validates an external [Uri] before launching via `url_launcher` or OS handlers.
bool isSafeExternalUri(Uri uri, {bool allowMailto = false}) {
  final raw = uri.toString();
  if (raw.isEmpty || _kControlCharRe.hasMatch(raw)) {
    return false;
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'http' || scheme == 'https') {
    return uri.hasAuthority &&
        uri.host.trim().isNotEmpty &&
        !RegExp(r'\s').hasMatch(uri.host);
  }
  if (allowMailto && scheme == 'mailto') {
    return !uri.hasAuthority &&
        uri.path.trim().isNotEmpty &&
        !RegExp(r'\s').hasMatch(uri.path);
  }
  return false;
}

@visibleForTesting
Future<bool> Function(Uri uri)? debugExternalUriLauncher;

Future<bool> launchSafeExternalUri(
  Uri uri, {
  bool allowMailto = false,
  Future<bool> Function(Uri uri)? launcher,
}) async {
  if (!isSafeExternalUri(uri, allowMailto: allowMailto)) {
    return false;
  }
  try {
    final fn = launcher ?? debugExternalUriLauncher;
    if (fn != null) {
      return await fn(uri);
    }
    return await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}

@visibleForTesting
({String executable, List<String> arguments})? buildExternalUrlFallbackCommand(
  Uri uri, {
  bool? isWindows,
  bool? isMacOS,
}) {
  if (!isSafeExternalUri(uri)) return null;
  final normalized = uri.toString();
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  if (win) {
    return (
      executable: 'rundll32.exe',
      arguments: ['url.dll,FileProtocolHandler', normalized],
    );
  }
  if (mac) {
    return (executable: 'open', arguments: ['--', normalized]);
  }
  return (executable: 'xdg-open', arguments: [normalized]);
}

({String executable, List<String> arguments})? buildExternalFileOpenCommand(
  String rawPath, {
  bool? isWindows,
  bool? isMacOS,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || _kControlCharRe.hasMatch(trimmed)) {
    return null;
  }
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  final pathCtx = win ? p.windows : p.posix;
  final absPath = pathCtx.isAbsolute(trimmed)
      ? pathCtx.normalize(trimmed)
      : pathCtx.normalize(pathCtx.absolute(trimmed));
  if (absPath.isEmpty || absPath.startsWith('-')) {
    return null;
  }
  if (win) {
    return (executable: 'explorer.exe', arguments: [absPath]);
  }
  if (mac) {
    return (executable: 'open', arguments: ['--', absPath]);
  }
  return (executable: 'xdg-open', arguments: [absPath]);
}

({String executable, List<String> arguments})? buildRevealInFileManagerCommand(
  String rawPath, {
  bool isDirectory = false,
  bool? isWindows,
  bool? isMacOS,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || _kControlCharRe.hasMatch(trimmed)) {
    return null;
  }
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  final pathCtx = win ? p.windows : p.posix;
  final absPath = pathCtx.isAbsolute(trimmed)
      ? pathCtx.normalize(trimmed)
      : pathCtx.normalize(pathCtx.absolute(trimmed));
  if (absPath.isEmpty || absPath.startsWith('-')) {
    return null;
  }
  if (win) {
    return (
      executable: 'explorer.exe',
      arguments: [if (isDirectory) absPath else '/select,$absPath'],
    );
  }
  if (mac) {
    return (
      executable: 'open',
      arguments: [if (!isDirectory) '-R', '--', absPath],
    );
  }
  return (
    executable: 'xdg-open',
    arguments: [isDirectory ? absPath : pathCtx.dirname(absPath)],
  );
}

@visibleForTesting
bool isSafeWslDistroName(String distro) {
  if (distro.isEmpty || distro.contains('..')) return false;
  return _kSafeWslDistroRe.hasMatch(distro);
}

@visibleForTesting
({String executable, List<String> arguments})? buildWslTerminalCommand(
  String distro, {
  bool useWindowsTerminal = true,
}) {
  if (!isSafeWslDistroName(distro)) return null;
  if (useWindowsTerminal) {
    return (executable: 'wt.exe', arguments: ['wsl.exe', '-d', distro]);
  }
  return (
    executable: 'cmd.exe',
    arguments: ['/c', 'start', '', 'wsl.exe', '-d', distro],
  );
}

class AgyController extends ChangeNotifier {
  late final TerminalController _terminal = TerminalController(
    session: _session,
    rpc: rpc,
    notify: _notify,
    reportCaught: _reportCaught,
    backend: _backend,
    readActiveCascadeId: () => _activeCascadeId,
    callCanSendTerminalInput: canSendTerminalInput,
  );

  late final ServerSession _session = ServerSession();

  static const Duration quotaAutoRefreshInterval = Duration(minutes: 5);

  static const int _quotaProbeConcurrency = 2;

  static const Duration _quotaProbeStartTimeout = Duration(seconds: 25);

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
              _clientSettingsFile(_initializedDataDir).parent,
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
    _cancelQuotaRefreshTimer();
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

  static Future<void> _geminiSettingsWrite = Future.value();

  ({Map<String, dynamic> after, Set<String> edited, Completer<void> done})?
  _queuedGeminiSettings;

  ({ClientSettings next, Completer<bool> done, bool notify})?
  _queuedClientSettings;

  bool _writingClientSettings = false;

  int _backendSwitchRequest = 0;

  Timer? _pollTimer;

  bool _pollInFlight = false;

  bool _pollQueued = false;

  Timer? _heartbeatTimer;

  bool _heartbeatReady = false;

  String _lastBreadcrumb = 'init';

  Timer? _followupTimer;

  Timer? _modelsRetryTimer;

  int _modelsRetryAttempts = 0;

  final _watches = <String, void Function()>{};

  final _streamGenerations = <String, int>{};

  int _nextStreamGeneration = 0;

  final _reconnectTimers = <String, Timer>{};

  final _retryDelays = <String, int>{};

  Timer? _cloudSyncTimer;

  Timer? _quotaRefreshTimer;

  DateTime? _lastQuotaRefreshAt;

  int _activeQuotaRefreshCount = 0;

  Future<void>? _activeSleepingProbe;

  final Set<String> _quotaProbeWorkers = <String>{};

  final Map<String, Completer<ServerStatus>> _poolWorkerReadyWaiters = {};

  ({int context, int selection})? _activeSync;

  final _stopSettingsWatches = <void Function()>[];

  @visibleForTesting
  Stream<FileSystemEvent> Function(Directory)? debugSettingsWatcher;

  @visibleForTesting
  Future<ClientSettings> Function(ClientSettings, ClientSettings)?
  debugPersistClientSettings;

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

  final Map<String, ({ServerStatus status, String? email})> _poolWorkers = {};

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

  int _profileSwitchRequest = 0;

  final List<String> _logs = [];

  AuthStatus _authStatus = const AuthStatus();

  bool _authChecked = false;

  String? _loginUrl;

  bool _loginInProgress = false;

  int _loginAttempt = 0;

  String? _autoLoginProfileId;

  String? _loginReturnProfileId;

  List<ModelOption> _models = const [];

  List<ModelModeOption> _modelModes = const [];

  final _draftProjects = <String, ProjectItem>{};

  ProjectItem? get _draftProject => _draftProjects[activeAccount.id];

  set _draftProject(ProjectItem? project) {
    final id = activeAccount.id;
    if (project == null) {
      _draftProjects.remove(id);
    } else {
      _draftProjects[id] = project;
    }
  }

  String _globalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';

  String? _localPermissionPreset;

  Map<String, dynamic> _quotaRaw = const {};

  List<QuotaSummaryGroup> _quotaGroups = const [];

  final Map<QuotaKey, ({AccountQuotaSnapshot snapshot, bool retry})>
  _accountQuotas = {};

  final Map<QuotaKey, ({Object token, bool forced})> _quotaRequests = {};

  Map<String, dynamic> _permissionSettingsRaw = const {};

  GeminiUserSettings _geminiUserSettings = const GeminiUserSettings();

  RemoteControlInfo _remoteControlInfo = const RemoteControlInfo();

  String? _cloudUnavailableReason;

  List<String> _wslDistros = const [];

  BackendUpdateStatus _backendUpdateStatus = const BackendUpdateStatus();

  bool _backendUpdateBannerDismissed = false;

  bool _checkingBackendUpdates = false;

  int _backendUpdateRequest = 0;

  String? _switchingBackendPath;

  bool _applyingBackendUpdate = false;

  String? _installingBackendVersion;

  String _backendInstallStage = '';

  double? _backendInstallProgress;

  String _alphaGateState = 'unknown';

  bool _alphaGateCanRestore = false;

  String? _inAppNotice;

  Timer? _noticeTimer;

  int _lastWaitingStepIndex = -1;

  List<ProjectItem> _projects = const [];

  int _conversationRefreshRequest = 0;

  int _projectSelectionRequest = 0;

  List<ConversationSummary> _conversations = const [];

  final Map<String, ConversationSummary> _streamedSummaries = {};

  final Map<String, ConversationSummary> _sessionCloudConversations = {};

  String? _activeCascadeId;

  String? _splitCascadeId;

  bool _splitIsSideQuestion = false;

  int _splitSelectionRevision = 0;

  int _activeSelectionRevision = 0;

  int _conversationAccountRevision = 0;

  final Set<(String, String)> _startingConversations = {};

  ChatStep? _optimisticSplitStep;

  ModelOption? _splitSelectedModel;

  final List<({String cascadeId, String title})> _sideQuestions = [];

  final SplayTreeMap<int, ChatStep> _splitSteps = SplayTreeMap<int, ChatStep>();

  bool _loadingConversation = false;

  final _profileMessageQueues =
      <String, Map<String, _ConversationMessageQueue>>{};

  Map<String, _ConversationMessageQueue> get _messageQueues =>
      _profileMessageQueues.putIfAbsent(activeAccount.id, () => {});

  final Map<String, _KnownStepSnapshot> _knownSteps = {};

  final Map<String, int> _agentStateEpochs = {};

  final SplayTreeMap<int, ChatStep> _activeSteps =
      SplayTreeMap<int, ChatStep>();

  ChatStep? _optimisticUserStep;

  List<ChatStep>? _activeStepsCache;

  List<ChatStep>? _splitStepsCache;

  ({List<ChatStep> source, List<ChatStep> visible, bool showTools})?
  _activeVisibleStepsCache;

  ({List<ChatStep> source, List<ChatStep> visible})? _splitVisibleStepsCache;

  List<ProjectItem>? _visibleProjectsCache;

  final Map<int, StepTokenUsage> _stepTokenUsage = {};

  final Map<String, ({int maxStep, StepTokenUsage usage})> _genCallUsage = {};

  final Map<(String, String), String> _draftTexts = {};

  final Map<(String, String), List<PendingAttachment>> _draftAttachments = {};

  final Map<(String, String), int> _draftRevisions = {};

  final ChangeNotifier _draftChanges = ChangeNotifier();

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

  int _newDraftRevision = 0;

  final Map<String, ({String status, bool idle})> _conversationRunStates = {};

  bool _activeOpenElsewhere = false;

  bool _openElsewhereDismissed = false;

  ContextUsage? _activeContextUsage;

  String _activeExecutionStatus = '';

  List<FileDiffItem> _activeDiffs = const [];

  int _diffRequest = 0;

  List<SlashCommandItem> _slashCommands = const [];

  List<String> _trackedWorkspaces = const [];

  String? _currentDirUri;

  List<WorkspaceEntry> _dirEntries = const [];

  int _directoryRequest = 0;

  int _workspaceGeneration = 0;

  final _gitRoots = <String, String>{};

  String? _vcsStreamId;

  String? _vcsWorkspaceUri;

  String? _openedFileUri;

  String _openedFileContent = '';

  List<int>? _openedFileBase;

  String? _openedFileTarget;

  bool _openedFileRemote = false;

  final _fileEdits =
      <
        String,
        ({
          int revision,
          String text,
          List<int>? base,
          String? target,
          bool remote,
        })
      >{};

  final _fileConflicts =
      <String, ({List<int>? disk, String target, bool remote})>{};

  static const _maxTextPreviewBytes = 2 * 1024 * 1024;

  static const _maxImagePreviewBytes = 16 * 1024 * 1024;

  final _savingFiles = <String>{};

  final _savingTargets = <String>{};

  bool _gitWorkingTreeBusy = false;

  int _gitWorkingTreeOp = 0;

  @visibleForTesting
  Future<({bool ok, String output})> Function(List<String> args, String repo)?
  debugGitRunner;

  @visibleForTesting
  Future<ProcessResult> Function(String workspace)? debugGitRootRunner;

  int _workingTreeRevision = 0;

  int _fileRevision = 0;

  int _openRequest = 0;

  String? _lastOpenKey;

  FilePreviewKind _openedFileKind = FilePreviewKind.text;

  int? _openedFileSizeBytes;

  int? _openedFileHighlightStart;

  int? _openedFileHighlightEnd;

  final List<String> _fileNavHistory = [];

  int _fileNavIndex = -1;

  List<String> _searchResults = const [];

  int _fileSearchRequestId = 0;

  VcsState _vcsState = const VcsState();

  List<McpServerItem> _mcpServers = const [];

  List<CustomizationItem> _skills = const [];

  List<CustomizationItem> _rules = const [];

  List<CustomizationItem> _workflows = const [];

  CustomizationTokenBase _customizationTokenBase =
      const CustomizationTokenBase();

  List<PluginItem> _plugins = const [];

  List<Map<String, dynamic>> _triggers = const [];

  List<Map<String, dynamic>> _sidecars = const [];

  List<SidecarStatusItem> _sidecarItems = const [];

  List<MarketplaceFeaturedCard> _marketplaceFeaturedCards = const [];

  List<MarketplaceItem> _marketplaceItems = const [];

  List<MarketplaceShelfGroup> _marketplaceShelves = const [];

  List<MarketplaceBundleInfo> _marketplaceBundles = const [];

  bool _marketplaceLoading = false;

  String? _marketplaceError;

  int _marketplaceRequestSeq = 0;

  ({String query, String groupId, String sort})? _marketplaceRequest;

  int _pluginRefreshSeq = 0;

  int _sidecarRefreshSeq = 0;

  int _pluginUpdatesRequestSeq = 0;

  List<MarketplacePluginUpdateInfo> _pluginUpdates = const [];

  final Set<String> _installingCatalogIds = {};

  final LinkedHashMap<
    String,
    ({MarketplaceItem? item, PluginItem? previewPlugin})
  >
  _marketplaceItemCache = LinkedHashMap();

  final Map<String, List<PluginAuthProviderInfo>> _pluginAuthProviders = {};

  final Map<String, List<PluginPermissionGrantInfo>> _pluginPermissionGrants =
      {};

  final Map<String, int> _authProviderSeq = {};

  final Map<String, int> _permissionGrantSeq = {};

  final Map<String, Timer> _authPollTimers = {};

  bool _busy = false;

  bool get isNativeLoaded => _backend.isNativeLoaded;

  String? get nativeLoadError => _backend.loadError;

  ServerStatus get serverStatus => _session.serverStatus;

  ClientSettings get settings => _session.settings;

  String? get discoveredBinaryPath => _session.discoveredBinaryPath;

  List<String> get logs => List.unmodifiable(_logs);

  AuthStatus get authStatus => _authStatus;

  bool get authChecked => _authChecked;

  String? get loginUrl => _loginUrl;

  bool get loginInProgress => _loginInProgress;

  List<AccountProfile> get accounts {
    AccountProfile? defaultProfile;
    final rawIsolated = <AccountProfile>[];
    final seenIds = <String>{};

    for (final a in _session.settings.accounts) {
      if (a.id == 'default' || !a.isolated) {
        defaultProfile ??= AccountProfile(
          id: 'default',
          appDataDir: 'antigravity',
          email: a.email,
          userName: a.userName,
          planName: a.planName,
          isPro: a.isPro,
          label: a.label.isNotEmpty ? a.label : 'Default',
          isolated: false,
        );
      } else if (a.isolated && seenIds.add(a.id)) {
        rawIsolated.add(a);
      }
    }

    defaultProfile ??= AccountProfile(
      id: 'default',
      appDataDir: 'antigravity',
      email: _session.settings.activeAccountId == 'default'
          ? _authStatus.userEmail
          : '',
      userName: _session.settings.activeAccountId == 'default'
          ? _authStatus.userName
          : '',
      planName: _session.settings.activeAccountId == 'default'
          ? _authStatus.planName
          : '',
      isPro: _session.settings.activeAccountId == 'default'
          ? _authStatus.isPro
          : false,
      label: 'Default',
      isolated: false,
    );

    // Deduplicate isolated profiles by email (preferring default or active profile)
    // and drop stale empty non-active isolated profiles.
    final seenEmails = <String>{};
    if (defaultProfile.email.trim().isNotEmpty) {
      seenEmails.add(defaultProfile.email.trim().toLowerCase());
    }

    final isolatedProfiles = <AccountProfile>[];
    for (final a in rawIsolated) {
      final emailKey = a.email.trim().toLowerCase();
      if (a.id == _session.settings.activeAccountId) {
        isolatedProfiles.add(a);
        if (emailKey.isNotEmpty) seenEmails.add(emailKey);
        continue;
      }
      if (emailKey.isEmpty || seenEmails.contains(emailKey)) {
        continue;
      }
      seenEmails.add(emailKey);
      isolatedProfiles.add(a);
    }

    return [defaultProfile, ...isolatedProfiles];
  }

  AccountProfile get activeAccount {
    final list = accounts;
    for (final a in list) {
      if (a.id == _session.settings.activeAccountId) return a;
    }
    return list.first;
  }

  List<AccountProfile> get sortedAccounts {
    final copy = List<AccountProfile>.from(accounts);
    final activeId = activeAccount.id;
    copy.sort((a, b) {
      if (a.isPro != b.isPro) return a.isPro ? -1 : 1;
      if (a.id == activeId) return -1;
      if (b.id == activeId) return 1;
      return a.displayTitle.toLowerCase().compareTo(
        b.displayTitle.toLowerCase(),
      );
    });
    return copy;
  }

  List<AccountProfile> get proAccounts =>
      accounts.where((a) => a.isPro).toList();

  List<ModelOption> get models => _models;

  List<ModelModeOption> get modelModes => _modelModes;

  String get plannerMode => _session.settings.plannerMode;

  String get executionMode => _session.settings.executionMode;

  bool get isCloudMode => _session.settings.executionMode == 'cloud';

  bool get isKnowledgeLayout =>
      _session.settings.interfaceLayout == 'knowledge';

  bool get cloudAvailable => true;

  List<CloudEnvironmentInfo> get cloudEnvironments =>
      _session.cloudEnvironments;

  String? get cloudUnavailableReason => _cloudUnavailableReason;

  GeminiUserSettings get geminiUserSettings => _geminiUserSettings;

  RemoteControlInfo get remoteControlInfo => _remoteControlInfo;

  List<String> get wslDistros => _wslDistros;

  BackendUpdateStatus get backendUpdateStatus => _backendUpdateStatus;

  bool get showBackendUpdateBanner =>
      _backendUpdateStatus.updateAvailable && !_backendUpdateBannerDismissed;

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

  String? get inAppNotice => _inAppNotice;

  ProjectItem? get draftProject => _draftProject;

  String get globalPermissionPreset => _globalPermissionPreset;

  String get effectivePermissionPreset =>
      _localPermissionPreset ?? _globalPermissionPreset;

  Map<String, dynamic> get quotaRaw => _quotaRaw;

  List<QuotaSummaryGroup> get quotaGroups => _quotaGroups;

  bool get refreshingQuota =>
      _quotaRequests.keys.any((key) => key.id == _session.serverProfileId);

  bool get refreshingAccountQuotas =>
      _activeQuotaRefreshCount > 0 || _quotaRequests.isNotEmpty;

  AccountQuotaSnapshot? quotaForAccount(AccountProfile account) =>
      _accountQuotas[(id: account.id, email: account.email)]?.snapshot;

  Map<String, dynamic> get userSettingsRaw => _geminiUserSettings.toJsonPatch();

  Map<String, dynamic> get permissionSettingsRaw => _permissionSettingsRaw;

  List<ProjectItem> get projects => _projects;

  List<ProjectItem> get visibleProjects => _visibleProjectsCache ??= _projects
      .where((p) => !p.isInternalProject)
      .toList(growable: false);

  List<ConversationSummary> get conversations => _conversations;

  String? get activeCascadeId => _activeCascadeId;

  String? get splitCascadeId => _splitCascadeId;

  bool get splitIsSideQuestion => _splitIsSideQuestion;

  bool get splitIsRunning {
    if (!_session.serverStatus.isRunning) return false;
    final id = _splitCascadeId;
    if (id == null) return false;
    final run = _stateFor(id);
    return _messageQueues[id]?.pendingTurns.isNotEmpty == true ||
        !run.idle ||
        (run.status.isEmpty &&
            _splitSteps.values.lastOrNull?.isRunning == true);
  }

  ModelOption? get splitSelectedModel =>
      _splitSelectedModel ?? selectedModelOption;

  List<({String cascadeId, String title})> get sideQuestions =>
      List.unmodifiable(_sideQuestions);

  List<ChatStep> get splitSteps => _splitStepsCache ??= List.unmodifiable([
    ..._splitSteps.values,
    ?_optimisticSplitStep,
  ]);

  List<ChatStep> get splitVisibleSteps {
    final steps = splitSteps;
    final cached = _splitVisibleStepsCache;
    if (cached != null && identical(cached.source, steps)) {
      return cached.visible;
    }
    final visible = List<ChatStep>.unmodifiable(
      steps.where((step) => !step.isInternalStep),
    );
    _splitVisibleStepsCache = (source: steps, visible: visible);
    return visible;
  }

  void selectSplitModel(ModelOption model) {
    _splitSelectedModel = model;
    _notify({ChangeSlice.splitConversation});
  }

  bool get loadingConversation => _loadingConversation;

  List<QueuedChatMessage> get queuedMessages => _messagesFor(_activeCascadeId);

  List<QueuedChatMessage> get splitQueuedMessages =>
      _messagesFor(_splitCascadeId);

  List<QueuedChatMessage> _messagesFor(String? id) =>
      List.unmodifiable(_messageQueues[id]?.messages ?? const []);

  bool get creatingConversation =>
      _activeCascadeId == null &&
      _startingConversations.contains(_draftKey(null));

  List<ChatStep> get activeSteps => _activeStepsCache ??= List.unmodifiable([
    ..._activeSteps.values,
    ?_optimisticUserStep,
  ]);

  List<ChatStep> get activeVisibleSteps {
    final steps = activeSteps;
    final showTools = settings.showToolSteps && !isKnowledgeLayout;
    final cached = _activeVisibleStepsCache;
    if (cached != null &&
        identical(cached.source, steps) &&
        cached.showTools == showTools) {
      return cached.visible;
    }
    final visible = List<ChatStep>.unmodifiable(
      steps.where(
        (step) =>
            !step.isInternalStep &&
            (showTools ||
                step.kind == ChatStepKind.userInput ||
                step.kind == ChatStepKind.plannerResponse ||
                step.kind == ChatStepKind.notifyUser ||
                step.kind == ChatStepKind.error ||
                step.waitingForInteraction),
      ),
    );
    _activeVisibleStepsCache = (
      source: steps,
      visible: visible,
      showTools: showTools,
    );
    return visible;
  }

  void _invalidateSteps({required bool split}) {
    if (split) {
      _splitStepsCache = null;
      _splitVisibleStepsCache = null;
    } else {
      _activeStepsCache = null;
      _activeVisibleStepsCache = null;
    }
  }

  Set<ChangeSlice> _conversationSlicesFor(String id) => {
    ChangeSlice.conversation,
    if (id == _activeCascadeId) ChangeSlice.mainConversation,
    if (id == _splitCascadeId) ChangeSlice.splitConversation,
  };

  @override
  void notifyListeners() => _notify(ChangeSlice.values.toSet());

  void _notify(Set<ChangeSlice> slices, {bool shellVisible = false}) {
    if (_session.disposed) return;
    if (slices.contains(ChangeSlice.mainConversation) ||
        slices.contains(ChangeSlice.splitConversation)) {
      slices.add(ChangeSlice.conversation);
    }
    if (slices.contains(ChangeSlice.sidebar)) _visibleProjectsCache = null;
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

  String get activeRunStatus => _stateFor(_activeCascadeId).status;

  bool get _activeFullyIdle => _stateFor(_activeCascadeId).idle;

  ConversationSummary? get activeConversationSummary {
    final id = _activeCascadeId;
    if (id == null) return null;
    return _summaryFor(id);
  }

  ConversationSummary? _listedSummary(String? id) => id == null
      ? null
      : _conversations.where((summary) => summary.cascadeId == id).firstOrNull;

  Set<ChangeSlice> _summaryPaneChanges(
    ConversationSummary? previousActive,
    ConversationSummary? previousListedActive,
    (String?, ({String status, bool idle})) previousSplit,
  ) => {
    if (!_sameSummary(previousActive, activeConversationSummary) ||
        !_sameSidebarSummary(
          previousListedActive,
          _listedSummary(_activeCascadeId),
        ))
      ChangeSlice.mainConversation,
    if (previousSplit != _splitSummaryState) ChangeSlice.splitConversation,
  };

  (String?, ({String status, bool idle})) get _splitSummaryState =>
      (_listedSummary(_splitCascadeId)?.title, _stateFor(_splitCascadeId));

  int get activeBackgroundTaskCount =>
      activeConversationSummary?.backgroundTaskCount ?? 0;

  bool get activeHasRunningSubagents =>
      activeConversationSummary?.hasRunningSubagents ?? false;

  bool get _activeWaitingForInteraction => activeRunStatus.contains('WAITING');

  /// True while the foreground turn is running or waiting for the user.
  bool get activeGenerating =>
      _session.serverStatus.isRunning &&
      (_messageQueues[_activeCascadeId]?.pendingTurns.isNotEmpty == true ||
          activeRunStatus.contains('RUNNING') ||
          _activeWaitingForInteraction ||
          (!_activeFullyIdle &&
              activeBackgroundTaskCount == 0 &&
              !activeHasRunningSubagents));

  /// True when the conversation is busy (generating, running background tasks, or subagents).
  bool get activeIsRunning =>
      _session.serverStatus.isRunning &&
      (_messageQueues[_activeCascadeId]?.pendingTurns.isNotEmpty == true ||
          !_activeFullyIdle ||
          activeRunStatus.contains('RUNNING') ||
          activeBackgroundTaskCount > 0 ||
          activeHasRunningSubagents);

  bool _isCloudConversation(String id) {
    if (_sessionCloudConversations.containsKey(id)) return true;
    final streamed = _streamedSummaries[id];
    if (streamed != null && streamed.isCloud) return true;
    final conv = _conversations.where((c) => c.cascadeId == id).firstOrNull;
    return conv?.isCloud == true;
  }

  bool get activeIsCloud {
    final id = _activeCascadeId;
    if (id == null) return isCloudMode;
    return _isCloudConversation(id);
  }

  bool get activeOpenElsewhere => _activeOpenElsewhere;

  bool get showOpenElsewhereBanner =>
      _activeOpenElsewhere && !_openElsewhereDismissed;

  ContextUsage? get activeContextUsage => _activeContextUsage;

  /// Resolves `AgentStateUpdate.open_elsewhere` (proto3 omits `false` booleans
  /// on full state updates that include `status`, while incremental step updates
  /// without `status` should preserve the last known value).
  static bool parseOpenElsewhereUpdate(
    Map<String, dynamic> update, {
    required bool current,
  }) {
    final raw = update['openElsewhere'] ?? update['open_elsewhere'];
    if (raw is bool) return raw;
    if (update['status'] != null) return false;
    return current;
  }

  StepTokenUsage? tokenUsageForStep(int stepIndex) =>
      _stepTokenUsage[stepIndex];

  /// Aggregates token usage across all LLM calls in the current turn
  /// (from the preceding `userInput` step up to [stepIndex] inclusive).
  StepTokenUsage? turnTokenUsageForStep(int stepIndex) {
    if (_genCallUsage.isEmpty) return _stepTokenUsage[stepIndex];

    var turnStart = -1;
    for (final entry in _activeSteps.entries) {
      if (entry.key < stepIndex &&
          entry.value.kind == ChatStepKind.userInput &&
          entry.key > turnStart) {
        turnStart = entry.key;
      }
    }

    StepTokenUsage? sum;
    for (final rec in _genCallUsage.values) {
      if (rec.maxStep > turnStart && rec.maxStep <= stepIndex) {
        sum = sum == null ? rec.usage : (sum + rec.usage);
      }
    }
    return sum ?? _stepTokenUsage[stepIndex];
  }

  bool get isInTray => _inTray;

  ValueListenable<bool> get trayMode => _trayMode;

  @visibleForTesting
  int get debugSessionCloudConversationCount =>
      _sessionCloudConversations.length;

  String? get logFilePath => _backend.getLogFilePath();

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
    _marketplaceItemCache.clear();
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
      _cancelQuotaRefreshTimer();
      _appUpdater.pauseAutoChecks();
      releaseInactiveCaches(includeLiveImages: true);
    } else {
      if (activeIsCloud && _activeCascadeId != null) {
        _ensureCloudSyncTimer(_activeCascadeId!);
      }
      final lastQuota = _lastQuotaRefreshAt;
      if (_canScheduleQuotaAutoRefresh &&
          !_quotaAutoRefreshBlocked &&
          lastQuota != null &&
          _quotaNow().difference(lastQuota) >= _quotaRefreshInterval) {
        unawaited(refreshAccountQuotas(force: true, probeSleeping: true));
      } else {
        _scheduleQuotaRefreshTimer();
      }
      if (_shouldRunAppAutoChecks) {
        _appUpdater.startAutoChecks();
        _appUpdater.onAppResumed();
      }
      final pending = Set<ChangeSlice>.of(_dirtyWhileInTray);
      _dirtyWhileInTray.clear();
      _notify(pending, shellVisible: true);
      if (pending.isNotEmpty && _activeCascadeId != null) {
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

  (String, String) _draftKey(String? cascadeId, {bool split = false}) {
    final profileId = activeAccount.id;
    if (cascadeId == null) return (profileId, 'new/${_draftProject?.id ?? ''}');
    return (profileId, split ? 'split/$cascadeId' : 'chat/$cascadeId');
  }

  int get newDraftRevision => _newDraftRevision;

  Listenable get draftChanges => _draftChanges;

  String getDraftText(String? cascadeId, {bool split = false}) =>
      _draftTexts[_draftKey(cascadeId, split: split)] ?? '';

  void setDraftText(String? cascadeId, String text, {bool split = false}) =>
      _writeDraftText(_draftKey(cascadeId, split: split), text);

  void _writeDraftText((String, String) key, String text) {
    if (_session.disposed || (_draftTexts[key] ?? '') == text) return;
    if (text.isEmpty) {
      _draftTexts.remove(key);
    } else {
      _draftTexts[key] = text;
    }
    _draftChanges.notifyListeners();
    _notify({
      key.$2.startsWith('split/')
          ? ChangeSlice.splitConversation
          : ChangeSlice.mainConversation,
    });
  }

  List<PendingAttachment> getDraftAttachments(String? cascadeId) =>
      List<PendingAttachment>.from(
        _draftAttachments[_draftKey(cascadeId)] ?? const [],
      );

  void setDraftAttachments(String? cascadeId, List<PendingAttachment> items) =>
      _writeDraftAttachments(_draftKey(cascadeId), items);

  void _writeDraftAttachments(
    (String, String) key,
    List<PendingAttachment> items,
  ) {
    if (_session.disposed ||
        listEquals(
          _draftAttachments[key] ?? const <PendingAttachment>[],
          items,
        )) {
      return;
    }
    if (items.isEmpty) {
      _draftAttachments.remove(key);
    } else {
      _draftAttachments[key] = List.of(items);
    }
    _draftChanges.notifyListeners();
    _notify({ChangeSlice.mainConversation});
  }

  void clearDraft(String? cascadeId, {bool split = false}) {
    if (_session.disposed) return;
    final key = _draftKey(cascadeId, split: split);
    _draftRevisions[key] = (_draftRevisions[key] ?? 0) + 1;
    final text = _draftTexts.remove(key);
    final attachments = split ? null : _draftAttachments.remove(key);
    if (text != null || attachments != null) {
      _draftChanges.notifyListeners();
      _notify({
        split ? ChangeSlice.splitConversation : ChangeSlice.mainConversation,
      });
    }
  }

  ChatDraftTarget captureChatDraft() {
    final id = activeCascadeId;
    final key = _draftKey(id);
    return ChatDraftTarget._(
      id,
      key,
      _draftRevisions[key] ?? 0,
      _conversationAccountRevision,
    );
  }

  bool _isCurrentDraft(ChatDraftTarget target) =>
      !_session.disposed &&
      _conversationAccountRevision == target._accountRevision &&
      (_draftRevisions[target._key] ?? 0) == target._revision;

  void addChatDraftAttachments(
    ChatDraftTarget target,
    List<PendingAttachment> items,
  ) {
    if (items.isEmpty || !_isCurrentDraft(target)) return;
    final combined = [...?_draftAttachments[target._key], ...items];
    if (target._key == _draftKey(target._cascadeId)) {
      setDraftAttachments(target._cascadeId, combined);
    } else {
      _writeDraftAttachments(target._key, combined);
    }
  }

  bool appendToChatDraft(String snippet, {ChatDraftTarget? target}) {
    final draft = target ?? captureChatDraft();
    if (snippet.isEmpty || !_isCurrentDraft(draft)) return false;
    final current = _draftTexts[draft._key] ?? '';
    final separator =
        current.isEmpty ||
            current.endsWith(' ') ||
            current.endsWith('\n') ||
            snippet.startsWith('\n')
        ? ''
        : '\n';
    _writeDraftText(draft._key, '$current$separator$snippet');
    return true;
  }

  String get activeExecutionStatus => _activeExecutionStatus;

  List<FileDiffItem> get activeDiffs => _activeDiffs;

  List<SlashCommandItem> get slashCommands => _slashCommands;

  List<String> get trackedWorkspaces => _trackedWorkspaces;

  String? get currentDirUri => _currentDirUri;

  List<WorkspaceEntry> get dirEntries => _dirEntries;

  int get workspaceGeneration => _workspaceGeneration;

  String? get openedFileUri => _openedFileUri;

  String get openedFileContent => _openedFileContent;

  bool isFileDirty(String uri) => _fileEdits.containsKey(_fileKey(uri));

  bool get openedFileDirty =>
      _openedFileUri != null && isFileDirty(_openedFileUri!);

  bool get savingOpenedFile =>
      _openedFileUri != null &&
      (_savingFiles.contains(_fileKey(_openedFileUri!)) ||
          _savingTargets.contains(_openedFileTarget));

  ({List<int>? disk, String target, bool remote})? get openedFileConflict {
    final uri = _openedFileUri;
    return uri == null ? null : _fileConflicts[_fileKey(uri)];
  }

  static String _fileKey(String uri) {
    final path = p.normalize(p.absolute(fileUriToPath(uri)));
    return Platform.isWindows ? path.toLowerCase() : path;
  }

  FilePreviewKind get openedFileKind => _openedFileKind;

  int? get openedFileSizeBytes => _openedFileSizeBytes;

  int? get openedFileHighlightStart => _openedFileHighlightStart;

  int? get openedFileHighlightEnd => _openedFileHighlightEnd;

  bool get canNavigateFileBack => _fileNavIndex > 0;

  bool get canNavigateFileForward =>
      _fileNavIndex >= 0 && _fileNavIndex + 1 < _fileNavHistory.length;

  Future<void> navigateFileBack() async {
    if (!canNavigateFileBack) return;
    _fileNavIndex--;
    await openFile(_fileNavHistory[_fileNavIndex], recordHistory: false);
  }

  Future<void> navigateFileForward() async {
    if (!canNavigateFileForward) return;
    _fileNavIndex++;
    await openFile(_fileNavHistory[_fileNavIndex], recordHistory: false);
  }

  /// Parses `#L123` or `#L123-L145` line fragments from a file URI/path.
  static ({String cleanUri, int? startLine, int? endLine})
  parseFileLineFragment(String rawUri) {
    final hashIdx = rawUri.indexOf('#');
    if (hashIdx < 0) {
      return (cleanUri: rawUri, startLine: null, endLine: null);
    }
    final clean = rawUri.substring(0, hashIdx);
    final frag = rawUri.substring(hashIdx + 1);
    final m = RegExp(
      r'^L?(\d+)(?:-L?(\d+))?$',
      caseSensitive: false,
    ).firstMatch(frag);
    if (m == null) {
      return (cleanUri: clean, startLine: null, endLine: null);
    }
    final start = int.tryParse(m.group(1)!);
    final end = m.group(2) != null ? int.tryParse(m.group(2)!) : start;
    return (cleanUri: clean, startLine: start, endLine: end);
  }

  static FilePreviewKind classifyFilePreviewKind(String pathOrUri) {
    final lower = pathOrUri.toLowerCase();
    final ext = p.extension(lower);
    if (_kImageExtensions.contains(ext)) return FilePreviewKind.image;
    if (ext == '.md' || ext == '.markdown' || ext == '.mdx') {
      return FilePreviewKind.markdown;
    }
    if (ext == '.ipynb') return FilePreviewKind.notebook;
    if (_kBinaryExtensions.contains(ext)) return FilePreviewKind.binary;
    return FilePreviewKind.text;
  }

  /// Heuristic binary detector matching git/VS Code: any NUL byte or
  /// excessive non-whitespace control bytes in the prefix indicates binary.
  static bool isLikelyBinaryBytes(List<int> sample) {
    if (sample.isEmpty) return false;
    var suspicious = 0;
    final len = sample.length > 4096 ? 4096 : sample.length;
    for (var i = 0; i < len; i++) {
      final b = sample[i];
      if (b == 0) return true;
      if (b < 7 || (b > 14 && b < 32 && b != 27)) {
        suspicious++;
      }
    }
    return suspicious / len > 0.15;
  }

  List<String> get searchResults => _searchResults;

  VcsState get vcsState => _vcsState;

  List<TerminalSession> get terminals => _terminal.terminals;

  String? get activeTerminalId => _terminal.activeTerminalId;

  TerminalSession? get activeTerminal => _terminal.activeTerminal;

  int get terminalGeneration => _terminal.terminalGeneration;

  String terminalDraft(String terminalId) =>
      _terminal.terminalDraft(terminalId);

  void setTerminalDraft(String terminalId, String text) =>
      _terminal.setTerminalDraft(terminalId, text);

  List<McpServerItem> get mcpServers => _mcpServers;

  List<McpServerItem> get mcpServersNeedingAuth =>
      _mcpServers.where((m) => m.needsAuth).toList();

  List<CustomizationItem> get skills => _skills;

  List<CustomizationItem> get rules => _rules;

  List<CustomizationItem> get workflows => _workflows;

  CustomizationTokenBase get customizationTokenBase => _customizationTokenBase;

  List<PluginItem> get plugins => _plugins;

  List<Map<String, dynamic>> get triggers => _triggers;

  List<Map<String, dynamic>> get sidecars => _sidecars;

  List<SidecarStatusItem> get sidecarItems => _sidecarItems;

  List<MarketplaceFeaturedCard> get marketplaceFeaturedCards =>
      _marketplaceFeaturedCards;

  List<MarketplaceItem> get marketplaceItems => _marketplaceItems;

  List<MarketplaceShelfGroup> get marketplaceShelves => _marketplaceShelves;

  List<MarketplaceBundleInfo> get marketplaceBundles => _marketplaceBundles;

  bool get marketplaceLoading => _marketplaceLoading;

  String? get marketplaceError => _marketplaceError;

  List<MarketplacePluginUpdateInfo> get pluginUpdates => _pluginUpdates;

  Set<String> get installingCatalogIds =>
      Set.unmodifiable(_installingCatalogIds);

  bool isInstallingCatalogId(String catalogId) =>
      _installingCatalogIds.contains(catalogId.trim().toLowerCase());

  List<PluginAuthProviderInfo> pluginAuthProvidersFor(String pluginName) =>
      _pluginAuthProviders[pluginName] ?? const [];

  List<PluginPermissionGrantInfo> pluginPermissionGrantsFor(
    String pluginName,
  ) => _pluginPermissionGrants[pluginName] ?? const [];

  String? get lastError => _session.lastError;

  bool get busy => _busy;

  ModelOption? get selectedModelOption {
    if (_models.isEmpty) return null;
    final sel = _session.settings.selectedModel;
    if (sel != null && sel.isNotEmpty) {
      for (final m in _models) {
        if (m.id == sel || m.label == sel) return m;
      }
    }
    for (final m in _models) {
      if (m.isRecommended && !m.disabled) return m;
    }
    return _models.firstWhere((m) => !m.disabled, orElse: () => _models.first);
  }

  Map<String, dynamic> readClipboardMediaSync() =>
      _backend.readClipboardMedia();

  void dismissBackendUpdateBanner() {
    _backendUpdateBannerDismissed = true;
    _notify({ChangeSlice.server});
  }

  Directory? get managedBackendsOverrideDir {
    final raw = _session.settings.managedBackendsDir?.trim() ?? '';
    return raw.isEmpty ? null : Directory(raw);
  }

  String get effectiveBackendsFolderPath =>
      managedBackendsOverrideDir?.path ?? managedBackendsRootDir().path;

  void _refreshLocalBackendsState() {
    final activePath = activeBackendBinaryPath;
    final installed = scanInstalledBackends(
      activeBinaryPath: activePath,
      discoveredBinaryPath: _session.discoveredBinaryPath,
      managedRootOverride: managedBackendsOverrideDir,
    );
    final currentVersion = _session.serverStatus.isError
        ? ''
        : detectInstalledAntigravityVersion(activePath);
    _applyLocalBackends(currentVersion, installed);
    refreshAlphaGateState();
  }

  void _applyLocalBackends(
    String currentVersion,
    List<InstalledBackendVersion> installed,
  ) {
    final latest = _backendUpdateStatus.latestVersion;
    final updateAvailable =
        currentVersion.isNotEmpty &&
        latest.isNotEmpty &&
        compareSemver(latest, currentVersion) > 0;
    _backendUpdateStatus = _backendUpdateStatus.copyWith(
      currentVersion: currentVersion,
      updateAvailable: updateAvailable,
      installedBackends: installed,
    );
  }

  void refreshAlphaGateState() {
    if (!_backend.isNativeLoaded) return;
    _applyAlphaGateState(_backend.getAlphaGateState());
  }

  void _applyAlphaGateState(Map<String, dynamic> info) {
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
    updateClientSettings(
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
        : activeBackendBinaryPath;
    try {
      final status = await checkAntigravityBackendUpdates(
        binaryPath: binaryPath,
        discoveredBinaryPath: _session.discoveredBinaryPath,
        managedRootOverride: managedBackendsOverrideDir,
      );
      if (_session.disposed || request != _backendUpdateRequest) return;
      _backendUpdateStatus = status;
      if (_backendUpdateStatus.updateAvailable) {
        _backendUpdateBannerDismissed = false;
      }
    } catch (e) {
      if (_session.disposed || request != _backendUpdateRequest) return;
      if (!silent) {
        final installed = scanInstalledBackends(
          activeBinaryPath: binaryPath,
          discoveredBinaryPath: _session.discoveredBinaryPath,
          managedRootOverride: managedBackendsOverrideDir,
        );
        _backendUpdateStatus = _backendUpdateStatus.copyWith(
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

  void _invalidateBackendUpdateCheck() {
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
      _switchingBackendPath = trimmed;
      startServer(binaryPath: trimmed);
    } else {
      _setInAppNotice('Updated language_server binary path.');
    }
    return true;
  }

  Future<void> installAndSwitchBackendVersion(HubReleaseInfo release) async {
    if (_applyingBackendUpdate) return;
    final existing = _backendUpdateStatus.installedByVersion(release.version);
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
        managedRootOverride: managedBackendsOverrideDir,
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
    final latest = _backendUpdateStatus.releaseByVersion(
      _backendUpdateStatus.latestVersion,
    );
    if (latest != null && latest.canDirectInstall) {
      await installAndSwitchBackendVersion(latest);
      return;
    }

    _applyingBackendUpdate = true;
    _notify({ChangeSlice.server});
    try {
      final targetUrl = _backendUpdateStatus.downloadUrl.isNotEmpty
          ? _backendUpdateStatus.downloadUrl
          : antigravityDownloadUrlForPlatform();
      await _launchExternalUrl(targetUrl);
      _backendUpdateBannerDismissed = true;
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

  void _setInAppNotice(String message) {
    _inAppNotice = message;
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(seconds: 6), () {
      if (!_session.disposed) {
        _inAppNotice = null;
        _notify({}, shellVisible: true);
      }
    });
    _notify({}, shellVisible: true);
  }

  Future<void> openBackendChangelog() async {
    final url = _backendUpdateStatus.changelogUrl;
    if (url.isEmpty) return;
    await _launchExternalUrl(url);
  }

  void clearError() {
    _session.lastError = null;
    _notify({});
  }

  void clearInAppNotice() {
    _noticeTimer?.cancel();
    _inAppNotice = null;
    _notify({}, shellVisible: true);
  }

  void _triggerNotification({
    required bool isPermission,
    required String message,
  }) {
    final enabled = isPermission
        ? _session.settings.notifyPermissionPrompt
        : _session.settings.notifyTaskComplete;
    if (!enabled) return;

    if (_session.settings.notifySound ||
        _geminiUserSettings.enableSoundsForSpecialEvents) {
      unawaited(SystemSound.play(SystemSoundType.alert));
    }
    _inAppNotice = message;
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(seconds: 6), () {
      if (!_session.disposed) {
        _inAppNotice = null;
        _notify({}, shellVisible: true);
      }
    });
    _notify({}, shellVisible: true);
  }

  void triggerTestNotification() {
    if (_session.settings.notifySound ||
        _geminiUserSettings.enableSoundsForSpecialEvents) {
      unawaited(SystemSound.play(SystemSoundType.alert));
    }
    _inAppNotice = 'Notifications are active';
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(seconds: 4), () {
      if (!_session.disposed) {
        _inAppNotice = null;
        _notify({}, shellVisible: true);
      }
    });
    _notify({}, shellVisible: true);
  }

  File? _geminiConfigFile() {
    if (_geminiConfigOverride != null) return _geminiConfigOverride;
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    final sep = Platform.pathSeparator;
    return File('$home$sep.gemini${sep}config${sep}config.json');
  }

  static Object _sanitizeConfigError(Object error) => error is FormatException
      ? FormatException(error.message, null, error.offset)
      : error;

  static Map<String, dynamic> _readGeminiConfig(File file) {
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Gemini config must be a JSON object');
      }
      if (decoded.containsKey('userSettings') &&
          decoded['userSettings'] is! Map<String, dynamic>) {
        throw const FormatException(
          'Gemini userSettings must be a JSON object',
        );
      }
      return decoded;
    } on FormatException catch (e, stack) {
      Error.throwWithStackTrace(_sanitizeConfigError(e), stack);
    } on PathNotFoundException {
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        rethrow;
      }
      return {};
    }
  }

  Future<void> loadGeminiUserSettings() async {
    try {
      final file = _geminiConfigFile();
      if (file == null) return;
      final config = await _loadGeminiConfig(file);
      if (_session.disposed) return;
      _adoptGeminiUserSettings(
        GeminiUserSettings.fromJson(
          config['userSettings'] as Map<String, dynamic>? ?? const {},
        ),
      );
    } catch (e) {
      _reportCaught('GEMINI_CONFIG', _sanitizeConfigError(e));
    }
  }

  static Future<Map<String, dynamic>> _loadGeminiConfig(File file) =>
      Isolate.run(() => _readGeminiConfig(file));

  void _adoptGeminiUserSettings(GeminiUserSettings settings) {
    if (jsonEquals(settings.toJsonPatch(), _geminiUserSettings.toJsonPatch())) {
      return;
    }
    _geminiUserSettings = settings;
    _notify({ChangeSlice.settings});
  }

  Future<void> updateGeminiUserSettings(GeminiUserSettings next) {
    if (_session.disposed) return Future.value();
    final previous = _geminiUserSettings.toJsonPatch();
    final after = next.toJsonPatch();
    final edited = {
      ...previous.keys,
      ...after.keys,
    }.where((key) => !jsonEquals(previous[key], after[key])).toList();
    if (edited.isEmpty) return Future.value();
    final queued =
        _queuedGeminiSettings ??
        (
          after: <String, dynamic>{},
          edited: <String>{},
          done: Completer<void>(),
        );
    for (final key in edited) {
      queued.edited.add(key);
      if (after.containsKey(key)) {
        queued.after[key] = after[key];
      } else {
        queued.after.remove(key);
      }
    }
    if (_queuedGeminiSettings == null) {
      _queuedGeminiSettings = queued;
      _geminiSettingsWrite = _geminiSettingsWrite.then((_) async {
        _queuedGeminiSettings = null;
        try {
          await _writeGeminiUserSettings(queued.after, queued.edited.toList());
        } finally {
          queued.done.complete();
        }
      });
    }
    return queued.done.future;
  }

  Future<void> _writeGeminiUserSettings(
    Map<String, dynamic> after,
    List<String> edited,
  ) async {
    if (_session.disposed) return;
    try {
      final file = _geminiConfigFile();
      if (file == null) throw StateError('Gemini config path is unavailable');
      final saved = await _persistGeminiConfig(file, after, edited);
      if (!_session.disposed) _adoptGeminiUserSettings(saved);
    } catch (e) {
      final error = _sanitizeConfigError(e);
      _reportCaught('GEMINI_CONFIG', error);
      if (_session.disposed) return;
      _session.lastError =
          'Failed to save ~/.gemini/config/config.json: $error';
      _notify({});
    }
  }

  static Future<GeminiUserSettings> _persistGeminiConfig(
    File file,
    Map<String, dynamic> after,
    List<String> edited,
  ) => Isolate.run(() => _saveGeminiConfig(file, after, edited));

  static GeminiUserSettings _saveGeminiConfig(
    File file,
    Map<String, dynamic> after,
    List<String> edited,
  ) => _editGeminiConfig(file, (root) {
    final userSettings = root['userSettings'] as Map<String, dynamic>? ?? {};
    GeminiUserSettings.fromJson(userSettings);
    for (final key in edited) {
      if (after.containsKey(key)) {
        userSettings[key] = after[key];
      } else {
        userSettings.remove(key);
      }
    }
    final saved = GeminiUserSettings.fromJson(userSettings);
    root['userSettings'] = userSettings;
    return saved;
  });

  static T _editGeminiConfig<T>(
    File file,
    T Function(Map<String, dynamic>) edit,
  ) {
    _assertNoSymlinkPath(file);
    file.parent.createSync(recursive: true);
    _assertNoSymlinkPath(file);
    final temporary = file.parent.createTempSync('.agy-gemini-');
    try {
      final staged = File(p.join(temporary.path, 'config.json'))..createSync();
      // Set permissions before writing data or taking the config lock.
      if (!Platform.isWindows &&
          Process.runSync('chmod', ['600', staged.path]).exitCode != 0) {
        throw FileSystemException(
          'Could not set Gemini config permissions',
          staged.path,
        );
      }
      _assertNoSymlinkPath(file);
      final lock = File('${file.path}.lock').openSync(mode: FileMode.append);
      try {
        lock.lockSync(FileLock.blockingExclusive);
        _assertNoSymlinkPath(file);
        final root = _readGeminiConfig(file);
        final saved = edit(root);
        staged.writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert(root),
          flush: true,
        );
        _assertNoSymlinkPath(file);
        staged.renameSync(file.path);
        return saved;
      } finally {
        lock.closeSync();
      }
    } finally {
      temporary.deleteSync(recursive: true);
    }
  }

  static void _assertNoSymlinkPath(File file) {
    void check(String path) {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw FileSystemException(
          'Refusing to operate through a symbolic link or junction',
          path,
        );
      }
    }

    for (
      var dir = file.parent.absolute;
      dir.path != dir.parent.path;
      dir = dir.parent
    ) {
      check(dir.path);
    }
    check(file.path);
    check('${file.path}.lock');
  }

  Future<void> refreshWslDistros() async {
    if (!Platform.isWindows) return;
    try {
      final res = await Process.run(
        'wsl.exe',
        ['--list', '--quiet'],
        stdoutEncoding: null,
        stderrEncoding: null,
      );
      if (res.exitCode != 0) return;
      final bytes = res.stdout is List<int>
          ? res.stdout as List<int>
          : const <int>[];
      if (bytes.isEmpty) return;
      // wsl.exe outputs UTF-16LE on Windows; decode cleanly by stripping null bytes.
      final decoded = String.fromCharCodes(bytes.where((b) => b != 0));
      final distros = decoded
          .split(RegExp(r'[\r\n]+'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      _wslDistros = distros;
      _notify({ChangeSlice.settings});
    } catch (e) {
      _reportCaught('WSL', e, null, 'DEBUG');
    }
  }

  Future<void> openWslTerminal(String distro) async {
    if (!Platform.isWindows || distro.isEmpty) return;
    final wtCmd = buildWslTerminalCommand(distro, useWindowsTerminal: true);
    final fallbackCmd = buildWslTerminalCommand(
      distro,
      useWindowsTerminal: false,
    );
    if (wtCmd == null || fallbackCmd == null) {
      _session.lastError = 'Invalid WSL distribution name: $distro';
      _notify({});
      return;
    }
    try {
      await Process.start(wtCmd.executable, wtCmd.arguments);
    } catch (_) {
      try {
        await Process.start(fallbackCmd.executable, fallbackCmd.arguments);
      } catch (e) {
        _session.lastError = 'Could not launch WSL terminal for $distro: $e';
        _notify({});
      }
    }
  }

  Future<void> openWslFiles(String distro) async {
    if (!Platform.isWindows || !isSafeWslDistroName(distro)) return;
    try {
      await Process.start('explorer.exe', ['\\\\wsl.localhost\\$distro']);
    } catch (e) {
      _session.lastError = 'Could not open WSL folder for $distro: $e';
      _notify({});
    }
  }

  Future<void> openSystemNotificationSettings() async {
    try {
      if (Platform.isWindows) {
        await Process.start('explorer.exe', ['ms-settings:notifications']);
      } else if (Platform.isMacOS) {
        await Process.start('open', [
          'x-apple.systempreferences:com.apple.preference.notifications',
        ]);
      } else {
        await Process.start('xdg-open', ['settings://notifications']);
      }
    } catch (e) {
      _reportUserError(
        'NOTIFY_SETTINGS',
        'Could not open notification settings',
        e,
      );
    }
  }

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
      _refreshLocalBackendsState();
    } catch (e, stack) {
      _session.lastError = e.toString();
      reportCaughtError('CORE_INIT', e, stack, 'ERROR');
    }
    registerDiagLogSink(_diagSink);

    unawaited(loadGeminiUserSettings());
    unawaited(refreshWslDistros());

    _scheduleNextPoll();
    _scheduleQuotaRefreshTimer();
    if (_backend.isNativeLoaded) {
      _startHeartbeatTimer();
      for (final stop in _stopSettingsWatches) {
        stop();
      }
      _stopSettingsWatches.clear();
      _watchSettingsFile(_clientSettingsFile(dataDir), _reloadClientSettings);
      final geminiConfig = _geminiConfigFile();
      if (geminiConfig != null) {
        _watchSettingsFile(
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
    _modelsRetryTimer?.cancel();
    _modelsRetryTimer = null;
    _modelsRetryAttempts = 0;
    _cloudSyncTimer?.cancel();
    _cloudSyncTimer = null;
    _conversationRunStates.clear();
    _activeExecutionStatus = '';
    _activeOpenElsewhere = false;
    _openElsewhereDismissed = false;
    _loadingConversation = false;
    _busy = false;
    final id =
        _session.serverProfileId ??
        _session.startingProfileId ??
        activeAccount.id;
    _quotaRequests.removeWhere((key, _) => key.id == id);
    _gitWorkingTreeOp++;
    _gitWorkingTreeBusy = false;
    for (final entry in _streamedSummaries.entries.toList()) {
      _streamedSummaries[entry.key] = _idleConversationSummary(entry.value);
    }
    if (_conversations.isNotEmpty) {
      _conversations = [
        for (final conv in _conversations) _idleConversationSummary(conv),
      ];
    }
    for (final entry in _messageQueues.entries.toList()) {
      final queue = entry.value;
      queue.pendingTurns.clear();
      queue.ready = false;
      if (queue.inFlight == 0 && queue.messages.isEmpty) {
        _messageQueues.remove(entry.key);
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
      _removePoolWorker(active.id);
      _advanceServerContext();
      _clearWatches();
      _loginAttempt++;
      _loginInProgress = false;
      _loginUrl = null;
      _authChecked = false;
      _invalidateBackendUpdateCheck();
      _session.startingProfileId = active.id;
      _session.serverProfileId = null;
      if (profileSwitchRequest == _profileSwitchRequest) {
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
      _switchingBackendPath = null;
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
      _loginAttempt++;
      _loginInProgress = false;
      _loginUrl = null;
      _authChecked = false;
      _invalidateBackendUpdateCheck();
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
      _loginAttempt++;
      _loginInProgress = false;
      _loginUrl = null;
      _authChecked = false;
      _clearWatches();
      _terminal.resetTerminals();
      _resetWorkspaceWatch();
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
        (_switchingBackendPath != null ||
            previous.binaryPath != status.binaryPath ||
            previous.state != status.state)) {
      _invalidateBackendUpdateCheck();
      _refreshLocalBackendsState();
    }
    if (!status.isStarting && _switchingBackendPath != null) {
      final requested = _switchingBackendPath!;
      _switchingBackendPath = null;
      final path = activeBackendBinaryPath;
      if (status.isRunning &&
          path != null &&
          p.equals(p.absolute(requested), p.absolute(path))) {
        _backendUpdateBannerDismissed = !_backendUpdateStatus.updateAvailable;
        final version = _backendUpdateStatus.currentVersion;
        _setInAppNotice(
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
      _scheduleQuotaRefreshTimer();
    }
    if (newlyRunning) unawaited(_bootstrapAfterConnect());
  }

  void updateClientSettings(ClientSettings next) {
    unawaited(_saveClientSettings(next));
  }

  Future<bool> _saveClientSettings(ClientSettings next, {bool notify = true}) {
    if (_session.disposed) return Future.value(false);
    final persist =
        debugPersistClientSettings ??
        (_backend is AgyCoreFfi ? _persistClientSettings : null);
    if (persist != null) {
      final previous = _session.settings;
      final queued = _queuedClientSettings;
      final done = queued?.done ?? Completer<bool>();
      _queuedClientSettings = (
        next: next,
        done: done,
        notify: notify || queued?.notify == true,
      );
      final startWriter = !_writingClientSettings;
      _writingClientSettings = true;
      _adoptClientSettings(
        next,
        localContext: next,
        notify: notify,
        refreshBackends: false,
      );
      if (startWriter) unawaited(_drainClientSettingsWrites(previous, persist));
      return done.future;
    }
    try {
      final saved = _backend.saveClientSettingsChanges(_session.settings, next);
      _adoptClientSettings(saved, localContext: next, notify: notify);
      return Future.value(true);
    } catch (e) {
      _session.lastError = e.toString();
      _notify({});
      return Future.value(false);
    }
  }

  static Future<ClientSettings> _persistClientSettings(
    ClientSettings before,
    ClientSettings next,
  ) => Isolate.run(() {
    final backend = AgyCoreFfi.loadOrMock();
    if (backend is! AgyCoreFfi) {
      throw StateError(backend.loadError ?? 'Native core unavailable');
    }
    return backend.saveClientSettingsChanges(before, next);
  });

  Future<void> _drainClientSettingsWrites(
    ClientSettings previous,
    Future<ClientSettings> Function(ClientSettings, ClientSettings) persist,
  ) async {
    assert(_writingClientSettings);
    var refreshBackends = false;
    var persisted = previous;
    final failedWrites = <Completer<bool>>[];
    while (true) {
      final queued = _queuedClientSettings;
      if (queued == null) break;
      _queuedClientSettings = null;
      final next = queued.next;
      try {
        final saved = await persist(previous, next);
        refreshBackends =
            refreshBackends ||
            persisted.managedBackendsDir != saved.managedBackendsDir ||
            persisted.languageServerPath != saved.languageServerPath ||
            persisted.alphaChannelOverride != saved.alphaChannelOverride;
        previous = next;
        persisted = saved;
      } catch (e) {
        failedWrites.add(queued.done);
        if (!_session.disposed) {
          _session.lastError = e.toString();
          if (_queuedClientSettings == null) {
            _adoptClientSettings(
              persisted,
              localContext: previous,
              refreshBackends: false,
            );
          }
          _notify({});
        }
        continue;
      }
      if (!_session.disposed && _queuedClientSettings == null) {
        _adoptClientSettings(
          persisted,
          localContext: next,
          notify: queued.notify,
          refreshBackends: false,
        );
        if (refreshBackends) {
          try {
            await _refreshBackendsAfterSettingsWrite(queued.notify);
          } catch (e) {
            _reportCaught('UPDATE_LOCAL_BACKENDS', e);
          }
          if (_queuedClientSettings == null) refreshBackends = false;
        }
      }
      queued.done.complete(true);
    }
    _writingClientSettings = false;
    // A failed switch must see the settled local selection, even with more writes queued.
    for (final done in failedWrites) {
      done.complete(false);
    }
  }

  static Future<
    ({
      String? discovered,
      String version,
      List<InstalledBackendVersion> installed,
      Map<String, dynamic> alpha,
    })
  >
  _readNativeBackends(
    String? runningPath,
    String? configuredPath,
    bool serverError,
    Directory? managedRoot,
  ) => Isolate.run(() {
    final backend = AgyCoreFfi.loadOrMock();
    if (backend is! AgyCoreFfi) {
      throw StateError(backend.loadError ?? 'Native core unavailable');
    }
    final discovered = backend.discoverBinary();
    final activePath = runningPath ?? configuredPath ?? discovered;
    return (
      discovered: discovered,
      version: serverError ? '' : detectInstalledAntigravityVersion(activePath),
      installed: scanInstalledBackends(
        activeBinaryPath: activePath,
        discoveredBinaryPath: discovered,
        managedRootOverride: managedRoot,
      ),
      alpha: backend.getAlphaGateState(),
    );
  });

  Future<void> _refreshBackendsAfterSettingsWrite(bool notify) async {
    final status = _session.serverStatus;
    final local = await _readNativeBackends(
      status.binaryPath,
      _session.settings.languageServerPath,
      status.isError,
      managedBackendsOverrideDir,
    );
    if (_session.disposed || _queuedClientSettings != null) return;
    _session.discoveredBinaryPath = local.discovered;
    if (status.binaryPath == _session.serverStatus.binaryPath &&
        status.isError == _session.serverStatus.isError) {
      _applyLocalBackends(local.version, local.installed);
      _applyAlphaGateState(local.alpha);
    }
    if (notify) _notify({ChangeSlice.settings, ChangeSlice.server});
  }

  File _clientSettingsFile(String? dataDir) {
    // Match ProjectDirs in rust/src/config.rs.
    final env = Platform.environment;
    final home = env[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    final roaming = env['APPDATA'];
    final xdg = env['XDG_CONFIG_HOME'];
    final override = dataDir?.trim() ?? '';
    final directory = override.isNotEmpty
        ? override
        : switch (Platform.operatingSystem) {
            'windows' when roaming != null && roaming.isNotEmpty => p.join(
              roaming,
              'gitveu',
              'AgyClient',
              'config',
            ),
            'macos' when home != null && home.isNotEmpty => p.join(
              home,
              'Library',
              'Application Support',
              'dev.gitveu.AgyClient',
            ),
            'linux' when home != null && home.isNotEmpty => p.join(
              xdg != null && p.isAbsolute(xdg) ? xdg : p.join(home, '.config'),
              'agyclient',
            ),
            _ => p.join(home ?? '', '.agy_client'),
          };
    return File(p.join(directory, 'client_settings.json'));
  }

  void _watchSettingsFile(File file, void Function() reload) {
    final target = p.normalize(file.absolute.path);
    final parent = Directory(p.dirname(target));
    StreamSubscription<FileSystemEvent>? subscription;
    Timer? debounce;
    Timer? polling;
    var stopped = false;

    void fallback() {
      if (stopped || polling != null) return;
      unawaited(subscription?.cancel());
      debounce?.cancel();
      polling = Timer.periodic(const Duration(seconds: 5), (_) => reload());
    }

    _stopSettingsWatches.add(() {
      stopped = true;
      unawaited(subscription?.cancel());
      debounce?.cancel();
      polling?.cancel();
    });
    try {
      final stream = debugSettingsWatcher?.call(parent) ?? parent.watch();
      subscription = stream.listen(
        (event) {
          if (stopped || polling != null) return;
          if (p.equals(event.path, parent.path) &&
              (event is FileSystemDeleteEvent ||
                  event is FileSystemMoveEvent)) {
            fallback();
            return;
          }
          if (!p.equals(event.path, target) &&
              !(event is FileSystemMoveEvent &&
                  event.destination != null &&
                  p.equals(event.destination!, target))) {
            return;
          }
          debounce?.cancel();
          debounce = Timer(const Duration(milliseconds: 250), reload);
        },
        onError: (Object _) => fallback(),
        onDone: fallback,
      );
    } catch (_) {
      fallback();
    }
  }

  void _reloadClientSettings() {
    if (_session.disposed || _writingClientSettings) return;
    try {
      _adoptClientSettings(
        _backend.getClientSettings(),
        localContext: _session.settings,
      );
    } catch (e) {
      final error = 'Could not load client settings: $e';
      if (_session.lastError == error) return;
      _session.lastError = error;
      _notify({});
    }
  }

  void _adoptClientSettings(
    ClientSettings saved, {
    required ClientSettings localContext,
    bool notify = true,
    bool refreshBackends = true,
  }) {
    final selectedId = localContext.activeAccountId;
    final knownSelected = localContext.accounts
        .where((profile) => profile.id == selectedId)
        .firstOrNull;
    final merged = saved.copyWith(
      activeAccountId: selectedId,
      activeWorkspaceUri: localContext.activeWorkspaceUri,
      clearActiveWorkspaceUri: localContext.activeWorkspaceUri == null,
      executionMode: localContext.executionMode,
      plannerMode: localContext.plannerMode,
      accounts: [
        ...saved.accounts,
        if (knownSelected != null &&
            !saved.accounts.any((profile) => profile.id == selectedId))
          knownSelected,
      ],
    );
    if (jsonEquals(merged.toJson(), _session.settings.toJson())) return;
    final backendPathsChanged =
        merged.managedBackendsDir != _session.settings.managedBackendsDir ||
        merged.languageServerPath != _session.settings.languageServerPath;
    final previous = activeAccount;
    _session.settings = merged;
    _syncQuotaProfiles(previous);
    if (backendPathsChanged) {
      _invalidateBackendUpdateCheck();
    }
    if (refreshBackends) {
      _session.discoveredBinaryPath = _backend.discoverBinary();
      if (backendPathsChanged) {
        _refreshLocalBackendsState();
      } else {
        refreshAlphaGateState();
      }
    }
    if (notify) {
      _notify({
        ChangeSlice.settings,
        if (backendPathsChanged) ChangeSlice.server,
      });
    }
  }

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

  Map<String, ServerStatus> get poolWorkerStatuses => Map.unmodifiable(
    _poolWorkers.map((id, worker) => MapEntry(id, worker.status)),
  );

  ServerStatus poolWorkerStatusFor(String profileId) {
    final trimmed = profileId.trim();
    if (trimmed.isEmpty || trimmed == _primaryProfileId) {
      return _session.serverStatus;
    }
    return _poolWorkers[trimmed]?.status ?? const ServerStatus();
  }

  bool isQuotaProbeWorker(String profileId) =>
      _quotaProbeWorkers.contains(profileId.trim());

  void _removePoolWorker(String id) {
    _quotaProbeWorkers.remove(id);
    final waiter = _poolWorkerReadyWaiters.remove(id);
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(const ServerStatus(state: 'stopped'));
    }
    if (_poolWorkers.remove(id) != null && id != _session.serverProfileId) {
      _cancelWorkerQuota(id);
    }
    _clearPendingRpcs('Worker stopped', workerId: id);
    _scheduleQuotaRefreshTimer();
  }

  void _updatePoolWorker(
    String id,
    ServerStatus status, {
    bool isProbe = false,
  }) {
    if (status.state == 'stopped') {
      _removePoolWorker(id);
      return;
    }
    // A profile may be signed in with a different email in another window.
    // Keep the worker bound to the identity it was started with.
    final previous = _poolWorkers[id];
    final sameSession =
        previous != null &&
        (previous.status.isStarting ||
            previous.status.sameRunningProcess(status));
    if (!sameSession && previous != null) {
      _removePoolWorker(id);
      if (isProbe) _quotaProbeWorkers.add(id);
    }
    final email = sameSession
        ? previous.email
        : accounts.where((account) => account.id == id).firstOrNull?.email;
    _poolWorkers[id] = (status: status, email: email);
    if (!status.isStarting) {
      final waiter = _poolWorkerReadyWaiters.remove(id);
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete(status);
      }
    }
    if (status.isRunning && !_quotaProbeWorkers.contains(id)) {
      _scheduleQuotaRefreshTimer();
    } else if (!_canScheduleQuotaAutoRefresh) {
      _cancelQuotaRefreshTimer();
    }
  }

  ServerStatus startPoolWorker(String profileId) {
    if (_session.disposed) return const ServerStatus(state: 'stopped');
    final trimmed = profileId.trim();
    if (trimmed.isEmpty) {
      return const ServerStatus(state: 'error', lastError: 'Empty profileId');
    }
    if (!accounts.any((account) => account.id == trimmed)) {
      return const ServerStatus(
        state: 'error',
        lastError: 'Account profile is unavailable',
      );
    }
    if (_session.switchingProfile && trimmed == activeAccount.id) {
      return poolWorkerStatusFor(trimmed);
    }
    if (trimmed == _primaryProfileId) {
      if (!_session.serverStatus.isRunning &&
          !_session.serverStatus.isStarting) {
        startServer();
      }
      return _session.serverStatus;
    }
    // Replace any sidecar-less ephemeral quota probe with a full worker so
    // Cluster runs get sidecars and the probe's finally block cannot stop it.
    if (_quotaProbeWorkers.remove(trimmed)) {
      try {
        _backend.poolStopWorker(trimmed);
      } catch (e) {
        _reportCaught('POOL_PROMOTE_PROBE', e);
      }
      _removePoolWorker(trimmed);
    }
    final status = _backend.poolStartWorkerAsync(
      profileId: trimmed,
      binaryPath: _session.settings.languageServerPath,
      appDataDir: 'antigravity',
      isolated: trimmed != 'default',
    );
    _updatePoolWorker(trimmed, status);
    harness.onWorkerStatusChanged();
    return status;
  }

  void stopPoolWorker(String profileId) {
    final trimmed = profileId.trim();
    if (_session.disposed || trimmed.isEmpty || trimmed == _primaryProfileId) {
      return;
    }
    _backend.poolStopWorker(trimmed);
    _removePoolWorker(trimmed);
    harness.onWorkerStatusChanged();
  }

  void stopAllPoolWorkers() {
    if (_session.disposed) return;
    _backend.poolStopAll();
    for (final id in _poolWorkers.keys.toList()) {
      _removePoolWorker(id);
    }
    harness.onWorkerStatusChanged();
  }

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
          _poolWorkers.values.any((worker) => worker.status.isStarting),
      loadingConversation: _loadingConversation,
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
        final cid = _activeCascadeId;
        if (id == 'agent_state' && cid != null) {
          unawaited(_syncActiveTrajectory(cid));
        }
        final splitId = _splitCascadeId;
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
            _updatePoolWorker(profileId, next);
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
          if (_loginInProgress && url.isNotEmpty && _loginUrl == null) {
            _loginUrl = url;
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

  Future<void> _launchExternalUrl(String rawUrl) async {
    if (_session.disposed) return;
    final context = _session.serverContext;
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty || _kControlCharRe.hasMatch(trimmed)) return;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !isSafeExternalUri(uri)) return;
    if (await launchSafeExternalUri(uri)) return;
    if (_session.disposed || context != _session.serverContext) return;
    if (debugExternalUriLauncher != null) return;
    final fallback = buildExternalUrlFallbackCommand(uri);
    if (fallback == null) return;
    try {
      await Process.start(fallback.executable, fallback.arguments);
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) {
        _reportCaught('OPEN_URL', e);
        return;
      }
      _reportUserError('OPEN_URL', 'Could not open link', e);
    }
  }

  Future<void> _bootstrapAfterConnect() async {
    final context = _session.serverContext;
    final workspaceGeneration = _workspaceGeneration;
    _busy = true;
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
      final active = _activeCascadeId;
      if (active != null && !_watches.containsKey('agent_state')) {
        _watchConversation(active);
        unawaited(_syncActiveTrajectory(active));
        if (activeIsCloud) _ensureCloudSyncTimer(active);
      }
      final split = _splitCascadeId;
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
      _watchPlugins();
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
          if (_models.isEmpty) unawaited(refreshModels());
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
          (_trackedWorkspaces.isNotEmpty ? _trackedWorkspaces.first : null);
      if (workspaceGeneration == _workspaceGeneration &&
          ws != null &&
          ws.isNotEmpty &&
          (_currentDirUri == null ||
              _fileKey(_currentDirUri!) != _fileKey(pathToFileUri(ws)))) {
        unawaited(openWorkspace(ws));
      }
    } catch (e) {
      _reportCaught('BOOTSTRAP', e);
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = e.toString();
      }
    } finally {
      if (!_session.disposed && context == _session.serverContext) {
        _busy = false;
        _notify({ChangeSlice.server});
      }
    }
  }

  /// Fetches fresh model quota limits directly via `RetrieveUserQuotaSummary`.
  /// Passes `forceRefresh: true` so `language_server` bypasses its in-memory cache.
  Future<void> refreshQuota({bool forceRefresh = true}) =>
      _fetchAccountQuota(activeAccount, forceRefresh: forceRefresh);

  AccountQuotaSnapshot? _cacheQuota(QuotaKey key, Map<String, dynamic> raw) {
    final snapshot = AccountQuotaSnapshot.fromJson(raw, fetchedAt: _quotaNow());
    if (!snapshot.groups.any((g) => g.buckets.isNotEmpty)) {
      // An empty reply should neither erase a balance nor delay the next read.
      final previous = _accountQuotas[key];
      if (previous != null) {
        _accountQuotas[key] = (snapshot: previous.snapshot, retry: true);
      }
      return null;
    }
    _accountQuotas[key] = (snapshot: snapshot, retry: false);
    _lastQuotaRefreshAt = snapshot.fetchedAt;
    return snapshot;
  }

  bool get _hasNonProbeRunningPoolWorker => _poolWorkers.entries.any(
    (entry) =>
        entry.value.status.isRunning && !_quotaProbeWorkers.contains(entry.key),
  );

  bool get _canScheduleQuotaAutoRefresh =>
      !_session.disposed &&
      !_inTray &&
      _quotaRefreshInterval > Duration.zero &&
      (_session.serverStatus.isRunning || _hasNonProbeRunningPoolWorker);

  bool get _canProbeSleepingAccounts =>
      !_session.disposed &&
      _backend.isNativeLoaded &&
      !_session.switchingProfile &&
      !_loginInProgress &&
      !harness.isRunning &&
      !_inTray;

  void _cancelQuotaRefreshTimer() {
    _quotaRefreshTimer?.cancel();
    _quotaRefreshTimer = null;
  }

  void _scheduleQuotaRefreshTimer({bool reset = false}) {
    if (!_canScheduleQuotaAutoRefresh) {
      _cancelQuotaRefreshTimer();
      return;
    }
    if (!reset && _quotaRefreshTimer?.isActive == true) return;
    _cancelQuotaRefreshTimer();
    _quotaRefreshTimer = Timer(_quotaRefreshInterval, _onQuotaRefreshTimer);
  }

  bool get _quotaAutoRefreshBlocked =>
      _session.switchingProfile ||
      _loginInProgress ||
      harness.isRunning ||
      _activeQuotaRefreshCount > 0 ||
      _activeSleepingProbe != null;

  void _onQuotaRefreshTimer() {
    _quotaRefreshTimer = null;
    if (!_canScheduleQuotaAutoRefresh) return;
    if (_quotaAutoRefreshBlocked) {
      _scheduleQuotaRefreshTimer(reset: true);
      return;
    }
    unawaited(refreshAccountQuotas(force: true, probeSleeping: true));
  }

  /// Reuse the cluster's existing read even if the worker goes to sleep before
  /// the account menu opens. Preflight still gets the original RPC response.
  Future<Map<String, dynamic>> readPreflightQuota(String id) async {
    final worker = _poolWorkers[id];
    final started = _quotaNow();
    final raw = await poolRpc(
      id,
      'RetrieveUserQuotaSummary',
      const {},
      kLanguageServerService,
      const Duration(seconds: 6),
    );
    final email = worker?.email;
    final current = _poolWorkers[id];
    if (_session.disposed ||
        worker == null ||
        email == null ||
        current?.email != email ||
        !worker.status.sameRunningProcess(current?.status) ||
        id == activeAccount.id) {
      return raw;
    }

    final key = (id: id, email: email);
    if (!_quotaRequests.containsKey(key) &&
        !(_accountQuotas[key]?.snapshot.fetchedAt.isAfter(started) ?? false) &&
        accounts.any((a) => a.id == id && a.email == email)) {
      try {
        if (_cacheQuota(key, raw) != null) _notify({ChangeSlice.server});
      } catch (e) {
        _reportCaught('QUOTA', e);
      }
    }
    return raw;
  }

  /// Refreshes account quotas.
  ///
  /// By default (`force: false, probeSleeping: false`), queries only already-running
  /// servers outside the 1-minute cooldown without spawning sleeping profiles.
  /// Passing `force: true` bypasses the cooldown; passing `probeSleeping: true`
  /// additionally probes sleeping profiles via ephemeral lightweight pool workers.
  Future<void> refreshAccountQuotas({
    bool force = false,
    bool probeSleeping = false,
  }) async {
    if (_session.disposed) return;

    // A primary restart can discard a worker's queued "running" event.
    // Reconcile only workers that we already know are starting.
    if (_poolWorkers.values.any((worker) => worker.status.isStarting)) {
      try {
        final statuses = _backend.poolStatuses();
        final activeId = activeAccount.id;
        var changed = false;
        for (final entry in statuses.entries) {
          if (entry.key == activeId ||
              entry.value.isStarting ||
              _poolWorkers[entry.key]?.status.isStarting != true) {
            continue;
          }
          _updatePoolWorker(entry.key, entry.value);
          changed = true;
        }
        if (changed) harness.onWorkerStatusChanged();
      } catch (e) {
        _reportCaught('QUOTA_WORKER_STATUS', e);
      }
    }

    final now = _quotaNow();
    bool needsUpdate(AccountProfile account) {
      if (force) return true;
      final cached = _accountQuotas[(id: account.id, email: account.email)];
      if (cached == null || cached.retry) return true;
      final snapshot = cached.snapshot;
      if (now.difference(snapshot.fetchedAt) >= const Duration(minutes: 1)) {
        return true;
      }
      return snapshot.groups.any(
        (g) => g.buckets.any((bucket) {
          final reset = bucket.resetTime;
          return reset != null &&
              reset.isAfter(snapshot.fetchedAt) &&
              !reset.isAfter(now);
        }),
      );
    }

    final targets = [
      for (final account in accounts)
        if (needsUpdate(account)) account,
    ];
    final canProbeSleeping = probeSleeping && _canProbeSleepingAccounts;
    final hasRunningTargets = targets.any((account) {
      final id = account.id;
      final active = id == activeAccount.id;
      final server = poolWorkerStatusFor(id);
      if (!server.isRunning) return false;
      if (active) {
        return _session.serverProfileId == id &&
            _authStatus.hasValidAuth &&
            (_authStatus.userEmail.isEmpty ||
                _authStatus.userEmail == account.email);
      }
      return _poolWorkers[id]?.email == account.email;
    });
    final sleepingTargets = canProbeSleeping
        ? targets.where(_isEligibleForSleepingProbe).toList()
        : const <AccountProfile>[];
    final hasWork =
        hasRunningTargets ||
        sleepingTargets.isNotEmpty ||
        (canProbeSleeping && _activeSleepingProbe != null);

    if (!hasWork) {
      if (force || probeSleeping) {
        _lastQuotaRefreshAt = _quotaNow();
        _scheduleQuotaRefreshTimer(reset: true);
      } else {
        _scheduleQuotaRefreshTimer();
      }
      return;
    }

    _activeQuotaRefreshCount++;
    if (_activeQuotaRefreshCount == 1) _notify({ChangeSlice.server});
    try {
      final runningWork = Future.wait([
        for (final account in targets)
          _fetchAccountQuota(account, forceRefresh: true),
      ]);
      final probeWork = canProbeSleeping
          ? _probeSleepingAccounts(sleepingTargets)
          : Future<void>.value();
      await Future.wait([runningWork, probeWork]);
    } finally {
      _activeQuotaRefreshCount--;
      _lastQuotaRefreshAt = _quotaNow();
      _scheduleQuotaRefreshTimer(reset: true);
      if (!_session.disposed && _activeQuotaRefreshCount == 0) {
        _notify({ChangeSlice.server});
      }
    }
  }

  bool _isEligibleForSleepingProbe(AccountProfile account) {
    final id = account.id;
    if (id == activeAccount.id || id == _primaryProfileId) return false;
    if (id != 'default' && account.email.trim().isEmpty) return false;
    final status = poolWorkerStatusFor(id);
    return !status.isRunning && !status.isStarting;
  }

  Future<void> _probeSleepingAccounts(List<AccountProfile> candidates) {
    final existing = _activeSleepingProbe;
    if (existing != null) return existing;
    if (candidates.isEmpty) return Future<void>.value();
    final future = _runSleepingAccountProbes(candidates);
    _activeSleepingProbe = future;
    return future.whenComplete(() {
      if (identical(_activeSleepingProbe, future)) {
        _activeSleepingProbe = null;
      }
    });
  }

  Future<void> _runSleepingAccountProbes(
    List<AccountProfile> candidates,
  ) async {
    final queue = Queue<AccountProfile>.from(
      candidates.where(_isEligibleForSleepingProbe),
    );
    if (queue.isEmpty) return;
    final workerCount = min(_quotaProbeConcurrency, queue.length);
    await Future.wait([
      for (var i = 0; i < workerCount; i++)
        () async {
          while (queue.isNotEmpty) {
            if (!_canProbeSleepingAccounts) break;
            final account = queue.removeFirst();
            await _probeSingleSleepingAccount(account);
          }
        }(),
    ]);
  }

  Future<void> _probeSingleSleepingAccount(AccountProfile account) async {
    final id = account.id;
    if (!_canProbeSleepingAccounts || !_isEligibleForSleepingProbe(account)) {
      return;
    }
    if (!accounts.any((a) => a.id == id && a.email == account.email)) return;

    if (_poolWorkers.containsKey(id)) _removePoolWorker(id);
    _quotaProbeWorkers.add(id);
    try {
      final initial = _backend.poolStartProbeWorkerAsync(
        profileId: id,
        binaryPath: _session.settings.languageServerPath,
        appDataDir: 'antigravity',
        isolated: id != 'default',
      );
      if (_session.disposed) return;
      _updatePoolWorker(id, initial, isProbe: true);
      harness.onWorkerStatusChanged();

      var ready = initial;
      if (initial.isStarting) {
        _scheduleNextPoll(onlyIfFaster: true);
        final previousWaiter = _poolWorkerReadyWaiters.remove(id);
        if (previousWaiter != null && !previousWaiter.isCompleted) {
          previousWaiter.complete(const ServerStatus(state: 'stopped'));
        }
        final waiter = _poolWorkerReadyWaiters[id] = Completer<ServerStatus>();
        ready = await waiter.future.timeout(
          _quotaProbeStartTimeout,
          onTimeout: () {
            if (identical(_poolWorkerReadyWaiters[id], waiter)) {
              _poolWorkerReadyWaiters.remove(id);
            }
            return const ServerStatus(
              state: 'error',
              lastError: 'Quota probe worker startup timed out',
            );
          },
        );
      }

      if (_session.disposed ||
          !ready.isRunning ||
          id == activeAccount.id ||
          id == _primaryProfileId ||
          !accounts.any((a) => a.id == id && a.email == account.email)) {
        return;
      }

      final verified = await _verifyProbeWorkerIdentity(account, ready);
      if (!verified || _session.disposed) return;

      await _fetchAccountQuota(
        account,
        forceRefresh: true,
        poolTimeout: const Duration(seconds: 15),
      );
    } catch (e) {
      _reportCaught('QUOTA_PROBE', e);
    } finally {
      if (_quotaProbeWorkers.remove(id) &&
          !_session.disposed &&
          id != _primaryProfileId &&
          id != activeAccount.id) {
        try {
          _backend.poolStopWorker(id);
        } catch (e) {
          _reportCaught('QUOTA_PROBE_STOP', e);
        }
        _removePoolWorker(id);
        harness.onWorkerStatusChanged();
      }
    }
  }

  Future<bool> _verifyProbeWorkerIdentity(
    AccountProfile account,
    ServerStatus startedServer,
  ) async {
    final id = account.id;
    try {
      final authFuture = poolRpc(
        id,
        'GetAuthStatus',
        const {},
        kLanguageServerService,
        const Duration(seconds: 8),
      );
      final userFuture =
          poolRpc(
            id,
            'GetUserStatus',
            const {},
            kLanguageServerService,
            const Duration(seconds: 8),
          ).then<Map<String, dynamic>?>(
            (v) => v,
            onError: (Object e) {
              _reportCaught('QUOTA_PROBE_USER', e, null, 'DEBUG');
              return null;
            },
          );
      final authResp = await authFuture;
      final userResp = await userFuture;
      if (_session.disposed ||
          id == activeAccount.id ||
          id == _primaryProfileId ||
          !startedServer.sameRunningProcess(poolWorkerStatusFor(id))) {
        return false;
      }
      final authRaw =
          (authResp['authResult'] as Map<String, dynamic>?) ?? authResp;
      if (authRaw['hasValidAuth'] != true) return false;
      final expectedEmail = account.email.trim().toLowerCase();
      if (expectedEmail.isNotEmpty) {
        final userStatus = userResp?['userStatus'] as Map<String, dynamic>?;
        final resolvedEmail =
            userStatus?['email']?.toString().trim().toLowerCase() ?? '';
        if (resolvedEmail != expectedEmail) return false;
      }
      return true;
    } catch (e) {
      _reportCaught('QUOTA_PROBE_AUTH', e);
      return false;
    }
  }

  Future<void> _fetchAccountQuota(
    AccountProfile account, {
    required bool forceRefresh,
    Duration poolTimeout = const Duration(seconds: 6),
  }) async {
    final id = account.id;
    final active = id == activeAccount.id;
    final server = poolWorkerStatusFor(id);
    final key = (id: id, email: account.email);
    if (!active && _poolWorkers[id]?.email != account.email) return;
    final pending = _quotaRequests[key];
    // An explicit refresh can supersede an older read from the server cache.
    if (!server.isRunning ||
        (pending != null && (!forceRefresh || pending.forced))) {
      return;
    }
    if (active &&
        (_session.serverProfileId != id ||
            !_authStatus.hasValidAuth ||
            (_authStatus.userEmail.isNotEmpty &&
                _authStatus.userEmail != account.email))) {
      return;
    }
    final request = _quotaRequests[key] = (
      token: Object(),
      forced: forceRefresh,
    );
    if (active) _notify({ChangeSlice.server});
    try {
      final quota = await poolRpc(
        id,
        'RetrieveUserQuotaSummary',
        {if (forceRefresh) 'forceRefresh': true},
        kLanguageServerService,
        active ? const Duration(seconds: 60) : poolTimeout,
      );
      if (_session.disposed || _quotaRequests[key] != request) return;
      final current = poolWorkerStatusFor(id);
      if (!server.sameRunningProcess(current) ||
          (!active &&
              (_poolWorkers[id]?.email != account.email ||
                  id == activeAccount.id)) ||
          !accounts.any((a) => a.id == id && a.email == account.email)) {
        return;
      }
      final snapshot = _cacheQuota(key, quota);
      if (snapshot != null &&
          active &&
          id == activeAccount.id &&
          _session.serverProfileId == id) {
        _quotaRaw = quota;
        _quotaGroups = snapshot.groups;
      }
    } catch (e) {
      if (_quotaRequests[key] == request) _reportCaught('QUOTA', e);
    } finally {
      if (_quotaRequests[key] == request) {
        _quotaRequests.remove(key);
        _notify({ChangeSlice.server});
      }
    }
  }

  void _forgetActiveQuota() {
    final id = activeAccount.id;
    _quotaRequests.removeWhere((key, _) => key.id == id);
    _accountQuotas.removeWhere((key, _) => key.id == id);
    _quotaRaw = const {};
    _quotaGroups = const [];
  }

  Future<void> refreshAuthAndProfile() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final profileId = _session.serverProfileId;
    if (profileId == null) return;
    try {
      // Query auth and user status in parallel so the UI updates immediately without
      // waiting for the slower network RetrieveUserQuotaSummary call.
      final authFuture = rpc('GetAuthStatus');
      final userFuture = rpc('GetUserStatus')
          .then<Map<String, dynamic>?>((v) => v, onError: (_) => null);
      final authResp = await authFuture;
      final userResp = await userFuture;
      if (_session.disposed ||
          context != _session.serverContext ||
          profileId != _session.serverProfileId) {
        return;
      }
      final authRaw =
          (authResp['authResult'] as Map<String, dynamic>?) ?? authResp;
      final authValid = authRaw['hasValidAuth'] == true;
      String email = '';
      String name = '';
      String plan = '';
      bool isPro = false;
      bool gotUserStatus = false;
      Map<String, dynamic>? embeddedModelConfig;
      if (userResp != null) {
        final us = userResp['userStatus'] as Map<String, dynamic>?;
        gotUserStatus = us != null;
        email = us?['email']?.toString() ?? '';
        name = us?['name']?.toString() ?? '';
        final planInfo =
            (us?['planStatus']?['planInfo'] as Map<String, dynamic>?) ??
            (us?['planInfo'] as Map<String, dynamic>?) ??
            (userResp['planInfo'] as Map<String, dynamic>?);
        final tier = us?['userTier'] as Map<String, dynamic>?;
        final tierName = tier?['name']?.toString().trim() ?? '';
        final tierId = tier?['id']?.toString().trim() ?? '';
        final g1Tier = us?['g1Tier']?.toString().trim() ?? '';
        final planInfoName = planInfo?['planName']?.toString().trim() ?? '';

        // `planStatus.planInfo.planName` is often a static legacy "Pro" stub even on
        // Ultra or unlicensed accounts; prefer the real `userTier` / `g1Tier` fields.
        if (tierName.isNotEmpty) {
          plan = tierName;
          final tierLower =
              '${tierName.toLowerCase()} ${tierId.toLowerCase()} ${g1Tier.toLowerCase()}';
          isPro =
              tierLower.contains('ultra') ||
              tierLower.contains('pro') ||
              tierLower.contains('enterprise') ||
              tierLower.contains('team');
        } else if (tierId.isNotEmpty || g1Tier.isNotEmpty) {
          final hint = tierId.isNotEmpty ? tierId : g1Tier;
          final lower = hint.toLowerCase();
          if (lower.contains('ultra')) {
            plan = 'Google AI Ultra';
            isPro = true;
          } else if (lower.contains('pro')) {
            plan = 'Google AI Pro';
            isPro = true;
          } else if (lower.contains('enterprise')) {
            plan = 'Enterprise';
            isPro = true;
          } else if (lower.contains('team')) {
            plan = 'Team';
            isPro = true;
          }
        } else if (authValid || us?['pro'] == true) {
          plan = planInfoName;
          final planLower = plan.toLowerCase();
          isPro =
              us?['pro'] == true ||
              planLower.contains('ultra') ||
              planLower.contains('pro') ||
              planLower.contains('enterprise') ||
              planLower.contains('team');
        }
        final rawModelCfg = us?['cascadeModelConfigData'];
        if (rawModelCfg is Map<String, dynamic>) {
          embeddedModelConfig = rawModelCfg;
        }
      }
      if (!authValid || (email.isNotEmpty && email != activeAccount.email)) {
        _forgetActiveQuota();
      }
      _authChecked = true;
      _authStatus = AuthStatus.fromAuthResult(
        authResp,
        userEmail: email,
        userName: name,
        planName: plan,
        isPro: isPro,
      );
      if (embeddedModelConfig != null && _models.isEmpty) {
        if (_applyModelConfigData(embeddedModelConfig)) {
          _modelsRetryTimer?.cancel();
          _modelsRetryTimer = null;
          _modelsRetryAttempts = 0;
          _notify({ChangeSlice.settings});
        }
      }
      _syncActiveAccountProfile(clearStalePlan: gotUserStatus);
      _notify({ChangeSlice.server});

      if (_autoLoginProfileId == activeAccount.id) {
        _autoLoginProfileId = null;
        if (!_authStatus.hasValidAuth && !_loginInProgress) {
          unawaited(startLogin());
        }
      }

      // Fetch quota summary asynchronously so network latency never stalls
      // the account pill, plan badge, or bootstrap completion.
      if (authValid) unawaited(refreshQuota(forceRefresh: false));
    } catch (e) {
      _reportCaught('AUTH_STATUS', e);
    }
  }

  void _syncActiveAccountProfile({bool clearStalePlan = false}) {
    if (!_authStatus.hasValidAuth && _authStatus.userEmail.isEmpty) return;
    final activeId = _session.serverProfileId;
    if (activeId == null || activeId != activeAccount.id) return;
    final list = List<AccountProfile>.from(_session.settings.accounts);
    final idx = list.indexWhere((a) => a.id == activeId);
    final existing = idx < 0 ? activeAccount : list[idx];
    final resolvedEmail = _authStatus.userEmail.isNotEmpty
        ? _authStatus.userEmail
        : existing.email;
    final resolvedPlan = _authStatus.planName.isNotEmpty
        ? _authStatus.planName
        : (clearStalePlan && !_authStatus.isPro ? '' : existing.planName);
    final updated = existing.copyWith(
      email: resolvedEmail,
      userName: _authStatus.userName.isNotEmpty
          ? _authStatus.userName
          : existing.userName,
      planName: resolvedPlan,
      isPro: _authStatus.isPro,
    );
    if (idx < 0) {
      list.add(updated);
    } else {
      list[idx] = updated;
    }

    final changed =
        idx < 0 ||
        updated.email != existing.email ||
        updated.userName != existing.userName ||
        updated.planName != existing.planName ||
        updated.isPro != existing.isPro;

    if (changed) {
      unawaited(
        _saveClientSettings(_session.settings.copyWith(accounts: list)),
      );
    }
  }

  /// Locally switches to a saved account profile without reopening the browser
  /// (each non-default profile stores its own isolated OAuth token file via
  /// `--gemini_dir` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`).
  Future<void> switchAccount(String accountId) async {
    final target = accounts.where((a) => a.id == accountId).firstOrNull;
    if (target == null) return;
    if (!_session.switchingProfile &&
        target.id == activeAccount.id &&
        ((_session.serverStatus.isRunning &&
                target.id == _session.serverProfileId) ||
            (_session.serverStatus.isStarting &&
                target.id == _session.startingProfileId))) {
      return;
    }
    await _switchProfile(
      _session.settings.copyWith(activeAccountId: target.id),
    );
  }

  Future<void> _switchProfile(ClientSettings next, {String? loginFrom}) async {
    if (_session.disposed) return;
    final request = ++_profileSwitchRequest;
    final previousActiveId = activeAccount.id;
    _session.switchingProfile = true;
    _advanceServerContext();
    try {
      _clearPendingRpcs('Switching account');
      final saved = await _saveClientSettings(next, notify: false);
      if (_session.disposed || request != _profileSwitchRequest) return;
      final selectedId = activeAccount.id;
      final requestedProfileSaved =
          saved && _session.settings.activeAccountId == next.activeAccountId;
      final settingsError = requestedProfileSaved ? null : _session.lastError;
      if (!requestedProfileSaved && _primaryProfileId == selectedId) {
        _session.switchingProfile = false;
        _notify({ChangeSlice.extensions});
        if (_session.serverStatus.isRunning) unawaited(refreshConversations());
        return;
      }
      final loginProfile = requestedProfileSaved ? loginFrom : null;
      logDiag(
        'INFO',
        'PROFILE',
        'switch to=$selectedId loginFrom=${loginProfile ?? ""}',
      );
      _recordBreadcrumb('switch_profile:$selectedId');
      _loginReturnProfileId = loginProfile;
      _autoLoginProfileId = loginProfile == null ? null : selectedId;

      _resetProfileState(previousActiveId);
      if (_session.disposed || request != _profileSwitchRequest) return;
      _startServer(profileSwitchRequest: request);
      if (_session.disposed || request != _profileSwitchRequest) return;
      if (_primaryProfileId != activeAccount.id) stopServer();
      if (_session.disposed || request != _profileSwitchRequest) return;
      _session.lastError ??= settingsError;
      _notifyDraftChanged();
      _notify({
        ChangeSlice.settings,
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
        ChangeSlice.extensions,
      });
    } finally {
      if (request == _profileSwitchRequest) _session.switchingProfile = false;
    }
  }

  void _advanceServerContext() {
    _session.serverContext++;
    _clearPluginSession();
  }

  void _resetProfileState(String previousActiveId) {
    _followupTimer?.cancel();
    _followupTimer = null;
    _modelsRetryTimer?.cancel();
    _modelsRetryTimer = null;
    _modelsRetryAttempts = 0;
    _stopWatch('agent_state');
    _cloudSyncTimer?.cancel();
    _cloudSyncTimer = null;
    _stopWatch('summaries_local');
    _stopWatch('summaries_cloud');
    _stopWatch('mcp_states');
    _stopWatch('plugins');
    _stopWatch('sidecars');
    _resetWorkspaceWatch();

    _authStatus = const AuthStatus();
    _authChecked = false;
    _loginUrl = null;
    _loginInProgress = false;
    _models = const [];
    _modelModes = const [];
    _quotaRequests.removeWhere((key, _) => key.id == previousActiveId);
    _globalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';
    _localPermissionPreset = null;
    _permissionSettingsRaw = const {};
    _remoteControlInfo = const RemoteControlInfo();
    _session.cloudEnvironments = const [];
    _cloudUnavailableReason = null;
    _resetConversationState();
    _slashCommands = const [];
    _trackedWorkspaces = const [];
    _resetPlugins();
  }

  /// Creates a new isolated local account profile and opens Google OAuth once
  /// so future switches to/from this account happen locally in 1 click.
  Future<void> addAccount({String label = ''}) async {
    final id = 'profile_${DateTime.now().microsecondsSinceEpoch}_$pid';
    final profile = AccountProfile(
      id: id,
      appDataDir: 'antigravity',
      label: label.isNotEmpty ? label : 'Account ${accounts.length + 1}',
      isolated: true,
    );
    final previous = activeAccount.id;
    final nextList = [..._session.settings.accounts, profile];
    await _switchProfile(
      _session.settings.copyWith(activeAccountId: id, accounts: nextList),
      loginFrom: previous,
    );
  }

  Future<void> switchToProAccount() async {
    final otherPro = proAccounts
        .where((a) => a.id != activeAccount.id)
        .firstOrNull;
    if (otherPro != null) {
      await switchAccount(otherPro.id);
    } else if (!activeAccount.isPro && !_authStatus.isPro) {
      await addAccount(label: 'Pro');
    }
  }

  Future<void> removeAccount(String accountId) async {
    await _removeAccount(accountId);
  }

  Future<void> _removeAccount(String accountId, {String? returnTo}) async {
    if (_session.disposed || accountId == 'default') return;
    if (_poolWorkers.containsKey(accountId)) stopPoolWorker(accountId);
    final wasActive = activeAccount.id == accountId;
    final nextList = _session.settings.accounts
        .where((a) => a.id != accountId)
        .toList();
    final canReturn = accounts.any(
      (a) => a.id != accountId && a.id == returnTo,
    );
    final nextActive = wasActive
        ? (canReturn ? returnTo! : 'default')
        : activeAccount.id;
    final next = _session.settings.copyWith(
      activeAccountId: nextActive,
      accounts: nextList,
    );
    if (wasActive) {
      await _switchProfile(next);
    } else {
      await _saveClientSettings(next);
    }
    if (_session.disposed ||
        _session.settings.accounts.any((account) => account.id == accountId)) {
      return;
    }
    if (_poolWorkers.containsKey(accountId)) stopPoolWorker(accountId);
    _removeAccountQueues(accountId);
    _draftProjects.remove(accountId);
    _draftTexts.removeWhere((key, _) => key.$1 == accountId);
    _draftAttachments.removeWhere((key, _) => key.$1 == accountId);
    _draftRevisions.removeWhere((key, _) => key.$1 == accountId);
    _startingConversations.removeWhere((key) => key.$1 == accountId);
  }

  Future<void> startLogin({String? loginHintEmail}) async {
    if (!_session.serverStatus.isRunning) {
      _session.lastError = 'Start language_server first before signing in.';
      _notify({});
      return;
    }
    final attempt = ++_loginAttempt;
    final context = _session.serverContext;
    bool isCurrent() =>
        !_session.disposed &&
        attempt == _loginAttempt &&
        context == _session.serverContext;
    if (_loginInProgress) {
      try {
        await rpc('CancelLogin');
      } catch (e) {
        _reportCaught('LOGIN', e, null, 'DEBUG');
      }
      if (!isCurrent()) return;
    }
    _loginInProgress = true;
    _loginUrl = null;
    _session.lastError = null;
    _notify({ChangeSlice.server});

    try {
      unawaited(
        rpc(
              'Login',
              const {},
              kLanguageServerService,
              const Duration(minutes: 10),
            )
            .then((resp) async {
              if (!isCurrent()) return;
              _authStatus = AuthStatus.fromAuthResult(resp);
              _loginInProgress = false;
              _loginUrl = null;
              _notify({ChangeSlice.server});
              await Future.wait([
                refreshAuthAndProfile(),
                refreshModels(),
                refreshConversations(),
              ]);
            })
            .catchError((Object e) {
              if (!isCurrent()) return;
              _loginInProgress = false;
              _loginUrl = null;
              final msg = e.toString();
              if (!msg.toLowerCase().contains('cancel')) {
                _session.lastError = msg;
              }
              unawaited(refreshAuthAndProfile());
              _notify({ChangeSlice.server});
            }),
      );

      // Poll GetLoginSession to store the loopback OAuth URL for manual reopen/copy.
      // Standalone language_server already opens the system browser via `open_start`,
      // so launching it again here would open a duplicate browser window.
      for (var i = 0; i < 25; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        if (!_loginInProgress || !isCurrent()) break;
        try {
          final sess = await rpc('GetLoginSession');
          if (!_loginInProgress || !isCurrent()) break;
          final rawUrl = sess['authUrl']?.toString() ?? '';
          if (rawUrl.isNotEmpty) {
            var finalUrl = rawUrl;
            final parsed = Uri.tryParse(rawUrl);
            if (parsed != null) {
              final nextParams = Map<String, String>.from(
                parsed.queryParameters,
              );
              if (loginHintEmail != null && loginHintEmail.trim().isNotEmpty) {
                nextParams['login_hint'] = loginHintEmail.trim();
              } else {
                nextParams['prompt'] = 'select_account consent';
              }
              finalUrl = parsed.replace(queryParameters: nextParams).toString();
            }
            _loginUrl = finalUrl;
            _notify({ChangeSlice.server});
            break;
          }
        } catch (e) {
          _reportCaught('LOGIN', e, null, 'DEBUG');
        }
      }
    } catch (e) {
      if (!isCurrent()) return;
      _loginInProgress = false;
      _session.lastError = e.toString();
      _notify({ChangeSlice.server});
    }
  }

  Future<void> reopenLoginUrl() async {
    final url = _loginUrl;
    if (url != null && url.isNotEmpty) {
      await _launchExternalUrl(url);
    }
  }

  Future<void> cancelLogin() async {
    final attempt = ++_loginAttempt;
    final context = _session.serverContext;
    final active = activeAccount;
    final returnTo = _loginReturnProfileId;
    _loginReturnProfileId = null;
    _autoLoginProfileId = null;
    _loginInProgress = false;
    _loginUrl = null;
    _notify({ChangeSlice.server});
    if (_session.serverStatus.isRunning) {
      try {
        await rpc('CancelLogin');
      } catch (e) {
        _reportCaught('LOGIN', e, null, 'DEBUG');
      }
    }
    if (_session.disposed ||
        context != _session.serverContext ||
        attempt != _loginAttempt ||
        active.id != activeAccount.id) {
      return;
    }
    if (active.isolated &&
        activeAccount.email.isEmpty &&
        !_authStatus.hasValidAuth) {
      await _removeAccount(active.id, returnTo: returnTo);
    }
  }

  Future<void> submitAuthCode(String code) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await rpc('SubmitLoginAuthCode', {'authCode': code.trim()});
      if (_session.disposed || context != _session.serverContext) return;
      await refreshAuthAndProfile();
      if (_session.disposed || context != _session.serverContext) return;
      await refreshModels();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> logout() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await rpc('AuthLogout');
      if (_session.disposed || context != _session.serverContext) return;
      _forgetActiveQuota();
      _authStatus = const AuthStatus();
      _notify({ChangeSlice.server});
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  bool _applyModelConfigData(Map<String, dynamic> payload) {
    final list = payload['clientModelConfigs'] as List<dynamic>? ?? const [];
    final parsed = list
        .whereType<Map<String, dynamic>>()
        .map(ModelOption.fromJson)
        .toList();
    if (parsed.isEmpty) return false;
    _models = parsed;
    final modes = payload['modelModes'] as List<dynamic>? ?? const [];
    if (modes.isNotEmpty || _modelModes.isEmpty) {
      _modelModes = modes
          .whereType<Map<String, dynamic>>()
          .map(ModelModeOption.fromJson)
          .toList();
    }
    return true;
  }

  void _scheduleModelsRetry(int context) {
    const delaysMs = [400, 1000, 2000, 4000];
    if (_modelsRetryAttempts >= delaysMs.length) return;
    if (_modelsRetryTimer?.isActive ?? false) return;
    final delay = Duration(milliseconds: delaysMs[_modelsRetryAttempts++]);
    _modelsRetryTimer = Timer(delay, () {
      _modelsRetryTimer = null;
      if (_session.disposed ||
          context != _session.serverContext ||
          !_session.serverStatus.isRunning) {
        return;
      }
      if (_models.isNotEmpty) return;
      unawaited(refreshModels());
    });
  }

  Future<void> refreshModels() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    var loaded = false;
    try {
      final resp = await rpc('GetCascadeModelConfigData');
      if (_session.disposed || context != _session.serverContext) return;
      loaded = _applyModelConfigData(resp);
      if (loaded) _notify({ChangeSlice.settings});
    } catch (_) {
      if (_session.disposed || context != _session.serverContext) return;
      try {
        final fallback = await rpc('GetCascadeModelConfigs');
        if (_session.disposed || context != _session.serverContext) return;
        loaded = _applyModelConfigData(fallback);
        if (loaded) _notify({ChangeSlice.settings});
      } catch (e) {
        _reportCaught('MODELS', e);
      }
    }

    if (!loaded && !_session.disposed && context == _session.serverContext) {
      try {
        final userResp = await rpc('GetUserStatus');
        if (_session.disposed || context != _session.serverContext) return;
        final us = userResp['userStatus'] as Map<String, dynamic>?;
        final embedded = us?['cascadeModelConfigData'];
        if (embedded is Map<String, dynamic>) {
          loaded = _applyModelConfigData(embedded);
          if (loaded) _notify({ChangeSlice.settings});
        }
      } catch (e) {
        _reportCaught('MODELS', e);
      }
    }

    if (_session.disposed || context != _session.serverContext) return;
    if (loaded || _models.isNotEmpty) {
      _modelsRetryTimer?.cancel();
      _modelsRetryTimer = null;
      _modelsRetryAttempts = 0;
    } else if (_session.serverStatus.isRunning &&
        _authStatus.failureSummary == null) {
      _scheduleModelsRetry(context);
    }
  }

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
    if (_draftProject?.id != proj?.id) {
      _newDraftRevision++;
      if (_activeCascadeId == null) _activeSelectionRevision++;
    }
    _draftProject = proj;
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
    final request = ++_projectSelectionRequest;
    final selection = _activeSelectionRevision;
    var workspace = _workspaceGeneration;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _projectSelectionRequest &&
        selection == _activeSelectionRevision &&
        workspace == _workspaceGeneration;

    final uris = <String>[];
    for (final raw in folderPathsOrUris) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final normalized = trimmed.startsWith('file://')
          ? trimmed
          : pathToFileUri(trimmed);
      if (!uris.any((u) => _sameWorkspace(u, normalized))) {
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
            project.workspaceUris.any((u) => _sameWorkspace(u, uris.first)),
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
          _projects = [
            created,
            ..._projects.where((project) => project.id != createdId),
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
      _projects = [
        created,
        ..._projects.where((project) => project.id != createdId),
      ];
      _notify({ChangeSlice.sidebar});
    }
    setExecutionMode(isRemote ? 'cloud' : 'local');
    startNewDraft(project: created, preserveDraft: true);
    return (ok: true, project: created, error: null);
  }

  bool _sameWorkspace(String first, String second) =>
      p.equals(fileUriToPath(first), fileUriToPath(second));

  Future<void> deleteProject(String projectId) async {
    if (!_session.serverStatus.isRunning || projectId.isEmpty) return;
    final context = _session.serverContext;
    try {
      await rpc('DeleteProject', {'id': projectId});
      if (_session.disposed || context != _session.serverContext) return;
      _conversationRefreshRequest++;
      _projects = _projects
          .where((project) => project.id != projectId)
          .toList();
      if (_draftProject?.id == projectId) {
        _draftProject = null;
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
    _localPermissionPreset = preset;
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
    final request = ++_conversationRefreshRequest;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _conversationRefreshRequest;
    try {
      final resp = await rpc('GetAllCascadeTrajectories', {
        'excludeSubtrajectories': true,
      });
      if (!current()) return;
      final summaries = resp['trajectorySummaries'];
      final byId = <String, ConversationSummary>{
        for (final entry in _streamedSummaries.entries)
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
            if (parsed.isCloud) _sessionCloudConversations.remove(id);
            if (parsed.isHiddenFromSidebar) {
              byId.remove(id);
              return;
            }
            if (_messageQueues.containsKey(id)) {
              final notIdle = val['notFullyIdle'];
              final state = _runState(
                val.containsKey('status') ? parsed.status : null,
                notIdle is bool ? !notIdle : null,
              );
              summaryUpdates[id] = (
                summary: parsed,
                state: state,
                prevStepCount: _summaryFor(id)?.stepCount ?? 0,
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
            for (final project in _projects)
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
                          (workspace) => _sameWorkspace(uri, workspace),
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
          _projects = parsedProjects;
        }
      } catch (e) {
        _reportCaught('PROJECTS', e);
      }
      if (!current()) return;

      // Keep cloud conversations created in this session visible with the cloud badge
      // even if the remote backend has not indexed them yet or ended in an error.
      _sessionCloudConversations.removeWhere(
        (id, _) => byId[id]?.isCloud == true,
      );
      for (final entry in _sessionCloudConversations.entries) {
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
      final previousListedActive = _listedSummary(_activeCascadeId);
      final previousSplit = _splitSummaryState;
      _conversations = parsed;
      for (final entry in summaryUpdates.entries) {
        final id = entry.key;
        if (id == _activeCascadeId || id == _splitCascadeId) continue;
        final queue = _messageQueues[id];
        if (queue == null) continue;
        final info = entry.value;
        final streamedStepCount = _streamedSummaries[id]?.stepCount ?? 0;
        final knownStepCount = _knownSteps[id]?.stepCount ?? 0;
        final minFreshStepCount = streamedStepCount > knownStepCount
            ? streamedStepCount
            : knownStepCount;
        if (info.summary.stepCount < minFreshStepCount) continue;
        final newStep = queue.pendingTurns.isNotEmpty
            ? _hasObservedSummaryStepCount(id, info.summary.stepCount)
            : info.summary.stepCount > info.prevStepCount;
        final state = info.state;
        if (state != null || newStep) {
          if (state != null) _conversationRunStates[id] = state;
          _updateQueueReadiness(
            id,
            ready: state?.idle == true,
            turnObserved: state?.idle == false || newStep,
          );
        }
      }
      _notify({
        ChangeSlice.sidebar,
        ChangeSlice.conversation,
        ..._summaryPaneChanges(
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
        _activeCascadeId != cascadeId ||
        _cloudSyncTimer?.isActive == true) {
      return;
    }
    final context = _session.serverContext;
    _cloudSyncTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (_session.disposed ||
          _inTray ||
          context != _session.serverContext ||
          _activeCascadeId != cascadeId ||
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
        _activeCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _activeSelectionRevision;
    final sync = (context: context, selection: revision);
    if (_activeSync == sync) return;
    _activeSync = sync;
    final previous = Map<int, ChatStep>.of(_activeSteps);
    try {
      final stepsResp = await rpc(
        'GetCascadeTrajectorySteps',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _activeSelectionRevision != revision) {
        return;
      }
      final rawSteps = stepsResp['steps'] as List<dynamic>? ?? const [];
      var stepsChanged = false;
      var newUserStep = false;
      for (var i = 0; i < rawSteps.length; i++) {
        final item = rawSteps[i];
        if (item is Map<String, dynamic> &&
            identical(_activeSteps[i], previous[i]) &&
            !jsonEquals(previous[i]?.raw, item)) {
          var step = ChatStep.fromJson(i, item);
          if (step.kind == ChatStepKind.userInput &&
              _activeSteps[i]?.kind != ChatStepKind.userInput) {
            newUserStep = true;
            step = _confirmUserStep(step);
          }
          _activeSteps[i] = step;
          stepsChanged = true;
        }
      }
      if (stepsChanged) {
        _invalidateSteps(split: false);
      }
      if (stepsChanged ||
          (rawSteps.isEmpty && !_knownSteps.containsKey(cascadeId))) {
        _recordKnownSteps(cascadeId, _activeSteps);
      }
      final previousRun = _stateFor(cascadeId);
      final previousExecutionStatus = _activeExecutionStatus;
      final hadPendingTurns =
          _messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      final turnObserved =
          _hasObservedPendingTurn(cascadeId, _activeSteps.values) ||
          (newUserStep && previous.isNotEmpty);
      // Reconcile stuck running/resuming state against streamed summary metadata.
      final summary =
          _streamedSummaries[cascadeId] ??
          _conversations.where((c) => c.cascadeId == cascadeId).firstOrNull;
      final lastStep = _activeSteps.isNotEmpty
          ? _activeSteps[_activeSteps.keys.reduce((a, b) => a > b ? a : b)]
          : null;
      final summaryCoversLastStep =
          lastStep?.kind != ChatStepKind.userInput ||
          (summary != null && summary.stepCount >= _activeSteps.length);
      if (summary != null &&
          !summary.notFullyIdle &&
          !summary.isRunning &&
          !summary.isWaitingForUser &&
          summaryCoversLastStep &&
          (activeIsRunning || _messageQueues[cascadeId]?.ready == false) &&
          lastStep?.isRunning != true &&
          lastStep?.waitingForInteraction != true) {
        _conversationRunStates[cascadeId] = (
          status: summary.status,
          idle: true,
        );
        _activeExecutionStatus = '';
        _updateQueueReadiness(
          cascadeId,
          ready: true,
          turnObserved: turnObserved,
        );
      } else if (turnObserved) {
        _updateQueueReadiness(cascadeId, ready: false, turnObserved: true);
      }
      final statusChanged =
          previousRun != _stateFor(cascadeId) ||
          hadPendingTurns !=
              (_messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true);
      if (stepsChanged ||
          statusChanged ||
          previousExecutionStatus != _activeExecutionStatus) {
        _notify({
          ChangeSlice.mainConversation,
          if (statusChanged && _splitCascadeId == cascadeId)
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
        _splitCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _splitSelectionRevision;
    final previous = Map<int, ChatStep>.of(_splitSteps);
    try {
      final stepsResp = await rpc(
        'GetCascadeTrajectorySteps',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _splitSelectionRevision != revision) {
        return;
      }
      final rawSteps = stepsResp['steps'] as List<dynamic>? ?? const [];
      var changed = false;
      var newUserStep = false;
      for (var i = 0; i < rawSteps.length; i++) {
        final item = rawSteps[i];
        if (item is Map<String, dynamic> &&
            identical(_splitSteps[i], previous[i]) &&
            !jsonEquals(previous[i]?.raw, item)) {
          var step = ChatStep.fromJson(i, item);
          if (step.kind == ChatStepKind.userInput &&
              _splitSteps[i]?.kind != ChatStepKind.userInput) {
            newUserStep = true;
            step = _confirmUserStep(step, split: true);
          }
          _splitSteps[i] = step;
          changed = true;
        }
      }
      if (changed) {
        _invalidateSteps(split: true);
      }
      if (changed ||
          (rawSteps.isEmpty && !_knownSteps.containsKey(cascadeId))) {
        _recordKnownSteps(cascadeId, _splitSteps);
      }
      final hadPendingTurns =
          _messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      final turnObserved =
          _hasObservedPendingTurn(cascadeId, _splitSteps.values) ||
          (newUserStep && previous.isNotEmpty);
      if (_activeCascadeId != cascadeId) {
        final summary =
            _streamedSummaries[cascadeId] ??
            _conversations.where((c) => c.cascadeId == cascadeId).firstOrNull;
        final lastStep = _splitSteps.isNotEmpty
            ? _splitSteps[_splitSteps.keys.reduce((a, b) => a > b ? a : b)]
            : null;
        final summaryCoversLastStep =
            lastStep?.kind != ChatStepKind.userInput ||
            (summary != null && summary.stepCount >= _splitSteps.length);
        if (summary != null &&
            !summary.notFullyIdle &&
            !summary.isRunning &&
            !summary.isWaitingForUser &&
            summaryCoversLastStep &&
            (_isConversationGenerating(cascadeId) ||
                _messageQueues[cascadeId]?.ready == false) &&
            lastStep?.isRunning != true &&
            lastStep?.waitingForInteraction != true) {
          _conversationRunStates[cascadeId] = (
            status: summary.status,
            idle: true,
          );
          _updateQueueReadiness(
            cascadeId,
            ready: true,
            turnObserved: turnObserved,
          );
          changed = true;
        } else if (turnObserved) {
          _updateQueueReadiness(cascadeId, ready: false, turnObserved: true);
        }
      } else if (turnObserved) {
        _updateQueueReadiness(cascadeId, ready: false, turnObserved: true);
      }
      final pendingChanged =
          hadPendingTurns !=
          (_messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true);
      if (changed || pendingChanged) {
        _notify({
          ChangeSlice.splitConversation,
          if (pendingChanged && _activeCascadeId == cascadeId)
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
    final revision = ++_splitSelectionRevision;
    final switching = _splitCascadeId != cascadeId;
    _optimisticSplitStep = null;
    _splitCascadeId = cascadeId;
    _splitIsSideQuestion = isSideQuestion;
    _splitSteps.clear();
    _invalidateSteps(split: true);
    if (switching) releaseInactiveCaches();
    _notify({ChangeSlice.splitConversation}, shellVisible: true);

    final startEpoch = _agentStateEpochFor(cascadeId);
    _watchConversation(cascadeId, split: true);

    try {
      final rawSteps = await _readTrajectoryHistory(
        cascadeId,
        isCurrent: () =>
            !_session.disposed &&
            context == _session.serverContext &&
            _splitSelectionRevision == revision,
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _splitSelectionRevision != revision) {
        return;
      }
      final observedTurn = _mergeTrajectoryHistory(
        _splitSteps,
        rawSteps,
        cascadeId: cascadeId,
      );
      if (observedTurn) {
        final lastStep = _splitSteps.isNotEmpty
            ? _splitSteps[_splitSteps.keys.last]
            : null;
        final receivedIdleDuringLoad =
            _activeCascadeId != cascadeId &&
            _hasObservedIdleAfterPendingTurns(cascadeId, startEpoch) &&
            lastStep?.isRunning != true &&
            lastStep?.waitingForInteraction != true &&
            lastStep?.kind != ChatStepKind.userInput;
        _updateQueueReadiness(
          cascadeId,
          ready: receivedIdleDuringLoad,
          turnObserved: true,
        );
      }
      _notify({
        ChangeSlice.splitConversation,
        if (observedTurn && _activeCascadeId == cascadeId)
          ChangeSlice.mainConversation,
      });
    } catch (e) {
      _reportCaught('OPEN_SPLIT', e);
    }
  }

  void closeSplitConversation({bool notify = true}) {
    _splitSelectionRevision++;
    _optimisticSplitStep = null;
    _stopWatch('agent_state_split');
    final closing = _splitCascadeId != null;
    _splitCascadeId = null;
    _splitIsSideQuestion = false;
    _splitSteps.clear();
    _invalidateSteps(split: true);
    if (notify) {
      if (closing) releaseInactiveCaches();
      _notify({ChangeSlice.splitConversation}, shellVisible: true);
    }
  }

  Future<void> cancelSplitRun() async {
    final cid = _splitCascadeId;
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

  bool _isConversationGenerating(String cascadeId) {
    if (_messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true) {
      return true;
    }
    final run = _stateFor(cascadeId);
    if (run.status.contains('RUNNING') || run.status.contains('WAITING')) {
      return true;
    }
    final summary = _summaryFor(cascadeId);
    if (!run.idle &&
        (summary?.backgroundTaskCount ?? 0) == 0 &&
        summary?.hasRunningSubagents != true) {
      return true;
    }
    if (run.status.isEmpty) {
      if (cascadeId == _activeCascadeId &&
          _activeSteps.values.lastOrNull?.isRunning == true) {
        return true;
      }
      if (cascadeId == _splitCascadeId &&
          _splitSteps.values.lastOrNull?.isRunning == true) {
        return true;
      }
    }
    return false;
  }

  Future<void> sendSplitMessage(
    String text, {
    bool forceImmediate = false,
  }) async {
    final cid = _splitCascadeId;
    if (cid == null) return;
    await _sendSplitMessageForId(
      cid,
      text.trim(),
      splitSelectedModel,
      forceImmediate: forceImmediate,
    );
  }

  Future<void> _sendSplitMessageForId(
    String cascadeId,
    String text,
    ModelOption? model, {
    bool forceImmediate = false,
  }) async {
    if (_session.disposed ||
        _session.switchingProfile ||
        text.isEmpty ||
        !_session.serverStatus.isRunning) {
      return;
    }
    if (_retryUnconfirmedSend(cascadeId, text, const [])) return;
    final request = _buildMessageRequest(
      isCloud: _isCloudConversation(cascadeId),
      model: model,
    );
    if (!forceImmediate &&
        _session.settings.queuedMessageDelivery != 'immediate' &&
        (_isConversationGenerating(cascadeId) ||
            _messageQueues.containsKey(cascadeId))) {
      final queue = _messageQueues.putIfAbsent(
        cascadeId,
        _ConversationMessageQueue.new,
      );
      queue.messages.add(
        QueuedChatMessage._(cascadeId, text, const [], request),
      );
      _notify(_conversationSlicesFor(cascadeId));
      unawaited(_dispatchQueuedMessage(cascadeId));
      return;
    }
    await _sendDirectMessage(cascadeId, text, const [], request);
  }

  /// Runs a `/btw` side question without changing the address of the send
  /// if the user picks a different split conversation during hydration.
  Future<bool> askSideQuestion(String question) async {
    final trimmed = question.trim();
    if (!_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    final selection = _splitSelectionRevision;
    final account = _conversationAccountRevision;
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
          _conversationAccountRevision != account) {
        return false;
      }
      final newId = resp['cascadeId']?.toString();
      if (newId == null || newId.isEmpty) {
        throw StateError('No side question was created');
      }
      final label = trimmed.isNotEmpty
          ? (trimmed.length > 48 ? '${trimmed.substring(0, 48)}…' : trimmed)
          : 'Side Question';
      _sideQuestions.removeWhere((e) => e.cascadeId == newId);
      _sideQuestions.insert(0, (cascadeId: newId, title: label));
      if (_splitSelectionRevision == selection) {
        await openSplitConversation(newId, isSideQuestion: true);
      } else {
        _notify({ChangeSlice.splitConversation});
      }
      if (!_session.disposed &&
          context == _session.serverContext &&
          _conversationAccountRevision == account &&
          _sideQuestions.any((e) => e.cascadeId == newId)) {
        await _sendSplitMessageForId(newId, trimmed, selModel);
      }
      return true;
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          _conversationAccountRevision != account) {
        return false;
      }
      _session.lastError = e.toString();
      _notify({});
      return false;
    }
  }

  ConversationSummary? _summaryFor(String cascadeId) =>
      _streamedSummaries[cascadeId] ?? _listedSummary(cascadeId);

  ({String status, bool idle}) _stateFor(String? cascadeId) {
    if (cascadeId == null) return (status: '', idle: true);
    final state = _conversationRunStates[cascadeId];
    if (state != null) return state;
    final summary = _summaryFor(cascadeId);
    return (
      status: summary?.status ?? '',
      idle:
          summary == null ||
          !(summary.notFullyIdle ||
              summary.isRunning ||
              summary.isWaitingForUser),
    );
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
    assert(identical(steps, _activeSteps) || identical(steps, _splitSteps));
    final previousLength = steps.length;
    for (var index = 0; index < rawSteps.length; index++) {
      final item = rawSteps[index];
      if (item is Map<String, dynamic>) {
        steps.putIfAbsent(index, () => ChatStep.fromJson(index, item));
      }
    }
    if (steps.length != previousLength) {
      _invalidateSteps(split: identical(steps, _splitSteps));
    }
    if (cascadeId == null) return false;
    _recordKnownSteps(cascadeId, steps);
    return _hasObservedPendingTurn(cascadeId, steps.values);
  }

  Future<void> selectConversation(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return;
    _recordBreadcrumb('select_conversation:$cascadeId');
    _cloudSyncTimer?.cancel();
    final revision = ++_activeSelectionRevision;
    final switching = _activeCascadeId != cascadeId;
    _activeCascadeId = cascadeId;
    _loadingConversation = true;
    _activeSteps.clear();
    _invalidateSteps(split: false);
    _optimisticUserStep = null;
    _stepTokenUsage.clear();
    _genCallUsage.clear();
    _diffRequest++;
    _activeDiffs = const [];
    _activeOpenElsewhere = false;
    _openElsewhereDismissed = false;
    _activeContextUsage = null;
    _activeExecutionStatus = '';
    _lastWaitingStepIndex = -1;
    if (switching) releaseInactiveCaches();
    _notify({ChangeSlice.mainConversation}, shellVisible: true);
    _scheduleNextPoll();

    // Subscribe to live agent state stream.
    final context = _session.serverContext;
    final startEpoch = _agentStateEpochFor(cascadeId);
    _watchConversation(cascadeId);

    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        _activeSelectionRevision == revision;
    var observedTurn = false;
    try {
      final rawSteps = await _readTrajectoryHistory(
        cascadeId,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      observedTurn = _mergeTrajectoryHistory(
        _activeSteps,
        rawSteps,
        cascadeId: cascadeId,
      );
    } catch (e) {
      _reportCaught('SELECT_CONVERSATION', e);
    } finally {
      if (isCurrent()) _loadingConversation = false;
    }

    if (!isCurrent()) return;
    if (observedTurn) {
      final lastStep = _activeSteps.isNotEmpty
          ? _activeSteps[_activeSteps.keys.last]
          : null;
      final receivedIdleDuringLoad =
          _hasObservedIdleAfterPendingTurns(cascadeId, startEpoch) &&
          lastStep?.isRunning != true &&
          lastStep?.waitingForInteraction != true &&
          lastStep?.kind != ChatStepKind.userInput;
      _updateQueueReadiness(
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
      if (observedTurn && _splitCascadeId == cascadeId)
        ChangeSlice.splitConversation,
    });
  }

  Future<void> _loadGeneratorMetadata(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _activeCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _activeSelectionRevision;
    try {
      final resp = await rpc(
        'GetCascadeTrajectoryGeneratorMetadata',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _activeSelectionRevision != revision) {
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
    final fallbackMaxStep = _activeSteps.isNotEmpty
        ? _activeSteps.keys.reduce((a, b) => a > b ? a : b)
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
          _stepTokenUsage[idx] = usage;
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
        _genCallUsage[key] = (maxStep: maxIdx, usage: usage);
      }
    }
  }

  void dismissQueuedMessage(QueuedChatMessage message) {
    final id = message._cascadeId;
    final queue = _messageQueues[id];
    if (queue == null ||
        message.sending ||
        message._editing ||
        !queue.messages.remove(message)) {
      return;
    }
    _pruneMessageQueue(id, queue);
    _notify(_conversationSlicesFor(id));
    unawaited(_dispatchQueuedMessage(id));
  }

  void retryQueuedMessage(QueuedChatMessage message) {
    final id = message._cascadeId;
    final queue = _messageQueues[id];
    if (queue == null ||
        message.sending ||
        message._editing ||
        message.error == null ||
        !queue.messages.contains(message)) {
      return;
    }
    message._error = null;
    _notify(_conversationSlicesFor(id));
    unawaited(_dispatchQueuedMessage(id));
  }

  void _pruneMessageQueue(String id, _ConversationMessageQueue queue) {
    if (queue.ready &&
        queue.pendingTurns.isEmpty &&
        queue.inFlight == 0 &&
        queue.messages.isEmpty) {
      _messageQueues.remove(id);
    }
  }

  int _agentStateEpochFor(String cascadeId) =>
      _agentStateEpochs[cascadeId] ?? 0;

  void _bumpAgentStateEpoch(String cascadeId) {
    _agentStateEpochs[cascadeId] = (_agentStateEpochs[cascadeId] ?? 0) + 1;
  }

  void _recordKnownSteps(String cascadeId, SplayTreeMap<int, ChatStep> steps) {
    final snap = _knownSteps[cascadeId] ??= _KnownStepSnapshot();
    snap.stepCount = steps.isEmpty ? 0 : steps.keys.last + 1;
    snap.userInputs
      ..clear()
      ..addEntries([
        for (final entry in steps.entries)
          if (entry.value.kind == ChatStepKind.userInput)
            MapEntry(entry.key, entry.value.text.trim()),
      ]);
  }

  void _recordKnownStepUpdate(String cascadeId, int stepIdx, ChatStep step) {
    final snap = _knownSteps[cascadeId] ??= _KnownStepSnapshot();
    if (stepIdx + 1 > snap.stepCount) {
      snap.stepCount = stepIdx + 1;
    }
    if (step.kind == ChatStepKind.userInput) {
      snap.userInputs[stepIdx] = step.text.trim();
    } else {
      snap.userInputs.remove(stepIdx);
    }
  }

  PendingTurn _createPendingTurn(
    String cascadeId,
    String text,
    List<PendingAttachment> attachments,
    _ConversationMessageQueue queue,
  ) {
    final trimmed = text.trim();
    final media = [
      for (final attachment in attachments)
        (
          mimeType: attachment.mimeType.toLowerCase(),
          data: attachment.base64Data,
        ),
    ];
    var baselineMatchingUserInputs = 0;
    var knownStepCount = 0;
    final steps = cascadeId == _activeCascadeId && !_loadingConversation
        ? _activeSteps
        : (cascadeId == _splitCascadeId && _splitSteps.isNotEmpty
              ? _splitSteps
              : null);
    if (steps != null) {
      knownStepCount = steps.isEmpty ? 0 : steps.keys.last + 1;
      baselineMatchingUserInputs = steps.values
          .where((step) => PendingTurn._matchesStep(step, trimmed, media))
          .length;
    } else {
      final snap = _knownSteps[cascadeId];
      if (snap != null) {
        knownStepCount = snap.stepCount;
        baselineMatchingUserInputs = snap.userInputs.values
            .where((text) => text == trimmed)
            .length;
      }
    }

    for (final existing in queue.pendingTurns) {
      if (existing.text == trimmed && listEquals(existing.attachments, media)) {
        baselineMatchingUserInputs++;
      }
    }

    final summaryStepCount = _summaryFor(cascadeId)?.stepCount ?? 0;
    final baselineSummaryStepCount = summaryStepCount > knownStepCount
        ? summaryStepCount
        : knownStepCount;

    return PendingTurn(
      text: trimmed,
      attachments: media,
      baselineMatchingUserInputs: baselineMatchingUserInputs,
      baselineSummaryStepCount: baselineSummaryStepCount,
      createdAgentStateEpoch: _agentStateEpochFor(cascadeId),
    );
  }

  bool _hasObservedPendingTurn(String cascadeId, Iterable<ChatStep> steps) {
    final queue = _messageQueues[cascadeId];
    if (queue == null || queue.pendingTurns.isEmpty) return false;
    for (final turn in queue.pendingTurns) {
      if (turn.isObservedInSteps(steps)) return true;
    }
    return false;
  }

  bool _hasObservedIdleAfterPendingTurns(String cascadeId, int startEpoch) {
    final currentEpoch = _agentStateEpochFor(cascadeId);
    if (currentEpoch <= startEpoch || !_stateFor(cascadeId).idle) return false;
    final queue = _messageQueues[cascadeId];
    if (queue == null || queue.pendingTurns.isEmpty) return false;
    for (final turn in queue.pendingTurns) {
      if (currentEpoch <= turn.createdAgentStateEpoch) return false;
    }
    return true;
  }

  bool _hasObservedSummaryStepCount(String cascadeId, int stepCount) {
    final queue = _messageQueues[cascadeId];
    if (queue == null || queue.pendingTurns.isEmpty) return false;
    for (final turn in queue.pendingTurns) {
      if (stepCount > turn.baselineSummaryStepCount) return true;
    }
    return false;
  }

  bool _isPendingTurnObservedAfterSend(
    String cascadeId,
    PendingTurn turn,
    Map<String, dynamic> rpcResponse,
  ) {
    final rawSteps =
        rpcResponse['steps'] ??
        (rpcResponse['trajectory'] is Map<String, dynamic>
            ? (rpcResponse['trajectory'] as Map<String, dynamic>)['steps']
            : null);
    if (rawSteps is List<dynamic> && rawSteps.isNotEmpty) {
      final parsed = <ChatStep>[];
      for (var i = 0; i < rawSteps.length; i++) {
        final item = rawSteps[i];
        if (item is Map<String, dynamic>) {
          parsed.add(ChatStep.fromJson(i, item));
        }
      }
      if (turn.isObservedInSteps(parsed)) return true;
    }
    final singleStep = rpcResponse['step'];
    if (singleStep is Map<String, dynamic>) {
      final parsed = ChatStep.fromJson(
        (rpcResponse['stepIndex'] as num?)?.toInt() ?? 0,
        singleStep,
      );
      if (turn.matchesStep(parsed)) return true;
    }
    if (cascadeId == _activeCascadeId &&
        !_loadingConversation &&
        turn.isObservedInSteps(_activeSteps.values)) {
      return true;
    }
    if (cascadeId == _splitCascadeId &&
        _splitSteps.isNotEmpty &&
        turn.isObservedInSteps(_splitSteps.values)) {
      return true;
    }
    final summary = _summaryFor(cascadeId);
    if (summary != null && summary.stepCount > turn.baselineSummaryStepCount) {
      return true;
    }
    return false;
  }

  void _updateQueueReadiness(
    String id, {
    required bool ready,
    bool turnObserved = false,
  }) {
    if (_session.switchingProfile) return;
    final profileId = activeAccount.id;
    final queue = _messageQueues[id];
    if (queue == null) return;
    if (turnObserved) queue.pendingTurns.clear();
    if (ready && queue.pendingTurns.isNotEmpty) return;
    queue.ready = ready;
    if (ready) {
      _pruneMessageQueue(id, queue);
      // Apply every event in the current backend batch before sending.
      scheduleMicrotask(() {
        if (profileId == activeAccount.id) {
          unawaited(_dispatchQueuedMessage(id));
        }
      });
    }
  }

  Future<void> _dispatchQueuedMessage(String id) async {
    if (_session.disposed ||
        _session.switchingProfile ||
        !_session.serverStatus.isRunning) {
      return;
    }
    final queues = _messageQueues;
    final queue = queues[id];
    final message = queue?.messages.firstOrNull;
    if (queue == null ||
        !queue.ready ||
        message == null ||
        message.sending ||
        message._editing ||
        message.error != null) {
      return;
    }
    message._sending = true;
    final error = await _transmitMessage(message, queue);
    if (_session.disposed || !identical(queues[id], queue)) return;
    message._sending = false;
    if (error == null) {
      queue.messages.remove(message);
    } else {
      message._error = error.toString();
    }
    if (!identical(_messageQueues, queues)) return;
    _pruneMessageQueue(id, queue);
    _notify(_conversationSlicesFor(id));
    if (error == null) unawaited(_dispatchQueuedMessage(id));
  }

  void dismissOpenElsewhereBanner() {
    if (_openElsewhereDismissed) return;
    _openElsewhereDismissed = true;
    _notify({ChangeSlice.mainConversation});
  }

  Future<void> reloadActiveConversation() async {
    final cid = _activeCascadeId;
    if (cid == null || !_session.serverStatus.isRunning) return;
    await selectConversation(cid);
  }

  void startNewDraft({ProjectItem? project, bool preserveDraft = false}) {
    _stopWatch('agent_state');
    _cloudSyncTimer?.cancel();
    final currentKey = _draftKey(null);
    final hasUnsentDraft =
        _draftTexts.containsKey(currentKey) ||
        _draftAttachments.containsKey(currentKey) ||
        _startingConversations.contains(currentKey);
    _activeSelectionRevision++;
    _newDraftRevision++;
    final switching = _activeCascadeId != null;
    _activeCascadeId = null;
    _loadingConversation = false;
    _draftProject =
        project ?? (preserveDraft && hasUnsentDraft ? _draftProject : null);
    _localPermissionPreset = null;
    _activeSteps.clear();
    _invalidateSteps(split: false);
    _optimisticUserStep = null;
    _stepTokenUsage.clear();
    _genCallUsage.clear();
    _diffRequest++;
    _activeDiffs = const [];
    _activeOpenElsewhere = false;
    _openElsewhereDismissed = false;
    _activeContextUsage = null;
    _activeExecutionStatus = '';
    _lastWaitingStepIndex = -1;
    if (switching) releaseInactiveCaches();
    if (!preserveDraft) clearDraft(null);
    _notify({ChangeSlice.mainConversation}, shellVisible: true);
  }

  Future<String?> createNewConversation({String? workspaceUri}) async {
    if (!_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    final selection = _activeSelectionRevision;
    final account = _conversationAccountRevision;
    try {
      final isCloud = _session.settings.executionMode == 'cloud';
      final CloudEnvironmentInfo? selectedCapsule =
          isCloud && _session.cloudEnvironments.isNotEmpty
          ? _session.cloudEnvironments.firstWhere(
              (e) => e.isDefault,
              orElse: () => _session.cloudEnvironments.first,
            )
          : null;

      final proj = _draftProject;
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
          account != _conversationAccountRevision) {
        return null;
      }
      final id = resp['cascadeId']?.toString();
      if (id != null && id.isNotEmpty) {
        if (isCloud) {
          final now = DateTime.now();
          _sessionCloudConversations[id] = ConversationSummary(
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
            account != _conversationAccountRevision) {
          return null;
        }
        if (_activeSelectionRevision == selection) {
          unawaited(selectConversation(id));
        }
      }
      return id;
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          account != _conversationAccountRevision) {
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
  }) async {
    final trimmed = text.trim();
    if (_session.disposed ||
        _session.switchingProfile ||
        (trimmed.isEmpty && attachments.isEmpty) ||
        !_session.serverStatus.isRunning) {
      return;
    }

    final context = _session.serverContext;
    final sourceDraft = captureChatDraft();
    final selectedId = _activeCascadeId;
    final wasActivelyGenerating = selectedId != null && activeGenerating;
    final isCloudConv = activeIsCloud;
    final model = selectedModelOption;
    final request = _buildMessageRequest(isCloud: isCloudConv, model: model);
    final staged = List<PendingAttachment>.unmodifiable(attachments);

    var cascadeId = selectedId;
    if (cascadeId == null) {
      if (!_startingConversations.add(sourceDraft._key)) return;
      _notify({ChangeSlice.mainConversation});
      try {
        cascadeId = await createNewConversation();
      } finally {
        _startingConversations.remove(sourceDraft._key);
        if (sourceDraft._key.$1 == activeAccount.id) {
          _notify({ChangeSlice.mainConversation});
        }
      }
      if (_session.disposed) return;
      if (cascadeId == null ||
          context != _session.serverContext ||
          sourceDraft._accountRevision != _conversationAccountRevision) {
        if ((_draftRevisions[sourceDraft._key] ?? 0) == sourceDraft._revision &&
            accounts.any((account) => account.id == sourceDraft._key.$1)) {
          final current = _draftTexts[sourceDraft._key] ?? '';
          _writeDraftText(
            sourceDraft._key,
            [trimmed, current].where((text) => text.isNotEmpty).join('\n'),
          );
          _writeDraftAttachments(sourceDraft._key, [
            ...?_draftAttachments[sourceDraft._key],
            ...staged,
          ]);
        }
        return;
      }
    }
    if (_retryUnconfirmedSend(cascadeId, trimmed, staged)) return;

    final cached = _sessionCloudConversations[cascadeId];
    if (trimmed.isNotEmpty && cached?.title == 'Cloud Conversation') {
      final shortTitle = trimmed.length > 48
          ? '${trimmed.substring(0, 48)}…'
          : trimmed;
      _sessionCloudConversations[cascadeId] = ConversationSummary(
        cascadeId: cached!.cascadeId,
        trajectoryId: cached.trajectoryId,
        title: shortTitle,
        snippet: trimmed,
        lastModifiedTime: DateTime.now(),
        createdTime: cached.createdTime,
        isCloud: true,
      );
    }
    if (!forceImmediate &&
        _session.settings.queuedMessageDelivery != 'immediate' &&
        (wasActivelyGenerating || _messageQueues.containsKey(cascadeId))) {
      final queue = _messageQueues.putIfAbsent(
        cascadeId,
        _ConversationMessageQueue.new,
      );
      queue.messages.add(
        QueuedChatMessage._(cascadeId, trimmed, staged, request),
      );
      _notify(_conversationSlicesFor(cascadeId));
      unawaited(_dispatchQueuedMessage(cascadeId));
      return;
    }

    await _sendDirectMessage(
      cascadeId,
      trimmed,
      staged,
      request,
      recoveryDraft: selectedId == null ? null : sourceDraft,
    );
  }

  Future<void> _sendDirectMessage(
    String cascadeId,
    String text,
    List<PendingAttachment> attachments,
    Map<String, dynamic> request, {
    ChatDraftTarget? recoveryDraft,
  }) async {
    final queues = _messageQueues;
    final queue = queues.putIfAbsent(
      cascadeId,
      () =>
          _ConversationMessageQueue()
            ..ready = !_isConversationGenerating(cascadeId),
    );
    final message = QueuedChatMessage._(cascadeId, text, attachments, request);
    final error = await _transmitMessage(message, queue);
    if (_session.disposed || !identical(queues[cascadeId], queue)) return;
    final current =
        identical(_messageQueues, queues) && !_session.switchingProfile;
    if (error != null) {
      if (current && cascadeId == _activeCascadeId) {
        _session.lastError = error.toString();
      }
      if (current &&
          message._unconfirmedTurn == null &&
          recoveryDraft != null &&
          cascadeId == _activeCascadeId &&
          queue.messages.isEmpty &&
          _isCurrentDraft(recoveryDraft) &&
          !_draftTexts.containsKey(recoveryDraft._key) &&
          !_draftAttachments.containsKey(recoveryDraft._key)) {
        setDraftText(cascadeId, text);
        setDraftAttachments(cascadeId, attachments);
      } else {
        queue.messages.add(message.._error = error.toString());
      }
    }
    if (!current) return;
    _pruneMessageQueue(cascadeId, queue);
    _notify(_conversationSlicesFor(cascadeId));
    if (error == null) unawaited(_dispatchQueuedMessage(cascadeId));
  }

  ChatStep _optimisticMessage(
    String text,
    List<PendingAttachment> attachments,
  ) {
    final now = DateTime.now();
    return ChatStep(
      index: -1,
      kind: ChatStepKind.userInput,
      rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
      status: 'CORTEX_STEP_STATUS_DONE',
      text: text,
      title: 'You',
      startedAt: now,
      completedAt: now,
      mediaBase64: attachments,
    );
  }

  ChatStep _confirmUserStep(ChatStep step, {bool split = false}) {
    final optimistic = split ? _optimisticSplitStep : _optimisticUserStep;
    if (optimistic == null || optimistic.text.trim() != step.text.trim()) {
      return step;
    }
    if (split) {
      _optimisticSplitStep = null;
    } else {
      _optimisticUserStep = null;
    }
    if (step.mediaBase64.isNotEmpty || optimistic.mediaBase64.isEmpty) {
      return step;
    }
    return ChatStep(
      index: step.index,
      kind: step.kind,
      rawType: step.rawType,
      status: step.status,
      text: step.text,
      thinking: step.thinking,
      thinkingDuration: step.thinkingDuration,
      startedAt: step.startedAt,
      completedAt: step.completedAt,
      title: step.title,
      subtitle: step.subtitle,
      fileUri: step.fileUri,
      codeOrOutput: step.codeOrOutput,
      exitCode: step.exitCode,
      messageId: step.messageId,
      modelLabel: step.modelLabel,
      isArtifact: step.isArtifact,
      waitingForInteraction: step.waitingForInteraction,
      requestedInteraction: step.requestedInteraction,
      mediaBase64: optimistic.mediaBase64,
      checklistItems: step.checklistItems,
      raw: step.raw,
    );
  }

  bool _retryUnconfirmedSend(
    String cascadeId,
    String text,
    List<PendingAttachment> attachments,
  ) {
    final message = _messageQueues[cascadeId]?.messages
        .where(
          (item) =>
              item._unconfirmedTurn?.text == text &&
              listEquals(item.attachments, attachments),
        )
        .firstOrNull;
    if (message == null) return false;
    retryQueuedMessage(message);
    return true;
  }

  Future<bool> _reconcileSend(
    String cascadeId,
    PendingTurn turn,
    bool Function() current,
  ) async {
    final params = {'cascadeId': cascadeId};
    Future<Map<String, dynamic>> readSteps() => rpc(
      'GetCascadeTrajectorySteps',
      params,
      kLanguageServerService,
      const Duration(seconds: 12),
    );
    Object? stepsOf(Map<String, dynamic> response) {
      final trajectory = response['trajectory'];
      return response['steps'] ??
          (trajectory is Map ? trajectory['steps'] : null);
    }

    var response = await readSteps();
    var rawSteps = stepsOf(response);
    if ((rawSteps == null || (rawSteps is List && rawSteps.isEmpty)) &&
        current()) {
      await rpc(
        'LoadTrajectory',
        params,
        kLanguageServerService,
        const Duration(seconds: 12),
      );
      if (current()) {
        response = await readSteps();
        rawSteps = stepsOf(response);
      }
    }
    if (!current()) {
      throw StateError('Account changed while checking the previous send.');
    }
    if (rawSteps is! List || rawSteps.length < turn.baselineSummaryStepCount) {
      throw StateError(
        'Could not verify the previous send from the conversation history.',
      );
    }
    var earlierMatches = 0;
    var newMatches = 0;
    var ambiguous = false;
    for (var index = 0; index < rawSteps.length; index++) {
      final raw = rawSteps[index];
      if (raw is! Map<String, dynamic>) {
        throw StateError(
          'Could not read the conversation step at index $index.',
        );
      }
      final step = ChatStep.fromJson(index, raw);
      if (step.kind != ChatStepKind.userInput || step.text.trim() != turn.text) {
        continue;
      }
      if (turn.matchesStep(step)) {
        if (index < turn.baselineSummaryStepCount) {
          earlierMatches++;
        } else {
          newMatches++;
        }
      } else if (index >= turn.baselineSummaryStepCount) {
        final media = PendingTurn._stepAttachments(step);
        ambiguous |=
            media == null || (media.isEmpty && turn.attachments.isNotEmpty);
      }
    }
    if (ambiguous ||
        newMatches > 1 ||
        (newMatches == 1 &&
            earlierMatches + newMatches <= turn.baselineMatchingUserInputs)) {
      throw StateError(
        'Could not confirm the previous send from the conversation history.',
      );
    }
    if (newMatches == 1) return true;
    final trajectory = response['trajectory'];
    final status =
        (response['status'] ??
                (trajectory is Map ? trajectory['status'] : null))
            ?.toString()
            .toUpperCase();
    if (status?.contains('RUNNING') == true ||
        status?.contains('WAITING') == true) {
      throw StateError(
        'The conversation is still active. Check the previous send again when it is idle.',
      );
    }
    return false;
  }

  Future<Object?> _transmitMessage(
    QueuedChatMessage message,
    _ConversationMessageQueue queue,
  ) async {
    final cascadeId = message._cascadeId;
    final context = _session.serverContext;
    bool current() =>
        !_session.disposed &&
        !_session.switchingProfile &&
        context == _session.serverContext &&
        identical(_messageQueues[cascadeId], queue);
    final unconfirmed = message._unconfirmedTurn;
    if (unconfirmed != null) {
      try {
        final landed = await _reconcileSend(cascadeId, unconfirmed, current);
        if (!current()) {
          return StateError(
            'Account changed while checking the previous send.',
          );
        }
        if (landed) {
          queue.ready = false;
          unawaited(refreshConversations());
          return null;
        }
        message._unconfirmedTurn = null;
      } catch (e) {
        _reportCaught('RECONCILE_SEND', e);
        return e;
      }
    }

    final text = message.text;
    final attachments = message.attachments;
    final turn = _createPendingTurn(cascadeId, text, attachments, queue);
    if (queue.pendingTurns.isEmpty) queue.readyBeforeSend = queue.ready;
    queue.ready = false;
    queue.pendingTurns.add(turn);
    queue.inFlight++;
    final optimistic = _optimisticMessage(text, attachments);
    if (_activeCascadeId == cascadeId) {
      _optimisticUserStep = optimistic;
      _invalidateSteps(split: false);
    }
    if (_splitCascadeId == cascadeId) {
      _optimisticSplitStep = optimistic;
      _invalidateSteps(split: true);
    }

    try {
      if (_activeCascadeId == cascadeId && activeIsCloud) {
        _ensureCloudSyncTimer(cascadeId);
      }
      final response = rpc('SendUserCascadeMessage', {
        ...message._request,
        'cascadeId': cascadeId,
        'items': [
          if (text.isNotEmpty) {'text': text},
        ],
        if (attachments.isNotEmpty)
          'media': [
            for (final attachment in attachments) attachment.toMediaJson(),
          ],
      });
      _notify(_conversationSlicesFor(cascadeId));
      _scheduleNextPoll();
      final rpcResp = await response;
      if (current()) {
        if (queue.pendingTurns.contains(turn) &&
            _isPendingTurnObservedAfterSend(cascadeId, turn, rpcResp)) {
          _updateQueueReadiness(cascadeId, ready: false, turnObserved: true);
        }
        unawaited(refreshConversations());
      }
      return null;
    } catch (e) {
      final timedOut =
          e is TimeoutException ||
          RegExp(
            r'timed out|deadline[_ ]exceeded',
            caseSensitive: false,
          ).hasMatch('$e');
      if (timedOut || !current()) {
        message._unconfirmedTurn = turn;
        if (current()) {
          try {
            final landed = await _reconcileSend(cascadeId, turn, current);
            if (current() && landed) {
              queue.pendingTurns.remove(turn);
              unawaited(refreshConversations());
              return null;
            }
          } catch (error) {
            _reportCaught('RECONCILE_SEND', error);
          }
        }
      }
      if (queue.pendingTurns.remove(turn) && queue.pendingTurns.isEmpty) {
        queue.ready = queue.readyBeforeSend;
      }
      if (!current()) return e;
      if (identical(_optimisticUserStep, optimistic)) {
        _optimisticUserStep = null;
        _invalidateSteps(split: false);
      }
      if (identical(_optimisticSplitStep, optimistic)) {
        _optimisticSplitStep = null;
        _invalidateSteps(split: true);
      }
      return e;
    } finally {
      queue.inFlight--;
    }
  }

  Future<bool> revertToStep(
    int stepIndex, {
    bool conversationOnly = false,
  }) async {
    final id = _activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning || stepIndex < 0) {
      return false;
    }
    final context = _session.serverContext;
    final selection = _activeSelectionRevision;
    try {
      await rpc('RevertToCascadeStep', {
        'cascadeId': id,
        'stepIndex': stepIndex,
        'conversationOnly': conversationOnly,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          _activeSelectionRevision != selection) {
        return false;
      }
      final reloads = <Future<void>>[selectConversation(id)];
      if (_splitCascadeId == id) {
        reloads.add(
          openSplitConversation(id, isSideQuestion: _splitIsSideQuestion),
        );
      }
      await Future.wait(reloads);
      return !_session.disposed &&
          context == _session.serverContext &&
          _activeSelectionRevision == selection + 1;
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          _activeSelectionRevision != selection) {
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
    final id = _activeCascadeId;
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
    final account = _conversationAccountRevision;
    try {
      await rpc('DeleteCascadeTrajectory', {'cascadeId': cascadeId});
      if (_session.disposed ||
          context != _session.serverContext ||
          account != _conversationAccountRevision) {
        return;
      }
      _streamedSummaries.remove(cascadeId);
      _sessionCloudConversations.remove(cascadeId);
      _messageQueues.remove(cascadeId);
      _knownSteps.remove(cascadeId);
      _agentStateEpochs.remove(cascadeId);
      _conversationRunStates.remove(cascadeId);
      clearDraft(cascadeId);
      clearDraft(cascadeId, split: true);
      _sideQuestions.removeWhere((q) => q.cascadeId == cascadeId);
      _conversations = _conversations
          .where((c) => c.cascadeId != cascadeId)
          .toList();
      if (_splitCascadeId == cascadeId) closeSplitConversation();
      if (_activeCascadeId == cascadeId) startNewDraft(preserveDraft: true);
      _notify({ChangeSlice.sidebar, ChangeSlice.conversation});
      await refreshConversations();
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          account != _conversationAccountRevision) {
        return;
      }
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> forkActiveConversation() async {
    final id = _activeCascadeId;
    if (id == null) return;
    await forkConversation(id);
  }

  Future<void> forkConversation(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final selection = _activeSelectionRevision;
    final account = _conversationAccountRevision;
    try {
      final resp = await rpc('ForkConversation', {'cascadeId': cascadeId});
      final newId =
          resp['cascadeId']?.toString() ?? resp['newCascadeId']?.toString();
      if (_session.disposed ||
          context != _session.serverContext ||
          _conversationAccountRevision != account) {
        return;
      }
      await refreshConversations();
      if (!_session.disposed &&
          context == _session.serverContext &&
          _activeSelectionRevision == selection &&
          newId != null &&
          newId.isNotEmpty) {
        await selectConversation(newId);
      }
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          _conversationAccountRevision != account) {
        return;
      }
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<String?> exportActiveMarkdown() async {
    final id = _activeCascadeId;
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
    final id = cascadeId ?? _activeCascadeId;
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

  Future<void> refreshActiveDiffs() async {
    final id = _activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final request = ++_diffRequest;
      final resp = await rpc('GetTrajectoryFileDiffs', {'conversationId': id});
      if (_session.disposed ||
          context != _session.serverContext ||
          _activeCascadeId != id ||
          request != _diffRequest) {
        return;
      }
      final raw = resp['diffs'] as List<dynamic>? ?? const [];
      _activeDiffs = raw
          .whereType<Map<String, dynamic>>()
          .map(FileDiffItem.fromJson)
          .where((d) => !d.isNoop)
          .toList();
      _notify({ChangeSlice.workspace});
    } catch (e) {
      _reportCaught('DIFFS', e);
    }
  }

  bool beginQueuedMessageEdit(QueuedChatMessage message) {
    if (message.sending ||
        message._editing ||
        message._unconfirmedTurn != null ||
        _messageQueues[_activeCascadeId]?.messages.contains(message) != true) {
      return false;
    }
    message._editing = true;
    _notify(_conversationSlicesFor(message._cascadeId));
    return true;
  }

  void finishQueuedMessageEdit(QueuedChatMessage message, String? newText) {
    final id = message._cascadeId;
    final queue = _messageQueues[id];
    if (!message._editing || queue?.messages.contains(message) != true) {
      message._editing = false;
      return;
    }
    final trimmed = newText?.trim();
    if (trimmed != null &&
        (trimmed.isNotEmpty || message.attachments.isNotEmpty)) {
      message._text = trimmed;
      message._error = null;
    }
    message._editing = false;
    _notify(_conversationSlicesFor(id));
    unawaited(_dispatchQueuedMessage(id));
  }

  /// Launches a new independent AgyClient window, optionally opening [workspaceUri].
  Future<void> openNewWindow({String? workspaceUri}) async {
    try {
      final exe = Platform.resolvedExecutable;
      final args = <String>[
        if (workspaceUri != null && workspaceUri.isNotEmpty) ...[
          '--workspace',
          workspaceUri,
        ],
      ];
      await Process.start(exe, args, mode: ProcessStartMode.detached);
    } catch (e) {
      _session.lastError = 'Failed to open new window: $e';
      _notify({});
    }
  }

  bool get gitWorkingTreeBusy => _gitWorkingTreeBusy;

  Future<bool> revertFileDiff(FileDiffItem diff, {String? patched}) {
    final content = patched ?? diff.originalContent;
    return _applyReviewChange(
      diff,
      expected: utf8.encode(diff.modifiedContent),
      replacement:
          patched == null && diff.isNewFile && diff.originalContent.isEmpty
          ? null
          : utf8.encode(content),
      text: content,
    );
  }

  List<String> _reviewWorkspaceRoots() {
    final roots = <String>[];
    final activeWs = _activeRepoFsPath;
    if (activeWs != null && activeWs.isNotEmpty) {
      roots.add(activeWs);
    } else {
      final conv = activeConversationSummary;
      if (conv != null) {
        for (final uri in conv.workspaceUris) {
          final fs = fileUriToPath(uri);
          if (fs.isNotEmpty) roots.add(fs);
        }
      }
    }
    return roots;
  }

  static File _validateReviewTargetFile(String uri, List<String> roots) {
    final rawPath = fileUriToPath(uri);
    if (rawPath.isEmpty) {
      throw StateError('Invalid file path');
    }
    final filePath = p.normalize(p.absolute(rawPath));
    if (roots.isEmpty) {
      throw StateError('No active workspace for review revert');
    }

    String? matchedRoot;
    for (final rawRoot in roots) {
      final normRoot = p.normalize(p.absolute(rawRoot));
      final rootType = FileSystemEntity.typeSync(normRoot, followLinks: false);
      if (rootType == FileSystemEntityType.link ||
          FileSystemEntity.isLinkSync(normRoot)) {
        continue;
      }
      if (p.isWithin(normRoot, filePath)) {
        matchedRoot = normRoot;
        break;
      }
      try {
        final resolvedRoot = p.normalize(
          Directory(normRoot).resolveSymbolicLinksSync(),
        );
        if (p.isWithin(resolvedRoot, filePath)) {
          matchedRoot = resolvedRoot;
          break;
        }
      } on FileSystemException {
        continue;
      }
    }
    if (matchedRoot == null) {
      throw StateError('Refusing to revert outside the active workspace');
    }

    var dir = p.dirname(filePath);
    while (!p.equals(dir, matchedRoot)) {
      if (!p.isWithin(matchedRoot, dir)) {
        throw StateError('Refusing to revert outside the active workspace');
      }
      final dirType = FileSystemEntity.typeSync(dir, followLinks: false);
      if (dirType == FileSystemEntityType.link ||
          FileSystemEntity.isLinkSync(dir)) {
        throw StateError('Refusing to traverse symlinked directory: $dir');
      }
      if (dirType != FileSystemEntityType.directory &&
          dirType != FileSystemEntityType.notFound) {
        throw StateError('Expected directory inside workspace: $dir');
      }
      dir = p.dirname(dir);
    }

    final targetType = FileSystemEntity.typeSync(filePath, followLinks: false);
    if (targetType == FileSystemEntityType.link ||
        FileSystemEntity.isLinkSync(filePath)) {
      throw StateError('Refusing to follow symlink target: $filePath');
    }
    if (targetType != FileSystemEntityType.file &&
        targetType != FileSystemEntityType.notFound) {
      throw StateError('Only regular files can be reverted');
    }
    return File(filePath);
  }

  static void _checkReviewBase(File file, File? pin, List<int> expected) {
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (pin == null &&
        type == FileSystemEntityType.notFound &&
        expected.isEmpty) {
      return;
    }
    if (pin != null &&
        type == FileSystemEntityType.file &&
        FileSystemEntity.identicalSync(file.path, pin.path)) {
      final input = file.openSync();
      try {
        if (input.lengthSync() == expected.length) {
          var offset = 0;
          while (offset < expected.length) {
            final part = input.readSync(
              min(64 * 1024, expected.length - offset),
            );
            if (part.isEmpty) break;
            for (final byte in part) {
              if (byte != expected[offset]) {
                throw StateError('File changed on disk. Refresh Review first.');
              }
              offset++;
            }
          }
          if (offset == expected.length &&
              input.readByteSync() == -1 &&
              FileSystemEntity.identicalSync(file.path, pin.path)) {
            return;
          }
        }
      } finally {
        input.closeSync();
      }
    }
    throw StateError('File changed on disk. Refresh Review first.');
  }

  static Future<void> _cleanReviewFiles(List<File?> files) async {
    for (final file in files.nonNulls) {
      try {
        await file.delete();
      } on PathNotFoundException {
        continue;
      } catch (e) {
        reportCaughtError('REVIEW_CLEANUP', e);
      }
    }
  }

  static Future<({File? pin, File? staged})> _prepareReviewChange(
    String uri,
    List<String> roots,
    List<int> expected,
    List<int>? replacement,
  ) => Isolate.run(() async {
    final file = _validateReviewTargetFile(uri, roots);
    final exists =
        FileSystemEntity.typeSync(file.path, followLinks: false) ==
        FileSystemEntityType.file;
    final id = Random.secure().nextInt(1 << 32).toRadixString(16);
    final prefix = p.join(file.parent.path, '.agy-review-$pid-$id');
    File? pin;
    File? staged;
    try {
      if (exists) {
        final original = File('$prefix.original');
        linkFileExclusive(file, original);
        pin = original;
      }
      _checkReviewBase(file, pin, expected);
      if (replacement != null) {
        file.parent.createSync(recursive: true);
        _validateReviewTargetFile(uri, roots);
        staged = File('$prefix.tmp')..createSync(exclusive: true);
        final output = staged.openSync(mode: FileMode.write);
        try {
          if (exists && !Platform.isWindows) {
            final mode = file.statSync().mode & 0x1ff;
            final permissions = await Process.run('chmod', [
              mode.toRadixString(8),
              staged.path,
            ]);
            if (permissions.exitCode != 0) {
              throw FileSystemException(
                'Cannot preserve file permissions',
                file.path,
              );
            }
          }
          output.writeFromSync(replacement);
          output.flushSync();
        } finally {
          output.closeSync();
        }
      }
      return (pin: pin, staged: staged);
    } catch (_) {
      await _cleanReviewFiles([staged, pin]);
      rethrow;
    }
  });

  static Future<void> _commitReviewChange(
    String uri,
    List<String> roots,
    List<int> expected,
    ({File? pin, File? staged}) change,
  ) => Isolate.run(() => commitReviewChangeSync(uri, roots, expected, change));

  @visibleForTesting
  static void commitReviewChangeSync(
    String uri,
    List<String> roots,
    List<int> expected,
    ({File? pin, File? staged}) change,
  ) {
    final file = _validateReviewTargetFile(uri, roots);
    final (:pin, :staged) = change;
    final before = stampDiscardFile(file.path);
    _checkReviewBase(file, pin, expected);
    _validateReviewTargetFile(uri, roots);
    if (stampDiscardFile(file.path) != before ||
        (pin != null && !FileSystemEntity.identicalSync(file.path, pin.path))) {
      throw StateError('File was changed during review revert');
    }
    if (pin == null) {
      if (staged != null) linkFileExclusive(staged, file);
      return;
    }

    final backup = File('${pin.path}.backup')..createSync(exclusive: true);
    try {
      file.renameSync(backup.path);
    } catch (e) {
      backup.deleteSync();
      rethrow;
    }
    try {
      _checkReviewBase(backup, pin, expected);
      _validateReviewTargetFile(uri, roots);
      if (staged != null) {
        linkFileExclusive(staged, file);
      } else if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw StateError('A file appeared during review revert');
      }
    } catch (error) {
      try {
        _validateReviewTargetFile(uri, roots);
        if (FileSystemEntity.typeSync(backup.path, followLinks: false) !=
            FileSystemEntityType.file) {
          throw StateError('Backup is not a regular file');
        }
        linkFileExclusive(backup, file);
        backup.deleteSync();
      } catch (_) {
        throw StateError(
          'Review revert conflict: $error. File retained at ${backup.path}',
        );
      }
      throw StateError('Review revert conflict: $error');
    }
    backup.deleteSync();
  }

  Future<bool> _applyReviewChange(
    FileDiffItem diff, {
    required List<int> expected,
    required List<int>? replacement,
    String? text,
  }) async {
    final uri = diff.uri;
    final target = _fileKey(uri);
    final generation = _workspaceGeneration;
    final serverContext = _session.serverContext;
    ({File? pin, File? staged})? prepared;
    var reserved = false;
    void checkReview() {
      if (_session.disposed ||
          generation != _workspaceGeneration ||
          serverContext != _session.serverContext ||
          _gitWorkingTreeBusy ||
          !_activeDiffs.contains(diff) ||
          classifyFilePreviewKind(uri) == FilePreviewKind.image ||
          isFileDirty(uri) ||
          _savingFiles.contains(target) ||
          (!reserved && _savingTargets.contains(target)) ||
          _fileEdits.values.any((edit) => edit.target == target)) {
        throw StateError(
          'File or review changed. Save edits and refresh Review first.',
        );
      }
    }

    try {
      if (_session.disposed || _gitWorkingTreeBusy) {
        throw StateError(
          _gitWorkingTreeBusy
              ? 'Wait for the current Git operation to finish before reverting.'
              : 'Controller is disposed.',
        );
      }
      checkReview();
      _savingTargets.add(target);
      reserved = true;
      final roots = _reviewWorkspaceRoots();
      final change = await _prepareReviewChange(
        uri,
        roots,
        expected,
        replacement,
      );
      prepared = change;
      checkReview();
      await _commitReviewChange(uri, roots, expected, change);
      if (_session.disposed ||
          generation != _workspaceGeneration ||
          serverContext != _session.serverContext) {
        return true;
      }
      if (_lastOpenKey == target) _workingTreeRevision++;
      if (_openedFileUri != null &&
          _fileKey(_openedFileUri!) == target &&
          !_fileEdits.containsKey(target)) {
        if (replacement == null) {
          _openedFileUri = null;
          _openedFileContent = '';
          _openedFileBase = null;
          _openedFileTarget = null;
          _openedFileRemote = false;
          _openedFileSizeBytes = null;
        } else if (text != null) {
          _openedFileContent = text;
          _openedFileBase = replacement;
          _openedFileTarget = target;
          _openedFileRemote = false;
          _openedFileSizeBytes = replacement.length;
        }
      }
      _notify({ChangeSlice.workspace});
      await refreshActiveDiffs();
      return true;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'Failed to revert ${diff.displayName}: $e';
        _notify({});
      }
      return false;
    } finally {
      if (prepared case final change?) {
        await _cleanReviewFiles([change.staged, change.pin]);
      }
      if (reserved) {
        _savingTargets.remove(target);
        if (!_session.disposed) _notify({ChangeSlice.workspace});
      }
    }
  }

  Future<void> refreshWorkspaces() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final resp = await rpc('GetWorkspaceInfos');
      if (_session.disposed || context != _session.serverContext) return;
      final infos = resp['workspaceInfos'] as List<dynamic>? ?? const [];
      final uris = <String>[];
      for (final info in infos) {
        if (info is Map<String, dynamic>) {
          final uri = info['workspaceUri']?.toString() ?? '';
          if (uri.isNotEmpty) uris.add(uri);
        }
      }
      for (final r in _session.settings.recentWorkspaces) {
        if (!uris.contains(r)) uris.add(r);
      }
      _trackedWorkspaces = uris;

      await refreshSlashCommands();
      if (_session.disposed || context != _session.serverContext) return;
      _notify({ChangeSlice.workspace});
    } catch (e) {
      _reportCaught('WORKSPACES', e);
    }
  }

  Future<void> refreshSlashCommands() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final cmds = await rpc('GetSlashCommands');
      if (_session.disposed || context != _session.serverContext) return;
      _slashCommands = _rpcItems(
        cmds['commands'],
        SlashCommandItem.fromJson,
      ).where((command) => command.name.length > 1).toList();
    } catch (e) {
      _reportCaught('SLASH_COMMANDS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    _notify({ChangeSlice.mainConversation});
  }

  void _resetWorkspaceWatch() {
    _workspaceGeneration++;
    _gitRoots.clear();
    _gitWorkingTreeOp++;
    _gitWorkingTreeBusy = false;
    final stream = _vcsStreamId;
    _vcsStreamId = null;
    _vcsWorkspaceUri = null;
    _vcsState = const VcsState();
    if (stream != null) _stopWatch(stream);
    releaseInactiveCaches();
  }

  Future<void> openWorkspace(String fsPathOrUri) async {
    if (_session.disposed) return;
    final uri = pathToFileUri(fsPathOrUri);
    final workspaceChanged = _session.settings.activeWorkspaceUri != uri;
    _resetWorkspaceWatch();
    final context = _session.serverContext;
    final generation = _workspaceGeneration;
    _directoryRequest++;
    if (workspaceChanged) _openRequest++;
    _currentDirUri = uri;
    _dirEntries = const [];
    _fileSearchRequestId++;
    _searchResults = const [];
    final recent = [
      uri,
      ..._session.settings.recentWorkspaces.where((w) => w != uri),
    ].take(12).toList();
    updateClientSettings(
      _session.settings.copyWith(
        activeWorkspaceUri: uri,
        recentWorkspaces: recent,
      ),
    );
    if (!_trackedWorkspaces.contains(uri)) {
      _trackedWorkspaces = [uri, ..._trackedWorkspaces];
    }

    if (!_session.disposed &&
        context == _session.serverContext &&
        generation == _workspaceGeneration &&
        _session.serverStatus.isRunning) {
      unawaited(
        rpc('AddTrackedWorkspace', {'workspace': uri}).catchError((Object e) {
          _reportCaught('TRACK_WORKSPACE', e, null, 'DEBUG');
          return <String, dynamic>{};
        }),
      );
      if (workspaceChanged) {
        _watchPlugins();
        unawaited(refreshPlugins());
      }
      await loadDirectory(uri);
      if (_session.disposed ||
          context != _session.serverContext ||
          generation != _workspaceGeneration ||
          _session.settings.activeWorkspaceUri != uri ||
          !_session.serverStatus.isRunning) {
        return;
      }
      final stream = 'vcs_state_$generation';
      _vcsStreamId = stream;
      _vcsWorkspaceUri = uri;
      _watch(stream, kLanguageServerService, 'WatchVersionControlState', {
        'workspaceUri': uri,
      });
    }
    _notify({ChangeSlice.workspace});
  }

  Future<void> loadDirectory(String dirUri) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final request = ++_directoryRequest;
    final generation = _workspaceGeneration;
    if (_currentDirUri != dirUri) _dirEntries = const [];
    _currentDirUri = dirUri;
    _notify({ChangeSlice.workspace});
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _directoryRequest &&
        generation == _workspaceGeneration;
    try {
      final resp = await rpc('ReadDir', {'uri': dirUri, 'userInitiated': true});
      if (!isCurrent()) return;
      final entries =
          (resp['entries'] as List<dynamic>? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(WorkspaceEntry.fromJson)
              .toList()
            ..sort((a, b) {
              if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
              return a.name.toLowerCase().compareTo(b.name.toLowerCase());
            });
      _dirEntries = entries;
      _notify({ChangeSlice.workspace});
    } catch (e) {
      if (!isCurrent()) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> openFile(String fileUri, {bool recordHistory = true}) async {
    _recordBreadcrumb('open_file:${p.basename(fileUri)}');
    final request = ++_openRequest;
    final workingTreeRevision = _workingTreeRevision;
    final parsed = parseFileLineFragment(fileUri);
    final normalizedUri = parsed.cleanUri.startsWith('file://')
        ? parsed.cleanUri
        : pathToFileUri(parsed.cleanUri);
    _openedFileHighlightStart = parsed.startLine;
    _openedFileHighlightEnd = parsed.endLine;
    if (recordHistory) {
      if (_fileNavIndex >= 0 && _fileNavIndex + 1 < _fileNavHistory.length) {
        _fileNavHistory.removeRange(_fileNavIndex + 1, _fileNavHistory.length);
      }
      if (_fileNavHistory.isEmpty || _fileNavHistory.last != fileUri) {
        _fileNavHistory.add(fileUri);
        if (_fileNavHistory.length > 40) _fileNavHistory.removeAt(0);
      }
      _fileNavIndex = _fileNavHistory.length - 1;
    }
    final key = _fileKey(normalizedUri);
    _lastOpenKey = key;
    final fsPath = fileUriToPath(normalizedUri);
    var kind = classifyFilePreviewKind(fsPath);
    final serverContext = _session.serverContext;
    var usedServer = false;
    try {
      final localFile = File(fsPath);
      final target = await _fileTargetKey(fsPath);
      final stat = await localFile.stat();
      final sizeBytes = stat.type == FileSystemEntityType.file
          ? stat.size
          : null;
      final tooLarge =
          sizeBytes != null &&
          sizeBytes >
              (kind == FilePreviewKind.image
                  ? _maxImagePreviewBytes
                  : _maxTextPreviewBytes);
      if (tooLarge) kind = FilePreviewKind.binary;
      if (_session.disposed || request != _openRequest) return;

      List<int>? disk;
      List<int>? base;
      if (kind != FilePreviewKind.image && kind != FilePreviewKind.binary) {
        disk = await _readWorkingFile(localFile);
        base = disk;
        if (disk == null &&
            stat.type == FileSystemEntityType.notFound &&
            !_fileEdits.containsKey(key) &&
            _session.serverStatus.isRunning) {
          usedServer = true;
          base = await _readServerFile(normalizedUri);
        }
        if (base != null &&
            kind == FilePreviewKind.text &&
            isLikelyBinaryBytes(base.take(4096).toList())) {
          kind = FilePreviewKind.binary;
          base = null;
        }
      }
      final diskTarget = await _fileTargetKey(fsPath);
      if (_session.disposed ||
          request != _openRequest ||
          (usedServer && serverContext != _session.serverContext)) {
        return;
      }
      if (workingTreeRevision != _workingTreeRevision) {
        return await openFile(fileUri, recordHistory: false);
      }
      if (diskTarget != target) {
        throw StateError('File target changed while opening');
      }
      final latestEdit = _fileEdits[key];
      final remote = usedServer && base != null;
      final text = base == null ? '' : utf8.decode(base, allowMalformed: true);
      _openedFileUri = normalizedUri;
      _openedFileContent = latestEdit?.text ?? text;
      _openedFileBase = latestEdit == null ? base : latestEdit.base;
      _openedFileTarget = latestEdit == null ? target : latestEdit.target;
      _openedFileRemote = latestEdit?.remote ?? remote;
      if (latestEdit != null) {
        final editKind = classifyFilePreviewKind(fsPath);
        if (!tooLarge || editKind != FilePreviewKind.image) kind = editKind;
        // A server-only file is checked with ReadFile before the next write.
        if (!latestEdit.remote || stat.type != FileSystemEntityType.notFound) {
          if (!tooLarge &&
              !latestEdit.remote &&
              diskTarget == latestEdit.target &&
              listEquals(disk, latestEdit.base)) {
            _fileConflicts.remove(key);
          } else {
            _fileConflicts[key] = (
              disk: disk,
              target: diskTarget,
              remote: false,
            );
          }
        }
      }
      _openedFileKind = kind;
      _openedFileSizeBytes = sizeBytes ?? base?.length;
      _notify({ChangeSlice.workspace});
    } catch (e) {
      if (_session.disposed ||
          request != _openRequest ||
          (usedServer && serverContext != _session.serverContext)) {
        return;
      }
      _session.lastError = e.toString();
      _notify({});
    }
  }

  void updateOpenedFileContent(String next) {
    final uri = _openedFileUri;
    if (uri == null) return;
    _openedFileContent = next;
    final key = _fileKey(uri);
    _fileEdits[key] = (
      revision: ++_fileRevision,
      text: next,
      base: _openedFileBase,
      target: _openedFileTarget,
      remote: _openedFileRemote,
    );
    _notify({ChangeSlice.workspace});
  }

  Future<void> saveOpenedFile() async {
    final uri = _openedFileUri;
    if (uri == null || !_session.serverStatus.isRunning || _gitWorkingTreeBusy) {
      return;
    }
    final key = _fileKey(uri);
    final edit = _fileEdits[key];
    final writeTarget = edit?.target;
    if (edit == null ||
        writeTarget == null ||
        _savingTargets.contains(key) ||
        _savingTargets.contains(writeTarget) ||
        !_savingFiles.add(key)) {
      return;
    }
    _savingTargets.add(writeTarget);
    final serverContext = _session.serverContext;
    _notify({ChangeSlice.workspace});
    try {
      final path = fileUriToPath(uri);
      final file = File(path);
      var target = await _fileTargetKey(path);
      var disk = await _readWorkingFile(file);
      var remote = false;
      if (edit.remote && disk == null) {
        final serverBytes = await _readServerFile(uri);
        if (_session.disposed || serverContext != _session.serverContext) {
          return;
        }
        target = await _fileTargetKey(path);
        disk = await _readWorkingFile(file);
        remote = disk == null;
        disk ??= serverBytes;
      }
      final currentTarget = await _fileTargetKey(path);
      if (_session.disposed || serverContext != _session.serverContext) {
        return;
      }
      if (currentTarget != target ||
          remote != edit.remote ||
          target != edit.target ||
          !listEquals(disk, edit.base)) {
        _fileConflicts[key] = (disk: disk, target: target, remote: remote);
        _session.lastError =
            'File changed on disk. Compare with your edits before saving.';
        return;
      }
      await rpc('WriteFile', {'uri': uri, 'content': edit.text});
      if (_session.disposed || serverContext != _session.serverContext) return;
      if (_lastOpenKey == key) _workingTreeRevision++;
      final base = utf8.encode(edit.text);
      if (_openedFileUri != null && _fileKey(_openedFileUri!) == key) {
        _openedFileBase = base;
        _openedFileTarget = target;
        _openedFileRemote = remote;
      }
      final latest = _fileEdits[key];
      if (latest?.revision == edit.revision) {
        _fileEdits.remove(key);
      } else if (latest != null) {
        _fileEdits[key] = (
          revision: latest.revision,
          text: latest.text,
          base: base,
          target: target,
          remote: remote,
        );
      }
      _fileConflicts.remove(key);
    } catch (e) {
      if (!_session.disposed && serverContext == _session.serverContext) {
        _session.lastError = e.toString();
      }
    } finally {
      _savingFiles.remove(key);
      _savingTargets.remove(writeTarget);
      if (!_session.disposed) _notify({ChangeSlice.workspace});
    }
  }

  static Future<List<int>?> _readWorkingFile(
    File file, {
    int limit = _maxTextPreviewBytes,
  }) async {
    final type = await FileSystemEntity.type(file.path);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file) {
      throw FileSystemException('Expected a regular file', file.path);
    }
    final input = await file.open();
    try {
      final length = await input.length();
      if (length <= limit) {
        final bytes = await input.read(length + 1);
        if (bytes.length <= length) return bytes;
        throw FileSystemException(
          'File grew while it was being read',
          file.path,
        );
      }
      throw FileSystemException(
        'File exceeds the $limit byte limit',
        file.path,
      );
    } finally {
      await input.close();
    }
  }

  Future<List<int>?> _readServerFile(String uri) async {
    final response = await rpc('ReadFile', {'uri': uri, 'userInitiated': true});
    final content = response['content']?.toString();
    if (content == null) return null;
    if (content.length > (_maxTextPreviewBytes + 2) ~/ 3 * 4) {
      throw const FormatException('File exceeds the preview byte limit');
    }
    final List<int> bytes;
    try {
      bytes = base64.decode(content);
    } on FormatException {
      final text = utf8.encode(content);
      if (text.length <= _maxTextPreviewBytes) return text;
      throw const FormatException('File exceeds the preview byte limit');
    }
    if (bytes.length > _maxTextPreviewBytes) {
      throw const FormatException('File exceeds the preview byte limit');
    }
    return bytes;
  }

  static Future<String> _fileTargetKey(String path) async {
    final file = File(path);
    try {
      return _fileKey(await file.resolveSymbolicLinks());
    } on FileSystemException {
      try {
        return _fileKey(
          p.join(await file.parent.resolveSymbolicLinks(), p.basename(path)),
        );
      } on FileSystemException {
        return _fileKey(path);
      }
    }
  }

  void keepOpenedFileEditsAfterComparison(
    String uri,
    ({List<int>? disk, String target, bool remote}) comparison,
  ) {
    if (_openedFileUri != uri) return;
    final key = _fileKey(uri);
    final edit = _fileEdits[key];
    if (edit == null ||
        _fileConflicts[key] != comparison ||
        _savingFiles.contains(key)) {
      return;
    }
    _openedFileBase = comparison.disk;
    _openedFileTarget = comparison.target;
    _openedFileRemote = comparison.remote;
    _fileEdits[key] = (
      revision: ++_fileRevision,
      text: edit.text,
      base: comparison.disk,
      target: comparison.target,
      remote: comparison.remote,
    );
    _fileConflicts.remove(key);
    _notify({ChangeSlice.workspace});
  }

  Future<void> searchFilesInWorkspace(String query) async {
    final context = _session.serverContext;
    final requestId = ++_fileSearchRequestId;
    final ws = _session.settings.activeWorkspaceUri;
    final trimmedQuery = query.trim();
    if (ws == null ||
        trimmedQuery.isEmpty ||
        !_session.serverStatus.isRunning) {
      _searchResults = const [];
      _notify({ChangeSlice.workspace});
      return;
    }
    List<String> results = const [];
    try {
      final resp = await rpc('SearchFiles', {
        'workspaceUri': ws,
        'query': trimmedQuery,
      });
      final raw =
          (resp['files'] ?? resp['uris'] ?? resp['results'])
              as List<dynamic>? ??
          const [];
      results = raw
          .map(
            (e) => e is Map
                ? (e['uri'] ?? e['path'] ?? '').toString()
                : e.toString(),
          )
          .where((s) => s.isNotEmpty)
          .toList();
    } catch (e) {
      _reportCaught('FILE_SEARCH', e, null, 'DEBUG');
    }
    if (_session.disposed ||
        context != _session.serverContext ||
        requestId != _fileSearchRequestId ||
        ws != _session.settings.activeWorkspaceUri) {
      return;
    }
    _searchResults = results;
    _notify({ChangeSlice.workspace});
  }

  bool isCurrentVcsSnapshot(VcsState snapshot) =>
      !_session.disposed &&
      identical(snapshot, _vcsState) &&
      _vcsWorkspaceUri != null &&
      _vcsWorkspaceUri == _session.settings.activeWorkspaceUri;

  Future<bool> gitStage(String path, {VcsState? snapshot}) async =>
      (await gitStageResult(path, snapshot: snapshot)).ok;

  Future<bool> gitUnstage(String path, {VcsState? snapshot}) async =>
      (await gitUnstageResult(path, snapshot: snapshot)).ok;

  Future<({bool ok, String output})> gitStageResult(
    String path, {
    VcsState? snapshot,
  }) => _changeGitIndex('GitStage', path, snapshot);

  Future<({bool ok, String output})> gitUnstageResult(
    String path, {
    VcsState? snapshot,
  }) => _changeGitIndex('GitUnstage', path, snapshot);

  Future<({bool ok, String output})> _changeGitIndex(
    String method,
    String path,
    VcsState? snapshot,
  ) async {
    final ws = _session.settings.activeWorkspaceUri;
    final context = _session.serverContext;
    final generation = _workspaceGeneration;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        generation == _workspaceGeneration;
    ({bool ok, String output}) fail(String output) {
      if (current()) {
        _session.lastError = output;
        _notify({});
      }
      return (ok: false, output: output);
    }

    if (_session.disposed || ws == null || !_session.serverStatus.isRunning) {
      return fail('No active Git workspace with a running language server.');
    }
    _session.lastError = null;
    if (snapshot != null &&
        (await _gitRootForSnapshot(snapshot) == null ||
            !current() ||
            !isCurrentVcsSnapshot(snapshot))) {
      return fail('The Git repository changed before the operation could run.');
    }

    try {
      final result = await rpc(method, {
        'workspaceUri': ws,
        'paths': [path],
      });
      if (!current()) return fail('The Git workspace changed during $method.');
      final output =
          [
                result['error'],
                result['stderr'],
                result['message'],
                result['output'],
              ].nonNulls
              .map((value) => value.toString().trim())
              .where((text) => text.isNotEmpty)
              .toSet()
              .join('\n');
      final exitCode = result['exitCode'];
      if (result['ok'] == false ||
          result['success'] == false ||
          result['value'] == false ||
          (exitCode is num && exitCode != 0) ||
          result['error']?.toString().trim().isNotEmpty == true) {
        return fail(output.isNotEmpty ? output : '$method failed for $path.');
      }
      _notify({});
      return (ok: true, output: output);
    } catch (e) {
      return fail(e is StateError ? e.message.toString() : e.toString());
    }
  }

  Future<bool> gitCommit(String message) async {
    final ws = _session.settings.activeWorkspaceUri;
    final trimmed = message.trim();
    if (ws == null || trimmed.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    final context = _session.serverContext;
    final generation = _workspaceGeneration;
    _session.lastError = null;
    _notify({});
    try {
      await rpc('GitCommit', {'workspaceUri': ws, 'message': trimmed});
      return !_session.disposed &&
          context == _session.serverContext &&
          generation == _workspaceGeneration;
    } catch (e) {
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = e.toString();
        _notify({});
      }
      return false;
    }
  }

  Future<String?> generateCommitMessage() async {
    final ws = _session.settings.activeWorkspaceUri;
    if (ws == null || !_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await rpc('GenerateCommitMessage', {'workspaceUri': ws});
      if (_session.disposed || context != _session.serverContext) return null;
      return resp['message']?.toString() ?? resp['commitMessage']?.toString();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return null;
      _session.lastError = e.toString();
      _notify({});
      return null;
    }
  }

  String? get _activeRepoFsPath {
    final ws = _session.settings.activeWorkspaceUri;
    if (ws == null || ws.isEmpty) return null;
    final fs = fileUriToPath(ws);
    return fs.isNotEmpty ? fs : null;
  }

  static String? _resolveWorkspacePath(String workspace) {
    try {
      return Directory(workspace).resolveSymbolicLinksSync();
    } on FileSystemException {
      return null;
    }
  }

  Future<String?> _resolveGitRoot(String workspace, {String? resolved}) async {
    final resolvedWorkspace = resolved ?? _resolveWorkspacePath(workspace);
    if (resolvedWorkspace == null) return null;
    final cached = _gitRoots[resolvedWorkspace];
    if (cached != null) return cached;
    final generation = _workspaceGeneration;
    try {
      final result =
          await (debugGitRootRunner?.call(resolvedWorkspace) ??
              Process.run(
                'git',
                ['rev-parse', '--show-toplevel'],
                workingDirectory: resolvedWorkspace,
                stdoutEncoding: utf8,
              ));
      if (result.exitCode != 0) return null;
      final root = (result.stdout as String).replaceFirst(
        RegExp(r'\r?\n$'),
        '',
      );
      final resolvedRoot = await Directory(root).resolveSymbolicLinks();
      final currentWorkspace = await Directory(workspace)
          .resolveSymbolicLinks();
      if (!_session.disposed &&
          generation == _workspaceGeneration &&
          p.equals(currentWorkspace, resolvedWorkspace)) {
        return _gitRoots[resolvedWorkspace] = resolvedRoot;
      }
    } catch (e) {
      _reportCaught('GIT_ROOT', e, null, 'DEBUG');
    }
    return null;
  }

  Future<String?> _gitRootForSnapshot(
    VcsState snapshot, {
    String? resolved,
  }) async {
    if (!isCurrentVcsSnapshot(snapshot)) return null;
    final workspace = _activeRepoFsPath;
    if (workspace == null) return null;
    final generation = _workspaceGeneration;
    try {
      final resolvedWorkspace =
          resolved ?? await Directory(workspace).resolveSymbolicLinks();
      if (generation != _workspaceGeneration || !isCurrentVcsSnapshot(snapshot)) {
        return null;
      }
      final root = await _resolveGitRoot(
        workspace,
        resolved: resolvedWorkspace,
      );
      if (root == null) return null;
      if (snapshot.repoPath.isNotEmpty) {
        final declared = await Directory(fileUriToPath(snapshot.repoPath))
            .resolveSymbolicLinks();
        if (!p.equals(root, declared)) return null;
      }
      final currentWorkspace = await Directory(workspace)
          .resolveSymbolicLinks();
      return generation == _workspaceGeneration &&
              isCurrentVcsSnapshot(snapshot) &&
              p.equals(_gitRoots[currentWorkspace] ?? '', root)
          ? root
          : null;
    } on FileSystemException {
      return null;
    }
  }

  Future<({bool ok, String output})> _runGit(
    List<String> args, {
    String? repo,
  }) async {
    repo ??= _activeRepoFsPath;
    if (repo == null) return (ok: false, output: 'No active workspace');
    try {
      final res = await Process.run('git', args, workingDirectory: repo);
      final out = [
        res.stdout.toString().trim(),
        res.stderr.toString().trim(),
      ].where((s) => s.isNotEmpty).join('\n');
      return (ok: res.exitCode == 0, output: out);
    } catch (e) {
      return (ok: false, output: e.toString());
    }
  }

  Future<({bool ok, String output})> gitFetch() =>
      _runGit(['fetch', '--all', '--prune']);

  Future<({bool ok, String output})> gitPull() => _runWorkingTreeGit(['pull']);

  Future<({bool ok, String output})> gitPush() => _runGit(['push']);

  Future<List<({String name, bool isCurrent})>> gitListBranches() async {
    final res = await _runGit(['branch', '--format=%(HEAD)|%(refname:short)']);
    if (!res.ok) return const [];
    final out = <({String name, bool isCurrent})>[];
    for (final line in res.output.split('\n')) {
      final parts = line.split('|');
      if (parts.length == 2 && parts[1].trim().isNotEmpty) {
        out.add((name: parts[1].trim(), isCurrent: parts[0].trim() == '*'));
      }
    }
    return out;
  }

  Future<({bool ok, String output})> gitCheckoutBranch(String name) =>
      _runWorkingTreeGit(['checkout', name]);

  Future<({bool ok, String output})> gitCreateBranch(String name) =>
      _runWorkingTreeGit(['checkout', '-b', name.trim()]);

  Future<({bool ok, String output})> gitDeleteBranch(String name) =>
      _runGit(['branch', '-d', name]);

  Future<({bool ok, String output})> _runWorkingTreeGit(
    List<String> args,
  ) async {
    final workspace = _activeRepoFsPath;
    if (_session.disposed || workspace == null) {
      return (ok: false, output: 'No active Git repository');
    }
    if (_gitWorkingTreeBusy || _savingTargets.isNotEmpty) {
      return (
        ok: false,
        output: 'Wait for the current file or Git operation to finish',
      );
    }
    final context = _session.serverContext;
    final workspaceGeneration = _workspaceGeneration;
    final op = ++_gitWorkingTreeOp;
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        workspaceGeneration == _workspaceGeneration &&
        workspace == _activeRepoFsPath &&
        op == _gitWorkingTreeOp;
    _gitWorkingTreeBusy = true;
    _notify({ChangeSlice.workspace});
    try {
      final repo = await _resolveGitRoot(workspace);
      if (!isCurrent()) {
        return (ok: false, output: 'The Git repository changed');
      }
      if (repo == null) return (ok: false, output: 'No active Git repository');
      bool isCurrentRepo() =>
          p.equals(_gitRoots[_resolveWorkspacePath(workspace)] ?? '', repo);
      if (!isCurrentRepo()) {
        return (ok: false, output: 'The Git repository changed');
      }
      final result = debugGitRunner != null
          ? await debugGitRunner!(args, repo)
          : await _runGit(args, repo: repo);
      if (!isCurrent() || !isCurrentRepo()) {
        return (ok: false, output: 'The Git repository changed');
      }
      _workingTreeRevision++;
      await _refreshFileAfterGit(repo);
      await refreshActiveDiffs();
      return result;
    } finally {
      if (op == _gitWorkingTreeOp) {
        _gitWorkingTreeBusy = false;
      }
      if (!_session.disposed) _notify({ChangeSlice.workspace});
    }
  }

  Future<void> _refreshFileAfterGit(String repo, {String? onlyKey}) async {
    final uri = _openedFileUri;
    if (uri == null) return;
    final key = _fileKey(uri);
    final path = fileUriToPath(uri);
    final request = _openRequest;
    final generation = _workspaceGeneration;
    final revision = _workingTreeRevision;
    bool isCurrent() =>
        !_session.disposed &&
        _openedFileUri == uri &&
        request == _openRequest &&
        generation == _workspaceGeneration &&
        revision == _workingTreeRevision;
    try {
      final target = await _fileTargetKey(path);
      if (!p.isWithin(_fileKey(repo), target)) return;
      if (onlyKey != null && onlyKey != key && onlyKey != target) return;
      final file = File(path);
      final stat = await file.stat();
      final exists = stat.type == FileSystemEntityType.file;
      var kind = classifyFilePreviewKind(path);
      final oversized =
          exists &&
          stat.size >
              (kind == FilePreviewKind.image
                  ? _maxImagePreviewBytes
                  : _maxTextPreviewBytes);
      if (oversized) kind = FilePreviewKind.binary;
      final bytes =
          exists &&
              kind != FilePreviewKind.image &&
              kind != FilePreviewKind.binary
          ? await _readWorkingFile(file)
          : null;
      if (await _fileTargetKey(path) != target || !isCurrent()) return;
      final edit = _fileEdits[key];
      if (edit != null) {
        if (edit.remote && !exists) return;
        if (!oversized &&
            !edit.remote &&
            target == edit.target &&
            listEquals(bytes, edit.base)) {
          _fileConflicts.remove(key);
        } else {
          _fileConflicts[key] = (disk: bytes, target: target, remote: false);
        }
        return;
      }
      if (bytes != null &&
          kind == FilePreviewKind.text &&
          isLikelyBinaryBytes(bytes.take(4096).toList())) {
        kind = FilePreviewKind.binary;
      }
      _openedFileUri = exists ? uri : null;
      _openedFileBase = kind == FilePreviewKind.binary ? null : bytes;
      _openedFileTarget = target;
      _openedFileRemote = false;
      _openedFileKind = kind;
      _openedFileSizeBytes = exists ? stat.size : null;
      _openedFileContent =
          bytes == null ||
              kind == FilePreviewKind.image ||
              kind == FilePreviewKind.binary
          ? ''
          : utf8.decode(bytes, allowMalformed: true);
    } catch (e) {
      if (isCurrent()) {
        _session.lastError = 'Could not refresh ${p.basename(path)}: $e';
      }
    }
  }

  Future<({bool ok, String output})> gitDiscardFile(
    String relPath, {
    VcsState? snapshot,
    Future<bool> Function()? confirmDelete,
    @visibleForTesting FutureOr<void> Function()? debugBeforeIndexCheck,
  }) async {
    final workspace = _activeRepoFsPath;
    if (workspace == null ||
        _session.disposed ||
        (snapshot != null && !isCurrentVcsSnapshot(snapshot))) {
      return (ok: false, output: 'The Git repository changed');
    }
    final generation = _workspaceGeneration;
    final requestedAt = DateTime.now();
    try {
      final (
        :resolvedWorkspace,
        :candidateRoot,
        :path,
        :before,
      ) = await _prepareGitDiscard(
        workspace,
        relPath,
        Map.of(_gitRoots),
        requestedAt,
      );
      if (_session.disposed ||
          generation != _workspaceGeneration ||
          _activeRepoFsPath != workspace ||
          (snapshot != null && !isCurrentVcsSnapshot(snapshot))) {
        return (ok: false, output: 'The Git repository changed');
      }
      final repo = snapshot == null
          ? await _resolveGitRoot(workspace, resolved: resolvedWorkspace)
          : await _gitRootForSnapshot(snapshot, resolved: resolvedWorkspace);
      if (repo == null || !p.equals(candidateRoot, repo)) {
        return (ok: false, output: 'The Git repository changed');
      }
      final key = _fileKey(pathToFileUri(path));
      Future<bool> canCommit() async {
        final currentWorkspace = await Directory(workspace)
            .resolveSymbolicLinks();
        return !_session.disposed &&
            generation == _workspaceGeneration &&
            _activeRepoFsPath == workspace &&
            !_gitWorkingTreeBusy &&
            p.equals(currentWorkspace, resolvedWorkspace) &&
            p.equals(_gitRoots[resolvedWorkspace] ?? '', repo) &&
            (snapshot == null || isCurrentVcsSnapshot(snapshot)) &&
            !_fileEdits.containsKey(key) &&
            !_savingFiles.contains(key) &&
            !_savingTargets.contains(key) &&
            !_fileEdits.values.any((edit) => edit.target == key);
      }

      final deleted = await discardGitFile(
        repo: repo,
        relativePath: relPath,
        canCommit: canCommit,
        confirmDelete: confirmDelete,
        initialStamp: before,
        beforeIndexCheck: debugBeforeIndexCheck,
      );
      if (!_session.disposed) {
        // An in-flight ReadFile for the discarded file must read again.
        if (_lastOpenKey == key) _workingTreeRevision++;
        await _refreshFileAfterGit(repo, onlyKey: key);
        if (!_session.disposed) _notify({ChangeSlice.workspace});
      }
      await refreshActiveDiffs();
      if (deleted &&
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        return (ok: false, output: 'File still exists after discard');
      }
      return (ok: true, output: '');
    } catch (e) {
      return (ok: false, output: e.toString());
    }
  }

  static Future<
    ({
      String resolvedWorkspace,
      String candidateRoot,
      String path,
      DiscardFileStamp before,
    })
  >
  _prepareGitDiscard(
    String workspace,
    String relPath,
    Map<String, String> gitRoots,
    DateTime requestedAt,
  ) => Isolate.run(() {
    final resolvedWorkspace = _resolveWorkspacePath(workspace);
    if (resolvedWorkspace == null) {
      throw StateError('The Git repository changed');
    }
    final candidateRoot =
        gitRoots[resolvedWorkspace] ?? _findDiscardRoot(resolvedWorkspace);
    final parts = p.split(relPath);
    final path = p.normalize(p.join(candidateRoot, relPath));
    if (p.isAbsolute(relPath) ||
        parts.contains('..') ||
        parts.any((part) => part.toLowerCase() == '.git') ||
        !p.isWithin(candidateRoot, path)) {
      throw StateError('Expected a file inside the active workspace');
    }
    final before = stampDiscardFile(path);
    if (before.type != FileSystemEntityType.file &&
        before.type != FileSystemEntityType.notFound) {
      throw StateError('Only regular files can be discarded');
    }
    // Detect writes made while the background isolate was starting.
    final ticks = before.windowsChangeTime;
    final changedAt = ticks == null
        ? before.changed
        : DateTime.fromMicrosecondsSinceEpoch(ticks ~/ 10 - 11644473600000000);
    if (before.type == FileSystemEntityType.file &&
        changedAt.isAfter(requestedAt)) {
      throw StateError('File changed during discard');
    }
    return (
      resolvedWorkspace: resolvedWorkspace,
      candidateRoot: candidateRoot,
      path: path,
      before: before,
    );
  });

  static String _findDiscardRoot(String workspace) {
    var directory = Directory(workspace);
    while (true) {
      final marker = FileSystemEntity.typeSync(p.join(directory.path, '.git'));
      if (marker == FileSystemEntityType.directory ||
          marker == FileSystemEntityType.file) {
        return directory.path;
      }
      final parent = directory.parent;
      if (p.equals(parent.path, directory.path)) return workspace;
      directory = parent;
    }
  }

  Future<String> gitShowHeadFile(String relPath) async {
    final bytes = await gitShowHeadBytes(relPath);
    return bytes == null ? '' : utf8.decode(bytes, allowMalformed: true);
  }

  Future<Uint8List?> gitShowHeadBytes(String relPath) async {
    final repo = _activeRepoFsPath;
    if (repo == null) return null;
    return _gitBlob(repo, 'HEAD', relPath);
  }

  Future<Uint8List?> _gitBlob(
    String repo,
    String revision,
    String relPath,
  ) async {
    final limit = classifyFilePreviewKind(relPath) == FilePreviewKind.image
        ? _maxImagePreviewBytes
        : _maxTextPreviewBytes;
    try {
      final norm = p.posix.joinAll(p.split(relPath));
      final process = await Process.start('git', [
        'show',
        '$revision:$norm',
      ], workingDirectory: repo);
      final stderr = process.stderr.drain<void>();
      final bytes = BytesBuilder(copy: false);
      try {
        await for (final chunk in process.stdout) {
          if (bytes.length + chunk.length > limit) {
            throw FileSystemException(
              'Git file exceeds the $limit byte limit',
              relPath,
            );
          }
          bytes.add(chunk);
        }
        return await process.exitCode == 0 ? bytes.takeBytes() : null;
      } catch (_) {
        process.kill();
        rethrow;
      } finally {
        await stderr;
        await process.exitCode;
      }
    } on FileSystemException {
      rethrow;
    } catch (e) {
      _reportCaught('GIT_SHOW_HEAD', e, null, 'DEBUG');
    }
    return null;
  }

  Future<bool> _hasSymlinkedAncestorWithin(String root, String filePath) async {
    if (await FileSystemEntity.type(root, followLinks: false) !=
        FileSystemEntityType.directory) {
      return true;
    }
    var dir = p.dirname(filePath);
    while (!p.equals(dir, root)) {
      if (!p.isWithin(root, dir)) return true;
      final dirType = await FileSystemEntity.type(dir, followLinks: false);
      if (dirType == FileSystemEntityType.link ||
          await FileSystemEntity.isLink(dir)) {
        return true;
      }
      if (dirType != FileSystemEntityType.directory &&
          dirType != FileSystemEntityType.notFound) {
        return true;
      }
      dir = p.dirname(dir);
    }
    return false;
  }

  Future<({List<int>? original, List<int>? modified})?> gitChangeDiff(
    VcsState snapshot,
    VcsChangeItem change,
  ) async {
    final generation = _workspaceGeneration;
    final repo = await _gitRootForSnapshot(snapshot);
    if (repo == null ||
        generation != _workspaceGeneration ||
        !isCurrentVcsSnapshot(snapshot)) {
      return null;
    }
    final rel = change.path;
    final path = p.normalize(p.join(repo, rel));
    if (p.isAbsolute(rel) ||
        p
            .split(rel)
            .any((part) => part == '..' || part.toLowerCase() == '.git') ||
        !p.isWithin(repo, path) ||
        await _hasSymlinkedAncestorWithin(repo, path)) {
      return null;
    }
    final index = await _gitBlob(repo, '', rel);
    final original = change.staged ? await _gitBlob(repo, 'HEAD', rel) : index;
    if (_session.disposed ||
        _workspaceGeneration != generation ||
        await _hasSymlinkedAncestorWithin(repo, path)) {
      return null;
    }
    final type = await FileSystemEntity.type(path, followLinks: false);
    final modified = change.staged
        ? index
        : switch (type) {
            FileSystemEntityType.file => await _readWorkingFile(
              File(path),
              limit: classifyFilePreviewKind(path) == FilePreviewKind.image
                  ? _maxImagePreviewBytes
                  : _maxTextPreviewBytes,
            ),
            FileSystemEntityType.link => utf8.encode(await Link(path).target()),
            _ => null,
          };
    if (await _hasSymlinkedAncestorWithin(repo, path) ||
        (!change.staged &&
            await FileSystemEntity.type(path, followLinks: false) != type) ||
        _session.disposed ||
        generation != _workspaceGeneration ||
        !isCurrentVcsSnapshot(snapshot)) {
      return null;
    }
    return (original: original, modified: modified);
  }

  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) async {
    final res = await _runGit([
      'log',
      '-n',
      '$limit',
      '--pretty=format:%h%x1f%s%x1f%an%x1f%cr',
    ]);
    if (!res.ok || res.output.isEmpty) return const [];
    final out = <({String hash, String subject, String author, String when})>[];
    for (final line in res.output.split('\n')) {
      final p = line.split('\x1f');
      if (p.length >= 4) {
        out.add((hash: p[0], subject: p[1], author: p[2], when: p[3]));
      }
    }
    return out;
  }

  Future<({bool ok, String output})> gitStashPush([String message = '']) =>
      _runWorkingTreeGit(
        message.trim().isEmpty
            ? ['stash', 'push', '-u']
            : ['stash', 'push', '-u', '-m', message.trim()],
      );

  Future<({bool ok, String output})> gitStashPop() =>
      _runWorkingTreeGit(['stash', 'pop']);

  Future<List<String>> gitStashList() async {
    final res = await _runGit(['stash', 'list']);
    if (!res.ok || res.output.isEmpty) return const [];
    return res.output.split('\n').where((s) => s.trim().isNotEmpty).toList();
  }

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

  Future<void> refreshMcpServers() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final resp = await rpc('GetMcpServerStates');
      if (_session.disposed || context != _session.serverContext) return;
      final states = resp['states'] as List<dynamic>? ?? const [];
      _mcpServers = states
          .whereType<Map<String, dynamic>>()
          .map(McpServerItem.fromJson)
          .toList();
      _notify({ChangeSlice.extensions});
    } catch (e) {
      _reportCaught('MCP', e);
    }
  }

  Future<void> reloadMcpServers() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await rpc('RefreshMcpServers');
      if (_session.disposed || context != _session.serverContext) return;
      await refreshMcpServers();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> startMcpOAuthSignIn(McpServerItem server) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      if (server.authUrl.isNotEmpty) {
        await _launchExternalUrl(server.authUrl);
        return;
      }
      final resp = await rpc('StartMcpOAuthSignIn', {
        'serverName': server.name,
      });
      if (_session.disposed || context != _session.serverContext) return;
      final url = (resp['authUrl'] ?? resp['url'] ?? '').toString().trim();
      if (url.isNotEmpty) {
        await _launchExternalUrl(url);
        if (_session.disposed || context != _session.serverContext) return;
      }
      await refreshMcpServers();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> toggleMcpServer(String serverName, bool enable) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await rpc('ToggleMcpServer', {
        'serverName': serverName,
        'enable': enable,
      });
      if (_session.disposed || context != _session.serverContext) return;
      await refreshMcpServers();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> refreshCustomizations() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final sResp = await rpc('GetAllSkills');
      if (_session.disposed || context != _session.serverContext) return;
      _skills = (sResp['skills'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map((e) => CustomizationItem.fromWorkflowSpec('skill', e))
          .toList();
    } catch (e) {
      _reportCaught('CUSTOMIZATIONS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    try {
      final rResp = await rpc('GetAllRules');
      if (_session.disposed || context != _session.serverContext) return;
      _rules = (rResp['memories'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(CustomizationItem.fromRule)
          .toList();
    } catch (e) {
      _reportCaught('CUSTOMIZATIONS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    try {
      final wResp = await rpc('GetAllWorkflows');
      if (_session.disposed || context != _session.serverContext) return;
      _workflows = (wResp['workflows'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map((e) => CustomizationItem.fromWorkflowSpec('workflow', e))
          .toList();
    } catch (e) {
      _reportCaught('CUSTOMIZATIONS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    try {
      final tResp = await rpc('GetTokenBase', const <String, dynamic>{});
      if (_session.disposed || context != _session.serverContext) return;
      _customizationTokenBase = CustomizationTokenBase.fromJson(tResp);
    } catch (e) {
      _reportCaught('CUSTOMIZATIONS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    _notify({ChangeSlice.extensions});
  }

  static List<T> _rpcItems<T>(
    Object? value,
    T Function(Map<String, dynamic>) fromJson,
  ) => List.unmodifiable(
    (value is List ? value : const []).whereType<Map>().map(
      (item) => fromJson(item.cast<String, dynamic>()),
    ),
  );

  static Map<String, dynamic> _rpcResponse(Map<String, dynamic> response) =>
      response['response'] is Map
      ? (response['response'] as Map).cast<String, dynamic>()
      : response;

  static void _checkExtensionResponse(
    Map<String, dynamic> response,
    String failureMessage,
  ) {
    if (response['success'] == false) {
      final message = response['message']?.toString() ?? '';
      throw StateError(message.isEmpty ? failureMessage : message);
    }
  }

  List<String> get _activePluginWorkspaceUris {
    final workspace = _session.settings.activeWorkspaceUri?.trim() ?? '';
    return workspace.isNotEmpty ? [workspace] : const [];
  }

  void _watchPlugins() {
    _watch('plugins', kLanguageServerService, 'SubscribeToPlugins', {
      'workspaceUris': _activePluginWorkspaceUris,
    });
  }

  void _replacePlugins(List<PluginItem> plugins, Set<ChangeSlice> slices) {
    final previousTheme = activePluginTheme;
    _pluginRefreshSeq++;
    _plugins = plugins;
    slices.add(ChangeSlice.extensions);
    final theme = activePluginTheme;
    if (theme != previousTheme) {
      slices.addAll({ChangeSlice.settings, ChangeSlice.mainConversation});
    }
    if (_session.disposed ||
        previousTheme == null ||
        theme != null ||
        plugins.isEmpty) {
      return;
    }
    // The previous active theme was owned by an installed plugin.
    final themeId = previousTheme.id;
    final owners = plugins.where(
      (plugin) => plugin.themes.any((theme) => theme.id == themeId),
    );
    if (owners.isEmpty ||
        owners.any((plugin) => !plugin.enabled || plugin.forceDisabled)) {
      final context = _session.serverContext;
      scheduleMicrotask(() {
        if (!_session.disposed &&
            context == _session.serverContext &&
            _session.settings.activePluginThemeId == themeId &&
            activePluginTheme == null) {
          unawaited(setActivePluginTheme(null));
        }
      });
    }
  }

  Future<void> refreshPlugins() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final workspace = _activePluginWorkspaceUris;
    final request = ++_pluginRefreshSeq;
    try {
      final resp = await rpc('GetAllPlugins', {'workspaceUris': workspace});
      if (_session.disposed ||
          context != _session.serverContext ||
          request != _pluginRefreshSeq ||
          !listEquals(workspace, _activePluginWorkspaceUris)) {
        return;
      }
      final slices = <ChangeSlice>{};
      _replacePlugins(_rpcItems(resp['plugins'], PluginItem.fromJson), slices);
      _notify(slices);
    } catch (e) {
      _reportCaught('PLUGINS', e);
    }
  }

  void _replaceSidecars(List<dynamic> sidecars) {
    final raw = _rpcItems(sidecars, (item) => item);
    _sidecarItems = List.unmodifiable(raw.map(SidecarStatusItem.fromJson));
    _sidecars = raw;
    _sidecarRefreshSeq++;
  }

  Future<void> refreshTriggersAndSidecars() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final tResp = await rpc('ListTriggers');
      if (_session.disposed || context != _session.serverContext) return;
      _triggers = (tResp['triggers'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();
    } catch (e) {
      _reportCaught('TRIGGERS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    final request = ++_sidecarRefreshSeq;
    try {
      final sResp = await rpc('GetSidecars');
      if (_session.disposed || context != _session.serverContext) return;
      if (request == _sidecarRefreshSeq) {
        _replaceSidecars(sResp['sidecars'] as List<dynamic>? ?? const []);
      }
    } catch (e) {
      _reportCaught('SIDECARS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    _notify({ChangeSlice.extensions});
  }

  static void _setExtensionConfigValue(
    Map<String, dynamic> config,
    List<String> path,
    Object value,
  ) {
    assert(path.length >= 3);
    var entry = config;
    for (final key in path.take(path.length - 1)) {
      final child =
          (entry[key] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
      entry[key] = child;
      entry = child;
    }
    entry[path.last] = value;
  }

  static Future<void> _patchGeminiExtensionConfig(
    File file,
    List<String> path,
    Object value,
  ) => Isolate.run(
    () => _editGeminiConfig(
      file,
      (root) => _setExtensionConfigValue(root, path, value),
    ),
  );

  Future<bool> _writeExtensionConfig(
    List<String> path,
    Object value,
    int context,
  ) {
    final write = _geminiSettingsWrite.then((_) async {
      if (_session.disposed || context != _session.serverContext) return false;
      if (_session.serverStatus.isRunning) {
        const readMethod = 'JetboxReadUserConfig';
        var operation = readMethod;
        try {
          final response = await rpc(readMethod);
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
          _checkExtensionResponse(
            response,
            'Could not read Gemini user config',
          );
          operation = 'Decode Gemini user config';
          final rawConfig =
              response['userConfig'] ??
              (const [
                    'plugins',
                    'sidecars',
                    'userSettings',
                  ].any(response.containsKey)
                  ? response
                  : null);
          if (rawConfig is! Map) {
            throw const FormatException('Gemini user config must be an object');
          }
          final config =
              jsonDecode(jsonEncode(rawConfig)) as Map<String, dynamic>;
          _setExtensionConfigValue(config, path, value);
          operation = 'JetboxWriteState';
          final written = await rpc(operation, {'userConfig': config});
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
          if (written['success'] == false) {
            throw StateError('Could not write Gemini user config');
          }
          return true;
        } catch (e, stack) {
          final error = _sanitizeConfigError(e);
          if (operation != readMethod ||
              error is FormatException ||
              error is TimeoutException ||
              !_isUnimplementedRpcError(error)) {
            final failure = error is FormatException
                ? error
                : StateError('$operation failed (${error.runtimeType})');
            _reportCaught('PLUGIN_CONFIG', failure, null, 'DEBUG');
            Error.throwWithStackTrace(failure, stack);
          }
          _reportCaught(
            'PLUGIN_CONFIG',
            '$readMethod is unimplemented',
            null,
            'DEBUG',
          );
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
        }
      }
      final file = _geminiConfigFile();
      if (file == null) throw StateError('Gemini config path is unavailable');
      await _patchGeminiExtensionConfig(file, path, value);
      return !_session.disposed && context == _session.serverContext;
    });
    _geminiSettingsWrite = write.then<void>(
      (_) {},
      onError: (Object error) {
        _reportCaught('PLUGIN_CONFIG', _sanitizeConfigError(error));
      },
    );
    return write;
  }

  Future<void> _refreshPluginDependents({bool includeUpdates = false}) async {
    await Future.wait([
      refreshPlugins(),
      refreshMcpServers(),
      refreshCustomizations(),
      refreshTriggersAndSidecars(),
      refreshSlashCommands(),
      if (includeUpdates) refreshPluginUpdates(),
    ]);
  }

  Future<bool> togglePluginEnabled(PluginItem plugin, bool enabled) async {
    if (_session.disposed) return false;
    if (plugin.forceDisabled) {
      _setInAppNotice(
        plugin.disabledReason.isNotEmpty
            ? plugin.disabledReason
            : 'This plugin is disabled by policy.',
      );
      return false;
    }
    final context = _session.serverContext;
    final dirKey = plugin.effectiveDirName;
    try {
      final saved = await _writeExtensionConfig(
        ['plugins', dirKey, 'enabled'],
        enabled,
        context,
      );
      if (_session.disposed || context != _session.serverContext || !saved) {
        return false;
      }
      final slices = <ChangeSlice>{};
      final clearTheme =
          !enabled &&
          [plugin, ..._plugins.where((item) => item.effectiveDirName == dirKey)]
              .expand((item) => item.themes)
              .any(
                (theme) => theme.id == _session.settings.activePluginThemeId,
              );
      _replacePlugins(
        List.unmodifiable([
          for (final item in _plugins)
            item.effectiveDirName == dirKey
                ? item.copyWith(enabled: enabled)
                : item,
        ]),
        slices,
      );
      if (clearTheme) {
        await setActivePluginTheme(null);
        if (_session.disposed || context != _session.serverContext) {
          return false;
        }
      }
      _notify(slices);
      if (!_session.disposed &&
          context == _session.serverContext &&
          _session.serverStatus.isRunning) {
        unawaited(_refreshPluginDependents());
      }
      return true;
    } catch (e) {
      _reportCaught('PLUGINS', e);
      if (_session.disposed || context != _session.serverContext) return false;
      _session.lastError =
          'Failed to update plugin ${plugin.effectiveDisplayName}: $e';
      _notify({ChangeSlice.extensions}, shellVisible: true);
      return false;
    }
  }

  Future<bool> savePluginMcpVariables(
    PluginItem plugin,
    String serverName,
    Map<String, String> variables, {
    String? liveServerName,
  }) async {
    final context = _session.serverContext;
    try {
      final saved = await _writeExtensionConfig(
        ['plugins', plugin.effectiveDirName, 'mcp', serverName, 'variables'],
        Map.of(variables),
        context,
      );
      if (_session.disposed || context != _session.serverContext || !saved) {
        return false;
      }
      if (_session.serverStatus.isRunning) {
        final liveName = liveServerName?.trim() ?? '';
        final refreshName = liveName.isNotEmpty
            ? liveName
            : [plugin.name, plugin.effectiveDirName].any(
                (name) => name.isNotEmpty && serverName.startsWith('${name}_'),
              )
            ? serverName
            : '${plugin.name}_$serverName';
        try {
          await rpc('RefreshMcpServers', {'serverName': refreshName});
        } catch (e) {
          _reportCaught('MCP', e, null, 'DEBUG');
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
          await rpc('RefreshMcpServers');
        }
        if (_session.disposed || context != _session.serverContext) {
          return false;
        }
        await refreshMcpServers();
      }
      return !_session.disposed && context == _session.serverContext;
    } catch (e) {
      _reportCaught('MCP', e);
      return false;
    }
  }

  Future<bool> uninstallPlugin(PluginItem plugin) async {
    if (_session.disposed) return false;
    if (plugin.isBuiltin) {
      _setInAppNotice(
        'Built-in plugins cannot be uninstalled; disable it instead.',
      );
      return false;
    }
    if (!_session.serverStatus.isRunning) {
      _setInAppNotice('Connect to language_server to uninstall plugins.');
      return false;
    }
    final context = _session.serverContext;
    final dirKey = plugin.effectiveDirName;
    try {
      final resp = await rpc('DeletePlugin', {'pluginId': dirKey});
      if (_session.disposed || context != _session.serverContext) return false;
      _checkExtensionResponse(resp, 'Could not uninstall plugin.');
      final slices = <ChangeSlice>{};
      final installed = _plugins.where(
        (item) => item.effectiveDirName == dirKey,
      );
      final clearTheme = [plugin, ...installed]
          .expand((item) => item.themes)
          .any((theme) => theme.id == _session.settings.activePluginThemeId);
      _marketplaceItemCache.remove(plugin.catalogId.trim().toLowerCase());
      _replacePlugins(
        List.unmodifiable(
          _plugins.where((item) => item.effectiveDirName != dirKey),
        ),
        slices,
      );
      if (clearTheme) {
        await setActivePluginTheme(null);
        if (_session.disposed || context != _session.serverContext) {
          return false;
        }
      }
      _notify(slices);
      if (_session.disposed || context != _session.serverContext) return false;
      await _refreshPluginDependents(includeUpdates: true);
      if (_session.disposed || context != _session.serverContext) return false;
      _setInAppNotice('Uninstalled ${plugin.effectiveDisplayName}.');
      return true;
    } catch (e) {
      _reportCaught('PLUGINS', e);
      if (_session.disposed || context != _session.serverContext) return false;
      _setInAppNotice('Failed to uninstall ${plugin.effectiveDisplayName}: $e');
      return false;
    }
  }

  Future<PluginItem?> fetchPluginDetails(String pluginId) async {
    final context = _session.serverContext;
    try {
      final resp = await _extensionRpc('GetPlugin', {'pluginId': pluginId});
      if (_session.disposed || context != _session.serverContext) return null;
      final plugin = resp?['plugin'];
      return plugin is Map
          ? PluginItem.fromJson(plugin.cast<String, dynamic>())
          : null;
    } catch (e) {
      _reportCaught('PLUGINS', e);
      return null;
    }
  }

  Future<Map<String, dynamic>?> _extensionRpc(
    String method,
    Map<String, dynamic> body,
  ) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await rpc(method, body);
      if (_session.disposed || context != _session.serverContext) return null;
      return _rpcResponse(resp);
    } catch (e) {
      _reportCaught(method, e, null, 'DEBUG');
      return null;
    }
  }

  Future<void> refreshPluginUpdates() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final request = ++_pluginUpdatesRequestSeq;
    try {
      final resp = _rpcResponse(await rpc('GetMarketplacePluginUpdates'));
      if (_session.disposed ||
          context != _session.serverContext ||
          request != _pluginUpdatesRequestSeq) {
        return;
      }
      _pluginUpdates = _rpcItems(
        resp['updates'],
        MarketplacePluginUpdateInfo.fromJson,
      );
      _notify({ChangeSlice.extensions});
    } catch (e) {
      _reportCaught('PLUGIN_UPDATES', e, null, 'DEBUG');
    }
  }

  Future<void> dismissPluginUpdates(List<String> ids) async {
    if (_session.disposed || ids.isEmpty || !_session.serverStatus.isRunning) {
      return;
    }
    final context = _session.serverContext;
    final dismissed = ids.toSet();
    try {
      final resp = await rpc('DismissMarketplacePluginUpdates', {
        'ids': dismissed.toList(),
      });
      if (_session.disposed || context != _session.serverContext) return;
      _checkExtensionResponse(
        _rpcResponse(resp),
        'Could not dismiss plugin updates.',
      );
      _pluginUpdatesRequestSeq++;
      _pluginUpdates = List.unmodifiable(
        _pluginUpdates.where(
          (update) =>
              !dismissed.contains(update.pluginId) &&
              !dismissed.contains(update.customization?.id),
        ),
      );
      _notify({ChangeSlice.extensions});
    } catch (e) {
      _reportCaught('PLUGIN_UPDATES', e, null, 'DEBUG');
    }
  }

  void _cacheMarketplaceItem(
    String key,
    ({MarketplaceItem? item, PluginItem? previewPlugin}) entry,
  ) {
    if (key.isEmpty || (entry.item == null && entry.previewPlugin == null)) {
      return;
    }
    final previous = _marketplaceItemCache.remove(key);
    _marketplaceItemCache[key] = (
      item: entry.item ?? previous?.item,
      previewPlugin: entry.previewPlugin ?? previous?.previewPlugin,
    );
    if (_marketplaceItemCache.length > 128) {
      _marketplaceItemCache.remove(_marketplaceItemCache.keys.first);
    }
    assert(_marketplaceItemCache.length <= 128);
  }

  void _adoptMarketplaceResults(
    Map<String, dynamic> response, {
    Map<String, dynamic> featured = const {},
    String filterQuery = '',
  }) {
    final items = <String, MarketplaceItem>{};
    for (final source in [
      response['customizations'] ?? response['items'],
      response['plugins'],
      featured['customizations'] ?? featured['items'],
    ]) {
      for (final item in _rpcItems(source, MarketplaceItem.fromJson)) {
        final key = item.id.trim().toLowerCase();
        if (key.isNotEmpty) items.putIfAbsent(key, () => item);
      }
    }
    _marketplaceItems = List.unmodifiable(
      items.values.where(
        (item) =>
            filterQuery.isEmpty ||
            [
              item.id,
              item.displayName,
              item.description,
            ].any((text) => text.toLowerCase().contains(filterQuery)),
      ),
    );
    _marketplaceShelves = _rpcItems(
      response['shelves'] ??
          response['shelfGroups'] ??
          response['groups'] ??
          featured['shelves'] ??
          featured['shelfGroups'],
      MarketplaceShelfGroup.fromJson,
    );
    _marketplaceBundles = _rpcItems(
      response['bundles'] ?? featured['bundles'],
      MarketplaceBundleInfo.fromJson,
    );
    _marketplaceFeaturedCards = _rpcItems(
      featured['featuredCards'] ??
          featured['cards'] ??
          response['featuredCards'],
      MarketplaceFeaturedCard.fromJson,
    );
    for (final item in items.entries) {
      _cacheMarketplaceItem(item.key, (item: item.value, previewPlugin: null));
    }
  }

  Future<void> loadMarketplace({
    String query = '',
    String groupId = '',
    String sort = 'MARKETPLACE_SORT_MOST_INSTALLED',
    bool force = false,
  }) async {
    final request = (query: query, groupId: groupId, sort: sort);
    if (_session.disposed ||
        (!force && _marketplaceLoading && _marketplaceRequest == request)) {
      return;
    }
    final context = _session.serverContext;
    final requestSeq = ++_marketplaceRequestSeq;
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        requestSeq == _marketplaceRequestSeq;
    if (_marketplaceRequest != request) {
      _marketplaceItems = const [];
      if (_marketplaceRequest?.query != query ||
          _marketplaceRequest?.groupId != groupId) {
        _marketplaceShelves = const [];
        _marketplaceFeaturedCards = const [];
      }
    }
    _marketplaceRequest = request;
    _marketplaceLoading = true;
    _marketplaceError = null;
    _notify({ChangeSlice.extensions});
    HttpClient? client;
    try {
      if (!isCurrent()) return;
      if (_session.serverStatus.isRunning) {
        try {
          final response = _rpcResponse(
            await rpc('SearchMarketplace', {
              'query': query,
              'groupId': groupId,
              'sort': sort,
            }),
          );
          if (!isCurrent()) return;
          _checkExtensionResponse(response, 'Marketplace search failed.');
          var featured = const <String, dynamic>{};
          if (query.trim().isEmpty && groupId.trim().isEmpty) {
            try {
              featured = _rpcResponse(await rpc('GetMarketplaceFeatured'));
            } catch (e) {
              _reportCaught('MARKETPLACE_FEATURED', e, null, 'DEBUG');
            }
            if (!isCurrent()) return;
          }
          _adoptMarketplaceResults(response, featured: featured);
          return;
        } catch (e) {
          _reportCaught('MARKETPLACE', e, null, 'DEBUG');
          if (!isCurrent()) return;
        }
      }
      const timeout = Duration(seconds: 12);
      client = HttpClient();
      client.connectionTimeout = timeout;
      final req = await client
          .getUrl(Uri.parse('https://antigravity.google/api/marketplace'))
          .timeout(timeout);
      if (!isCurrent()) return;
      req.headers.set(HttpHeaders.userAgentHeader, 'AgyClient');
      final resp = await req.close().timeout(timeout);
      if (!isCurrent()) return;
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final body = await resp.transform(utf8.decoder).join().timeout(timeout);
      if (!isCurrent()) return;
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      _adoptMarketplaceResults(
        decoded,
        filterQuery: query.trim().toLowerCase(),
      );
    } catch (e) {
      _reportCaught('MARKETPLACE', e, null, 'DEBUG');
      if (isCurrent()) {
        _marketplaceError = e.toString();
      }
    } finally {
      try {
        client?.close(force: true);
      } catch (e) {
        _reportCaught('MARKETPLACE', e, null, 'DEBUG');
      }
      if (isCurrent()) {
        _marketplaceLoading = false;
        _notify({ChangeSlice.extensions});
      }
    }
  }

  Future<({MarketplaceItem? item, PluginItem? previewPlugin})>
  lookupMarketplaceCustomization(
    String catalogId, {
    bool includePreview = false,
  }) async {
    catalogId = catalogId.trim();
    const empty = (item: null, previewPlugin: null);
    if (_session.disposed || catalogId.isEmpty) return empty;
    final key = catalogId.toLowerCase();
    final hit = _marketplaceItemCache.remove(key);
    if (hit != null) {
      _marketplaceItemCache[key] = hit;
      if (!includePreview || hit.previewPlugin != null) return hit;
    }
    final context = _session.serverContext;
    try {
      final resp = await _extensionRpc('GetMarketplaceCustomization', {
        'id': catalogId,
        'includePreview': includePreview,
      });
      if (_session.disposed || context != _session.serverContext) return empty;
      final customization = resp?['customization'];
      final plugin = resp?['plugin'];
      final item = customization is Map && customization.isNotEmpty
          ? MarketplaceItem.fromJson(customization.cast<String, dynamic>())
          : null;
      final preview = plugin is Map && plugin.isNotEmpty
          ? PluginItem.fromJson(plugin.cast<String, dynamic>())
          : null;
      if (item != null || preview != null) {
        _cacheMarketplaceItem(key, (item: item, previewPlugin: preview));
        return _marketplaceItemCache[key]!;
      }
    } catch (e) {
      _reportCaught('MARKETPLACE', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return empty;
    return (
      item:
          hit?.item ??
          _marketplaceItems
              .where((item) => item.id.trim().toLowerCase() == key)
              .firstOrNull,
      previewPlugin: installedPluginForCatalogId(catalogId),
    );
  }

  Future<bool> installMarketplaceCustomization(
    String catalogId, {
    String? bundleId,
    bool isUpgrade = false,
  }) async {
    catalogId = catalogId.trim();
    final key = catalogId.toLowerCase();
    if (_session.disposed ||
        catalogId.isEmpty ||
        _installingCatalogIds.contains(key)) {
      return false;
    }
    if (!_session.serverStatus.isRunning) {
      _setInAppNotice('Connect to language_server to install plugins.');
      return false;
    }
    final context = _session.serverContext;
    _installingCatalogIds.add(key);
    _notify({ChangeSlice.extensions});
    try {
      if (_session.disposed || context != _session.serverContext) return false;
      final bundle = bundleId?.trim() ?? '';
      final resp = _rpcResponse(
        await rpc('InstallCustomization', {
          'id': catalogId,
          if (bundle.isNotEmpty) 'bundleId': bundle,
          if (isUpgrade) 'isUpgrade': true,
        }),
      );
      if (_session.disposed || context != _session.serverContext) return false;
      _checkExtensionResponse(resp, 'Could not install plugin.');
      _marketplaceItemCache.remove(key);
      await _refreshPluginDependents(includeUpdates: true);
      if (_session.disposed || context != _session.serverContext) return false;
      _setInAppNotice(isUpgrade ? 'Updated plugin.' : 'Installed plugin.');
      return true;
    } catch (e) {
      _reportCaught('MARKETPLACE', e);
      if (_session.disposed || context != _session.serverContext) return false;
      _setInAppNotice('Failed to install plugin: $e');
      return false;
    } finally {
      if (!_session.disposed && context == _session.serverContext) {
        _installingCatalogIds.remove(key);
        _notify({ChangeSlice.extensions});
      }
    }
  }

  Future<List<PluginAuthProviderInfo>> refreshPluginAuthProviders(
    String pluginName,
  ) async {
    final context = _session.serverContext;
    final seq = (_authProviderSeq[pluginName] ?? 0) + 1;
    _authProviderSeq[pluginName] = seq;
    try {
      final resp = await _extensionRpc('ListPluginAuthProviders', {
        'plugin': pluginName,
        'syncRemoteSignIns': true,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          seq != _authProviderSeq[pluginName] ||
          resp == null) {
        return pluginAuthProvidersFor(pluginName);
      }
      _checkExtensionResponse(resp, 'Could not list plugin auth providers.');
      final providers = _rpcItems(
        resp['providers'] ?? resp['authProviders'],
        PluginAuthProviderInfo.fromJson,
      );
      _pluginAuthProviders[pluginName] = providers;
      _notify({ChangeSlice.extensions});
      return providers;
    } catch (e) {
      _reportCaught('PLUGIN_AUTH', e, null, 'DEBUG');
      return pluginAuthProvidersFor(pluginName);
    }
  }

  void _cancelAuthPollTimers() {
    for (final timer in _authPollTimers.values) {
      timer.cancel();
    }
    _authPollTimers.clear();
  }

  void _syncAuthPendingPoll(
    String pluginName,
    int context,
    List<PluginAuthProviderInfo> providers,
  ) {
    _authPollTimers.remove(pluginName)?.cancel();
    if (_session.disposed ||
        context != _session.serverContext ||
        !_session.serverStatus.isRunning ||
        !providers.any((provider) => provider.signInPending)) {
      return;
    }

    const maxAttempts = 10;
    var refreshing = false;
    void poll(Timer timer) {
      void stop() {
        timer.cancel();
        if (identical(_authPollTimers[pluginName], timer)) {
          _authPollTimers.remove(pluginName);
        }
      }

      if (_session.disposed ||
          context != _session.serverContext ||
          !_session.serverStatus.isRunning ||
          timer.tick > maxAttempts) {
        stop();
        return;
      }
      if (timer.tick == maxAttempts) stop();
      if (refreshing) return;
      refreshing = true;
      unawaited(() async {
        try {
          final current = await refreshPluginAuthProviders(pluginName);
          if (!current.any((provider) => provider.signInPending)) stop();
        } catch (e) {
          _reportCaught('PLUGIN_AUTH', e, null, 'DEBUG');
        } finally {
          refreshing = false;
        }
      }());
    }

    _authPollTimers[pluginName] = Timer.periodic(
      const Duration(seconds: 3),
      poll,
    );
  }

  Future<String?> startPluginAuthSignIn({
    required String plugin,
    required String provider,
    String? accountId,
    bool addAccount = false,
  }) async {
    final context = _session.serverContext;
    try {
      final resp = await _extensionRpc('StartPluginAuthSignIn', {
        'plugin': plugin,
        'provider': provider,
        'accountId': ?accountId,
        if (addAccount) 'addAccount': true,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          resp == null) {
        return null;
      }
      _checkExtensionResponse(resp, 'Could not start plugin sign-in.');
      final url = resp['authUrl']?.toString().trim() ?? '';
      if (url.isNotEmpty) {
        await _launchExternalUrl(url);
        if (_session.disposed || context != _session.serverContext) return null;
      }
      final providers = await refreshPluginAuthProviders(plugin);
      if (_session.disposed || context != _session.serverContext) return null;
      _syncAuthPendingPoll(plugin, context, providers);
      return url.isEmpty ? null : url;
    } catch (e) {
      _reportCaught('PLUGIN_AUTH', e);
      return null;
    }
  }

  Future<bool> signInPluginAuthWithSecret({
    required String plugin,
    required String provider,
    required String secret,
    String? accountId,
    bool addAccount = false,
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    try {
      final resp = _rpcResponse(
        await rpc('SignInPluginAuthProvider', {
          'plugin': plugin,
          'provider': provider,
          'secret': secret,
          'accountId': ?accountId,
          if (addAccount) 'addAccount': true,
        }),
      );
      if (_session.disposed || context != _session.serverContext) return false;
      _checkExtensionResponse(resp, 'Could not sign in to plugin.');
      await Future.wait([
        refreshPluginAuthProviders(plugin),
        refreshMcpServers(),
      ]);
      return !_session.disposed &&
          context == _session.serverContext &&
          resp['connected'] == true;
    } catch (e) {
      _reportCaught(
        'PLUGIN_AUTH',
        'SignInPluginAuthProvider failed (${e.runtimeType})',
      );
      return false;
    }
  }

  Future<bool> signOutPluginAuthProvider({
    required String plugin,
    required String provider,
    required String accountId,
  }) => _updatePluginAuthAccount(
    'SignOutPluginAuthProvider',
    plugin,
    provider,
    accountId,
  );

  Future<bool> setDefaultPluginAuthAccount({
    required String plugin,
    required String provider,
    required String accountId,
  }) => _updatePluginAuthAccount(
    'SetDefaultPluginAuthAccount',
    plugin,
    provider,
    accountId,
  );

  Future<bool> setPluginAuthAccountLabel({
    required String plugin,
    required String provider,
    required String accountId,
    required String label,
  }) => _updatePluginAuthAccount(
    'SetPluginAuthAccountLabel',
    plugin,
    provider,
    accountId,
    label: label,
  );

  Future<bool> _updatePluginAuthAccount(
    String method,
    String plugin,
    String provider,
    String accountId, {
    String? label,
  }) async {
    final context = _session.serverContext;
    final resp = await _extensionRpc(method, {
      'plugin': plugin,
      'provider': provider,
      'accountId': accountId,
      'label': ?label,
    });
    if (_session.disposed || context != _session.serverContext || resp == null) {
      return false;
    }
    if (resp['success'] == false) {
      _reportCaught(method, resp['message'] ?? 'Plugin account update failed.');
      return false;
    }
    await refreshPluginAuthProviders(plugin);
    return !_session.disposed && context == _session.serverContext;
  }

  Future<List<PluginPermissionGrantInfo>> refreshPluginPermissionGrants(
    String pluginName,
  ) async {
    final context = _session.serverContext;
    final seq = (_permissionGrantSeq[pluginName] ?? 0) + 1;
    _permissionGrantSeq[pluginName] = seq;
    try {
      final resp = await _extensionRpc('ListPluginPermissionGrants', {
        'plugin': pluginName,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          seq != _permissionGrantSeq[pluginName] ||
          resp == null) {
        return pluginPermissionGrantsFor(pluginName);
      }
      _checkExtensionResponse(resp, 'Could not list plugin permission grants.');
      final grants = _rpcItems(
        resp['grants'],
        PluginPermissionGrantInfo.fromJson,
      );
      _pluginPermissionGrants[pluginName] = grants;
      _notify({ChangeSlice.extensions});
      return grants;
    } catch (e) {
      _reportCaught('PLUGIN_PERMISSIONS', e, null, 'DEBUG');
      return pluginPermissionGrantsFor(pluginName);
    }
  }

  Future<bool> revokePluginPermissionGrant(
    PluginPermissionGrantInfo grant,
  ) async {
    final context = _session.serverContext;
    final resp = await _extensionRpc('RevokePluginPermissionGrant', {
      'grant': grant.grant,
      'scope': grant.scope,
      if (grant.projectId.isNotEmpty) 'projectId': grant.projectId,
    });
    if (_session.disposed || context != _session.serverContext || resp == null) {
      return false;
    }
    if (resp['success'] == false) {
      _reportCaught(
        'PLUGIN_PERMISSIONS',
        resp['message'] ?? 'Could not revoke grant.',
      );
      return false;
    }
    await refreshPluginPermissionGrants(
      grant.plugin.isNotEmpty ? grant.plugin : grant.pluginId,
    );
    return !_session.disposed && context == _session.serverContext;
  }

  static bool _isUnimplementedRpcError(Object error) => const [
    'unimplemented',
    'not implemented',
    'unknown method',
    'unknown rpc',
    'unknown service',
    'method not found',
    'rpc error (404)',
    'rpc error (unknown)',
  ].any(error.toString().toLowerCase().contains);

  Future<bool> manageSidecar(String sidecarId, String action) async {
    if (_session.disposed) return false;
    const prefix = 'SIDECAR_ACTION_';
    final upper = action.trim().toUpperCase();
    final normalizedAction = upper.startsWith(prefix) ? upper : '$prefix$upper';
    final enabled = switch (normalizedAction) {
      'SIDECAR_ACTION_ENABLE' => true,
      'SIDECAR_ACTION_DISABLE' => false,
      _ => null,
    };
    final context = _session.serverContext;
    try {
      var managed = false;
      if (_session.serverStatus.isRunning) {
        try {
          final resp = await rpc('ManageSidecar', {
            'sidecarId': sidecarId,
            'action': normalizedAction,
          });
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
          _checkExtensionResponse(
            _rpcResponse(resp),
            'Could not manage sidecar.',
          );
          managed = true;
        } catch (e) {
          if (enabled == null || !_isUnimplementedRpcError(e)) {
            rethrow;
          }
          _reportCaught('SIDECARS', e, null, 'DEBUG');
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
        }
      }
      if (!managed) {
        if (enabled == null) return false;
        final saved = await _writeExtensionConfig(
          ['sidecars', sidecarId, 'enabled'],
          enabled,
          context,
        );
        if (_session.disposed || context != _session.serverContext || !saved) {
          return false;
        }
      }
      await refreshTriggersAndSidecars();
      return !_session.disposed && context == _session.serverContext;
    } catch (e) {
      _reportCaught('SIDECARS', e);
      return false;
    }
  }

  Future<String> fetchSidecarLogs(
    String sidecarId, {
    int tailLines = 200,
  }) async {
    final context = _session.serverContext;
    final resp = await _extensionRpc('GetSidecarLogs', {
      'sidecarId': sidecarId,
      'tailLines': tailLines,
    });
    if (_session.disposed || context != _session.serverContext) return '';
    return resp?['logs']?.toString() ?? '';
  }

  Future<({String html, String mimeType, String metaJson})?>
  fetchMcpAppResource(String serverName, String uri) async {
    final context = _session.serverContext;
    final resp = await _extensionRpc('GetMcpAppResource', {
      'serverName': serverName,
      'uri': uri,
    });
    if (_session.disposed || context != _session.serverContext || resp == null) {
      return null;
    }
    return (
      html: resp['html']?.toString() ?? '',
      mimeType: resp['mimeType']?.toString() ?? '',
      metaJson: resp['metaJson']?.toString() ?? '',
    );
  }

  Future<Map<String, dynamic>?> launchMcpApp(
    String serverName,
    String toolName, {
    String argumentsJson = '{}',
    String? cascadeId,
  }) => _extensionRpc('LaunchMcpApp', {
    'serverName': serverName,
    'toolName': toolName,
    'argumentsJson': argumentsJson,
    'cascadeId': ?cascadeId,
  });

  Future<Map<String, dynamic>?> callMcpAppTool(
    String serverName,
    String toolName,
    String argumentsJson, {
    String? appResourceUri,
    String? cascadeId,
  }) => _extensionRpc('CallMcpAppTool', {
    'serverName': serverName,
    'toolName': toolName,
    'argumentsJson': argumentsJson,
    'appResourceUri': ?appResourceUri,
    'cascadeId': ?cascadeId,
  });

  PluginItem? _findPlugin(
    String key,
    List<List<String> Function(PluginItem)> keyTiers,
  ) {
    final normalized = key.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    for (final keysFor in keyTiers) {
      final match =
          _plugins
              .where((plugin) => keysFor(plugin).contains(key))
              .firstOrNull ??
          _plugins
              .where(
                (plugin) => keysFor(plugin)
                    .any((value) => value.trim().toLowerCase() == normalized),
              )
              .firstOrNull;
      if (match != null) return match;
    }
    return null;
  }

  PluginItem? findPluginByKey(String key) => _findPlugin(key, [
    (plugin) => [plugin.effectiveDirName],
    (plugin) => [
      plugin.catalogId,
      plugin.id,
      plugin.name,
      plugin.effectiveDisplayName,
    ],
  ]);

  PluginItem? installedPluginForCatalogId(String catalogId) =>
      _findPlugin(catalogId, [
        (plugin) => [plugin.catalogId],
        (plugin) => [plugin.effectiveDirName],
        (plugin) => [plugin.id],
      ]);

  MarketplacePluginUpdateInfo? pluginUpdateFor(PluginItem plugin) =>
      _pluginUpdates
          .where(
            (update) =>
                [
                  plugin.effectiveDirName,
                  plugin.id,
                  plugin.name,
                ].any((id) => id.isNotEmpty && id == update.pluginId) ||
                (plugin.catalogId.isNotEmpty &&
                    update.customization?.id == plugin.catalogId),
          )
          .firstOrNull;

  PluginItem? findPluginForMcpServer(String serverName) {
    if (serverName.isEmpty) return null;
    return _plugins
            .where(
              (plugin) => plugin.mcpServers.any(
                (server) =>
                    server.effectiveName == serverName ||
                    server.originalServerName == serverName,
              ),
            )
            .firstOrNull ??
        _plugins
            .where(
              (plugin) => [plugin.name, plugin.effectiveDirName].any(
                (name) => name.isNotEmpty && serverName.startsWith('${name}_'),
              ),
            )
            .firstOrNull;
  }

  PluginThemeInfo? get activePluginTheme {
    final id = _session.settings.activePluginThemeId;
    if (id == null || id.isEmpty) return null;
    return _plugins
        .where((plugin) => plugin.enabled && !plugin.forceDisabled)
        .expand((plugin) => plugin.themes)
        .where((theme) => theme.id == id)
        .firstOrNull;
  }

  Future<void> setActivePluginTheme(String? themeId) async {
    if (_session.disposed) return;
    final id = themeId == null || themeId.isEmpty ? null : themeId;
    if (id == _session.settings.activePluginThemeId) return;
    final context = _session.serverContext;
    updateClientSettings(
      _session.settings.copyWith(
        activePluginThemeId: id,
        clearActivePluginThemeId: id == null,
      ),
    );
    if (!_session.disposed && context == _session.serverContext) {
      _notify({ChangeSlice.mainConversation});
    }
  }

  Future<void> openExternalPluginUrl(String url) => _launchExternalUrl(url);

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

    _applyVcsEvent(streamId, payload, slices);

    _applyPluginEvent(streamId, payload, slices);

    _terminal.applyTerminalEvent(streamId, payload, slices);
  }

  void _mergeStreamedSummariesIntoState(Set<String> removedIds) {
    final byId = <String, ConversationSummary>{
      for (final c in _conversations)
        if (!removedIds.contains(c.cascadeId)) c.cascadeId: c,
    };
    for (final entry in _streamedSummaries.entries) {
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
    if (_projects.isNotEmpty) {
      final updatedProjects = <ProjectItem>[];
      for (final proj in _projects) {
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
      _projects = updatedProjects;
    }

    _conversations = byId.values.toList()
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

  static ({String status, bool idle})? _runState(
    String? status,
    Object? fullyIdle, {
    bool waitingStep = false,
  }) {
    if (status?.contains('WAITING') == true) {
      return (status: 'CASCADE_RUN_STATUS_WAITING', idle: false);
    }
    if (status?.contains('RUNNING') == true) {
      return (status: status!, idle: false);
    }
    if (fullyIdle == false) {
      return (status: 'CASCADE_RUN_STATUS_RUNNING', idle: false);
    }
    final terminal = status != null && _isTerminalRunStatus(status);
    if (fullyIdle == true || terminal) {
      return (
        status: terminal ? status : 'CASCADE_RUN_STATUS_IDLE',
        idle: true,
      );
    }
    if (waitingStep) return (status: 'CASCADE_RUN_STATUS_WAITING', idle: false);
    return null;
  }

  static bool _isTerminalRunStatus(String status) {
    final upper = status.toUpperCase();
    return upper.contains('IDLE') ||
        upper.contains('DONE') ||
        upper.contains('CANCEL') ||
        upper.contains('FAIL') ||
        upper.contains('ERROR');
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
    _cancelAuthPollTimers();
    for (final stop in _stopSettingsWatches) {
      stop();
    }
    _stopSettingsWatches.clear();
    _followupTimer?.cancel();
    _modelsRetryTimer?.cancel();
    _cloudSyncTimer?.cancel();
    _cancelQuotaRefreshTimer();
    if (_ownsAppUpdater) {
      _appUpdater.dispose();
    } else {
      _appUpdater.pauseAutoChecks();
    }
    _noticeTimer?.cancel();
    _quotaProbeWorkers.clear();
    for (final waiter in _poolWorkerReadyWaiters.values) {
      if (!waiter.isCompleted) {
        waiter.complete(const ServerStatus(state: 'stopped'));
      }
    }
    _poolWorkerReadyWaiters.clear();
    _draftChanges.dispose();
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
      final splitId = _splitCascadeId;
      if (update == null || splitId == null) return;
      final cid = update['conversationId']?.toString();
      if (cid != null && cid != splitId) return;
      final previousRun = _stateFor(splitId);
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
          final previousStep = _splitSteps[stepIdx];
          if (previousStep != null && jsonEquals(previousStep.raw, stepMap)) {
            waitingStep |= previousStep.waitingForInteraction;
            continue;
          }
          var step = ChatStep.fromJson(stepIdx, stepMap);
          final alreadyKnownUser =
              _knownSteps[splitId]?.userInputs[stepIdx] == step.text.trim();
          if (step.kind == ChatStepKind.userInput &&
              _splitSteps[stepIdx]?.kind != ChatStepKind.userInput) {
            if (!alreadyKnownUser) newUserStep = true;
            step = _confirmUserStep(step, split: true);
          }
          _splitSteps[stepIdx] = step;
          _invalidateSteps(split: true);
          _recordKnownStepUpdate(splitId, stepIdx, step);
          waitingStep |= step.waitingForInteraction;
        }
      }
      final state = _runState(runStatus, fullyIdle, waitingStep: waitingStep);
      if (state != null) _bumpAgentStateEpoch(splitId);
      if (_activeCascadeId != splitId && (state != null || newUserStep)) {
        if (state != null) _conversationRunStates[splitId] = state;
        _updateQueueReadiness(
          splitId,
          ready: state?.idle == true,
          turnObserved:
              newUserStep ||
              state?.idle == false ||
              _hasObservedPendingTurn(splitId, _splitSteps.values),
        );
      }
      slices.add(ChangeSlice.splitConversation);
      if (previousRun != _stateFor(splitId)) slices.add(ChangeSlice.sidebar);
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
      final activeId = _activeCascadeId;
      if (activeId == null || (cid != null && cid != activeId)) {
        return;
      }
      final previousRun = _stateFor(activeId);
      final hadPendingTurns =
          _messageQueues[activeId]?.pendingTurns.isNotEmpty == true;
      final mainUpd = update['mainTrajectoryUpdate'] as Map<String, dynamic>?;
      final fullyIdle = mainUpd?['fullyIdle'] ?? update['fullyIdle'];
      final runStatus = (mainUpd?['status'] ?? update['status'])?.toString();
      final nextOpenElsewhere = parseOpenElsewhereUpdate(
        update,
        current: _activeOpenElsewhere,
      );
      if (nextOpenElsewhere != _activeOpenElsewhere) {
        _activeOpenElsewhere = nextOpenElsewhere;
        if (!nextOpenElsewhere) {
          _openElsewhereDismissed = false;
        }
      }
      if (update['contextWindowUsage'] is Map<String, dynamic>) {
        _activeContextUsage = ContextUsage.fromJson(
          update['contextWindowUsage'] as Map<String, dynamic>,
        );
      }
      if (update['executionStatus'] is Map<String, dynamic>) {
        final es = update['executionStatus'] as Map<String, dynamic>;
        final initText = es['initialization']?.toString().trim() ?? '';
        if (initText.isNotEmpty) {
          _activeExecutionStatus = initText;
        } else if (es['modelRequest'] != null) {
          _activeExecutionStatus = 'Generating response…';
        } else if (es['toolExecution'] != null) {
          _activeExecutionStatus = 'Running tool…';
        } else {
          _activeExecutionStatus = '';
        }
      } else if (_activeFullyIdle) {
        _activeExecutionStatus = '';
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
              final previousStep = _activeSteps[stepIdx];
              if (previousStep != null &&
                  jsonEquals(previousStep.raw, stepMap)) {
                waitingStep |= previousStep.waitingForInteraction;
                continue;
              }
              var parsedStep = ChatStep.fromJson(stepIdx, stepMap);
              final alreadyKnownUser =
                  _knownSteps[activeId]?.userInputs[stepIdx] ==
                  parsedStep.text.trim();
              if (parsedStep.kind == ChatStepKind.userInput &&
                  _activeSteps[stepIdx]?.kind != ChatStepKind.userInput) {
                if (!alreadyKnownUser) newUserStep = true;
                parsedStep = _confirmUserStep(parsedStep);
              }
              _activeSteps[stepIdx] = parsedStep;
              _invalidateSteps(split: false);
              _recordKnownStepUpdate(activeId, stepIdx, parsedStep);
              waitingStep |= parsedStep.waitingForInteraction;
              if (_loadingConversation) {
                _loadingConversation = false;
              }
              if (_activeExecutionStatus.toLowerCase().contains('resuming') &&
                  parsedStep.kind != ChatStepKind.userInput) {
                _activeExecutionStatus = '';
              }
              if (parsedStep.waitingForInteraction &&
                  stepIdx > _lastWaitingStepIndex) {
                _lastWaitingStepIndex = stepIdx;
                _triggerNotification(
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
      if (_activeCascadeId != null &&
          diffsUpd != null &&
          diffsUpd['diffs'] is List) {
        _diffRequest++;
        _activeDiffs = (diffsUpd['diffs'] as List<dynamic>)
            .whereType<Map<String, dynamic>>()
            .map(FileDiffItem.fromJson)
            .where((d) => !d.isNoop)
            .toList();
      }
      final state = _runState(runStatus, fullyIdle, waitingStep: waitingStep);
      if (state != null) {
        _bumpAgentStateEpoch(activeId);
        final wasBusy =
            !_activeFullyIdle ||
            _messageQueues[activeId]?.pendingTurns.isNotEmpty == true;
        _conversationRunStates[activeId] = state;
        if (state.idle) {
          _activeExecutionStatus = '';
          if (wasBusy &&
              !(_messageQueues[activeId]?.pendingTurns.isNotEmpty == true)) {
            unawaited(refreshConversations());
            _triggerNotification(
              isPermission: false,
              message: 'Agent completed response',
            );
          }
        }
      }
      if (state != null || newUserStep) {
        _updateQueueReadiness(
          activeId,
          ready: state?.idle == true,
          turnObserved:
              newUserStep ||
              state?.idle == false ||
              _hasObservedPendingTurn(activeId, _activeSteps.values),
        );
      }
      slices.add(ChangeSlice.mainConversation);
      final runChanged = previousRun != _stateFor(activeId);
      if (runChanged) slices.add(ChangeSlice.sidebar);
      if (activeId == _splitCascadeId &&
          (runChanged ||
              hadPendingTurns !=
                  (_messageQueues[activeId]?.pendingTurns.isNotEmpty ==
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
      final previousListedActive = _listedSummary(_activeCascadeId);
      final previousSplit = _splitSummaryState;
      final removedIds = <String>{};
      var changed = false;

      if (updates is Map<String, dynamic>) {
        updates.forEach((id, val) {
          if (val is Map<String, dynamic>) {
            final parsed = ConversationSummary.fromMapEntry(id, val);
            if (isCloudStream || parsed.isCloud) {
              if (_sessionCloudConversations.remove(id) != null &&
                  id == _activeCascadeId) {
                slices.add(ChangeSlice.mainConversation);
              }
            }
            if (id != _activeCascadeId && id != _splitCascadeId) {
              final notIdle = val['notFullyIdle'];
              final state = _runState(
                val.containsKey('status') ? parsed.status : null,
                notIdle is bool ? !notIdle : null,
              );
              if (state != null) _conversationRunStates[id] = state;
              final queue = _messageQueues[id];
              final newStep = queue != null && queue.pendingTurns.isNotEmpty
                  ? _hasObservedSummaryStepCount(id, parsed.stepCount)
                  : parsed.stepCount > (_summaryFor(id)?.stepCount ?? 0);
              if (state != null || newStep) {
                _updateQueueReadiness(
                  id,
                  ready: state?.idle == true,
                  turnObserved: state?.idle == false || newStep,
                );
              }
            }
            if (parsed.isHiddenFromSidebar) {
              if (_streamedSummaries.remove(id) != null ||
                  _listedSummary(id) != null) {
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
            if (!_sameSummary(_streamedSummaries[id], next)) {
              _streamedSummaries[id] = next;
              changed = true;
            }
          }
        });
      }

      for (final d in deletes) {
        final id = d.toString();
        if (_streamedSummaries.remove(id) != null ||
            _listedSummary(id) != null) {
          removedIds.add(id);
        }
        if (_sessionCloudConversations.remove(id) != null &&
            id == _activeCascadeId) {
          slices.add(ChangeSlice.mainConversation);
        }
      }

      if (changed || removedIds.isNotEmpty) {
        final previousConversations = _conversations;
        final previousProjects = _projects;
        _mergeStreamedSummariesIntoState(removedIds);
        final sidebarChanged =
            previousConversations.length != _conversations.length ||
            Iterable<int>.generate(_conversations.length).any(
              (i) => !_sameSidebarSummary(
                previousConversations[i],
                _conversations[i],
              ),
            ) ||
            Iterable<int>.generate(_projects.length).any(
              (i) =>
                  previousProjects[i].updatedAt != _projects[i].updatedAt ||
                  !listEquals(
                    previousProjects[i].conversationIds,
                    _projects[i].conversationIds,
                  ),
            );
        if (sidebarChanged) slices.add(ChangeSlice.sidebar);
        slices.add(ChangeSlice.conversation);
        slices.addAll(
          _summaryPaneChanges(
            previousActive,
            previousListedActive,
            previousSplit,
          ),
        );
      }
      return;
    }
  }

  void _applyVcsEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == _vcsStreamId &&
        _vcsWorkspaceUri == _session.settings.activeWorkspaceUri) {
      _vcsState = VcsState.fromJson(payload);
      slices.add(ChangeSlice.workspace);
      return;
    }
  }

  void _applyPluginEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == 'mcp_states') {
      final states = payload['states'] as List<dynamic>?;
      if (states != null) {
        _mcpServers = states
            .whereType<Map<String, dynamic>>()
            .map(McpServerItem.fromJson)
            .toList();
        slices.add(ChangeSlice.extensions);
      }
      return;
    }

    if (streamId == 'plugins') {
      if (payload['plugins'] case final List<dynamic> plugins) {
        _replacePlugins(_rpcItems(plugins, PluginItem.fromJson), slices);
      }
      return;
    }

    if (streamId == 'sidecars') {
      if (payload['sidecars'] case final List<dynamic> sidecars) {
        _replaceSidecars(sidecars);
        slices.add(ChangeSlice.extensions);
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

  void _clearPluginSession() {
    _sidecars = const [];
    _sidecarItems = const [];
    _marketplaceFeaturedCards = const [];
    _marketplaceItems = const [];
    _marketplaceShelves = const [];
    _marketplaceBundles = const [];
    _marketplaceLoading = false;
    _marketplaceError = null;
    _marketplaceRequest = null;
    _pluginUpdates = const [];
    _installingCatalogIds.clear();
    _pluginAuthProviders.clear();
    _pluginPermissionGrants.clear();
    _authProviderSeq.clear();
    _permissionGrantSeq.clear();
    _cancelAuthPollTimers();
    _marketplaceItemCache.clear();
  }

  void _resetPlugins() {
    _mcpServers = const [];
    _skills = const [];
    _rules = const [];
    _workflows = const [];
    _customizationTokenBase = const CustomizationTokenBase();
    _plugins = const [];
    _triggers = const [];
  }

  void _resetConversationState() {
    _projects = const [];
    _conversationRefreshRequest++;
    _projectSelectionRequest++;
    _conversations = const [];
    _streamedSummaries.clear();
    _sessionCloudConversations.clear();
    _conversationAccountRevision++;
    _activeSelectionRevision++;
    _optimisticSplitStep = null;
    _splitSelectedModel = null;
    _knownSteps.clear();
    _agentStateEpochs.clear();
    _newDraftRevision++;
    _activeCascadeId = null;
    _conversationRunStates.clear();
    _loadingConversation = false;
    _busy = false;
    _sideQuestions.clear();
    closeSplitConversation(notify: false);
    _activeOpenElsewhere = false;
    _openElsewhereDismissed = false;
    _activeSteps.clear();
    _invalidateSteps(split: false);
    _optimisticUserStep = null;
    _stepTokenUsage.clear();
    _genCallUsage.clear();
    _diffRequest++;
    _activeDiffs = const [];
    _activeContextUsage = null;
    _activeExecutionStatus = '';
    _lastWaitingStepIndex = -1;
  }

  void _syncQuotaProfiles(AccountProfile previous) {
    if (_accountQuotas.isNotEmpty || _quotaRequests.isNotEmpty) {
      final profiles = {for (final a in accounts) (id: a.id, email: a.email)};
      _accountQuotas.removeWhere((key, _) => !profiles.contains(key));
      _quotaRequests.removeWhere((key, _) => !profiles.contains(key));
    }
    final active = activeAccount;
    if (previous.id != active.id || previous.email != active.email) {
      _quotaRaw = const {};
      _quotaGroups =
          quotaForAccount(active)?.currentGroups(_quotaNow()) ?? const [];
    }
  }

  void _cancelWorkerQuota(String id) {
    _quotaRequests.removeWhere((key, _) => key.id == id);
  }

  void _notifyDraftChanged() {
    _draftChanges.notifyListeners();
  }

  void _removeAccountQueues(String accountId) {
    _profileMessageQueues.remove(accountId)?.clear();
  }
}
