import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models.dart';
import '../session.dart';

bool sameSidebarSummary(ConversationSummary? a, ConversationSummary? b) =>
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

bool sameSummary(ConversationSummary? a, ConversationSummary? b) =>
    identical(a, b) ||
    (a != null &&
        b != null &&
        sameSidebarSummary(a, b) &&
        a.trajectoryId == b.trajectoryId &&
        a.snippet == b.snippet &&
        a.stepCount == b.stepCount &&
        a.status == b.status &&
        a.notFullyIdle == b.notFullyIdle &&
        a.waitingStepCount == b.waitingStepCount);

class ConversationState {
  ConversationState({
    required this._readActiveAccount,
    required this._readSelectedModelOption,
    required this._readSplitSteps,
    required this._readActiveSteps,
    required this._readSettings,
    required this._readIsKnowledgeLayout,
    required this._readActiveConversationSummary,
    required this._readActiveRunStatus,
    required this._readIsCloudMode,
  });

  final AccountProfile Function() _readActiveAccount;
  final ModelOption? Function() _readSelectedModelOption;
  final List<ChatStep> Function() _readSplitSteps;
  final List<ChatStep> Function() _readActiveSteps;
  final ClientSettings Function() _readSettings;
  final bool Function() _readIsKnowledgeLayout;
  final ConversationSummary? Function() _readActiveConversationSummary;
  final String Function() _readActiveRunStatus;
  final bool Function() _readIsCloudMode;
  final draftProjects = <String, ProjectItem>{};

  ProjectItem? get draftProject => draftProjects[_readActiveAccount().id];

  set draftProject(ProjectItem? project) {
    final id = _readActiveAccount().id;
    if (project == null) {
      draftProjects.remove(id);
    } else {
      draftProjects[id] = project;
    }
  }

  String? localPermissionPreset;
  int lastWaitingStepIndex = -1;
  List<ProjectItem> projects = const [];
  int conversationRefreshRequest = 0;
  int projectSelectionRequest = 0;
  List<ConversationSummary> conversations = const [];
  final Map<String, ConversationSummary> streamedSummaries = {};
  final Map<String, ConversationSummary> sessionCloudConversations = {};
  final Map<String, String> trajectoryIdsByCascadeId = {};
  final Set<(String, int)> pendingInteractions = {};
  String? activeCascadeId;
  String? splitCascadeId;
  bool splitIsSideQuestion = false;
  int splitSelectionRevision = 0;
  int activeSelectionRevision = 0;
  int conversationAccountRevision = 0;
  final Set<(String, String)> startingConversations = {};

  ChatStep? optimisticSplitStep;

  ModelOption? splitModelOverride;

  final List<({String cascadeId, String title})> sideQuestionEntries = [];

  final SplayTreeMap<int, ChatStep> splitStepsByIndex =
      SplayTreeMap<int, ChatStep>();

  bool loadingConversation = false;

  final SplayTreeMap<int, ChatStep> activeStepsByIndex =
      SplayTreeMap<int, ChatStep>();

  ChatStep? optimisticUserStep;

  List<ChatStep>? _activeStepsCache;
  List<ChatStep>? _splitStepsCache;

  ({List<ChatStep> source, List<ChatStep> visible, bool showTools})?
  _activeVisibleStepsCache;

  ({List<ChatStep> source, List<ChatStep> visible})? _splitVisibleStepsCache;

  List<ProjectItem>? visibleProjectsCache;
  final Map<int, StepTokenUsage> stepTokenUsage = {};
  final Map<String, ({int maxStep, StepTokenUsage usage})> genCallUsage = {};
  final Map<String, ({String status, bool idle})> conversationRunStates = {};
  bool activeOpenElsewhere = false;
  bool openElsewhereDismissed = false;

  ContextUsage? activeContextUsage;

  String activeExecutionStatus = '';
  List<FileDiffItem> activeDiffs = const [];
  int diffRequest = 0;
  bool busy = false;

  List<ProjectItem> get visibleProjects => visibleProjectsCache ??= projects
      .where((p) => !p.isInternalProject)
      .toList(growable: false);

  ModelOption? get splitSelectedModel =>
      splitModelOverride ?? _readSelectedModelOption();

  List<({String cascadeId, String title})> get sideQuestions =>
      List.unmodifiable(sideQuestionEntries);

  List<ChatStep> get splitSteps => _splitStepsCache ??= List.unmodifiable([
    ...splitStepsByIndex.values,
    ?optimisticSplitStep,
  ]);

  List<ChatStep> get splitVisibleSteps {
    final steps = _readSplitSteps();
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

  List<ChatStep> get activeSteps => _activeStepsCache ??= List.unmodifiable([
    ...activeStepsByIndex.values,
    ?optimisticUserStep,
  ]);

  List<ChatStep> get activeVisibleSteps {
    final steps = _readActiveSteps();
    final showTools =
        _readSettings().showToolSteps && !_readIsKnowledgeLayout();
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
                step.kind == ChatStepKind.updateSteps ||
                step.kind == ChatStepKind.updateFocus ||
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

  void invalidateSteps({required bool split}) {
    if (split) {
      _splitStepsCache = null;
      _splitVisibleStepsCache = null;
    } else {
      _activeStepsCache = null;
      _activeVisibleStepsCache = null;
    }
  }

  Set<ChangeSlice> conversationSlicesFor(String id) => {
    ChangeSlice.conversation,
    if (id == activeCascadeId) ChangeSlice.mainConversation,
    if (id == splitCascadeId) ChangeSlice.splitConversation,
  };

  String get activeRunStatus => stateFor(activeCascadeId).status;

  bool get activeFullyIdle => stateFor(activeCascadeId).idle;

  ConversationSummary? get activeConversationSummary {
    final id = activeCascadeId;
    if (id == null) return null;
    return summaryFor(id);
  }

  ConversationSummary? listedSummary(String? id) => id == null
      ? null
      : conversations.where((summary) => summary.cascadeId == id).firstOrNull;

  Set<ChangeSlice> summaryPaneChanges(
    ConversationSummary? previousActive,
    ConversationSummary? previousListedActive,
    (String?, ({String status, bool idle})) previousSplit,
  ) => {
    if (!sameSummary(previousActive, _readActiveConversationSummary()) ||
        !sameSidebarSummary(
          previousListedActive,
          listedSummary(activeCascadeId),
        ))
      ChangeSlice.mainConversation,
    if (previousSplit != splitSummaryState) ChangeSlice.splitConversation,
  };

  (String?, ({String status, bool idle})) get splitSummaryState =>
      (listedSummary(splitCascadeId)?.title, stateFor(splitCascadeId));

  int get activeBackgroundTaskCount =>
      _readActiveConversationSummary()?.backgroundTaskCount ?? 0;

  bool get activeHasRunningSubagents =>
      _readActiveConversationSummary()?.hasRunningSubagents ?? false;

  bool get activeWaitingForInteraction =>
      _readActiveRunStatus().contains('WAITING');

  bool isCloudConversation(String id) {
    if (sessionCloudConversations.containsKey(id)) return true;
    final streamed = streamedSummaries[id];
    if (streamed != null && streamed.isCloud) return true;
    final conv = conversations.where((c) => c.cascadeId == id).firstOrNull;
    return conv?.isCloud == true;
  }

  bool get activeIsCloud {
    final id = activeCascadeId;
    if (id == null) return _readIsCloudMode();
    return isCloudConversation(id);
  }

  bool get showOpenElsewhereBanner =>
      activeOpenElsewhere && !openElsewhereDismissed;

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

  StepTokenUsage? tokenUsageForStep(int stepIndex) => stepTokenUsage[stepIndex];

  /// Aggregates token usage across all LLM calls in the current turn
  /// (from the preceding `userInput` step up to [stepIndex] inclusive).
  StepTokenUsage? turnTokenUsageForStep(int stepIndex) {
    if (genCallUsage.isEmpty) return stepTokenUsage[stepIndex];

    var turnStart = -1;
    for (final entry in activeStepsByIndex.entries) {
      if (entry.key < stepIndex &&
          entry.value.kind == ChatStepKind.userInput &&
          entry.key > turnStart) {
        turnStart = entry.key;
      }
    }

    StepTokenUsage? sum;
    for (final rec in genCallUsage.values) {
      if (rec.maxStep > turnStart && rec.maxStep <= stepIndex) {
        sum = sum == null ? rec.usage : (sum + rec.usage);
      }
    }
    return sum ?? stepTokenUsage[stepIndex];
  }

  int get debugSessionCloudConversationCount =>
      sessionCloudConversations.length;

  bool sameWorkspace(String first, String second) {
    if (first == second) return true;
    final firstPath = fileUriToPath(first);
    final secondPath = fileUriToPath(second);
    return firstPath.isNotEmpty &&
        secondPath.isNotEmpty &&
        p.equals(firstPath, secondPath);
  }

  ConversationSummary? summaryFor(String cascadeId) =>
      streamedSummaries[cascadeId] ?? listedSummary(cascadeId);

  void recordTrajectoryId(String? cascadeId, String? trajectoryId) {
    final cid = cascadeId?.trim() ?? '';
    final tid = trajectoryId?.trim() ?? '';
    if (cid.isEmpty || tid.isEmpty) return;
    trajectoryIdsByCascadeId[cid] = tid;
  }

  String? knownTrajectoryIdFor(String cascadeId) {
    final cached = trajectoryIdsByCascadeId[cascadeId];
    if (cached != null && cached.isNotEmpty) return cached;
    final summary = summaryFor(cascadeId) ?? listedSummary(cascadeId);
    final summaryTid = summary?.trajectoryId.trim() ?? '';
    if (summaryTid.isNotEmpty && summaryTid != cascadeId) {
      trajectoryIdsByCascadeId[cascadeId] = summaryTid;
      return summaryTid;
    }
    return null;
  }

  bool isInteractionPending(String? cascadeId, int stepIndex) =>
      cascadeId != null && pendingInteractions.contains((cascadeId, stepIndex));

  ({String status, bool idle}) stateFor(String? cascadeId) {
    if (cascadeId == null) return (status: '', idle: true);
    final state = conversationRunStates[cascadeId];
    if (state != null) return state;
    final summary = summaryFor(cascadeId);
    return (
      status: summary?.status ?? '',
      idle:
          summary == null ||
          !(summary.notFullyIdle ||
              summary.isRunning ||
              summary.isWaitingForUser),
    );
  }

  static ({String status, bool idle})? runState(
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

  void resetRunState() {
    conversationRunStates.clear();
    activeExecutionStatus = '';
    activeOpenElsewhere = false;
    openElsewhereDismissed = false;
    loadingConversation = false;
    busy = false;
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

  void markConversationsIdle() {
    for (final entry in streamedSummaries.entries.toList()) {
      streamedSummaries[entry.key] = _idleConversationSummary(entry.value);
    }
    if (conversations.isNotEmpty) {
      conversations = [
        for (final conv in conversations) _idleConversationSummary(conv),
      ];
    }
  }
}
