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

part 'chat/actions.dart';
part 'chat/interactions.dart';
part 'chat/extended_rpcs.dart';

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
    this._readDraftLocalPermissionPreset,
    this._promoteDraftPermissionPreset,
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
  final String? Function()? _readDraftLocalPermissionPreset;
  final void Function(String cascadeId, String? draftPreset)?
  _promoteDraftPermissionPreset;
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
      if (!_readActiveIsCloud()) {
        final summary = _state.summaryFor(cascadeId);
        var targetWs = summary?.workspaceUris.firstOrNull?.trim();
        if ((targetWs == null || targetWs.isEmpty) &&
            summary != null &&
            summary.projectId.isNotEmpty) {
          final proj = _state.projects
              .where((p) => !p.isCloud && p.id == summary.projectId)
              .firstOrNull;
          targetWs = proj?.workspaceUris.firstOrNull?.trim();
        }
        final currentWs = _session.settings.activeWorkspaceUri;
        if (targetWs != null &&
            targetWs.isNotEmpty &&
            (currentWs == null || !_state.sameWorkspace(currentWs, targetWs))) {
          unawaited(_openWorkspace(targetWs));
        }
      }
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
      final page = await _history.readTrajectoryHistoryPage(
        cascadeId,
        isCurrent: isCurrent,
        joinPrefetch: switching,
      );
      if (!isCurrent()) return;
      final rawSteps = page.steps;
      final stepOffset = page.stepOffset;
      final loadedEnd = stepOffset + rawSteps.length;
      if (loadedEnd > _state.activeTotalStepCount) {
        _state.activeTotalStepCount = loadedEnd;
      }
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
          stepOffset: stepOffset,
        );
        reconciledChanged = result.changed;
        observedTurn = result.observedTurn;
      } else {
        final preParsed =
            rawSteps.length >= ConversationHistory.isolateStepParseThreshold
            ? await ConversationHistory.parseTrajectoryStepsAsync(
                rawSteps,
                stepOffset: stepOffset,
              )
            : null;
        if (preParsed != null && !isCurrent()) return;
        observedTurn = _history.mergeTrajectoryHistory(
          _state.activeStepsByIndex,
          rawSteps,
          cascadeId: cascadeId,
          preParsed: preParsed,
          stepOffset: stepOffset,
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
      // Fallback for backends that do not implement RequestAgentStatePageUpdate:
      // fetch the older slice directly via GetCascadeTrajectorySteps(stepOffset).
      try {
        bool isCurrent() =>
            !_session.disposed &&
            context == _session.serverContext &&
            (split
                ? _state.splitCascadeId == cascadeId
                : _state.activeCascadeId == cascadeId);
        final page = await _history.fetchTrajectoryStepSlice(
          cascadeId,
          startIndex: startIndex,
          endIndexExclusive: earliest,
          isCurrent: isCurrent,
        );
        if (!isCurrent() || page.steps.isEmpty) return false;
        final preParsed =
            page.steps.length >= ConversationHistory.isolateStepParseThreshold
            ? await ConversationHistory.parseTrajectoryStepsAsync(
                page.steps,
                stepOffset: page.stepOffset,
              )
            : null;
        if (!isCurrent()) return false;
        _history.mergeTrajectoryHistory(
          steps,
          page.steps,
          cascadeId: cascadeId,
          preParsed: preParsed,
          stepOffset: page.stepOffset,
        );
        _notify({
          if (split)
            ChangeSlice.splitConversation
          else
            ChangeSlice.mainConversation,
        });
        return true;
      } catch (fallbackErr) {
        _reportCaught('TRAJECTORY_PAGE_FALLBACK', fallbackErr, null, 'DEBUG');
        return false;
      }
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
    final capturedDraftPermissionPreset = _state.activeCascadeId == null
        ? _readDraftLocalPermissionPreset?.call()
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
        _promoteDraftPermissionPreset?.call(id, capturedDraftPermissionPreset);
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


  final Map<
    String,
    ({int serverContext, String clientMessageId, int stepCountAtSend})
  >
  _pendingProceedRequests = {};

  final Map<String, List<ConversationChapter>> _chaptersByCascadeId = {};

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
