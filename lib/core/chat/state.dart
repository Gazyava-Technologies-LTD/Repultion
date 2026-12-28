import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models.dart';
import '../session.dart';
import 'cache.dart';

Object? _normalizeJson(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return {for (final k in keys) k: _normalizeJson(value[k])};
  }
  if (value is List) {
    return [for (final item in value) _normalizeJson(item)];
  }
  return value;
}

const int _maxRetiredRequestKeys = 32;
const int _maxInactiveInteractionTracks = 200;

String? interactionRequestKey(Object? requestedInteraction) {
  if (requestedInteraction is! Map || requestedInteraction.isEmpty) {
    return null;
  }
  final bytes = utf8.encode(jsonEncode(_normalizeJson(requestedInteraction)));
  var h1 = 0x811c9dc5;
  var h2 = 0x01000193;
  for (final b in bytes) {
    h1 = ((h1 ^ b) * 0x01000193) & 0xffffffff;
    h2 = ((h2 ^ (b + 0x9e)) * 0x85ebca6b) & 0xffffffff;
  }
  final hex1 = h1.toRadixString(16).padLeft(8, '0');
  final hex2 = h2.toRadixString(16).padLeft(8, '0');
  return '${bytes.length}:$hex1:$hex2';
}

class AnsweredInteraction {
  const AnsweredInteraction({
    required this.answeredAt,
    required this.generation,
    this.requestKey,
  });

  final DateTime answeredAt;
  final int generation;
  final String? requestKey;
}

class InteractionStepTrack {
  int generation = 0;
  String? activeRequestKey;
  bool hasActiveRequest = false;
  bool activeIsExplicitWaiting = false;
  bool terminal = false;
  bool settled = false;
  String? terminalRequestKey;
  bool timedOut = false;
  final Set<String> retiredRequestKeys = {};

  void retireRequestKey(String? key) {
    if (key == null) return;
    retiredRequestKeys.remove(key);
    retiredRequestKeys.add(key);
    while (retiredRequestKeys.length > _maxRetiredRequestKeys) {
      retiredRequestKeys.remove(retiredRequestKeys.first);
    }
  }
}

bool sameSidebarSummary(ConversationSummary? a, ConversationSummary? b) =>
    identical(a, b) ||
    (a != null &&
        b != null &&
        a.cascadeId == b.cascadeId &&
        a.title == b.title &&
        a.lastModifiedTime == b.lastModifiedTime &&
        a.createdTime == b.createdTime &&
        a.isRunning == b.isRunning &&
        a.isActivelyGenerating == b.isActivelyGenerating &&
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

String _normalizeRunStatusName(String status) {
  const prefix = 'CASCADE_RUN_STATUS_';
  final normalized = status.trim().toUpperCase();
  return normalized.startsWith(prefix)
      ? normalized.substring(prefix.length)
      : normalized;
}

bool runStatusIsIdle(String status) => switch (_normalizeRunStatusName(status)) {
  'IDLE' ||
  'DONE' ||
  'COMPLETED' ||
  'CANCELED' ||
  'CANCELLED' ||
  'FAILED' ||
  'ERROR' ||
  'INTERRUPTED' ||
  'ABORTED' ||
  'STOPPED' => true,
  _ => false,
};

bool runStatusIsActive(String status) {
  final normalized = _normalizeRunStatusName(status);
  return normalized.isNotEmpty &&
      normalized != 'UNSPECIFIED' &&
      !runStatusIsIdle(status);
}

/// Returns true when a Cloud snapshot step lags behind a fresher step already
/// received via `StreamAgentStateUpdates`.
bool isCloudStepRegression(ChatStep existing, ChatStep incoming) {
  if (ChatStep.isTerminalStepStatus(existing.status) &&
      !ChatStep.isTerminalStepStatus(incoming.status)) {
    return true;
  }
  if (existing.kind != incoming.kind) return false;
  if (existing.completedAt != null && incoming.completedAt == null) {
    return true;
  }
  final existingText = existing.text.trim();
  final incomingText = incoming.text.trim();
  if (existingText.isNotEmpty && incomingText.length < existingText.length) {
    return true;
  }
  final existingThinking = existing.thinking.trim();
  final incomingThinking = incoming.thinking.trim();
  if (existingThinking.isNotEmpty &&
      incomingThinking.length < existingThinking.length) {
    return true;
  }
  return false;
}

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
  List<ConversationSummary> _conversations = const [];
  Map<String, ConversationSummary>? _conversationsByIdCache;

  List<ConversationSummary> get conversations => _conversations;
  set conversations(List<ConversationSummary> value) {
    _conversations = value;
    _conversationsByIdCache = null;
  }

  final Map<String, ConversationSummary> streamedSummaries = {};
  final Map<String, ConversationSummary> sessionCloudConversations = {};
  final Set<String> hiddenConversationIds = {};
  final Set<String> failedHistoryLoads = {};
  final Map<String, String> trajectoryIdsByCascadeId = {};
  final Set<String> unresolvedTrajectoryIds = {};
  int? _unresolvedTrajectoryContext;
  final Set<(String, int)> pendingInteractions = {};
  final Map<(String, int), int> _pendingTokens = {};
  int _nextPendingToken = 0;
  final Map<(String, int), AnsweredInteraction> answeredInteractions = {};
  final Map<(String, int), InteractionStepTrack> interactionTracks = {};
  final Map<(String, int), Timer> _interactionTimers = {};
  static const int _maxMessageFeedbackEntries = 512;
  final Map<String, bool> messageFeedback = {};

  void setMessageFeedback(String messageId, bool? positive) {
    if (messageId.isEmpty) return;
    if (positive == null) {
      messageFeedback.remove(messageId);
      return;
    }
    messageFeedback.remove(messageId);
    messageFeedback[messageId] = positive;
    while (messageFeedback.length > _maxMessageFeedbackEntries) {
      messageFeedback.remove(messageFeedback.keys.first);
    }
  }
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
  final Map<String, String> sideQuestionParentIds = {};
  final Map<String, int> sideQuestionForkStepCounts = {};
  final Map<String, String> conversationAnswerSnippets = {};

  static String cleanSnippet(String raw, {int maxChars = 40}) {
    final normalized = raw
        .replaceAll(RegExp(r'```[\s\S]*?```'), ' ')
        .replaceAll(RegExp(r'[`*_#>\[\]]+'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (normalized.isEmpty) return '';
    if (normalized.length <= maxChars) return normalized;
    return '${normalized.substring(0, maxChars).trimRight()}…';
  }

  void recordConversationSnippet(String cascadeId, String rawText) {
    final cid = cascadeId.trim();
    if (cid.isEmpty) return;
    final cleaned = cleanSnippet(rawText);
    if (cleaned.isEmpty) return;
    conversationAnswerSnippets[cid] = cleaned;
  }

  ({String title, String snippet}) conversationChipInfo(
    String cascadeId, {
    String fallbackTitle = '',
  }) {
    final cid = cascadeId.trim();
    final conv = summaryFor(cid);
    final side = sideQuestionEntries
        .where((e) => e.cascadeId == cid)
        .firstOrNull;
    final convTitle = conv?.title.trim() ?? '';
    final hasMeaningfulConvTitle =
        convTitle.isNotEmpty &&
        convTitle != 'New Conversation' &&
        convTitle != 'Side Question';
    final title = hasMeaningfulConvTitle
        ? convTitle
        : (fallbackTitle.trim().isNotEmpty
              ? fallbackTitle.trim()
              : (side?.title.trim().isNotEmpty == true
                    ? side!.title.trim()
                    : 'Side Question'));
    final cachedSnippet = conversationAnswerSnippets[cid] ?? '';
    final fallbackSnippet = cachedSnippet.isNotEmpty
        ? cachedSnippet
        : cleanSnippet(conv?.snippet ?? '');
    return (title: title, snippet: fallbackSnippet);
  }

  final SplayTreeMap<int, ChatStep> splitStepsByIndex =
      SplayTreeMap<int, ChatStep>();

  bool loadingConversation = false;

  final SplayTreeMap<int, ChatStep> activeStepsByIndex =
      SplayTreeMap<int, ChatStep>();

  final ConversationSnapshotCache conversationCache =
      ConversationSnapshotCache();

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
  final Set<String> inferredNotFullyIdleRunIds = {};
  final Set<String> userCancelledCascadeIds = {};
  final Map<String, int> lastNotifiedCompletionStepCount = {};
  final Set<String> notifiedWaitingStepKeys = {};
  final Set<String> activeTrackedNotFullyIdleIds = {};
  final Set<String> seededSummaryStreamIds = {};
  List<BackgroundTaskItem> activeBackgroundTasksRaw = const [];
  bool activeHasLiveBackgroundTasksUpdate = false;
  List<BackgroundTaskItem> activeAccumulatedBackgroundTasks = const [];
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

  ConversationSummary? listedSummary(String? id) {
    if (id == null) return null;
    final cache = _conversationsByIdCache ??= {
      for (final summary in _conversations) summary.cascadeId: summary,
    };
    return cache[id];
  }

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

  /// Currently running background tasks for the active conversation.
  List<BackgroundTaskItem> get activeRunningBackgroundTasks {
    if (activeHasLiveBackgroundTasksUpdate) {
      return activeBackgroundTasksRaw
          .where((t) => t.isRunning)
          .toList(growable: false);
    }
    return [
      for (final step in activeStepsByIndex.values)
        if (step.kind == ChatStepKind.runCommand && step.isRunning)
          BackgroundTaskItem.fromStep(step),
    ];
  }

  /// Combined list of background tasks (running + recorded) for the active
  /// conversation, deduplicated by id/stepIndex with running entries first.
  List<BackgroundTaskItem> get activeBackgroundTasks {
    final byId = <String, BackgroundTaskItem>{};
    final stepKeys = <int, String>{};

    void upsert(BackgroundTaskItem item, {required bool preferNew}) {
      String? existingKey;
      if (byId.containsKey(item.id)) {
        existingKey = item.id;
      } else if (item.stepIndex >= 0 && stepKeys.containsKey(item.stepIndex)) {
        existingKey = stepKeys[item.stepIndex];
      }
      if (existingKey == null) {
        byId[item.id] = item;
        if (item.stepIndex >= 0) stepKeys[item.stepIndex] = item.id;
        return;
      }
      final prev = byId[existingKey]!;
      if (preferNew) {
        byId[existingKey] = item.copyWith(
          label: item.label.trim().isNotEmpty ? item.label : prev.label,
          command: item.command.trim().isNotEmpty ? item.command : prev.command,
          logUri: item.logUri.trim().isNotEmpty ? item.logUri : prev.logUri,
          inlineOutput: item.inlineOutput.isNotEmpty
              ? item.inlineOutput
              : prev.inlineOutput,
          stepIndex: item.stepIndex >= 0 ? item.stepIndex : prev.stepIndex,
          toolName: item.toolName.isNotEmpty ? item.toolName : prev.toolName,
          exitCode: item.exitCode ?? prev.exitCode,
        );
      } else {
        byId[existingKey] = prev.copyWith(
          label: prev.label.trim().isNotEmpty ? prev.label : item.label,
          command: prev.command.trim().isNotEmpty ? prev.command : item.command,
          logUri: prev.logUri.trim().isNotEmpty ? prev.logUri : item.logUri,
          inlineOutput: prev.inlineOutput.isNotEmpty
              ? prev.inlineOutput
              : item.inlineOutput,
          stepIndex: prev.stepIndex >= 0 ? prev.stepIndex : item.stepIndex,
          toolName: prev.toolName.isNotEmpty ? prev.toolName : item.toolName,
          exitCode: prev.exitCode ?? item.exitCode,
        );
      }
    }

    for (final t in activeBackgroundTasksRaw) {
      upsert(t, preferNew: true);
    }
    for (final t in activeAccumulatedBackgroundTasks) {
      upsert(t, preferNew: false);
    }
    for (final step in activeStepsByIndex.values) {
      if (step.kind == ChatStepKind.runCommand ||
          step.rawType.toUpperCase().contains('SCHEDULE')) {
        upsert(BackgroundTaskItem.fromStep(step), preferNew: false);
      }
    }

    final list = byId.values.toList();
    list.sort((a, b) {
      if (a.isRunning != b.isRunning) return a.isRunning ? -1 : 1;
      if (a.stepIndex != b.stepIndex && a.stepIndex >= 0 && b.stepIndex >= 0) {
        return b.stepIndex.compareTo(a.stepIndex);
      }
      return 0;
    });
    return List.unmodifiable(list);
  }

  void clearActiveBackgroundTasks() {
    activeBackgroundTasksRaw = const [];
    activeHasLiveBackgroundTasksUpdate = false;
    activeAccumulatedBackgroundTasks = const [];
  }

  int get activeBackgroundTaskCount {
    if (activeHasLiveBackgroundTasksUpdate) {
      return activeBackgroundTasksRaw.where((t) => t.isRunning).length;
    }
    return _readActiveConversationSummary()?.backgroundTaskCount ?? 0;
  }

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
  /// (from the preceding `userInput` step up to the next `userInput` step).
  StepTokenUsage? turnTokenUsageForStep(int stepIndex) {
    if (genCallUsage.isEmpty) return stepTokenUsage[stepIndex];

    var turnStart = -1;
    int? nextTurnStart;
    for (final entry in activeStepsByIndex.entries) {
      if (entry.value.kind != ChatStepKind.userInput) continue;
      if (entry.key < stepIndex && entry.key > turnStart) {
        turnStart = entry.key;
      } else if (entry.key > stepIndex &&
          (nextTurnStart == null || entry.key < nextTurnStart)) {
        nextTurnStart = entry.key;
      }
    }

    StepTokenUsage? sum;
    for (final rec in genCallUsage.values) {
      final afterStart = rec.maxStep > turnStart;
      final beforeNext = nextTurnStart == null || rec.maxStep < nextTurnStart;
      if (afterStart && beforeNext) {
        sum = sum == null ? rec.usage : (sum + rec.usage);
      }
    }
    return sum ?? stepTokenUsage[stepIndex];
  }

  /// Aggregates token usage across all LLM calls in the active conversation.
  StepTokenUsage? get conversationTokenUsage {
    if (genCallUsage.isEmpty) return null;
    StepTokenUsage? sum;
    for (final rec in genCallUsage.values) {
      if (!rec.usage.hasData) continue;
      sum = sum == null ? rec.usage : (sum + rec.usage);
    }
    return sum;
  }

  /// Wall-clock elapsed time for the single turn ending at [stepIndex]
  /// (from its preceding `userInput` to the output step).
  TurnElapsedTiming? turnElapsedForStep(int stepIndex) =>
      TurnElapsedTiming.forStep(activeStepsByIndex.values, stepIndex);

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
    unresolvedTrajectoryIds.remove(cid);
  }

  bool isTrajectoryIdUnresolved(String cascadeId, int context) {
    if (_unresolvedTrajectoryContext != context) {
      unresolvedTrajectoryIds.clear();
      _unresolvedTrajectoryContext = null;
      return false;
    }
    return unresolvedTrajectoryIds.contains(cascadeId);
  }

  void markTrajectoryIdUnresolved(String cascadeId, int context) {
    if (cascadeId.isEmpty) return;
    if (_unresolvedTrajectoryContext != context) {
      unresolvedTrajectoryIds.clear();
      _unresolvedTrajectoryContext = context;
    }
    unresolvedTrajectoryIds.add(cascadeId);
  }

  void clearTrajectoryIdCache() {
    trajectoryIdsByCascadeId.clear();
    unresolvedTrajectoryIds.clear();
    _unresolvedTrajectoryContext = null;
  }

  void resetSummaryStepCount(String cascadeId, int stepCount) {
    final streamed = streamedSummaries[cascadeId];
    if (streamed != null && streamed.stepCount != stepCount) {
      streamedSummaries[cascadeId] = streamed.copyWith(stepCount: stepCount);
    }
    final index = conversations.indexWhere((c) => c.cascadeId == cascadeId);
    if (index >= 0 && conversations[index].stepCount != stepCount) {
      final updated = List<ConversationSummary>.of(conversations);
      updated[index] = updated[index].copyWith(stepCount: stepCount);
      conversations = updated;
    }
  }

  String? knownTrajectoryIdFor(String cascadeId) {
    final cached = trajectoryIdsByCascadeId[cascadeId];
    if (cached != null && cached.isNotEmpty) return cached;
    final summary = summaryFor(cascadeId) ?? listedSummary(cascadeId);
    final summaryTid = summary?.trajectoryId.trim() ?? '';
    if (summaryTid.isNotEmpty && summaryTid != cascadeId) {
      trajectoryIdsByCascadeId[cascadeId] = summaryTid;
      unresolvedTrajectoryIds.remove(cascadeId);
      return summaryTid;
    }
    return null;
  }

  bool isInteractionPending(String? cascadeId, int stepIndex) =>
      cascadeId != null && pendingInteractions.contains((cascadeId, stepIndex));

  bool isInteractionAnswered(String? cascadeId, int stepIndex) =>
      cascadeId != null &&
      answeredInteractions.containsKey((cascadeId, stepIndex));

  bool canRespondToInteraction(String? cascadeId, int stepIndex) {
    if (cascadeId == null) return false;
    final key = (cascadeId, stepIndex);
    if (pendingInteractions.contains(key) ||
        answeredInteractions.containsKey(key)) {
      return false;
    }
    final track = interactionTracks[key];
    if (track == null || track.timedOut) return true;
    if (track.terminal) return false;
    if (track.settled && !track.hasActiveRequest) return false;
    return true;
  }

  int? beginPendingInteraction(String cascadeId, int stepIndex) {
    final key = (cascadeId, stepIndex);
    if (!canRespondToInteraction(cascadeId, stepIndex)) return null;
    if (!pendingInteractions.add(key)) return null;
    final token = ++_nextPendingToken;
    _pendingTokens[key] = token;
    return token;
  }

  bool isPendingInteractionCurrent(
    String cascadeId,
    int stepIndex,
    int token,
  ) {
    final key = (cascadeId, stepIndex);
    return pendingInteractions.contains(key) && _pendingTokens[key] == token;
  }

  bool endPendingInteraction(String cascadeId, int stepIndex, int token) {
    final key = (cascadeId, stepIndex);
    if (_pendingTokens[key] != token) return false;
    _pendingTokens.remove(key);
    return pendingInteractions.remove(key);
  }

  void _evictInactiveInteractionTracks() {
    if (interactionTracks.length <= _maxInactiveInteractionTracks) return;
    final removable = [
      for (final key in interactionTracks.keys)
        if (key.$1 != activeCascadeId &&
            key.$1 != splitCascadeId &&
            !pendingInteractions.contains(key) &&
            !answeredInteractions.containsKey(key))
          key,
    ];
    for (final key in removable) {
      if (interactionTracks.length <= _maxInactiveInteractionTracks) break;
      interactionTracks.remove(key);
    }
  }

  InteractionStepTrack ensureInteractionTrack(String cascadeId, int stepIndex) {
    final key = (cascadeId, stepIndex);
    final existing = interactionTracks[key];
    if (existing != null) return existing;
    _evictInactiveInteractionTracks();
    return interactionTracks[key] = InteractionStepTrack();
  }

  void markInteractionAnswered(
    String cascadeId,
    int stepIndex, {
    required DateTime answeredAt,
    required int generation,
    required String? requestKey,
    Timer? timer,
  }) {
    final key = (cascadeId, stepIndex);
    _interactionTimers.remove(key)?.cancel();
    interactionTracks[key]?.timedOut = false;
    answeredInteractions[key] = AnsweredInteraction(
      answeredAt: answeredAt,
      generation: generation,
      requestKey: requestKey,
    );
    if (timer != null) _interactionTimers[key] = timer;
  }

  bool clearAnsweredInteraction(String cascadeId, int stepIndex) {
    final key = (cascadeId, stepIndex);
    _interactionTimers.remove(key)?.cancel();
    return answeredInteractions.remove(key) != null;
  }

  bool expireAnsweredInteraction(
    String cascadeId,
    int stepIndex, {
    required int expectedGeneration,
    required DateTime expectedAnsweredAt,
  }) {
    final key = (cascadeId, stepIndex);
    final current = answeredInteractions[key];
    if (current == null ||
        current.generation != expectedGeneration ||
        current.answeredAt != expectedAnsweredAt) {
      return false;
    }
    _interactionTimers.remove(key)?.cancel();
    answeredInteractions.remove(key);
    final track = interactionTracks[key];
    if (track != null &&
        !track.terminal &&
        track.generation == expectedGeneration) {
      track.timedOut = true;
    }
    for (final (map, isSplit) in [
      (activeStepsByIndex, false),
      (splitStepsByIndex, true),
    ]) {
      final matchesPane = isSplit
          ? splitCascadeId == cascadeId
          : activeCascadeId == cascadeId;
      if (!matchesPane) continue;
      final existing = map[stepIndex];
      if (existing != null &&
          !ChatStep.isTerminalStepStatus(existing.status) &&
          existing.requestedInteraction?.isNotEmpty == true &&
          !existing.waitingForInteraction) {
        map[stepIndex] = ChatStep.fromJson(
          stepIndex,
          existing.raw,
          interactionResumed: false,
        );
        invalidateSteps(split: isSplit);
      }
    }
    return true;
  }

  void clearInteractionsFor(String cascadeId, {int fromStepIndex = 0}) {
    bool matches((String, int) k) => k.$1 == cascadeId && k.$2 >= fromStepIndex;
    pendingInteractions.removeWhere(matches);
    _pendingTokens.removeWhere((k, _) => matches(k));
    answeredInteractions.removeWhere((k, _) => matches(k));
    interactionTracks.removeWhere((k, _) => matches(k));
    final timerKeys = [
      for (final k in _interactionTimers.keys)
        if (matches(k)) k,
    ];
    for (final k in timerKeys) {
      _interactionTimers.remove(k)?.cancel();
    }
  }

  void clearInteractions() {
    pendingInteractions.clear();
    _pendingTokens.clear();
    answeredInteractions.clear();
    interactionTracks.clear();
    for (final timer in _interactionTimers.values) {
      timer.cancel();
    }
    _interactionTimers.clear();
  }

  /// Resolves an incoming step update against tracked interaction state so
  /// stale `RUNNING`/`DONE` events from superseded requests cannot roll back
  /// newer waiting/pending/answered interactions or wipe received stdout.
  ChatStep? resolveIncomingStep(
    String cascadeId,
    int stepIndex,
    Map<String, dynamic> stepMap, {
    ChatStep? existingStep,
  }) {
    final key = (cascadeId, stepIndex);
    final status = stepMap['status']?.toString() ?? '';
    final isTerminal = ChatStep.isTerminalStepStatus(status);
    final isExplicitWaiting =
        !isTerminal && status.toUpperCase().contains('WAITING');
    final incomingKey = interactionRequestKey(
      stepMap['requestedInteraction'] ?? stepMap['requested_interaction'],
    );
    var track = interactionTracks[key];
    final answered = answeredInteractions[key];
    final pending = pendingInteractions.contains(key);

    if (isTerminal) {
      // Ignore delayed terminal snapshots for previously superseded requests
      // both while a newer request is active and after a newer DONE arrived.
      if (track != null &&
          incomingKey != null &&
          track.retiredRequestKeys.contains(incomingKey) &&
          ((!track.terminal && incomingKey != track.activeRequestKey) ||
              (track.terminal && incomingKey != track.terminalRequestKey))) {
        return null;
      }
      final existingKey = interactionRequestKey(
        existingStep?.requestedInteraction,
      );
      final parsed = ChatStep.fromJson(stepIndex, stepMap);
      final hadInteraction =
          track != null ||
          answered != null ||
          pending ||
          incomingKey != null ||
          existingKey != null ||
          existingStep?.waitingForInteraction == true;
      if (hadInteraction) {
        track ??= ensureInteractionTrack(cascadeId, stepIndex);
        final prevActive = track.activeRequestKey;
        track.retireRequestKey(prevActive);
        track.retireRequestKey(existingKey);
        track.retireRequestKey(incomingKey);
        final effectiveTerminalKey = incomingKey ?? prevActive ?? existingKey;
        if (effectiveTerminalKey != null) {
          track.terminalRequestKey = effectiveTerminalKey;
        }
        track.terminal = true;
        track.settled =
            track.settled ||
            answered != null ||
            prevActive != null ||
            existingKey != null ||
            incomingKey != null ||
            existingStep?.waitingForInteraction == true;
        track.hasActiveRequest = false;
        track.activeRequestKey = null;
        track.activeIsExplicitWaiting = false;
        track.timedOut = false;
      }
      if (answered != null) {
        clearAnsweredInteraction(cascadeId, stepIndex);
      }
      if (existingStep != null &&
          ChatStep.isTerminalStepStatus(existingStep.status) &&
          parsed.codeOrOutput.isEmpty &&
          existingStep.codeOrOutput.isNotEmpty &&
          (parsed.exitCode == null ||
              parsed.exitCode == existingStep.exitCode)) {
        return null;
      }
      return parsed;
    }

    if (isExplicitWaiting) {
      if (track != null &&
          !track.terminal &&
          incomingKey != null &&
          incomingKey != track.activeRequestKey &&
          track.retiredRequestKeys.contains(incomingKey)) {
        return null;
      }
      // Keep activeRequestKey on status-only WAITING updates that omit
      // requestedInteraction so flicker snapshots do not reset answered state.
      if (track != null &&
          !track.terminal &&
          track.hasActiveRequest &&
          (incomingKey == track.activeRequestKey ||
              (incomingKey == null && track.activeRequestKey != null))) {
        track.activeIsExplicitWaiting = true;
        return ChatStep.fromJson(
          stepIndex,
          stepMap,
          interactionResumed: answered != null,
        );
      }
      track ??= ensureInteractionTrack(cascadeId, stepIndex);
      final prevActive = track.activeRequestKey;
      if (prevActive != null && prevActive != incomingKey) {
        track.retireRequestKey(prevActive);
      }
      if (answered != null) {
        clearAnsweredInteraction(cascadeId, stepIndex);
      }
      track.generation++;
      track.activeRequestKey = incomingKey;
      track.hasActiveRequest = true;
      track.activeIsExplicitWaiting = true;
      track.terminal = false;
      track.settled = false;
      track.timedOut = false;
      return ChatStep.fromJson(stepIndex, stepMap, interactionResumed: false);
    }

    if (incomingKey != null) {
      if (track != null &&
          !track.terminal &&
          track.hasActiveRequest &&
          incomingKey == track.activeRequestKey) {
        return ChatStep.fromJson(
          stepIndex,
          stepMap,
          interactionResumed: answered != null,
        );
      }
      if (track != null && track.retiredRequestKeys.contains(incomingKey)) {
        final existingKey = interactionRequestKey(
          existingStep?.requestedInteraction,
        );
        if (existingStep != null &&
            !ChatStep.isTerminalStepStatus(existingStep.status) &&
            existingStep.waitingForInteraction &&
            existingKey == incomingKey) {
          return ChatStep.fromJson(
            stepIndex,
            stepMap,
            interactionResumed: true,
          );
        }
        return null;
      }
      if (track != null &&
          track.terminal &&
          incomingKey == track.terminalRequestKey) {
        return null;
      }
      if (pending) {
        return null;
      }
      track ??= ensureInteractionTrack(cascadeId, stepIndex);
      final prevActive = track.activeRequestKey;
      if (prevActive != null && prevActive != incomingKey) {
        track.retireRequestKey(prevActive);
      }
      if (answered != null) {
        clearAnsweredInteraction(cascadeId, stepIndex);
      }
      track.generation++;
      track.activeRequestKey = incomingKey;
      track.hasActiveRequest = true;
      track.activeIsExplicitWaiting = false;
      track.terminal = false;
      track.settled = false;
      track.timedOut = false;
      return ChatStep.fromJson(stepIndex, stepMap, interactionResumed: false);
    }

    // Non-terminal, not explicitly waiting, and no requestedInteraction.
    if (track != null && track.terminal) {
      return null;
    }
    if (pending && track != null && track.hasActiveRequest) {
      return null;
    }
    if (track != null && !pending) {
      if (answered != null) {
        track.retireRequestKey(track.activeRequestKey);
        track.settled = true;
        clearAnsweredInteraction(cascadeId, stepIndex);
      }
      track.hasActiveRequest = false;
      track.activeRequestKey = null;
      track.activeIsExplicitWaiting = false;
      track.timedOut = false;
    }
    return ChatStep.fromJson(stepIndex, stepMap, interactionResumed: false);
  }

  ({String status, bool idle}) stateFor(String? cascadeId) {
    if (cascadeId == null) return (status: '', idle: true);
    final state = conversationRunStates[cascadeId];
    if (state != null) return state;
    final summary = summaryFor(cascadeId);
    final status = summary?.status ?? '';
    return (
      status: status,
      idle:
          summary == null ||
          !(summary.notFullyIdle ||
              summary.isRunning ||
              summary.isWaitingForUser ||
              runStatusIsActive(status)),
    );
  }

  void setRunState(
    String cascadeId,
    ({String status, bool idle}) state, {
    bool inferredFromNotFullyIdle = false,
  }) {
    conversationRunStates[cascadeId] = state;
    if (inferredFromNotFullyIdle) {
      inferredNotFullyIdleRunIds.add(cascadeId);
    } else {
      inferredNotFullyIdleRunIds.remove(cascadeId);
    }
  }

  static ({({String status, bool idle}) state, bool inferredFromNotFullyIdle})?
  runStateDetailed(
    String? status,
    Object? fullyIdle, {
    bool waitingStep = false,
  }) {
    final upper = status?.trim().toUpperCase() ?? '';
    if (upper.contains('WAITING')) {
      return (
        state: (status: 'CASCADE_RUN_STATUS_WAITING', idle: false),
        inferredFromNotFullyIdle: false,
      );
    }
    if (upper.contains('RUNNING')) {
      return (
        state: (status: status!, idle: false),
        inferredFromNotFullyIdle: false,
      );
    }
    final terminal = status != null && runStatusIsIdle(status);
    if (status != null && !terminal && runStatusIsActive(status)) {
      return (
        state: (status: status, idle: false),
        inferredFromNotFullyIdle: false,
      );
    }
    if (fullyIdle == false) {
      return (
        state: (status: 'CASCADE_RUN_STATUS_RUNNING', idle: false),
        inferredFromNotFullyIdle: true,
      );
    }
    if (fullyIdle == true || terminal) {
      return (
        state: (
          status: terminal ? status : 'CASCADE_RUN_STATUS_IDLE',
          idle: true,
        ),
        inferredFromNotFullyIdle: false,
      );
    }
    if (waitingStep) {
      return (
        state: (status: 'CASCADE_RUN_STATUS_WAITING', idle: false),
        inferredFromNotFullyIdle: false,
      );
    }
    return null;
  }

  static ({String status, bool idle})? runState(
    String? status,
    Object? fullyIdle, {
    bool waitingStep = false,
  }) => runStateDetailed(
    status,
    fullyIdle,
    waitingStep: waitingStep,
  )?.state;

  void resetRunState() {
    clearInteractions();
    messageFeedback.clear();
    conversationRunStates.clear();
    inferredNotFullyIdleRunIds.clear();
    userCancelledCascadeIds.clear();
    lastNotifiedCompletionStepCount.clear();
    notifiedWaitingStepKeys.clear();
    activeTrackedNotFullyIdleIds.clear();
    seededSummaryStreamIds.clear();
    clearActiveBackgroundTasks();
    activeExecutionStatus = '';
    activeOpenElsewhere = false;
    openElsewhereDismissed = false;
    loadingConversation = false;
    busy = false;
    if (optimisticUserStep != null) {
      optimisticUserStep = null;
      invalidateSteps(split: false);
    }
    if (optimisticSplitStep != null) {
      optimisticSplitStep = null;
      invalidateSteps(split: true);
    }
  }

  static ConversationSummary _idleConversationSummary(ConversationSummary s) {
    final activeStatus = runStatusIsActive(s.status);
    if (!s.notFullyIdle &&
        !s.isRunning &&
        !s.isWaitingForUser &&
        !activeStatus &&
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
      status: (activeStatus || s.isWaitingForUser)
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
