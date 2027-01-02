import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../agy_ffi.dart' show kLanguageServerService;
import '../chat/cache.dart';
import '../chat/drafts.dart';
import '../chat/history.dart';
import '../chat/interaction_decision.dart';
import '../chat/queue.dart';
import '../chat/state.dart';
import '../chat/trajectory.dart';
import '../models.dart';
import '../session.dart';
import 'workspace.dart';

class ChatController {
  ChatController({
    required this._state,
    required this._openWorkspace,
    required this._notify,
    required this._drafts,
    required this._callCreateProject,
    required this._session,
    required this._workspace,
    required this._rpc,
    required this._logDiag,
    required this._refreshConversations,
    required this._readVisibleProjects,
    required this._reportCaught,
    required this._setExecutionMode,
    required this._callStartNewDraft,
    required this._readUseAiCredits,
    required this._readEffectivePermissionPreset,
    required this._recordBreadcrumb,
    required this._trajectory,
    required this._releaseInactiveCaches,
    required this._scheduleNextPoll,
    required this._queue,
    required this._watchConversation,
    required this._history,
    required this._callRefreshActiveDiffs,
    required this._readActiveIsCloud,
    required this._callSelectConversation,
    required this._stopWatch,
    required this._clearDraft,
    required this._readSelectedModelOption,
    required this._openSplitConversation,
    required this._callRespondToInteraction,
    required this._closeSplitConversation,
    required this._callForkConversation,
    required this._callExportConversationMarkdown,
    required this._refreshSlashCommands,
    this._onActiveConversationChanged,
    DateTime Function()? interactionNow,
    Duration? interactionAnswerTimeout,
  }) : _interactionNow = interactionNow ?? DateTime.now,
       _interactionAnswerTimeout =
           interactionAnswerTimeout ?? const Duration(seconds: 30);

  final ConversationState _state;
  final Future<void> Function(String) _openWorkspace;
  final NotifyChanges _notify;
  final ChatDrafts _drafts;
  final Future<({String? error, bool ok, ProjectItem? project})> Function({
    List<String> folderPathsOrUris,
    bool isRemote,
    String? name,
  })
  _callCreateProject;
  final ServerSession _session;
  final WorkspaceController _workspace;
  final RpcCall _rpc;
  final void Function(String, String, String) _logDiag;
  final Future<void> Function() _refreshConversations;
  final List<ProjectItem> Function() _readVisibleProjects;
  final ReportCaught _reportCaught;
  final void Function(String) _setExecutionMode;
  final void Function({bool preserveDraft, ProjectItem? project})
  _callStartNewDraft;
  final bool Function() _readUseAiCredits;
  final String Function() _readEffectivePermissionPreset;
  final void Function(String) _recordBreadcrumb;
  final TrajectoryController _trajectory;
  final void Function({bool includeLiveImages}) _releaseInactiveCaches;
  final void Function({bool onlyIfFaster}) _scheduleNextPoll;
  final MessageQueue _queue;
  final void Function(String, {bool split, bool force}) _watchConversation;
  final ConversationHistory _history;
  final Future<void> Function() _callRefreshActiveDiffs;
  final bool Function() _readActiveIsCloud;
  final Future<void> Function(String) _callSelectConversation;
  final void Function(String) _stopWatch;
  final void Function(String?, {bool split}) _clearDraft;
  final ModelOption? Function() _readSelectedModelOption;
  final Future<void> Function(String, {bool isSideQuestion})
  _openSplitConversation;
  final Future<void> Function({
    String? cascadeId,
    required Map<String, dynamic> interactionPayload,
    required int stepIndex,
  })
  _callRespondToInteraction;
  final void Function({bool notify}) _closeSplitConversation;
  final Future<void> Function(String) _callForkConversation;
  final Future<String?> Function(String) _callExportConversationMarkdown;
  final Future<void> Function() _refreshSlashCommands;
  final void Function(String? nextCascadeId)? _onActiveConversationChanged;
  final DateTime Function() _interactionNow;
  final Duration _interactionAnswerTimeout;
  String? _pendingDraftPromotionCascadeId;
  final Set<String> _freshlyCreatedCascadeIds = {};
  final Map<String, DateTime> _lastWarmUpAt = {};

  static const Duration _spareWarmUpThrottle = Duration(minutes: 1);
  static const Duration _cascadeWarmUpThrottle = Duration(minutes: 5);

  /// Warms up a Cloud sandbox environment (`WarmUpEnvironment`), throttled 1:1
  /// with `ref_ui/main.js` (1 minute for spare `cascadeId == ''`, 5 minutes per
  /// conversation `cascadeId`).
  Future<void> warmUpCloudEnvironment(
    String cascadeId, {
    String? projectId,
    bool force = false,
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final key = cascadeId.trim();
    final now = _interactionNow();
    final throttle = key.isEmpty
        ? _spareWarmUpThrottle
        : _cascadeWarmUpThrottle;
    final last = _lastWarmUpAt[key];
    if (!force && last != null && now.difference(last) < throttle) {
      return;
    }
    _lastWarmUpAt[key] = now;
    try {
      await _rpc('WarmUpEnvironment', {
        'cascadeId': key,
        if (projectId != null && projectId.isNotEmpty) 'projectId': projectId,
      });
    } catch (e) {
      _reportCaught('WARMUP_ENV', e, null, 'DEBUG');
    }
  }

  Future<void> prepareSpareEnvironment({bool force = false}) =>
      warmUpCloudEnvironment('', force: force);

  static bool _isMissingTrajectoryError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('not found in any store') ||
        msg.contains('file does not exist') ||
        msg.contains('trajectory not found') ||
        msg.contains('not_found');
  }

  void setDraftProject(ProjectItem? proj) {
    if (proj != null) {
      final targetMode = proj.isCloud ? 'cloud' : 'local';
      if (_session.settings.executionMode != targetMode) {
        _setExecutionMode(targetMode);
      }
    }
    final oldKey = _drafts.draftKey(null);
    if (_state.draftProject?.id != proj?.id) {
      _drafts.newDraftRevision++;
      if (_state.activeCascadeId == null) {
        _state.activeSelectionRevision++;
      }
    }
    _state.draftProject = proj;
    final newKey = _drafts.draftKey(null);
    if (oldKey != newKey) {
      _drafts.moveDraft(oldKey, newKey);
    }
    if (proj != null && !proj.isCloud && proj.workspaceUris.isNotEmpty) {
      unawaited(_openWorkspace(proj.workspaceUris.first));
    }
    _notify({ChangeSlice.mainConversation}, shellVisible: true);
  }

  Future<void> createProjectFromFolder(
    String folderPathOrUri, {
    String? name,
  }) async {
    await _callCreateProject(folderPathsOrUris: [folderPathOrUri], name: name);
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
    bool reportError = true,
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
    var workspace = _workspace.workspaceGeneration;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _state.projectSelectionRequest &&
        selection == _state.activeSelectionRevision &&
        workspace == _workspace.workspaceGeneration;

    final uris = <String>[];
    for (final raw in folderPathsOrUris) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final normalized = trimmed.startsWith('file://')
          ? trimmed
          : (trimmed.startsWith('/')
                ? Uri.file(trimmed, windows: false).toString()
                : pathToFileUri(trimmed));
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
      final response = await _rpc('CreateProject', requestBody);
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
      _logDiag(
        'ERROR',
        'PROJECT',
        'CreateProject failed name=$projectName remote=$isRemote folders=${uris.length} err=$e',
      );
      if (reportError && !_session.disposed && context == _session.serverContext) {
        _session.lastError = 'Failed to create project: $e';
        _notify({ChangeSlice.server}, shellVisible: true);
      }
      return (ok: false, project: null, error: e.toString());
    }

    if (!current()) return (ok: true, project: null, error: null);
    if (!isRemote && uris.isNotEmpty) {
      workspace++;
      await _openWorkspace(uris.first);
      if (!current()) return (ok: true, project: null, error: null);
    }
    await _refreshConversations();
    if (!current()) return (ok: true, project: null, error: null);

    ProjectItem? created = _readVisibleProjects()
        .where(
          (project) => project.id == createdId && project.isCloud == isRemote,
        )
        .firstOrNull;
    if (created == null && !isRemote && uris.isNotEmpty) {
      final exact = _readVisibleProjects().where(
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
        final response = await _rpc('ReadProjects', {
          'ids': [createdId],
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
          _state.projects = [
            created,
            ..._state.projects.where((project) => project.id != createdId),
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
      _state.projects = [
        created,
        ..._state.projects.where((project) => project.id != createdId),
      ];
      _notify({ChangeSlice.sidebar});
    }
    _setExecutionMode(isRemote ? 'cloud' : 'local');
    _callStartNewDraft(project: created, preserveDraft: true);
    return (ok: true, project: created, error: null);
  }

  /// Validates delayed actions against the profile and server they started on.
  bool Function() captureConversationContext() {
    final serverContext = _session.serverContext;
    final accountRevision = _state.conversationAccountRevision;
    final accountId = _session.settings.activeAccountId;
    final remoteId = _session.activeRemoteId;
    return () =>
        !_session.disposed &&
        !_session.switchingProfile &&
        serverContext == _session.serverContext &&
        accountRevision == _state.conversationAccountRevision &&
        accountId == _session.settings.activeAccountId &&
        remoteId == _session.activeRemoteId;
  }

  Future<bool> deleteProject(String projectId) async {
    if (!_session.serverStatus.isRunning || projectId.isEmpty) return false;
    final isCurrent = captureConversationContext();
    if (!isCurrent()) return false;
    try {
      await _rpc('DeleteProject', {'id': projectId});
      if (!isCurrent()) return false;
      _state.conversationRefreshRequest++;
      _state.projects = _state.projects
          .where((project) => project.id != projectId)
          .toList();
      if (_state.draftProject?.id == projectId) {
        _state.draftProject = null;
      }
      _notify({ChangeSlice.sidebar, ChangeSlice.mainConversation});
      if (!isCurrent()) return false;
      await _refreshConversations();
      return isCurrent();
    } catch (e) {
      if (isCurrent()) {
        _session.lastError = e.toString();
        _notify({});
      }
      return false;
    }
  }

  void startNewConversationInProject(ProjectItem proj) {
    _setExecutionMode(proj.isCloud ? 'cloud' : 'local');
    if (!proj.isCloud && proj.workspaceUris.isNotEmpty) {
      unawaited(_openWorkspace(proj.workspaceUris.first));
    }
    _callStartNewDraft(project: proj, preserveDraft: true);
  }

  void notifyConversationSlices({required bool split, String? cascadeId}) {
    final slices = <ChangeSlice>{
      if (split) ChangeSlice.splitConversation else ChangeSlice.mainConversation,
      if (cascadeId != null && cascadeId.isNotEmpty) ...[
        if (_state.activeCascadeId == cascadeId) ChangeSlice.mainConversation,
        if (_state.splitCascadeId == cascadeId) ChangeSlice.splitConversation,
      ],
    };
    _notify(slices);
  }

  void syncSlashCommands() => unawaited(_refreshSlashCommands());

  Map<String, dynamic> buildMessageRequest({
    required bool isCloud,
    required ModelOption? model,
    String? cascadeId,
    ModelOption? orchestratorExecutor,
    bool hasExplicitOrchestratorExecutor = false,
  }) {
    final preset = _readEffectivePermissionPreset();
    final autoExecPolicy = switch (preset) {
      'AGENT_PERMISSION_PRESET_TURBO' => 'CASCADE_COMMANDS_AUTO_EXECUTION_EAGER',
      'AGENT_PERMISSION_PRESET_REQUEST_REVIEW' =>
        'CASCADE_COMMANDS_AUTO_EXECUTION_OFF',
      _ => 'CASCADE_COMMANDS_AUTO_EXECUTION_AUTO',
    };
    final planModel = model?.validPlanModelEnum;
    final requestedModel = model?.toRequestedModelOrAliasJson();
    final execModel = model?.isOrchestrator == true
        ? (hasExplicitOrchestratorExecutor
              ? orchestratorExecutor
              : (orchestratorExecutor ??
                    _state.orchestratorExecutorFor(cascadeId)))
        : null;
    final execEnum = execModel?.validPlanModelEnum;
    final customOverride = model?.customModelInfoOverride;
    final customModelName = customOverride?['modelName']?.toString().trim();
    final useAiCredits = _readUseAiCredits();
    final plannerConfig = <String, dynamic>{
      'planModel': ?planModel,
      'requestedModel': ?requestedModel,
      if (customModelName != null && customModelName.isNotEmpty)
        'modelName': customModelName,
      if (customOverride != null && customOverride.isNotEmpty)
        'customModelInfoOverride': customOverride,
      if (execEnum != null)
        'planExecuteConfig': {'executionModel': execEnum},
      'supportsLatexRendering': true,
      if (useAiCredits) 'useAiCredits': true,
      if (!isCloud)
        'toolConfig': {
          'permissionConfig': {
            'effectivePermissionPreset': preset,
          },
          'runCommand': {
            'autoCommandConfig': {
              'autoExecutionPolicy': autoExecPolicy,
            },
          },
        },
    };
    return {
      'deliveryStrategy': 'MESSAGE_DELIVERY_STRATEGY_NEXT_INVOCATION',
      'cascadeConfig': {
        'plannerConfig': plannerConfig,
        'conversationHistoryConfig': const <String, dynamic>{},
      },
      'customAgentSpec': {
        'builtinAgent': {
          'defaultAgent': {
            'isGoogle': false,
            'isInteractive': true,
            'surface': 'AGENT_SURFACE_HUB',
            if (execEnum != null) 'planExecute': true,
          },
        },
      },
    };
  }

  void _snapshotActiveConversation(String cascadeId) {
    if (_state.activeStepsByIndex.isEmpty) return;
    _state.conversationCache.put(
      cascadeId,
      ConversationSnapshot(
        serverContext: _session.serverContext,
        steps: _state.activeStepsByIndex,
        stepTokenUsage: _state.stepTokenUsage,
        genCallUsage: _state.genCallUsage,
        contextUsage: _state.activeContextUsage,
        diffs: _state.activeDiffs,
        lastWaitingStepIndex: _state.lastWaitingStepIndex,
      ),
    );
  }

  Future<void> prefetchConversation(String cascadeId) =>
      _history.prefetchConversation(cascadeId);

  Future<void> selectConversation(
    String cascadeId, {
    bool forceReload = false,
  }) async {
    if (!_session.serverStatus.isRunning) return;
    final prevId = _state.activeCascadeId;
    final switching = prevId != cascadeId;
    if (!switching &&
        !forceReload &&
        !_state.failedHistoryLoads.contains(cascadeId) &&
        _state.activeStepsByIndex.isNotEmpty) {
      _watchConversation(cascadeId);
      return;
    }
    _recordBreadcrumb('select_conversation:$cascadeId');
    _trajectory.cancelCloudSync();
    final context = _session.serverContext;
    final revision = ++_state.activeSelectionRevision;
    final prevIsCloud = _state.activeIsCloud;
    final promotingDraft =
        prevId == null && _pendingDraftPromotionCascadeId == cascadeId;
    _pendingDraftPromotionCascadeId = null;
    final isFreshConversation =
        _freshlyCreatedCascadeIds.remove(cascadeId) || promotingDraft;
    if (switching && prevId != null && _state.activeStepsByIndex.isNotEmpty) {
      _snapshotActiveConversation(prevId);
    }
    final cached = switching
        ? _state.conversationCache.get(cascadeId, serverContext: context)
        : null;
    final restoredFromCache = cached != null && cached.steps.isNotEmpty;
    final preserveSameChatState = !switching && !forceReload;
    _state.activeCascadeId = cascadeId;
    if (switching && !promotingDraft) {
      _state.localPermissionPreset = null;
    }
    _state.loadingConversation = !restoredFromCache && !preserveSameChatState;
    if (switching || forceReload) {
      _state.activeTotalStepCount = 0;
      _state.loadingOlderSteps = false;
      _state.activeStepsByIndex.clear();
      if (restoredFromCache) {
        _state.activeStepsByIndex.addAll(cached.steps);
        _state.observeStepsModel(cascadeId, _state.activeStepsByIndex.values);
      }
      _state.invalidateSteps(split: false);
      _queue.restoreOptimisticStep(cascadeId, split: false);
      _state.stepTokenUsage.clear();
      _state.genCallUsage.clear();
      if (restoredFromCache) {
        _state.stepTokenUsage.addAll(cached.stepTokenUsage);
        _state.genCallUsage.addAll(cached.genCallUsage);
      }
      _state.diffRequest++;
      _state.activeDiffs = restoredFromCache ? cached.diffs : const [];
      _state.clearActiveBackgroundTasks();
      _state.activeOpenElsewhere = false;
      _state.openElsewhereDismissed = false;
      _state.activeContextUsage = restoredFromCache
          ? cached.contextUsage
          : null;
      _state.activeExecutionStatus = '';
      _state.activeModelRequestStatus = null;
      _state.activeHook = null;
      _state.lastWaitingStepIndex = restoredFromCache
          ? cached.lastWaitingStepIndex
          : -1;
    }
    final closedSplit =
        switching &&
        !promotingDraft &&
        _state.splitCascadeId != null &&
        _state.splitIsSideQuestion;
    if (switching && !promotingDraft) {
      _state.conversationSwitchEpoch++;
      if (closedSplit) {
        _closeSplitConversation(notify: false);
      }
    }
    if (switching) {
      _onActiveConversationChanged?.call(cascadeId);
      _releaseInactiveCaches();
    }
    if (switching || _state.activeIsCloud != prevIsCloud) {
      unawaited(_refreshSlashCommands());
    }
    _notify({
      ChangeSlice.mainConversation,
      if (closedSplit) ChangeSlice.splitConversation,
      if (restoredFromCache && cached.diffs.isNotEmpty) ChangeSlice.workspace,
    }, shellVisible: true);
    _scheduleNextPoll();

    // Subscribe to live agent state stream.
    final startEpoch = _queue.agentStateEpochFor(cascadeId);
    _watchConversation(cascadeId, force: forceReload);
    if (_readActiveIsCloud()) {
      final projectId = _state.summaryFor(cascadeId)?.projectId;
      unawaited(
        warmUpCloudEnvironment(
          cascadeId,
          projectId: (projectId != null && projectId.isNotEmpty)
              ? projectId
              : null,
        ),
      );
    }
    if (restoredFromCache) {
      unawaited(_callRefreshActiveDiffs());
      unawaited(_trajectory.loadGeneratorMetadata(cascadeId));
    }

    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        _state.activeSelectionRevision == revision;
    final pendingStart = _state.pendingStartCascade(cascadeId);
    if (pendingStart != null) {
      try {
        await pendingStart;
      } catch (e) {
        _reportCaught('START_CASCADE_BARRIER', e, null, 'DEBUG');
      }
      if (!isCurrent()) return;
    }
    final preLoad = restoredFromCache
        ? Map<int, ChatStep>.of(_state.activeStepsByIndex)
        : null;
    var observedTurn = false;
    var reconciledChanged = false;
    try {
      final rawSteps = await _history.readTrajectoryHistory(
        cascadeId,
        isCurrent: isCurrent,
        joinPrefetch: switching,
      );
      if (!isCurrent()) return;
      if (preLoad != null) {
        final allowPrune =
            _state.stateFor(cascadeId).idle &&
            _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty != true;
        final result = _history.reconcileCachedTrajectoryHistory(
          _state.activeStepsByIndex,
          rawSteps,
          cascadeId: cascadeId,
          preLoad: preLoad,
          isCloud: _readActiveIsCloud(),
          allowPruneTrailing: allowPrune,
        );
        reconciledChanged = result.changed;
        observedTurn = result.observedTurn;
      } else {
        final preParsed =
            rawSteps.length >= ConversationHistory.isolateStepParseThreshold
            ? await ConversationHistory.parseTrajectoryStepsAsync(rawSteps)
            : null;
        if (preParsed != null && !isCurrent()) return;
        observedTurn = _history.mergeTrajectoryHistory(
          _state.activeStepsByIndex,
          rawSteps,
          cascadeId: cascadeId,
          preParsed: preParsed,
        );
      }
      var maxWaiting = -1;
      for (final entry in _state.activeStepsByIndex.entries) {
        if (entry.value.waitingForInteraction && entry.key > maxWaiting) {
          maxWaiting = entry.key;
        }
      }
      _state.lastWaitingStepIndex = maxWaiting;
      if (_state.observeStepsModel(cascadeId, _state.activeStepsByIndex.values)) {
        unawaited(_refreshSlashCommands());
      }
      _state.failedHistoryLoads.remove(cascadeId);
    } catch (e) {
      final isFreshOrPending =
          isFreshConversation ||
          _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      if (isFreshOrPending && _isMissingTrajectoryError(e)) {
        // Freshly started Cloud/local conversations may not have materialized
        // a persisted trajectory file yet while the first turn is streaming.
        _reportCaught('SELECT_CONVERSATION', e, null, 'DEBUG');
        _state.failedHistoryLoads.remove(cascadeId);
      } else {
        _reportCaught('SELECT_CONVERSATION', e);
        if (isCurrent()) {
          _state.failedHistoryLoads.add(cascadeId);
          _state.loadingConversation = false;
          _session.lastError = 'Failed to load conversation history: $e';
          _notify({ChangeSlice.mainConversation}, shellVisible: true);
        }
        return;
      }
    } finally {
      if (isCurrent()) _state.loadingConversation = false;
    }

    if (!isCurrent()) return;
    final hadPendingTurns =
        _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
    if (observedTurn) {
      final observedTurns = _queue.observedPendingTurns(
        cascadeId,
        _state.activeStepsByIndex.values,
      );
      final lastStep = _state.activeStepsByIndex.isNotEmpty
          ? _state.activeStepsByIndex[_state.activeStepsByIndex.keys.last]
          : null;
      final receivedIdleDuringLoad =
          _queue.hasObservedIdleAfterPendingTurns(cascadeId, startEpoch) &&
          lastStep?.isRunning != true &&
          lastStep?.waitingForInteraction != true &&
          lastStep?.kind != ChatStepKind.userInput;
      _queue.updateQueueReadiness(
        cascadeId,
        ready: receivedIdleDuringLoad,
        observedTurns: observedTurns,
      );
    }
    final pendingChanged =
        hadPendingTurns !=
        (_queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true);
    if (!restoredFromCache || reconciledChanged) {
      unawaited(_callRefreshActiveDiffs());
      unawaited(_trajectory.loadGeneratorMetadata(cascadeId));
    }
    _snapshotActiveConversation(cascadeId);
    if (_readActiveIsCloud()) {
      _trajectory.ensureCloudSyncTimer(cascadeId);
    }
    if (!restoredFromCache ||
        reconciledChanged ||
        observedTurn ||
        pendingChanged) {
      _notify({
        ChangeSlice.mainConversation,
        if (observedTurn && _state.splitCascadeId == cascadeId)
          ChangeSlice.splitConversation,
        if (pendingChanged) ChangeSlice.sidebar,
      });
    }
  }

  void dismissOpenElsewhereBanner() {
    if (_state.openElsewhereDismissed) return;
    _state.openElsewhereDismissed = true;
    _notify({ChangeSlice.mainConversation});
  }

  /// Requests an older page of trajectory steps via
  /// `RequestAgentStatePageUpdate` (`ref_ui/main.js` `Yda`).
  Future<bool> loadOlderTrajectorySteps({
    int pageSize = 50,
    bool split = false,
  }) async {
    final cascadeId = split ? _state.splitCascadeId : _state.activeCascadeId;
    if (cascadeId == null ||
        cascadeId.isEmpty ||
        !_session.serverStatus.isRunning) {
      return false;
    }
    if (!split && _state.loadingOlderSteps) return false;
    final steps = split ? _state.splitStepsByIndex : _state.activeStepsByIndex;
    if (steps.isEmpty) return false;
    final earliest = steps.keys.first;
    if (earliest <= 0) return false;
    final startIndex = (earliest - pageSize).clamp(0, earliest);
    final context = _session.serverContext;
    if (!split) {
      _state.loadingOlderSteps = true;
      _notify({ChangeSlice.mainConversation});
    }
    try {
      await _rpc('RequestAgentStatePageUpdate', {
        'conversationId': cascadeId,
        'subscriberId': split
            ? 'agy_client_flutter_split'
            : 'agy_client_flutter',
        'stepPageBounds': {
          'startIndex': startIndex,
          'endIndexExclusive': earliest,
        },
      });
      return !_session.disposed && context == _session.serverContext;
    } catch (e) {
      _reportCaught('TRAJECTORY_PAGE', e, null, 'DEBUG');
      return false;
    } finally {
      if (!split && !_session.disposed && context == _session.serverContext) {
        _state.loadingOlderSteps = false;
        _notify({ChangeSlice.mainConversation});
      }
    }
  }

  Future<void> reloadActiveConversation() async {
    final cid = _state.activeCascadeId;
    if (cid == null || !_session.serverStatus.isRunning) return;
    _state.conversationCache.remove(cid);
    await selectConversation(cid, forceReload: true);
  }

  void startNewDraft({ProjectItem? project, bool preserveDraft = false}) {
    _stopWatch('agent_state');
    _trajectory.cancelCloudSync();
    final prevId = _state.activeCascadeId;
    if (prevId != null && _state.activeStepsByIndex.isNotEmpty) {
      _snapshotActiveConversation(prevId);
    }
    final currentKey = _drafts.draftKey(null);
    final hasUnsentDraft =
        _drafts.draftTexts.containsKey(currentKey) ||
        _drafts.draftAttachments.containsKey(currentKey) ||
        _state.startingConversations.contains(currentKey);
    _state.activeSelectionRevision++;
    _drafts.newDraftRevision++;
    final prevIsCloud = _state.activeIsCloud;
    final switching = _state.activeCascadeId != null;
    _state.activeCascadeId = null;
    _state.loadingConversation = false;
    _state.loadingOlderSteps = false;
    _state.activeTotalStepCount = 0;
    _state.draftProject =
        project ??
        (preserveDraft && hasUnsentDraft ? _state.draftProject : null);
    final nextKey = _drafts.draftKey(null);
    if (preserveDraft && currentKey != nextKey) {
      _drafts.moveDraft(currentKey, nextKey);
    }
    _pendingDraftPromotionCascadeId = null;
    _state.localPermissionPreset = null;
    _state.activeStepsByIndex.clear();
    _state.invalidateSteps(split: false);
    _state.optimisticUserStep = null;
    _state.stepTokenUsage.clear();
    _state.genCallUsage.clear();
    _state.diffRequest++;
    _state.activeDiffs = const [];
    _state.clearActiveBackgroundTasks();
    _state.activeOpenElsewhere = false;
    _state.openElsewhereDismissed = false;
    _state.activeContextUsage = null;
    _state.activeExecutionStatus = '';
    _state.activeModelRequestStatus = null;
    _state.activeHook = null;
    _state.lastWaitingStepIndex = -1;
    final closedSplit =
        switching &&
        _state.splitCascadeId != null &&
        _state.splitIsSideQuestion;
    if (switching) {
      _state.conversationSwitchEpoch++;
      if (closedSplit) {
        _closeSplitConversation(notify: false);
      }
      _onActiveConversationChanged?.call(null);
      _releaseInactiveCaches();
    }
    if ((switching || _state.activeIsCloud != prevIsCloud) &&
        _session.serverStatus.isRunning) {
      unawaited(_refreshSlashCommands());
    }
    if (!preserveDraft) _clearDraft(null);
    _notify({
      ChangeSlice.mainConversation,
      if (closedSplit) ChangeSlice.splitConversation,
    }, shellVisible: true);
  }

  Future<String?> createNewConversation({String? workspaceUri}) async {
    if (!_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    final selection = _state.activeSelectionRevision;
    final account = _state.conversationAccountRevision;
    final sourceDraft = _state.activeCascadeId == null
        ? _drafts.captureChatDraft()
        : null;
    try {
      final isCloud = _session.settings.executionMode == 'cloud';
      final CloudEnvironmentInfo? selectedCloudEnv =
          isCloud && _session.cloudEnvironments.isNotEmpty
          ? _session.cloudEnvironments.firstWhere(
              (e) => e.isDefault,
              orElse: () => _session.cloudEnvironments.first,
            )
          : null;

      final proj = _state.draftProject;
      final ws =
          workspaceUri ??
          (proj != null && proj.workspaceUris.isNotEmpty
              ? proj.workspaceUris.first
              : null);
      final selModel = _readSelectedModelOption();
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
          'cloudOptions': selectedCloudEnv != null && selectedCloudEnv.isCapsule
              ? {
                  'environmentType': 'ENVIRONMENT_TYPE_CAPSULE',
                  'capsuleId': selectedCloudEnv.capsuleId,
                }
              : const {'environmentType': 'ENVIRONMENT_TYPE_ACE'},
        },
      };
      final resp = await _rpc('StartCascade', body);
      if (_session.disposed ||
          context != _session.serverContext ||
          account != _state.conversationAccountRevision) {
        return null;
      }
      final id = resp['cascadeId']?.toString();
      if (id != null && id.isNotEmpty) {
        final trajId = extractTrajectoryId(resp);
        _state.recordTrajectoryId(id, trajId);
        _state.seedConversationModel(id, selModel);
        _state.promoteDraftOrchestratorExecutor(id);
        final now = DateTime.now();
        final projectId =
            (proj != null &&
                proj.id.isNotEmpty &&
                proj.id != 'outside-of-project' &&
                proj.isCloud == isCloud)
            ? proj.id
            : '';
        final tempSummary = isCloud
            ? ConversationSummary(
                cascadeId: id,
                trajectoryId: trajId ?? id,
                title: 'Cloud Conversation',
                lastModifiedTime: now,
                createdTime: now,
                isCloud: true,
                projectId: projectId,
              )
            : ConversationSummary(
                cascadeId: id,
                trajectoryId: trajId ?? id,
                title: 'New Conversation',
                lastModifiedTime: now,
                createdTime: now,
                workspaceUris: ws != null && ws.isNotEmpty ? [ws] : const [],
                projectId: projectId,
              );
        if (isCloud) {
          _state.sessionCloudConversations[id] = tempSummary;
          unawaited(
            warmUpCloudEnvironment(
              id,
              projectId: projectId.isNotEmpty ? projectId : null,
            ),
          );
        }
        if (!_state.conversations.any((c) => c.cascadeId == id)) {
          _state.conversations = [tempSummary, ..._state.conversations];
          _notify({ChangeSlice.sidebar});
        }
        if (sourceDraft != null &&
            _drafts.newDraftRevision == sourceDraft.newDraftRevision &&
            (_drafts.draftRevisions[sourceDraft.key] ?? 0) ==
                sourceDraft.revision) {
          _drafts.recordCreatedConversation(sourceDraft, id);
          _drafts.moveDraft(sourceDraft.key, _drafts.draftKey(id));
        }
        if (_state.activeSelectionRevision == selection) {
          _freshlyCreatedCascadeIds.add(id);
          _pendingDraftPromotionCascadeId = sourceDraft != null ? id : null;
          try {
            unawaited(_callSelectConversation(id));
          } finally {
            _pendingDraftPromotionCascadeId = null;
          }
        }
        unawaited(_refreshConversations());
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

  Future<List<RevertFilePreview>> getRevertPreview(int stepIndex) async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning || stepIndex < 0) {
      return const [];
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GetRevertPreview', {
        'cascadeId': id,
        'stepIndex': stepIndex,
      });
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final raw =
          (resp['codeEditPreviews'] ?? resp['code_edit_previews'])
              as List<dynamic>? ??
          const [];
      return raw
          .whereType<Map<String, dynamic>>()
          .map(RevertFilePreview.fromJson)
          .nonNulls
          .toList();
    } catch (e) {
      _reportCaught('REVERT_PREVIEW', e, null, 'DEBUG');
      return const [];
    }
  }

  Future<bool> revertToStep(
    int stepIndex, {
    bool conversationOnly = false,
  }) async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning || stepIndex < 0) {
      return false;
    }
    final context = _session.serverContext;
    final selection = _state.activeSelectionRevision;
    try {
      await _rpc('RevertToCascadeStep', {
        'cascadeId': id,
        'stepIndex': stepIndex,
        'conversationOnly': conversationOnly,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeSelectionRevision != selection) {
        return false;
      }
      _state.clearInteractionsFor(id, fromStepIndex: stepIndex);
      _state.conversationCache.remove(id);
      _state.resetSummaryStepCount(id, 0);
      _queue.knownSteps.remove(id);
      final reloads = <Future<void>>[
        selectConversation(id, forceReload: true),
      ];
      if (_state.splitCascadeId == id) {
        reloads.add(
          _openSplitConversation(
            id,
            isSideQuestion: _state.splitIsSideQuestion,
          ),
        );
      }
      await Future.wait(reloads);
      final ok =
          !_session.disposed &&
          context == _session.serverContext &&
          _state.activeSelectionRevision == selection + 1;
      if (ok) {
        final reloadedCount = _state.activeStepsByIndex.isEmpty
            ? 0
            : _state.activeStepsByIndex.keys.last + 1;
        _state.resetSummaryStepCount(id, reloadedCount);
        if (reloadedCount == 0 && !_state.failedHistoryLoads.contains(id)) {
          _queue.markAuthoritativeEmpty(id);
        }
      }
      return ok;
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

  Future<bool> editAndResendMessage({
    required String cascadeId,
    required int stepIndex,
    required String text,
    List<PendingAttachment> attachments = const [],
  }) async {
    final trimmed = text.trim();
    if (_session.disposed || cascadeId.isEmpty || stepIndex < 0) {
      return false;
    }
    final validAttachments = <PendingAttachment>[];
    var droppedAttachments = 0;
    for (final attachment in attachments) {
      if (attachment.hasSendableMedia) {
        validAttachments.add(attachment);
      } else {
        droppedAttachments++;
      }
    }
    if (droppedAttachments > 0) {
      _logDiag(
        'WARN',
        'EDIT_RESEND',
        'Dropped $droppedAttachments attachment(s) without inlineData or uri',
      );
    }
    if (trimmed.isEmpty && validAttachments.isEmpty) {
      return false;
    }
    final staged = List<PendingAttachment>.unmodifiable(validAttachments);
    final sourceKey = _drafts.draftKey(cascadeId);
    final sourceAccountId = sourceKey.$1;
    final sourceAccountRevision = _state.conversationAccountRevision;
    final sourceServerContext = _session.serverContext;

    bool sourceAccountExists() =>
        sourceAccountId == 'default' ||
        _session.settings.accounts.any((a) => a.id == sourceAccountId);

    void saveRecoveryDraft() {
      if (_session.disposed || !sourceAccountExists()) return;
      final existing = _drafts.draftTexts[sourceKey] ?? '';
      if (trimmed.isNotEmpty && existing != trimmed) {
        _drafts.writeDraftText(
          sourceKey,
          existing.isEmpty ? trimmed : '$trimmed\n$existing',
        );
      }
      if (staged.isNotEmpty) {
        final existingAtts = _drafts.draftAttachments[sourceKey] ?? const [];
        final merged = mergeUniqueAttachments(existingAtts, staged);
        if (merged.length != existingAtts.length) {
          _drafts.writeDraftAttachments(sourceKey, merged);
        }
      }
    }

    if (!_session.serverStatus.isRunning || _state.activeCascadeId != cascadeId) {
      saveRecoveryDraft();
      return false;
    }
    final reverted = await revertToStep(stepIndex, conversationOnly: true);
    if (!reverted ||
        _session.disposed ||
        !_session.serverStatus.isRunning ||
        _session.switchingProfile ||
        _state.conversationAccountRevision != sourceAccountRevision ||
        _session.serverContext != sourceServerContext ||
        _state.activeCascadeId != cascadeId) {
      saveRecoveryDraft();
      return false;
    }
    try {
      await _queue.sendMessage(trimmed, attachments: staged);
    } catch (e, st) {
      _reportCaught('EDIT_RESEND', e, st);
      saveRecoveryDraft();
      return false;
    }
    if (_session.disposed ||
        _state.conversationAccountRevision != sourceAccountRevision ||
        _session.serverContext != sourceServerContext) {
      return false;
    }
    final restoredText =
        trimmed.isNotEmpty && _drafts.draftTexts[sourceKey] == trimmed;
    final restoredAttachments =
        trimmed.isEmpty &&
        staged.isNotEmpty &&
        (_drafts.draftAttachments[sourceKey]?.isNotEmpty == true);
    if (restoredText || restoredAttachments) {
      return false;
    }
    final failedInQueue =
        _queue.messageQueues[cascadeId]?.messages.any(
          (m) =>
              m.error != null &&
              m.text == trimmed &&
              _attachmentsMatch(m.attachments, staged),
        ) ==
        true;
    return !failedInQueue;
  }

  static bool _attachmentsMatch(
    List<PendingAttachment> a,
    List<PendingAttachment> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final dataA = a[i].base64Data.trim();
      final dataB = b[i].base64Data.trim();
      if (dataA != dataB) return false;
      if (dataA.isEmpty && a[i].effectiveUri != b[i].effectiveUri) {
        return false;
      }
      final pa = a[i].filePath;
      final pb = b[i].filePath;
      final normA = (pa != null && pa.isNotEmpty)
          ? normalizeAttachmentPath(pa)
          : null;
      final normB = (pb != null && pb.isNotEmpty)
          ? normalizeAttachmentPath(pb)
          : null;
      if (normA != normB) return false;
    }
    return true;
  }

  bool? feedbackForMessage(String messageId) =>
      _state.messageFeedback[messageId];

  Future<void> sendFeedback(String messageId, {required bool positive}) async {
    if (_session.disposed ||
        messageId.isEmpty ||
        !_session.serverStatus.isRunning) {
      return;
    }
    final context = _session.serverContext;
    final previous = _state.messageFeedback[messageId];
    if (previous == positive) return;
    _state.setMessageFeedback(messageId, positive);
    _notify({ChangeSlice.mainConversation});
    try {
      await _rpc('RecordChatFeedback', {
        'messageId': messageId,
        'feedback': positive
            ? 'CHAT_FEEDBACK_TYPE_ACCEPT'
            : 'CHAT_FEEDBACK_TYPE_REJECT',
      });
    } catch (e) {
      if (!_session.disposed &&
          context == _session.serverContext &&
          _state.messageFeedback[messageId] == positive) {
        _state.setMessageFeedback(messageId, previous);
        _notify({ChangeSlice.mainConversation});
      }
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
    final isCurrent = captureConversationContext();
    if (!isCurrent()) return;
    try {
      await _rpc('UpdateConversationAnnotations', {
        'cascadeId': cascadeId,
        'mergeAnnotations': true,
        'annotations': {
          'title': ?title,
          'pinned': ?pinned,
          'starred': ?starred,
          'archived': ?archived,
        },
      });
      if (!isCurrent()) return;
      await _refreshConversations();
    } catch (e) {
      if (!isCurrent()) return;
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
    await _callRespondToInteraction(
      cascadeId: cascadeId,
      stepIndex: stepIndex,
      interactionPayload: askQuestionDecision(responses, cancelled: cancelled),
    );
  }

  Future<void> submitElicitation(
    int stepIndex, {
    required String action,
    String? contentJson,
    String? cascadeId,
  }) async {
    await _callRespondToInteraction(
      cascadeId: cascadeId,
      stepIndex: stepIndex,
      interactionPayload: elicitationDecision(
        action: action,
        contentJson: contentJson,
      ),
    );
  }

  final Map<
    String,
    ({int serverContext, String clientMessageId, int stepCountAtSend})
  >
  _pendingProceedRequests = {};

  int _stepCountForCascade(String cascadeId) {
    if (cascadeId == _state.activeCascadeId) {
      return _state.activeStepsByIndex.length;
    }
    if (cascadeId == _state.splitCascadeId) {
      return _state.splitStepsByIndex.length;
    }
    return 0;
  }

  /// Approves a `RequestFeedback` artifact (e.g. an implementation plan) and
  /// tells the agent to proceed, matching Antigravity's `Proceed` action.
  /// Returns `true` when the approval succeeded (or the server already advanced
  /// the turn after an ambiguous timeout), and preserves `clientMessageId`
  /// across retries for the same artifact so retried clicks stay idempotent.
  Future<bool> approveArtifactFeedback({
    required String artifactUri,
    String artifactName = '',
    String? cascadeId,
  }) async {
    final id = cascadeId ?? _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return false;
    final trimmedUri = artifactUri.trim();
    final context = _session.serverContext;
    final pendingKey = '$id|$trimmedUri';
    final currentStepCount = _stepCountForCascade(id);
    final existingPending = _pendingProceedRequests[pendingKey];
    if (existingPending != null && existingPending.serverContext == context) {
      // If a previous click timed out after the server already accepted it,
      // the cascade will either be running or have progressed to new steps.
      if (!_state.stateFor(id).idle ||
          currentStepCount > existingPending.stepCountAtSend) {
        _pendingProceedRequests.remove(pendingKey);
        return true;
      }
    }
    final clientMessageId =
        (existingPending != null && existingPending.serverContext == context)
        ? existingPending.clientMessageId
        : 'proceed_${DateTime.now().microsecondsSinceEpoch}';
    _pendingProceedRequests[pendingKey] = (
      serverContext: context,
      clientMessageId: clientMessageId,
      stepCountAtSend: currentStepCount,
    );
    try {
      if (trimmedUri.isEmpty) {
        final label = artifactName.trim().isNotEmpty
            ? artifactName.trim()
            : 'the plan';
        await _rpc('SendUserCascadeMessage', {
          'cascadeId': id,
          'clientMessageId': clientMessageId,
          'items': [
            {'text': 'Looks good on $label — go ahead and proceed.'},
          ],
          'media': const <Map<String, dynamic>>[],
        });
      } else {
        await _rpc('SendUserCascadeMessage', {
          'cascadeId': id,
          'clientMessageId': clientMessageId,
          'items': const <Map<String, dynamic>>[],
          'media': const <Map<String, dynamic>>[],
          'artifactComments': [
            {
              'artifactUri': trimmedUri,
              'scope': {'fullFile': <String, dynamic>{}},
              'approvalStatus': 'ARTIFACT_APPROVAL_STATUS_APPROVED',
              'comment': '',
            },
          ],
        });
      }
      _pendingProceedRequests.remove(pendingKey);
      if (_session.disposed || context != _session.serverContext) return false;
      _notify({
        ..._state.conversationSlicesFor(id),
        ChangeSlice.sidebar,
      });
      _scheduleNextPoll();
      return true;
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) {
        _pendingProceedRequests.remove(pendingKey);
        return false;
      }
      if (e is TimeoutException) {
        // Trigger an immediate sync so the UI observes whether the server
        // accepted the message despite the lost RPC reply.
        _scheduleNextPoll();
      }
      _session.lastError = e.toString();
      _notify({});
      return false;
    }
  }

  Future<void> cancelActiveCascade() async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final hasRunningSubagents =
        _state.summaryFor(id)?.hasRunningSubagents == true;
    if (hasRunningSubagents) {
      await forceStopCascadeTree(cascadeId: id);
      return;
    }
    final addedCancel = _state.userCancelledCascadeIds.add(id);
    final context = _session.serverContext;
    try {
      await _rpc('CancelCascadeInvocation', {'cascadeId': id});
    } catch (e) {
      if (addedCancel) _state.userCancelledCascadeIds.remove(id);
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<List<String>> forceStopCascadeTree({String? cascadeId}) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null || id.isEmpty || !_session.serverStatus.isRunning) {
      return const [];
    }
    final addedCancel = _state.userCancelledCascadeIds.add(id);
    final context = _session.serverContext;
    try {
      final resp = await _rpc('ForceStopCascadeTree', {'conversationId': id});
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final raw =
          (resp['stoppedConversationIds'] ??
                  resp['stopped_conversation_ids'])
              as List<dynamic>? ??
          const [];
      return raw.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
    } catch (e) {
      if (e.toString().toLowerCase().contains('unimplemented')) {
        try {
          await _rpc('CancelCascadeInvocation', {'cascadeId': id});
          return [id];
        } catch (fallbackErr) {
          if (addedCancel) _state.userCancelledCascadeIds.remove(id);
          if (_session.disposed || context != _session.serverContext) {
            return const [];
          }
          _session.lastError = fallbackErr.toString();
          _notify({});
          return const [];
        }
      }
      if (addedCancel) _state.userCancelledCascadeIds.remove(id);
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      _session.lastError = e.toString();
      _notify({});
      return const [];
    }
  }

  Future<bool> stopBackgroundTask(BackgroundTaskItem task) async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    if (task.stepIndex < 0) {
      _session.lastError =
          'Cannot stop this task individually because it has no step index. Use "Stop all tasks" to stop the entire run.';
      _notify({});
      return false;
    }
    try {
      await _rpc('CancelCascadeSteps', {
        'cascadeId': id,
        'stepIndices': [task.stepIndex],
      });
      return true;
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return false;
      if (e.toString().toLowerCase().contains('unimplemented')) {
        _session.lastError =
            'This backend does not support stopping an individual task. Use "Stop all tasks" to stop the entire run.';
      } else {
        _session.lastError = e.toString();
      }
      _notify({});
      return false;
    }
  }

  Future<bool> stopAllBackgroundTasks() async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return false;
    final addedCancel = _state.userCancelledCascadeIds.add(id);
    final context = _session.serverContext;
    try {
      await _rpc('CancelCascadeInvocation', {
        'cascadeId': id,
        'killBackgroundTasks': true,
      });
      return true;
    } catch (e) {
      if (addedCancel) _state.userCancelledCascadeIds.remove(id);
      if (_session.disposed || context != _session.serverContext) return false;
      _session.lastError = e.toString();
      _notify({});
      return false;
    }
  }

  Future<void> deleteConversation(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return;
    final isCurrent = captureConversationContext();
    if (!isCurrent()) return;
    try {
      await _rpc('DeleteCascadeTrajectory', {'cascadeId': cascadeId});
      if (!isCurrent()) return;
      _state.streamedSummaries.remove(cascadeId);
      _state.conversationCache.remove(cascadeId);
      _state.sessionCloudConversations.remove(cascadeId);
      _state.trajectoryIdsByCascadeId.remove(cascadeId);
      _state.unresolvedTrajectoryIds.remove(cascadeId);
      _state.hiddenConversationIds.remove(cascadeId);
      _state.failedHistoryLoads.remove(cascadeId);
      _state.clearInteractionsFor(cascadeId);
      _queue.messageQueues.remove(cascadeId);
      _queue.knownSteps.remove(cascadeId);
      _queue.agentStateEpochs.remove(cascadeId);
      _queue.clearConversationTracking(cascadeId);
      _state.conversationRunStates.remove(cascadeId);
      _state.inferredNotFullyIdleRunIds.remove(cascadeId);
      _state.clearConversationModelState(cascadeId);
      _clearDraft(cascadeId);
      _clearDraft(cascadeId, split: true);
      _drafts.createdConversations.removeWhere(
        (_, target) => target.cascadeId == cascadeId,
      );
      _state.sideQuestionEntries.removeWhere((q) => q.cascadeId == cascadeId);
      _state.sideQuestionParentIds.remove(cascadeId);
      _state.sideQuestionForkStepCounts.remove(cascadeId);
      _state.conversations = _state.conversations
          .where((c) => c.cascadeId != cascadeId)
          .toList();
      if (_state.splitCascadeId == cascadeId) _closeSplitConversation();
      if (_state.activeCascadeId == cascadeId) {
        _callStartNewDraft(preserveDraft: true);
        _state.conversationCache.remove(cascadeId);
      }
      _notify({ChangeSlice.sidebar, ChangeSlice.conversation});
      if (isCurrent()) await _refreshConversations();
    } catch (e) {
      if (!isCurrent()) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> forkActiveConversation() async {
    final id = _state.activeCascadeId;
    if (id == null) return;
    await _callForkConversation(id);
  }

  Future<void> forkConversation(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return;
    if (_state.isCloudConversation(cascadeId)) {
      _session.lastError = 'Forking is not supported in Cloud conversations.';
      _notify({});
      return;
    }
    final context = _session.serverContext;
    final selection = _state.activeSelectionRevision;
    final account = _state.conversationAccountRevision;
    try {
      final resp = await _rpc('ForkConversation', {'cascadeId': cascadeId});
      final newId =
          resp['cascadeId']?.toString() ?? resp['newCascadeId']?.toString();
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.conversationAccountRevision != account) {
        return;
      }
      await _refreshConversations();
      if (!_session.disposed &&
          context == _session.serverContext &&
          _state.activeSelectionRevision == selection &&
          newId != null &&
          newId.isNotEmpty) {
        _state.seedConversationModel(newId, null, sourceCascadeId: cascadeId);
        await _callSelectConversation(newId);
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
    final id = _state.activeCascadeId;
    if (id == null) return null;
    return _callExportConversationMarkdown(id);
  }

  Future<String?> exportConversationMarkdown(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await _rpc('ConvertTrajectoryToMarkdown', {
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

  Future<String> _resolveTrajectoryId(String cascadeId, int context) async {
    final cached = _state.knownTrajectoryIdFor(cascadeId);
    if (cached != null) return cached;
    if (_state.isTrajectoryIdUnresolved(cascadeId, context)) {
      return cascadeId;
    }
    var lookupFailed = false;
    try {
      final resp = await _rpc(
        'GetCascadeTrajectory',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 5),
      );
      if (_session.disposed || context != _session.serverContext) {
        return cascadeId;
      }
      final resolved = extractTrajectoryId(resp);
      if (resolved != null) {
        _state.recordTrajectoryId(cascadeId, resolved);
        return resolved;
      }
    } catch (e) {
      lookupFailed = true;
      _reportCaught('TRAJECTORY_ID', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) {
      return cascadeId;
    }
    try {
      final resp = await _rpc(
        'GetAllCascadeTrajectories',
        const {'excludeSubtrajectories': true},
        kLanguageServerService,
        const Duration(seconds: 5),
      );
      if (_session.disposed || context != _session.serverContext) {
        return cascadeId;
      }
      final summaries = resp['trajectorySummaries'];
      if (summaries is Map) {
        final resolved = extractTrajectoryId(summaries[cascadeId]);
        if (resolved != null) {
          _state.recordTrajectoryId(cascadeId, resolved);
          return resolved;
        }
      }
    } catch (e) {
      lookupFailed = true;
      _reportCaught('TRAJECTORY_ID', e, null, 'DEBUG');
    }
    if (!lookupFailed &&
        !_session.disposed &&
        context == _session.serverContext) {
      _state.markTrajectoryIdUnresolved(cascadeId, context);
    }
    return cascadeId;
  }

  Future<void> checkExpiredAnsweredInteractions() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final now = _interactionNow();
    final context = _session.serverContext;
    final expired = [
      for (final entry in _state.answeredInteractions.entries)
        if (now.difference(entry.value.answeredAt) >= _interactionAnswerTimeout)
          (
            cascadeId: entry.key.$1,
            stepIndex: entry.key.$2,
            generation: entry.value.generation,
            answeredAt: entry.value.answeredAt,
          ),
    ];
    for (final item in expired) {
      await _handleInteractionAnswerTimeout(
        item.cascadeId,
        item.stepIndex,
        item.generation,
        item.answeredAt,
        context,
      );
    }
  }

  Future<void> _handleInteractionAnswerTimeout(
    String cascadeId,
    int stepIndex,
    int expectedGeneration,
    DateTime expectedAnsweredAt,
    int context,
  ) async {
    if (_session.disposed || context != _session.serverContext) return;
    final key = (cascadeId, stepIndex);
    final current = _state.answeredInteractions[key];
    if (current == null ||
        current.generation != expectedGeneration ||
        current.answeredAt != expectedAnsweredAt) {
      return;
    }
    if (_session.serverStatus.isRunning) {
      final refreshes = <Future<void>>[
        if (_state.activeCascadeId == cascadeId)
          _trajectory.syncActiveTrajectory(cascadeId, force: true),
        if (_state.splitCascadeId == cascadeId)
          _trajectory.syncSplitTrajectory(cascadeId),
      ];
      if (refreshes.isNotEmpty) {
        await Future.wait(refreshes);
      }
    }
    if (_session.disposed || context != _session.serverContext) return;
    final expired = _state.expireAnsweredInteraction(
      cascadeId,
      stepIndex,
      expectedGeneration: expectedGeneration,
      expectedAnsweredAt: expectedAnsweredAt,
    );
    if (expired) {
      _notify(_state.conversationSlicesFor(cascadeId));
    }
  }

  Future<void> respondToInteraction({
    required int stepIndex,
    required Map<String, dynamic> interactionPayload,
    String? cascadeId,
  }) async {
    final id = cascadeId ?? _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final pendingKey = (id, stepIndex);
    final token = _state.beginPendingInteraction(id, stepIndex);
    if (token == null) return;
    final track = _state.ensureInteractionTrack(id, stepIndex);
    final startGeneration = track.generation;
    final startRequestKey = track.activeRequestKey;
    _notify(_state.conversationSlicesFor(id));
    try {
      final trajectoryId = await _resolveTrajectoryId(id, context);
      if (_session.disposed ||
          context != _session.serverContext ||
          !_state.isPendingInteractionCurrent(id, stepIndex, token)) {
        return;
      }
      await _rpc('HandleCascadeUserInteraction', {
        'cascadeId': id,
        'interaction': {
          'trajectoryId': trajectoryId,
          'stepIndex': stepIndex,
          ...interactionPayload,
        },
      });
      if (_session.disposed || context != _session.serverContext) return;
      if (!_state.endPendingInteraction(id, stepIndex, token)) return;
      final currentTrack = _state.interactionTracks[pendingKey];
      final stillCurrent =
          currentTrack != null &&
          currentTrack.generation == startGeneration &&
          !currentTrack.terminal;
      if (stillCurrent) {
        final answeredAt = _interactionNow();
        final timer = Timer(
          _interactionAnswerTimeout,
          () => unawaited(
            _handleInteractionAnswerTimeout(
              id,
              stepIndex,
              startGeneration,
              answeredAt,
              context,
            ),
          ),
        );
        _state.markInteractionAnswered(
          id,
          stepIndex,
          answeredAt: answeredAt,
          generation: startGeneration,
          requestKey: startRequestKey,
          timer: timer,
        );
      }
      _notify(_state.conversationSlicesFor(id));
    } catch (e, st) {
      final keys = interactionPayload.keys.join(',');
      _reportCaught(
        'INTERACTION',
        'cascadeId=$id stepIndex=$stepIndex keys=[$keys]: $e',
        st,
        'ERROR',
      );
      if (_session.disposed || context != _session.serverContext) return;
      if (!_state.endPendingInteraction(id, stepIndex, token)) return;
      _session.lastError = 'Failed to submit response: $e';
      _notify(
        {ChangeSlice.server, ..._state.conversationSlicesFor(id)},
        shellVisible: true,
      );
    } finally {
      if (!_session.disposed && context == _session.serverContext) {
        final removed = _state.endPendingInteraction(id, stepIndex, token);
        if (removed) {
          _notify(_state.conversationSlicesFor(id));
        }
      }
    }
  }

  static const int _maxBackgroundLogBytes = 512 * 1024;

  static String _decodeTailBytes(List<int> bytes) {
    final tail = bytes.length > _maxBackgroundLogBytes
        ? bytes.sublist(bytes.length - _maxBackgroundLogBytes)
        : bytes;
    return utf8.decode(tail, allowMalformed: true);
  }

  /// Reads the latest log output for [task], choosing the local filesystem
  /// asynchronously for local sessions or `ReadFile` RPC for SSH/Cloud sessions
  /// (decoding Base64 `content` and preserving plain `text`), capped to the
  /// trailing 512 KiB, then falling back to step / inline output.
  Future<String> readBackgroundTaskOutput(BackgroundTaskItem task) async {
    final uri = task.logUri.trim();
    final isRemoteContext =
        _session.activeRemoteId != null ||
        _state.activeIsCloud ||
        (uri.isNotEmpty &&
            uri.contains('://') &&
            !uri.toLowerCase().startsWith('file:'));

    if (!isRemoteContext) {
      final localPath = task.localLogPath;
      if (localPath != null && localPath.isNotEmpty) {
        try {
          final file = File(localPath);
          if (await file.exists()) {
            final raf = await file.open(mode: FileMode.read);
            try {
              final len = await raf.length();
              final toRead = len > _maxBackgroundLogBytes
                  ? _maxBackgroundLogBytes
                  : len;
              if (len > _maxBackgroundLogBytes) {
                await raf.setPosition(len - _maxBackgroundLogBytes);
              }
              final bytes = await raf.read(toRead);
              return utf8.decode(bytes, allowMalformed: true);
            } finally {
              await raf.close();
            }
          }
        } catch (e) {
          _reportCaught('BG_TASK_LOG', e, null, 'DEBUG');
        }
      }
    }

    if (uri.isNotEmpty && _session.serverStatus.isRunning) {
      try {
        final cloudId =
            _state.activeIsCloud &&
                _state.activeCascadeId != null &&
                _state.activeCascadeId!.isNotEmpty
            ? _state.activeCascadeId
            : null;
        final resp = await _rpc('ReadFile', {
          'uri': uri,
          'userInitiated': true,
          'conversationId': ?cloudId,
        });
        final rawContent = resp['content'];
        if (rawContent is String && rawContent.isNotEmpty) {
          List<int> bytes;
          try {
            bytes = base64.decode(rawContent);
          } on FormatException {
            bytes = utf8.encode(rawContent);
          }
          return _decodeTailBytes(bytes);
        }
        final rawText = resp['text'];
        if (rawText is String && rawText.isNotEmpty) {
          final encoded = utf8.encode(rawText);
          if (encoded.length <= _maxBackgroundLogBytes) {
            return rawText;
          }
          return _decodeTailBytes(encoded);
        }
      } catch (e) {
        _reportCaught('BG_TASK_LOG', e, null, 'DEBUG');
      }
    }

    if (task.stepIndex >= 0) {
      final step = _state.activeStepsByIndex[task.stepIndex];
      if (step != null && step.codeOrOutput.isNotEmpty) {
        return step.codeOrOutput;
      }
    }
    return task.inlineOutput;
  }

  Future<void> refreshActiveDiffs() async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final request = ++_state.diffRequest;
      final resp = await _rpc('GetTrajectoryFileDiffs', {'conversationId': id});
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeCascadeId != id ||
          request != _state.diffRequest) {
        return;
      }
      final raw = resp['diffs'] as List<dynamic>? ?? const [];
      final nextDiffs = raw
          .whereType<Map<String, dynamic>>()
          .map(FileDiffItem.fromJson)
          .where((d) => !d.isNoop)
          .toList();
      final prevDiffs = _state.activeDiffs;
      var sameDiffs = prevDiffs.length == nextDiffs.length;
      if (sameDiffs) {
        for (var i = 0; i < nextDiffs.length; i++) {
          final a = prevDiffs[i];
          final b = nextDiffs[i];
          if (a.uri != b.uri ||
              a.isNewFile != b.isNewFile ||
              a.originalContent != b.originalContent ||
              a.modifiedContent != b.modifiedContent) {
            sameDiffs = false;
            break;
          }
        }
      }
      _state.activeDiffs = nextDiffs;
      if (!sameDiffs) {
        _notify({ChangeSlice.workspace});
      }
    } catch (e) {
      _reportCaught('DIFFS', e);
    }
  }

  /// Fetches server-computed per-turn diffs via `GetTurnDiff`.
  Future<TurnDiffResult?> getTurnDiff(
    int stepIndex, {
    String? cascadeId,
    bool statsOnly = false,
    List<String>? fileUris,
  }) async {
    final id = cascadeId ?? _state.activeCascadeId;
    if (id == null || id.isEmpty || !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('GetTurnDiff', {
        'conversationId': id,
        'stepIndex': stepIndex,
        'statsOnly': statsOnly,
        if (fileUris != null && fileUris.isNotEmpty) 'fileUris': fileUris,
      });
      return TurnDiffResult.fromJson(resp);
    } catch (e) {
      _reportCaught('TURN_DIFF', e, null, 'DEBUG');
      return null;
    }
  }

  /// Resolves an active Battle Mode / Best-of-N session via `EndBattleMode`.
  Future<bool> endBattleMode({
    required String sourceConversationId,
    String winnerConversationId = '',
    String endType = 'BATTLE_END_TYPE_WINNER',
    String mergeStrategy = 'MERGE_STRATEGY_SAFE_MERGE',
    bool forceStopRunning = true,
  }) async {
    if (sourceConversationId.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await _rpc('EndBattleMode', {
        'sourceConversationId': sourceConversationId,
        'winnerConversationId': winnerConversationId,
        'endType': endType,
        'mergeStrategy': mergeStrategy,
        'forceStopRunning': forceStopRunning,
      });
      if (_session.disposed) return true;
      unawaited(_history.refreshConversations());
      unawaited(refreshActiveDiffs());
      _notify({ChangeSlice.mainConversation, ChangeSlice.sidebar});
      return true;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'EndBattleMode failed: $e';
        _notify({});
      }
      return false;
    }
  }

  /// Eliminates one arm from an active Battle Mode session via
  /// `EliminateBattleModeArm`.
  Future<BattleModeInfo?> eliminateBattleModeArm({
    required String sourceConversationId,
    required String eliminatedConversationId,
  }) async {
    if (sourceConversationId.isEmpty ||
        eliminatedConversationId.isEmpty ||
        !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('EliminateBattleModeArm', {
        'sourceConversationId': sourceConversationId,
        'eliminatedConversationId': eliminatedConversationId,
      });
      final updated = BattleModeInfo.fromJson(
        resp['battleModeInfo'] ?? resp['battle_mode_info'],
      );
      if (!_session.disposed) {
        unawaited(_history.refreshConversations());
        _notify({ChangeSlice.mainConversation, ChangeSlice.sidebar});
      }
      return updated;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'EliminateBattleModeArm failed: $e';
        _notify({});
      }
      return null;
    }
  }

  /// Computes changed files between a Battle Mode arm worktree and its parent
  /// workspace via `GetBattleWorktreeDiff`.
  Future<List<VcsChangeItem>> getBattleWorktreeDiff({
    required String armWorkspaceUri,
    required String parentWorkspaceUri,
  }) async {
    if (armWorkspaceUri.isEmpty ||
        parentWorkspaceUri.isEmpty ||
        !_session.serverStatus.isRunning) {
      return const [];
    }
    try {
      final resp = await _rpc('GetBattleWorktreeDiff', {
        'armWorkspaceUri': armWorkspaceUri,
        'parentWorkspaceUri': parentWorkspaceUri,
      });
      final raw =
          (resp['fileChanges'] ?? resp['file_changes']) as List<dynamic>? ??
          const [];
      return raw
          .whereType<Map<String, dynamic>>()
          .map(VcsChangeItem.fromJson)
          .toList(growable: false);
    } catch (e) {
      _reportCaught('BATTLE_WORKTREE_DIFF', e, null, 'DEBUG');
      return const [];
    }
  }

  /// Imports a Firebase Studio / signed project archive via
  /// `ImportProjectFromUrl`.
  Future<ImportedProjectResult?> importProjectFromUrl({
    required String blobId,
    required String signature,
    String gcpGroupName = '',
  }) async {
    final trimmedBlob = blobId.trim();
    final trimmedSig = signature.trim();
    if (trimmedBlob.isEmpty ||
        trimmedSig.isEmpty ||
        !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('ImportProjectFromUrl', {
        'blobId': trimmedBlob,
        'signature': trimmedSig,
        if (gcpGroupName.trim().isNotEmpty)
          'gcpGroupName': gcpGroupName.trim(),
      });
      final imported = ImportedProjectResult.fromJson(resp);
      if (!_session.disposed) {
        unawaited(_history.refreshConversations());
      }
      return imported;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'ImportProjectFromUrl failed: $e';
        _notify({});
      }
      return null;
    }
  }

  /// Creates a shareable link for a trajectory via `CreateTrajectoryShare`.
  Future<String?> createTrajectoryShare(
    String cascadeId, {
    String? shareStatus,
  }) async {
    final id = cascadeId.trim();
    if (id.isEmpty || !_session.serverStatus.isRunning) return null;
    try {
      final resp = await _rpc('CreateTrajectoryShare', {
        'cascadeId': id,
        'shareStatus': ?shareStatus,
      });
      final url = (resp['url'] ?? '').toString().trim();
      return url.isEmpty ? null : url;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'CreateTrajectoryShare failed: $e';
        _notify({});
      }
      return null;
    }
  }

  /// Loads a shared trajectory by path/URL via `LoadSharedTrajectory`.
  Future<String?> loadSharedTrajectory(
    String path, {
    bool openAfterLoad = true,
  }) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty || !_session.serverStatus.isRunning) return null;
    try {
      final resp = await _rpc('LoadSharedTrajectory', {'path': trimmed});
      final id = (resp['cascadeId'] ?? resp['cascade_id'] ?? '')
          .toString()
          .trim();
      if (id.isEmpty) return null;
      if (openAfterLoad && !_session.disposed) {
        await selectConversation(id);
      }
      return id;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'LoadSharedTrajectory failed: $e';
        _notify({});
      }
      return null;
    }
  }

  /// Requests a server-suggested follow-up user prompt via `GetSuggestedUserInput`.
  Future<SuggestedUserInput?> getSuggestedUserInput({String? cascadeId}) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null || id.isEmpty || !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('GetSuggestedUserInput', {'cascadeId': id});
      final parsed = SuggestedUserInput.fromJson(id, resp);
      return parsed.isEmpty ? null : parsed;
    } catch (e) {
      _reportCaught('SUGGESTED_USER_INPUT', e, null, 'DEBUG');
      return null;
    }
  }

  /// Requests an inline ghost completion via `GetInputCompletion`.
  Future<InputCompletionResult?> getInputCompletion({
    required String content,
    required int cursor,
    String? cascadeId,
    String? completionId,
  }) async {
    if (!_session.serverStatus.isRunning || content.isEmpty) return null;
    final cid = (completionId != null && completionId.trim().isNotEmpty)
        ? completionId.trim()
        : 'cmp_${DateTime.now().microsecondsSinceEpoch}';
    final targetCascade = (cascadeId ?? _state.activeCascadeId ?? '').trim();
    try {
      final resp = await _rpc('GetInputCompletion', {
        'completionId': cid,
        'cascadeId': targetCascade,
        'content': content,
        'cursor': cursor.clamp(0, content.length),
      });
      final parsed = InputCompletionResult.fromJson(
        resp,
        fallbackCompletionId: cid,
      );
      return parsed.isEmpty ? null : parsed;
    } catch (e) {
      _reportCaught('INPUT_COMPLETION', e, null, 'DEBUG');
      return null;
    }
  }

  /// Reports accept (`1`), reject (`2`), or cancel (`3`) feedback for an inline
  /// completion via `SendInputCompletionFeedback`.
  Future<void> sendInputCompletionFeedback({
    required String completionId,
    required int feedback,
    int durationMs = 0,
    String outputTextId = '',
  }) async {
    final cid = completionId.trim();
    if (cid.isEmpty || !_session.serverStatus.isRunning) return;
    try {
      await _rpc('SendInputCompletionFeedback', {
        'completionId': cid,
        'feedback': feedback,
        'durationMs': durationMs < 0 ? 0 : durationMs,
        if (outputTextId.isNotEmpty) 'outputTextId': outputTextId,
      });
    } catch (e) {
      _reportCaught('INPUT_COMPLETION_FEEDBACK', e, null, 'DEBUG');
    }
  }

  final Map<String, List<ConversationChapter>> _chaptersByCascadeId = {};

  List<ConversationChapter> chaptersForConversation(String? cascadeId) {
    final id = cascadeId?.trim();
    if (id == null || id.isEmpty) return const [];
    return _chaptersByCascadeId[id] ?? const [];
  }

  /// Fetches chapter titles for turn ranges via `GetChapterTitles`.
  Future<List<ConversationChapter>> getChapterTitles(
    List<({int startStepIndex, int endStepIndexExclusive})> ranges, {
    String? cascadeId,
  }) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null ||
        id.isEmpty ||
        ranges.isEmpty ||
        !_session.serverStatus.isRunning) {
      return const [];
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GetChapterTitles', {
        'cascadeId': id,
        'ranges': [
          for (final r in ranges)
            {
              'startStepIndex': r.startStepIndex,
              'endStepIndexExclusive': r.endStepIndexExclusive,
            },
        ],
      });
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final raw =
          (resp['chapters'] ?? resp['chapterTitles']) as List<dynamic>? ??
          const [];
      final parsed = List<ConversationChapter>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(ConversationChapter.fromJson)
            .where((c) => c.title.isNotEmpty),
      );
      _chaptersByCascadeId[id] = parsed;
      _notify(_state.conversationSlicesFor(id));
      return parsed;
    } catch (e) {
      _reportCaught('GET_CHAPTER_TITLES', e, null, 'DEBUG');
      return const [];
    }
  }

  /// Fetches condensed turn summaries via `GetTrajectoryTurns`.
  Future<List<TrajectoryTurnSummary>> getTrajectoryTurns({
    List<int> stepIndices = const [],
    String? cascadeId,
  }) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null || id.isEmpty || !_session.serverStatus.isRunning) {
      return const [];
    }
    try {
      final resp = await _rpc('GetTrajectoryTurns', {
        'cascadeId': id,
        'stepIndices': stepIndices,
        'trajectoryVerbosity': 'CLIENT_TRAJECTORY_VERBOSITY_PROD_UI',
      });
      final raw = resp['turns'] as List<dynamic>? ?? const [];
      return List<TrajectoryTurnSummary>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(TrajectoryTurnSummary.fromJson),
      );
    } catch (e) {
      _reportCaught('GET_TRAJECTORY_TURNS', e, null, 'DEBUG');
      return const [];
    }
  }

  /// Sends a direct message to another agent/worker via `SendAgentMessage`.
  Future<bool> sendAgentMessage({
    required String recipient,
    required String content,
    String? senderId,
    String displayTitle = '',
    Map<String, dynamic>? sourceMetadata,
  }) async {
    final target = recipient.trim();
    final body = content.trim();
    if (target.isEmpty || body.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await _rpc('SendAgentMessage', {
        'content': body,
        'recipient': target,
        'senderId': (senderId ?? _state.activeCascadeId ?? '').trim(),
        if (displayTitle.trim().isNotEmpty) 'displayTitle': displayTitle.trim(),
        'sourceMetadata': ?sourceMetadata,
      });
      return true;
    } catch (e) {
      _reportCaught('SEND_AGENT_MESSAGE', e);
      return false;
    }
  }

  /// Cancels an active turn for a remote/background agent via `CancelAgentTurn`.
  Future<bool> cancelAgentTurn({
    required String agentId,
    required String sessionId,
    String threadId = '',
    String? queueAction,
  }) async {
    final aid = agentId.trim();
    final sid = sessionId.trim();
    if (aid.isEmpty || sid.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await _rpc('CancelAgentTurn', {
        'agentId': aid,
        'target': {'sessionId': sid},
        'threadId': threadId.trim(),
        'queueAction': ?queueAction,
        'backend': 2,
      });
      return true;
    } catch (e) {
      _reportCaught('CANCEL_AGENT_TURN', e);
      return false;
    }
  }

  /// Deletes an agent message via `DeleteAgentMessage`.
  Future<bool> deleteAgentMessage({
    required String conversationId,
    required String messageId,
  }) async {
    final cid = conversationId.trim();
    final mid = messageId.trim();
    if (cid.isEmpty || mid.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await _rpc('DeleteAgentMessage', {
        'conversationId': cid,
        'messageId': mid,
      });
      return true;
    } catch (e) {
      _reportCaught('DELETE_AGENT_MESSAGE', e);
      return false;
    }
  }

  /// Fetches the diff for a specific code-action step via `GetCodeActionDiff`.
  Future<FileDiffItem?> getCodeActionDiff(
    int stepIndex, {
    String? cascadeId,
  }) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null ||
        id.isEmpty ||
        stepIndex < 0 ||
        !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('GetCodeActionDiff', {
        'cascadeId': id,
        'stepIndex': stepIndex,
      });
      final rawDiff =
          (resp['diff'] ?? resp['fileDiff'] ?? resp) as Map<String, dynamic>?;
      if (rawDiff == null) return null;
      final item = FileDiffItem.fromJson(rawDiff);
      return item.uri.isEmpty &&
              item.originalContent.isEmpty &&
              item.modifiedContent.isEmpty
          ? null
          : item;
    } catch (e) {
      _reportCaught('GET_CODE_ACTION_DIFF', e, null, 'DEBUG');
      return null;
    }
  }

  /// Hydrates running background tasks from the server via `ListBackgroundTasks`.
  Future<List<BackgroundTaskItem>> refreshBackgroundTasks({
    String? cascadeId,
  }) async {
    if (!_session.serverStatus.isRunning) return const [];
    final context = _session.serverContext;
    final targetId = (cascadeId ?? _state.activeCascadeId)?.trim();
    try {
      final resp = await _rpc('ListBackgroundTasks', {
        if (targetId != null && targetId.isNotEmpty) 'cascadeId': targetId,
      });
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final raw =
          (resp['tasks'] ?? resp['backgroundTasks'] ?? resp['background_tasks'])
              as List<dynamic>? ??
          const [];
      final parsed = List<BackgroundTaskItem>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(BackgroundTaskItem.fromRunningProto),
      );
      if (parsed.isNotEmpty &&
          (targetId == null ||
              targetId.isEmpty ||
              targetId == _state.activeCascadeId)) {
        _state.activeBackgroundTasksRaw = parsed;
        _state.activeHasLiveBackgroundTasksUpdate = true;
        _notify({ChangeSlice.mainConversation, ChangeSlice.conversation});
      }
      return parsed;
    } catch (e) {
      _reportCaught('LIST_BACKGROUND_TASKS', e, null, 'DEBUG');
      return const [];
    }
  }

  /// Persists media bytes or URI as a server artifact via `SaveMediaAsArtifact`.
  Future<String?> saveMediaAsArtifact({
    required String mimeType,
    String inlineDataBase64 = '',
    String uri = '',
    String description = '',
  }) async {
    if (!_session.serverStatus.isRunning) return null;
    if (inlineDataBase64.trim().isEmpty && uri.trim().isEmpty) return null;
    try {
      final resp = await _rpc('SaveMediaAsArtifact', {
        'media': {
          'mimeType': mimeType.trim().isNotEmpty
              ? mimeType.trim()
              : 'image/png',
          if (inlineDataBase64.trim().isNotEmpty)
            'inlineData': inlineDataBase64.trim(),
          if (uri.trim().isNotEmpty) 'uri': uri.trim(),
          if (description.trim().isNotEmpty) 'description': description.trim(),
        },
      });
      final savedUri = (resp['uri'] ?? resp['artifactUri'] ?? '')
          .toString()
          .trim();
      return savedUri.isEmpty ? null : savedUri;
    } catch (e) {
      _reportCaught('SAVE_MEDIA_ARTIFACT', e);
      return null;
    }
  }

  /// Removes a server media artifact via `DeleteMediaArtifact`.
  Future<bool> deleteMediaArtifact(String uri) async {
    final target = uri.trim();
    if (target.isEmpty || !_session.serverStatus.isRunning) return false;
    try {
      final resp = await _rpc('DeleteMediaArtifact', {'uri': target});
      final err =
          (resp['errorMessage'] ?? resp['error_message'] ?? '')
              .toString()
              .trim();
      return resp['success'] != false && err.isEmpty;
    } catch (e) {
      _reportCaught('DELETE_MEDIA_ARTIFACT', e);
      return false;
    }
  }

  void resetConversationState() {
    _state.projects = const [];
    _state.conversationRefreshRequest++;
    _state.projectSelectionRequest++;
    _state.conversations = const [];
    _state.streamedSummaries.clear();
    _state.sessionCloudConversations.clear();
    _state.hiddenConversationIds.clear();
    _state.failedHistoryLoads.clear();
    _state.clearTrajectoryIdCache();
    _state.clearInteractions();
    _state.clearStartCascadeBarriers();
    _state.clearArtifactSnapshots();
    _chaptersByCascadeId.clear();
    _lastWarmUpAt.clear();
    _state.conversationAccountRevision++;
    _state.activeSelectionRevision++;
    _state.optimisticSplitStep = null;
    _state.clearAllConversationModelStates();
    _queue.knownSteps.clear();
    _queue.agentStateEpochs.clear();
    _drafts.createdConversations.clear();
    _drafts.newDraftRevision++;
    _state.activeCascadeId = null;
    _state.conversationRunStates.clear();
    _state.inferredNotFullyIdleRunIds.clear();
    _state.userCancelledCascadeIds.clear();
    _state.lastNotifiedCompletionStepCount.clear();
    _state.activeTrackedNotFullyIdleIds.clear();
    _state.seededSummaryStreamIds.clear();
    _state.clearActiveBackgroundTasks();
    _state.loadingConversation = false;
    _state.loadingOlderSteps = false;
    _state.activeTotalStepCount = 0;
    _state.busy = false;
    _state.sideQuestionEntries.clear();
    _state.sideQuestionParentIds.clear();
    _state.sideQuestionForkStepCounts.clear();
    _state.extraPaneCascadeIds.clear();
    _closeSplitConversation(notify: false);
    _state.activeOpenElsewhere = false;
    _state.openElsewhereDismissed = false;
    _state.activeStepsByIndex.clear();
    _state.conversationCache.clear();
    _history.clearPrefetches();
    _state.invalidateSteps(split: false);
    _state.optimisticUserStep = null;
    _state.stepTokenUsage.clear();
    _state.genCallUsage.clear();
    _state.diffRequest++;
    _state.activeDiffs = const [];
    _state.activeContextUsage = null;
    _state.activeExecutionStatus = '';
    _state.activeModelRequestStatus = null;
    _state.activeHook = null;
    _state.splitExecutionStatus = '';
    _state.splitModelRequestStatus = null;
    _state.splitActiveHook = null;
    _state.lastWaitingStepIndex = -1;
  }
}
