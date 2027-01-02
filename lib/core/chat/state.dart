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
  static List<ModelOption> _emptyModels() => const [];

  ConversationState({
    required this._readActiveAccount,
    required this._readSelectedModelOption,
    List<ModelOption> Function()? readModels,
    List<ModelOption> Function({required bool isRemote})? readScopedModels,
    ModelOption? Function({required bool isRemote})? readScopedDefaultModel,
    required this._readSplitSteps,
    required this._readActiveSteps,
    required this._readSettings,
    required this._readIsKnowledgeLayout,
    required this._readActiveConversationSummary,
    required this._readActiveRunStatus,
    required this._readIsCloudMode,
  }) : _readModels = readModels ?? _emptyModels,
       _scopedModelsReader = readScopedModels,
       _scopedDefaultModelReader = readScopedDefaultModel;

  final AccountProfile Function() _readActiveAccount;
  final ModelOption? Function() _readSelectedModelOption;
  final List<ModelOption> Function() _readModels;
  final List<ModelOption> Function({required bool isRemote})? _scopedModelsReader;
  final ModelOption? Function({required bool isRemote})?
  _scopedDefaultModelReader;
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
  final List<String> extraPaneCascadeIds = [];
  bool splitIsSideQuestion = false;
  int splitSelectionRevision = 0;
  int activeSelectionRevision = 0;
  int conversationSwitchEpoch = 0;
  int conversationAccountRevision = 0;
  final Set<(String, String)> startingConversations = {};

  ChatStep? optimisticSplitStep;

  /// One-shot model override used only when starting a split/side-question
  /// conversation before it has a `cascadeId`.
  ModelOption? splitModelOverride;

  /// Per-conversation resolved/selected model (mirrors Antigravity 2.0
  /// `modelSelection.byConversation`).
  final Map<String, ModelOption> conversationModels = {};

  /// Raw model hints observed from trajectory steps / generator metadata before
  /// the full model list finished loading, resolved lazily once models arrive.
  final Map<
    String,
    ({Object? modelEnum, Object? alias, String? modelName, String? label})
  >
  conversationModelHints = {};

  /// Highest step index present when the user explicitly picked a model in a
  /// conversation, so historical metadata from earlier steps cannot overwrite
  /// an explicit pick until a new turn advances past it.
  final Map<String, int> conversationModelPickSteps = {};

  /// Latest `userInput` step index when the user explicitly picked a model in a
  /// conversation. Additional steps or metadata from the same in-flight turn
  /// update only [runningModelLabels] and do not clear the manual pick until a
  /// new user turn starts.
  final Map<String, int> conversationModelPickUserSteps = {};

  /// Display label of the model actively executing the current turn per
  /// conversation (decoupled from the picker so switching models mid-turn does
  /// not misreport the running turn's model).
  final Map<String, String> runningModelLabels = {};

  /// Per-conversation executor model chosen for Orchestrator `planExecute` mode
  /// (`''` key stores the draft selection before a conversation ID exists).
  final Map<String, ModelOption> conversationOrchestratorExecutors = {};

  /// Per-conversation model selector locks (`reason` + optional pinned `modelLabel`),
  /// mirroring Antigravity 2.0's `modelSelectorLock`.
  final Map<String, ({String reason, String? modelLabel})> modelSelectorLocks =
      {};

  /// Active model mode preset ID per conversation (or `''` for draft).
  final Map<String, String> conversationModelModes = {};

  /// Per-conversation Best of N toggle (`''` key is the new draft).
  final Set<String> bestOfNEnabledConversations = {};

  /// Per-conversation selected models for Best of N comparison runs.
  final Map<String, List<ModelOption>> bestOfNModelsByConversation = {};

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
  bool loadingOlderSteps = false;
  int activeTotalStepCount = 0;

  int get activeEarliestLoadedStepIndex =>
      activeStepsByIndex.isEmpty ? 0 : activeStepsByIndex.keys.first;

  bool get hasOlderSteps =>
      activeStepsByIndex.isNotEmpty && activeEarliestLoadedStepIndex > 0;

  final SplayTreeMap<int, ChatStep> activeStepsByIndex =
      SplayTreeMap<int, ChatStep>();

  final ConversationSnapshotCache conversationCache =
      ConversationSnapshotCache();

  ChatStep? optimisticUserStep;

  List<ChatStep>? _activeStepsCache;
  List<ChatStep>? _splitStepsCache;
  List<int>? _activeUserStepIndicesCache;
  final Map<int, TurnElapsedTiming?> _turnElapsedCache = {};
  List<ChatStep>? _cachedActiveGoalsSteps;
  List<ActiveGoalItem>? _cachedActiveGoals;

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
  final Map<String, int> lastTurnCompletedStepCount = {};
  final Set<String> notifiedWaitingStepKeys = {};
  final Set<String> initialSeededWaitingStepKeys = {};

  void markInitialWaitingStep(String key) {
    initialSeededWaitingStepKeys.add(key);
    if (initialSeededWaitingStepKeys.length > 512) {
      initialSeededWaitingStepKeys.remove(initialSeededWaitingStepKeys.first);
    }
  }

  bool claimWaitingStepNotification(String key) {
    if (initialSeededWaitingStepKeys.contains(key)) return false;
    if (!notifiedWaitingStepKeys.add(key)) return false;
    if (notifiedWaitingStepKeys.length > 512) {
      notifiedWaitingStepKeys.remove(notifiedWaitingStepKeys.first);
    }
    return true;
  }
  final Set<String> activeTrackedNotFullyIdleIds = {};
  final Set<String> seededSummaryStreamIds = {};
  List<BackgroundTaskItem?> activeBackgroundTaskSlots = const [];
  bool activeHasLiveBackgroundTasksUpdate = false;
  List<BackgroundTaskItem?> activeAccumulatedBackgroundTaskSlots = const [];
  List<ActiveGoalItem?> activeGoalSlots = const [];
  List<ActiveGoalItem?> allGoalSlots = const [];
  bool activeHasLiveGoalsUpdate = false;

  List<BackgroundTaskItem> get activeBackgroundTasksRaw => [
    for (final item in activeBackgroundTaskSlots) ?item,
  ];
  set activeBackgroundTasksRaw(List<BackgroundTaskItem> items) {
    activeBackgroundTaskSlots = List<BackgroundTaskItem?>.from(items);
  }

  List<BackgroundTaskItem> get activeAccumulatedBackgroundTasks => [
    for (final item in activeAccumulatedBackgroundTaskSlots) ?item,
  ];
  set activeAccumulatedBackgroundTasks(List<BackgroundTaskItem> items) {
    activeAccumulatedBackgroundTaskSlots = List<BackgroundTaskItem?>.from(
      items,
    );
  }
  bool activeOpenElsewhere = false;
  bool openElsewhereDismissed = false;

  ContextUsage? activeContextUsage;

  String activeExecutionStatus = '';
  ModelRequestStatus? activeModelRequestStatus;
  ActiveHookStatus? activeHook;
  String splitExecutionStatus = '';
  ModelRequestStatus? splitModelRequestStatus;
  ActiveHookStatus? splitActiveHook;

  bool get activeHasExecutionStatus =>
      activeExecutionStatus.isNotEmpty || activeModelRequestStatus != null;

  bool get splitHasExecutionStatus =>
      splitExecutionStatus.isNotEmpty || splitModelRequestStatus != null;

  bool get activeIsCanceling =>
      _normalizeRunStatusName(activeRunStatus) == 'CANCELING';

  bool get splitIsCanceling =>
      splitCascadeId != null &&
      _normalizeRunStatusName(stateFor(splitCascadeId).status) == 'CANCELING';

  bool get activeIsCheckpointCompacting =>
      activeStepsByIndex.values.lastOrNull?.isActiveCheckpointStep == true;

  bool get splitIsCheckpointCompacting =>
      splitStepsByIndex.values.lastOrNull?.isActiveCheckpointStep == true;

  bool get activeIsCompacting =>
      activeIsCheckpointCompacting || activeHook?.isCompacting == true;

  bool get splitIsCompacting =>
      splitIsCheckpointCompacting || splitActiveHook?.isCompacting == true;

  List<FileDiffItem> activeDiffs = const [];
  int diffRequest = 0;
  bool busy = false;

  List<ProjectItem> get visibleProjects => visibleProjectsCache ??= projects
      .where((p) => !p.isInternalProject)
      .toList(growable: false);

  static bool _isValidModelValue(Object? value) {
    if (value == null) return false;
    if (value is num) return value != 0;
    final s = value.toString().trim();
    if (s.isEmpty) return false;
    final upper = s.toUpperCase();
    return upper != 'MODEL_UNSPECIFIED' &&
        upper != '0' &&
        upper != 'UNSPECIFIED';
  }

  List<ModelOption> _modelsForCascade(String? cascadeId) {
    final isRemote = cascadeId != null && cascadeId.isNotEmpty
        ? isCloudConversation(cascadeId)
        : activeIsCloud;
    return _scopedModelsReader?.call(isRemote: isRemote) ?? _readModels();
  }

  ModelOption? _defaultModelForCascade(String? cascadeId) {
    final isRemote = cascadeId != null && cascadeId.isNotEmpty
        ? isCloudConversation(cascadeId)
        : activeIsCloud;
    return _scopedDefaultModelReader?.call(isRemote: isRemote) ??
        _readSelectedModelOption();
  }

  ModelOption? _resolveFreshModelOption(
    ModelOption option, {
    List<ModelOption>? scopedModels,
    bool requireMembership = false,
  }) {
    final models = scopedModels ?? _readModels();
    if (models.isEmpty) return option;
    final hasEnabledReplacement = models.any((m) => !m.disabled);
    ModelOption? accept(ModelOption candidate) {
      if (candidate.disabled && hasEnabledReplacement) return null;
      return candidate;
    }

    for (final m in models) {
      if (m.id == option.id) return accept(m);
    }
    if (option.isCustom) {
      final optName = option.customModelInfoOverride?['modelName']
          ?.toString()
          .trim();
      for (final m in models) {
        if (!m.isCustom) continue;
        if (m.label == option.label ||
            (optName != null &&
                optName.isNotEmpty &&
                m.customModelInfoOverride?['modelName']?.toString().trim() ==
                    optName)) {
          return accept(m);
        }
      }
      return requireMembership ? null : (hasEnabledReplacement ? null : option);
    }
    if (option.modelEnum != null) {
      for (final m in models) {
        if (m.isCustom) continue;
        if (m.modelEnum == option.modelEnum ||
            (m.modelEnum != null &&
                m.modelEnum.toString() == option.modelEnum.toString())) {
          return accept(m);
        }
      }
    }
    if (option.alias != null) {
      for (final m in models) {
        if (m.isCustom) continue;
        if (m.alias == option.alias ||
            (m.alias != null && m.alias.toString() == option.alias.toString())) {
          return accept(m);
        }
      }
    }
    for (final m in models) {
      if (m.label == option.label) return accept(m);
    }
    return requireMembership ? null : option;
  }

  ModelOption? _matchCustomModelOption(
    List<ModelOption> models, {
    String? modelName,
    String? displayLabel,
  }) {
    final cleanLabel = displayLabel?.trim() ?? '';
    final cleanName = modelName?.trim() ?? '';
    if (cleanLabel.isEmpty && cleanName.isEmpty) return null;
    final customModels = models.where((m) => m.isCustom).toList();
    if (customModels.isEmpty) return null;
    if (cleanLabel.isNotEmpty) {
      for (final m in customModels) {
        if (m.label == cleanLabel || m.id == 'custom:$cleanLabel') return m;
      }
      final lowerLabel = cleanLabel.toLowerCase();
      for (final m in customModels) {
        if (m.label.toLowerCase() == lowerLabel ||
            m.id.toLowerCase() == 'custom:$lowerLabel') {
          return m;
        }
      }
    }
    if (cleanName.isNotEmpty) {
      for (final m in customModels) {
        final ovName = m.customModelInfoOverride?['modelName']
            ?.toString()
            .trim();
        final ovChat = m.customModelInfoOverride?['chatModelName']
            ?.toString()
            .trim();
        if (m.id == cleanName ||
            m.label == cleanName ||
            ovName == cleanName ||
            ovChat == cleanName) {
          return m;
        }
      }
      final lowerName = cleanName.toLowerCase();
      for (final m in customModels) {
        final ovName =
            m.customModelInfoOverride?['modelName']
                ?.toString()
                .trim()
                .toLowerCase() ??
            '';
        final ovChat =
            m.customModelInfoOverride?['chatModelName']
                ?.toString()
                .trim()
                .toLowerCase() ??
            '';
        if (m.id.toLowerCase() == lowerName ||
            m.label.toLowerCase() == lowerName ||
            ovName == lowerName ||
            ovChat == lowerName) {
          return m;
        }
      }
    }
    return null;
  }

  ModelOption? matchModelOption({
    Object? modelEnum,
    Object? alias,
    String? modelName,
    String? displayLabel,
    bool preferCustom = false,
    List<ModelOption>? scopedModels,
  }) {
    final models = scopedModels ?? _readModels();
    if (models.isEmpty) return null;
    if (preferCustom ||
        (modelName != null && modelName.trim().isNotEmpty) ||
        (displayLabel != null && displayLabel.trim().isNotEmpty)) {
      final customMatch = _matchCustomModelOption(
        models,
        modelName: modelName,
        displayLabel: displayLabel,
      );
      if (customMatch != null) return customMatch;
    }
    if (_isValidModelValue(modelEnum)) {
      final enumStr = modelEnum.toString().trim();
      for (final m in models) {
        if (m.isCustom) continue;
        if (m.modelEnum == modelEnum ||
            (m.modelEnum != null && m.modelEnum.toString() == enumStr) ||
            m.id == enumStr) {
          return m;
        }
      }
    }
    if (_isValidModelValue(alias)) {
      final aliasStr = alias.toString().trim();
      for (final m in models) {
        if (m.isCustom) continue;
        if (m.alias == alias ||
            (m.alias != null && m.alias.toString() == aliasStr) ||
            m.id == aliasStr) {
          return m;
        }
      }
    }
    final cleanName = modelName?.trim() ?? '';
    if (cleanName.isNotEmpty) {
      for (final m in models) {
        if (m.id == cleanName || m.label == cleanName) return m;
      }
      final lower = cleanName.toLowerCase();
      for (final m in models) {
        if (m.id.toLowerCase() == lower || m.label.toLowerCase() == lower) {
          return m;
        }
      }
    }
    final cleanLabel = displayLabel?.trim() ?? '';
    if (cleanLabel.isNotEmpty) {
      for (final m in models) {
        if (m.label == cleanLabel) return m;
      }
      final lower = cleanLabel.toLowerCase();
      for (final m in models) {
        if (m.label.toLowerCase() == lower) return m;
      }
    }
    return null;
  }

  ModelOption? _lookupConversationModel(
    String cascadeId, {
    List<ModelOption>? scopedModels,
    bool requireMembership = false,
  }) {
    final stored = conversationModels[cascadeId];
    if (stored != null) {
      return _resolveFreshModelOption(
        stored,
        scopedModels: scopedModels,
        requireMembership: requireMembership,
      );
    }
    final hint = conversationModelHints[cascadeId];
    if (hint != null) {
      final matched = matchModelOption(
        modelEnum: hint.modelEnum,
        alias: hint.alias,
        modelName: hint.modelName,
        displayLabel: hint.label,
        scopedModels: scopedModels,
      );
      if (matched != null) {
        conversationModels[cascadeId] = matched;
        conversationModelHints.remove(cascadeId);
        return matched;
      }
    }
    return null;
  }

  /// Resolves the model picker selection for [cascadeId], falling back to
  /// [fallbackCascadeId] (e.g. a side-question's parent) and then to the
  /// scope's default model (local or remote override).
  ModelOption? modelForConversation(
    String? cascadeId, {
    String? fallbackCascadeId,
  }) {
    final scopedModels = _modelsForCascade(cascadeId);
    final isRemoteScope =
        (cascadeId != null && cascadeId.isNotEmpty
            ? isCloudConversation(cascadeId)
            : activeIsCloud) &&
        scopedModels.isNotEmpty;
    if (cascadeId != null && cascadeId.isNotEmpty) {
      final own = _lookupConversationModel(
        cascadeId,
        scopedModels: scopedModels,
        requireMembership: isRemoteScope,
      );
      if (own != null) return own;
    }
    if (fallbackCascadeId != null && fallbackCascadeId.isNotEmpty) {
      final parent = _lookupConversationModel(
        fallbackCascadeId,
        scopedModels: scopedModels,
        requireMembership: isRemoteScope,
      );
      if (parent != null) return parent;
    }
    return _defaultModelForCascade(cascadeId);
  }

  ModelOption? get activeSelectedModelOption =>
      modelForConversation(activeCascadeId);

  ModelOption? get splitSelectedModel {
    final cid = splitCascadeId;
    if (cid != null && cid.isNotEmpty) {
      final parentId = splitIsSideQuestion ? sideQuestionParentIds[cid] : null;
      return modelForConversation(cid, fallbackCascadeId: parentId);
    }
    return splitModelOverride ?? modelForConversation(activeCascadeId);
  }

  int _currentStepWatermarkFor(String cascadeId) {
    if (cascadeId == activeCascadeId && activeStepsByIndex.isNotEmpty) {
      return activeStepsByIndex.keys.last;
    }
    if (cascadeId == splitCascadeId && splitStepsByIndex.isNotEmpty) {
      return splitStepsByIndex.keys.last;
    }
    final summaryCount = summaryFor(cascadeId)?.stepCount ?? 0;
    return summaryCount > 0 ? summaryCount - 1 : -1;
  }

  int _currentUserStepWatermarkFor(String cascadeId) {
    Iterable<ChatStep>? steps;
    if (cascadeId == activeCascadeId && activeStepsByIndex.isNotEmpty) {
      steps = activeStepsByIndex.values;
    } else if (cascadeId == splitCascadeId && splitStepsByIndex.isNotEmpty) {
      steps = splitStepsByIndex.values;
    }
    var maxUser = -1;
    if (steps != null) {
      for (final step in steps) {
        if (step.kind == ChatStepKind.userInput && step.index > maxUser) {
          maxUser = step.index;
        }
      }
    }
    return maxUser;
  }

  int currentUserStepWatermarkFor(String cascadeId) =>
      _currentUserStepWatermarkFor(cascadeId);

  void pickModelForConversation(
    String cascadeId,
    ModelOption model, {
    int? atStep,
    int? atUserStep,
  }) {
    if (cascadeId.isEmpty) return;
    conversationModels[cascadeId] = model;
    conversationModelHints.remove(cascadeId);
    conversationModelPickSteps[cascadeId] =
        atStep ?? _currentStepWatermarkFor(cascadeId);
    conversationModelPickUserSteps[cascadeId] =
        atUserStep ?? _currentUserStepWatermarkFor(cascadeId);
  }

  void seedConversationModel(
    String cascadeId,
    ModelOption? model, {
    String? sourceCascadeId,
  }) {
    if (cascadeId.isEmpty || conversationModels.containsKey(cascadeId)) return;
    final resolved =
        model ??
        (sourceCascadeId != null && sourceCascadeId.isNotEmpty
            ? _lookupConversationModel(sourceCascadeId)
            : null);
    if (resolved != null) {
      conversationModels[cascadeId] = resolved;
      conversationModelHints.remove(cascadeId);
    }
  }

  void recordRunningModel(String cascadeId, String label) {
    final trimmed = label.trim();
    if (cascadeId.isEmpty || trimmed.isEmpty) return;
    runningModelLabels[cascadeId] = trimmed;
  }

  void clearRunningModel(String cascadeId) {
    runningModelLabels.remove(cascadeId);
  }

  bool observeTrajectoryModel(
    String cascadeId, {
    ModelOption? option,
    Object? modelEnum,
    Object? alias,
    String? modelName,
    String? label,
    bool preferCustom = false,
    int? stepWatermark,
    int? userStepWatermark,
    bool updateRunningLabel = false,
  }) {
    if (cascadeId.isEmpty) return false;
    final resolved =
        option ??
        matchModelOption(
          modelEnum: modelEnum,
          alias: alias,
          modelName: modelName,
          displayLabel: label,
          preferCustom: preferCustom,
          scopedModels: _modelsForCascade(cascadeId),
        );
    final effectiveLabel = (resolved?.label ?? label ?? modelName ?? '').trim();
    var changed = false;

    final pickAt = conversationModelPickSteps[cascadeId];
    final staleForPick =
        pickAt != null && stepWatermark != null && stepWatermark <= pickAt;

    if (updateRunningLabel && !staleForPick && effectiveLabel.isNotEmpty) {
      if (runningModelLabels[cascadeId] != effectiveLabel) {
        runningModelLabels[cascadeId] = effectiveLabel;
        changed = true;
      }
    }

    if (pickAt != null) {
      final pickUserAt = conversationModelPickUserSteps[cascadeId];
      final hasNewUserTurn =
          pickUserAt != null &&
          userStepWatermark != null &&
          userStepWatermark > pickUserAt &&
          stepWatermark != null &&
          stepWatermark > userStepWatermark;
      if (!hasNewUserTurn) {
        return changed;
      }
      conversationModelPickSteps.remove(cascadeId);
      conversationModelPickUserSteps.remove(cascadeId);
    }

    if (resolved != null) {
      final prev = conversationModels[cascadeId];
      if (prev == null || prev.id != resolved.id || prev.label != resolved.label) {
        conversationModels[cascadeId] = resolved;
        conversationModelHints.remove(cascadeId);
        changed = true;
      }
    } else if (!conversationModels.containsKey(cascadeId) &&
        (_isValidModelValue(modelEnum) ||
            _isValidModelValue(alias) ||
            (modelName != null && modelName.trim().isNotEmpty) ||
            (label != null && label.trim().isNotEmpty))) {
      conversationModelHints[cascadeId] = (
        modelEnum: _isValidModelValue(modelEnum) ? modelEnum : null,
        alias: _isValidModelValue(alias) ? alias : null,
        modelName: modelName?.trim().isNotEmpty == true ? modelName!.trim() : null,
        label: label?.trim().isNotEmpty == true ? label!.trim() : null,
      );
    }
    return changed;
  }

  bool Function(ChatStep) _inheritedStepPredicateFor(
    String cascadeId,
    Iterable<ChatStep> steps,
  ) {
    final forkStepCount = sideQuestionForkStepCounts[cascadeId];
    final isSideQuestion =
        sideQuestionParentIds.containsKey(cascadeId) ||
        forkStepCount != null ||
        (cascadeId == splitCascadeId && splitIsSideQuestion);
    if (!isSideQuestion) return (_) => false;
    final trajectoryId = knownTrajectoryIdFor(cascadeId);
    bool isKnownInherited(ChatStep step) =>
        (forkStepCount != null && step.index < forkStepCount) ||
        step.isInheritedFromForkFor(
          cascadeId: cascadeId,
          trajectoryId: trajectoryId,
        );

    var explicitBoundaryIdx = -1;
    for (final step in steps) {
      if (step.index >= 0 &&
          step.isExplicitSideQuestionBoundary &&
          (explicitBoundaryIdx < 0 || step.index < explicitBoundaryIdx)) {
        explicitBoundaryIdx = step.index;
      }
    }

    var effectiveBoundaryCutoff = explicitBoundaryIdx;
    if (explicitBoundaryIdx >= 0) {
      // Match partitionSideQuestionSteps: when the server emits the explicit
      // boundary AFTER the first own user question (e.g. own user idx=2,
      // boundary idx=3, own reply idx=4), keep idx=2 as an own turn so
      // observeStepsModel sees lastUserIndex=2 and unlocks the pick lock.
      ChatStep? firstAfterBoundary;
      ChatStep? lastBeforeBoundary;
      for (final step in steps) {
        if (step.index < 0 ||
            step.isExplicitSideQuestionBoundary ||
            step.isSideQuestionBoundary ||
            step.kind == ChatStepKind.other) {
          continue;
        }
        if (step.index < explicitBoundaryIdx) {
          if (lastBeforeBoundary == null ||
              step.index > lastBeforeBoundary.index) {
            lastBeforeBoundary = step;
          }
        } else if (step.index > explicitBoundaryIdx) {
          if (firstAfterBoundary == null ||
              step.index < firstAfterBoundary.index) {
            firstAfterBoundary = step;
          }
        }
      }
      final boundaryAfterFirstQuestion =
          (firstAfterBoundary != null &&
              firstAfterBoundary.kind != ChatStepKind.userInput) ||
          (firstAfterBoundary == null &&
              lastBeforeBoundary != null &&
              lastBeforeBoundary.kind == ChatStepKind.userInput &&
              !isKnownInherited(lastBeforeBoundary) &&
              steps.any(
                (s) => s.index >= 0 && s.index < lastBeforeBoundary!.index,
              ));
      if (boundaryAfterFirstQuestion) {
        var questionIdx = -1;
        for (final step in steps) {
          if (step.index >= 0 &&
              step.index < explicitBoundaryIdx &&
              step.kind == ChatStepKind.userInput &&
              !isKnownInherited(step) &&
              step.index > questionIdx) {
            questionIdx = step.index;
          }
        }
        if (questionIdx >= 0) {
          effectiveBoundaryCutoff = questionIdx - 1;
        }
      }
    }

    return (ChatStep step) {
      if (explicitBoundaryIdx >= 0 && step.index == explicitBoundaryIdx) {
        return true;
      }
      if (effectiveBoundaryCutoff >= 0 &&
          step.index <= effectiveBoundaryCutoff) {
        return true;
      }
      return isKnownInherited(step);
    };
  }

  bool observeStepsModel(String cascadeId, Iterable<ChatStep> steps) {
    if (cascadeId.isEmpty) return false;
    final forkStepCount = sideQuestionForkStepCounts[cascadeId];
    final isSideQuestion =
        sideQuestionParentIds.containsKey(cascadeId) ||
        forkStepCount != null ||
        (cascadeId == splitCascadeId && splitIsSideQuestion);

    var lastUserIndex = -1;
    ChatStep? latestModelStep;
    if (!isSideQuestion && steps is List<ChatStep>) {
      // Fast reverse scan for non-fork conversations: steps are ordered by
      // ascending step.index (except optional optimistic step with index < 0),
      // so we can stop as soon as both latestModelStep and lastUserIndex are found.
      for (var i = steps.length - 1; i >= 0; i--) {
        final step = steps[i];
        if (step.index < 0) continue;
        if (step.kind == ChatStepKind.userInput) {
          if (step.index > lastUserIndex) lastUserIndex = step.index;
          if (latestModelStep != null) break;
          continue;
        }
        if (latestModelStep == null &&
            (step.modelLabel.trim().isNotEmpty ||
                _extractStepModelInfo(step) != null)) {
          latestModelStep = step;
          if (lastUserIndex >= 0) break;
        }
      }
    } else {
      final isInheritedStep = _inheritedStepPredicateFor(cascadeId, steps);
      for (final step in steps) {
        if (step.index < 0 || isInheritedStep(step)) continue;
        if (step.kind == ChatStepKind.userInput) {
          if (step.index > lastUserIndex) lastUserIndex = step.index;
          continue;
        }
        if (step.modelLabel.trim().isNotEmpty ||
            _extractStepModelInfo(step) != null) {
          if (latestModelStep == null || step.index >= latestModelStep.index) {
            latestModelStep = step;
          }
        }
      }
    }
    if (latestModelStep == null) return false;
    final info = _extractStepModelInfo(latestModelStep);
    final label = latestModelStep.modelLabel.trim().isNotEmpty
        ? latestModelStep.modelLabel.trim()
        : info?.label;
    final inCurrentTurn = latestModelStep.index > lastUserIndex;
    final isRunning = !stateFor(cascadeId).idle || latestModelStep.isRunning;
    return observeTrajectoryModel(
      cascadeId,
      modelEnum: info?.modelEnum,
      alias: info?.alias,
      modelName: info?.modelName,
      label: label,
      stepWatermark: latestModelStep.index,
      userStepWatermark: lastUserIndex,
      updateRunningLabel: inCurrentTurn && isRunning,
    );
  }

  static ({Object? modelEnum, Object? alias, String? modelName, String? label})?
  _extractStepModelInfo(ChatStep step) {
    final meta = step.raw['metadata'];
    if (meta is! Map) return null;
    final info = meta['modelInfo'] ?? meta['model_info'];
    if (info is! Map) return null;
    final modelEnum = info['model'] ?? info['modelEnum'] ?? info['model_enum'];
    final alias = info['alias'];
    final modelName = (info['modelName'] ?? info['model_name'] ?? info['modelId'] ?? info['model_id'])
        ?.toString()
        .trim();
    final label = (info['displayName'] ?? info['display_name'] ?? info['label'])
        ?.toString()
        .trim();
    if (!_isValidModelValue(modelEnum) &&
        !_isValidModelValue(alias) &&
        (modelName == null || modelName.isEmpty) &&
        (label == null || label.isEmpty)) {
      return null;
    }
    return (
      modelEnum: _isValidModelValue(modelEnum) ? modelEnum : null,
      alias: _isValidModelValue(alias) ? alias : null,
      modelName: modelName != null && modelName.isNotEmpty ? modelName : null,
      label: label != null && label.isNotEmpty ? label : null,
    );
  }

  bool observeGeneratorMetadatasModel(
    String cascadeId,
    List<dynamic> list, {
    bool isRunning = false,
  }) {
    if (cascadeId.isEmpty || list.isEmpty) return false;
    final forkStepCount = sideQuestionForkStepCounts[cascadeId];
    final pickAt = conversationModelPickSteps[cascadeId];
    Map<String, dynamic>? latestItem;
    int? latestStepWatermark;
    Object? modelEnum;
    Object? alias;
    String? modelName;
    String? customLabel;

    for (var i = list.length - 1; i >= 0; i--) {
      final item = list[i];
      if (item is! Map<String, dynamic>) continue;
      int? itemStepWatermark;
      final rawSteps = item['stepIndices'] ?? item['step_indices'];
      if (rawSteps is List) {
        for (final rawIdx in rawSteps) {
          final idx = switch (rawIdx) {
            final num n when n.isFinite => n.toInt(),
            final Object o => int.tryParse(o.toString()),
            null => null,
          };
          if (idx != null &&
              (itemStepWatermark == null || idx > itemStepWatermark)) {
            itemStepWatermark = idx;
          }
        }
      }
      if (forkStepCount != null &&
          itemStepWatermark != null &&
          itemStepWatermark < forkStepCount) {
        continue;
      }
      if (pickAt != null &&
          itemStepWatermark != null &&
          itemStepWatermark <= pickAt) {
        continue;
      }
      final pc = switch (item['plannerConfig'] ?? item['planner_config']) {
        final Map<String, dynamic> m => m,
        _ => null,
      };
      final chatModel = switch (item['chatModel'] ?? item['chat_model']) {
        final Map<String, dynamic> m => m,
        _ => null,
      };
      final rawPlanModel = pc?['planModel'] ?? pc?['plan_model'];
      final rawChatModel = chatModel?['model'];
      final rawReq = pc?['requestedModel'] ?? pc?['requested_model'];
      Object? reqModel;
      Object? reqAlias;
      if (rawReq is Map) {
        reqModel = rawReq['model'];
        reqAlias = rawReq['alias'];
      } else if (rawReq != null) {
        reqModel = rawReq;
      }
      final rawModelName = (pc?['modelName'] ?? pc?['model_name'])
          ?.toString()
          .trim();
      final customOverride = switch (pc?['customModelInfoOverride'] ??
          pc?['custom_model_info_override']) {
        final Map<String, dynamic> m => m,
        _ => null,
      };
      final customDisplay =
          (customOverride?['displayName'] ??
                  customOverride?['display_name'] ??
                  customOverride?['chatModelName'] ??
                  customOverride?['chat_model_name'])
              ?.toString()
              .trim();
      final customModelName =
          (customOverride?['modelName'] ?? customOverride?['model_name'])
              ?.toString()
              .trim();

      final hasPlanModel = _isValidModelValue(rawPlanModel);
      final hasChatModel = _isValidModelValue(rawChatModel);
      final hasReqModel = _isValidModelValue(reqModel);
      final hasReqAlias = _isValidModelValue(reqAlias);
      final hasName =
          (rawModelName != null && rawModelName.isNotEmpty) ||
          (customModelName != null && customModelName.isNotEmpty);
      final hasCustom = customDisplay != null && customDisplay.isNotEmpty;

      if (!hasPlanModel &&
          !hasChatModel &&
          !hasReqModel &&
          !hasReqAlias &&
          !hasName &&
          !hasCustom) {
        continue;
      }
      latestItem = item;
      latestStepWatermark = itemStepWatermark;
      modelEnum = hasPlanModel
          ? rawPlanModel
          : (hasChatModel ? rawChatModel : (hasReqModel ? reqModel : null));
      alias = hasReqAlias ? reqAlias : null;
      modelName = (rawModelName != null && rawModelName.isNotEmpty)
          ? rawModelName
          : (customModelName != null && customModelName.isNotEmpty
                ? customModelName
                : null);
      customLabel = hasCustom ? customDisplay : null;
      break;
    }

    if (latestItem == null) return false;

    return observeTrajectoryModel(
      cascadeId,
      modelEnum: modelEnum,
      alias: alias,
      modelName: modelName,
      label: customLabel,
      preferCustom: customLabel != null && customLabel.isNotEmpty,
      stepWatermark: latestStepWatermark,
      updateRunningLabel: isRunning,
    );
  }

  /// Resolves the display label of the model currently executing [cascadeId].
  String? runningModelLabelFor(
    String? cascadeId, {
    Iterable<ChatStep>? steps,
  }) {
    if (cascadeId == null || cascadeId.isEmpty) return null;
    final recorded = runningModelLabels[cascadeId]?.trim() ?? '';
    if (recorded.isNotEmpty) return recorded;
    if (steps != null) {
      final isInheritedStep = _inheritedStepPredicateFor(cascadeId, steps);
      final pickAt = conversationModelPickSteps[cascadeId];
      var lastUserIndex = -1;
      ChatStep? currentTurnStep;
      for (final s in steps) {
        if (s.index < 0 || isInheritedStep(s)) continue;
        if (s.kind == ChatStepKind.userInput) {
          if (s.index > lastUserIndex) lastUserIndex = s.index;
          continue;
        }
        if (pickAt != null && s.index <= pickAt) continue;
        if (s.modelLabel.trim().isNotEmpty &&
            s.index > lastUserIndex &&
            (currentTurnStep == null || s.index >= currentTurnStep.index)) {
          currentTurnStep = s;
        }
      }
      if (currentTurnStep != null) {
        return currentTurnStep.modelLabel.trim();
      }
    }
    final fallback = modelForConversation(cascadeId)?.label.trim() ?? '';
    return fallback.isNotEmpty ? fallback : null;
  }

  void clearConversationModelState(String cascadeId) {
    conversationModels.remove(cascadeId);
    conversationModelHints.remove(cascadeId);
    conversationModelPickSteps.remove(cascadeId);
    conversationModelPickUserSteps.remove(cascadeId);
    runningModelLabels.remove(cascadeId);
    conversationOrchestratorExecutors.remove(cascadeId);
    modelSelectorLocks.remove(cascadeId);
    conversationModelModes.remove(cascadeId);
    bestOfNEnabledConversations.remove(cascadeId);
    bestOfNModelsByConversation.remove(cascadeId);
  }

  void clearAllConversationModelStates() {
    conversationModels.clear();
    conversationModelHints.clear();
    conversationModelPickSteps.clear();
    conversationModelPickUserSteps.clear();
    runningModelLabels.clear();
    conversationOrchestratorExecutors.clear();
    modelSelectorLocks.clear();
    conversationModelModes.clear();
    bestOfNEnabledConversations.clear();
    bestOfNModelsByConversation.clear();
    splitModelOverride = null;
  }

  bool isBestOfNEnabledFor(String? cascadeId) =>
      bestOfNEnabledConversations.contains((cascadeId ?? '').trim());

  List<ModelOption> bestOfNModelsFor(String? cascadeId) {
    final key = (cascadeId ?? '').trim();
    final stored = bestOfNModelsByConversation[key];
    if (stored == null || stored.isEmpty) return const [];
    final scoped = _modelsForCascade(cascadeId);
    return List<ModelOption>.unmodifiable([
      for (final m in stored)
        _resolveFreshModelOption(m, scopedModels: scoped) ?? m,
    ]);
  }

  void setBestOfNEnabled(
    String? cascadeId,
    bool enabled,
    List<ModelOption> availableModels,
  ) {
    final key = (cascadeId ?? '').trim();
    if (!enabled) {
      bestOfNEnabledConversations.remove(key);
      return;
    }
    bestOfNEnabledConversations.add(key);
    final existing = bestOfNModelsByConversation[key];
    if (existing == null || existing.length < 2) {
      final eligible = availableModels
          .where((m) => !m.disabled)
          .take(2)
          .toList();
      if (eligible.isNotEmpty) {
        bestOfNModelsByConversation[key] = eligible;
      }
    }
  }

  void toggleBestOfNModel(String? cascadeId, ModelOption model) {
    final key = (cascadeId ?? '').trim();
    final current = List<ModelOption>.of(
      bestOfNModelsByConversation[key] ?? const [],
    );
    final idx = current.indexWhere((m) => m.id == model.id);
    if (idx >= 0) {
      if (current.length > 1) {
        current.removeAt(idx);
      }
    } else if (current.length < 4) {
      current.add(model);
    }
    bestOfNModelsByConversation[key] = current;
  }

  void handleCustomModelUpdated(
    ModelOption updated, {
    String? oldLabel,
  }) {
    final oldId = oldLabel != null && oldLabel.trim().isNotEmpty
        ? 'custom:${oldLabel.trim()}'
        : updated.id;
    for (final key in conversationModels.keys.toList()) {
      final existing = conversationModels[key];
      if (existing != null &&
          (existing.id == oldId ||
              existing.id == updated.id ||
              (existing.isCustom && existing.label == oldLabel))) {
        conversationModels[key] = updated;
      }
    }
  }

  void handleCustomModelRemoved(String label) {
    final targetId = 'custom:${label.trim()}';
    conversationModels.removeWhere(
      (_, m) => m.id == targetId || (m.isCustom && m.label == label.trim()),
    );
  }

  ModelOption? orchestratorExecutorFor(String? cascadeId) {
    final key = (cascadeId ?? '').trim();
    final stored = conversationOrchestratorExecutors[key];
    if (stored == null) return null;
    return _resolveFreshModelOption(
      stored,
      scopedModels: _modelsForCascade(cascadeId),
    );
  }

  void setOrchestratorExecutor(String? cascadeId, ModelOption? executor) {
    final key = (cascadeId ?? '').trim();
    if (executor == null) {
      conversationOrchestratorExecutors.remove(key);
    } else {
      conversationOrchestratorExecutors[key] = executor;
    }
  }

  void promoteDraftOrchestratorExecutor(String cascadeId) {
    if (cascadeId.isEmpty) return;
    final draft = conversationOrchestratorExecutors.remove('');
    if (draft != null &&
        !conversationOrchestratorExecutors.containsKey(cascadeId)) {
      conversationOrchestratorExecutors[cascadeId] = draft;
    }
    final draftMode = conversationModelModes.remove('');
    if (draftMode != null && !conversationModelModes.containsKey(cascadeId)) {
      conversationModelModes[cascadeId] = draftMode;
    }
  }

  ({String reason, String? modelLabel})? modelSelectorLockFor(
    String? cascadeId,
  ) {
    if (cascadeId != null && cascadeId.isNotEmpty) {
      final specific = modelSelectorLocks[cascadeId];
      if (specific != null) return specific;
    }
    return modelSelectorLocks[''];
  }

  void setModelSelectorLock(
    String? cascadeId, {
    required String reason,
    String? modelLabel,
  }) {
    final key = (cascadeId ?? '').trim();
    final trimmed = reason.trim();
    if (trimmed.isEmpty) {
      modelSelectorLocks.remove(key);
    } else {
      modelSelectorLocks[key] = (
        reason: trimmed,
        modelLabel: modelLabel?.trim().isNotEmpty == true
            ? modelLabel!.trim()
            : null,
      );
    }
  }

  void clearModelSelectorLock(String? cascadeId) {
    modelSelectorLocks.remove((cascadeId ?? '').trim());
  }

  String? activeModelModeIdFor(
    String? cascadeId,
    List<ModelModeOption> modes,
  ) {
    if (modes.isEmpty) return null;
    final key = (cascadeId ?? '').trim();
    final selected = modelForConversation(cascadeId);
    final explicit = conversationModelModes[key];
    if (explicit != null) {
      final matched = modes.where((m) => m.id == explicit).firstOrNull;
      if (matched != null &&
          (matched.defaultModelId.isEmpty ||
              selected == null ||
              selected.id == matched.defaultModelId ||
              selected.modelEnum?.toString() == matched.defaultModelId)) {
        return matched.id;
      }
    }
    if (selected != null) {
      for (final m in modes) {
        if (m.defaultModelId.isNotEmpty &&
            (selected.id == m.defaultModelId ||
                selected.modelEnum?.toString() == m.defaultModelId ||
                selected.label == m.defaultModelId)) {
          return m.id;
        }
      }
    }
    return null;
  }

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
      _activeUserStepIndicesCache = null;
      _turnElapsedCache.clear();
      _cachedActiveGoalsSteps = null;
      _cachedActiveGoals = null;
    }
  }

  Set<ChangeSlice> conversationSlicesFor(String id) => {
    ChangeSlice.conversation,
    if (id == activeCascadeId) ChangeSlice.mainConversation,
    if (id == splitCascadeId || extraPaneCascadeIds.contains(id))
      ChangeSlice.splitConversation,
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
    activeBackgroundTaskSlots = const [];
    activeHasLiveBackgroundTasksUpdate = false;
    activeAccumulatedBackgroundTaskSlots = const [];
    activeGoalSlots = const [];
    allGoalSlots = const [];
    activeHasLiveGoalsUpdate = false;
  }

  static final RegExp _kGoalSlashRe = RegExp(
    r'^\s*/goal(?:\s|$)',
    caseSensitive: false,
  );
  static final RegExp _kGoalPrefixRe = RegExp(
    r'^\s*/goal(?:\s+|$)',
    caseSensitive: false,
  );
  static final RegExp _kGoalWhitespaceRe = RegExp(r'\s+');

  /// Active and completed `/goal` entries for the active conversation, using
  /// live `accumulatedSections` (`active_goal` / `all_goals`) when available
  /// and falling back to scanning conversation `/goal` turns otherwise.
  List<ActiveGoalItem> get activeGoals {
    if (activeHasLiveGoalsUpdate) {
      final byId = <String, ActiveGoalItem>{};
      for (final g in activeGoalSlots) {
        if (g == null) continue;
        byId[g.id] = g.copyWith(isActive: true);
      }
      for (final g in allGoalSlots) {
        if (g == null) continue;
        final existing = byId[g.id];
        if (existing == null) {
          byId[g.id] = g;
        } else {
          byId[g.id] = existing.copyWith(
            title: existing.title.trim().isNotEmpty ? existing.title : g.title,
            isActive: existing.isActive || g.isActive,
            stepIndex: existing.stepIndex >= 0 ? existing.stepIndex : g.stepIndex,
          );
        }
      }
      final merged = byId.values.toList();
      merged.sort((a, b) {
        if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
        return b.stepIndex.compareTo(a.stepIndex);
      });
      return List.unmodifiable(merged);
    }

    final steps = activeSteps;
    if (identical(_cachedActiveGoalsSteps, steps) &&
        _cachedActiveGoals != null) {
      return _cachedActiveGoals!;
    }
    // Single O(N) pass: any later /goal userInput or GOAL_COMPLETE / GOAL_CANCELLED
    // planner response concludes the currently open /goal item.
    final goals = <ActiveGoalItem>[];
    int? openGoalIdx;
    for (var i = 0; i < steps.length; i++) {
      final s = steps[i];
      if (s.kind == ChatStepKind.userInput) {
        final raw = s.text.trim();
        if (!_kGoalSlashRe.hasMatch(raw)) continue;
        if (openGoalIdx != null) {
          goals[openGoalIdx] = goals[openGoalIdx].copyWith(isActive: false);
        }
        final body = raw
            .replaceFirst(_kGoalPrefixRe, '')
            .replaceAll(_kGoalWhitespaceRe, ' ')
            .trim();
        openGoalIdx = goals.length;
        goals.add(
          ActiveGoalItem(
            id: 'goal-${s.index}',
            title: body.isNotEmpty ? body : 'Goal',
            isActive: true,
            stepIndex: s.index,
          ),
        );
      } else if (openGoalIdx != null &&
          s.kind == ChatStepKind.plannerResponse) {
        final txt = s.text;
        if (txt.contains('<!-- GOAL_COMPLETE -->') ||
            txt.contains('<!-- GOAL_CANCELLED -->')) {
          goals[openGoalIdx] = goals[openGoalIdx].copyWith(isActive: false);
          openGoalIdx = null;
        }
      }
    }
    final result = List<ActiveGoalItem>.unmodifiable(goals);
    _cachedActiveGoalsSteps = steps;
    _cachedActiveGoals = result;
    return result;
  }

  /// Number of currently active `/goal` runs in the active conversation.
  int get activeGoalCount => activeGoals.where((g) => g.isActive).length;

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

  bool get splitWaitingForInteraction =>
      stateFor(splitCascadeId).status.toUpperCase().contains('WAITING') ||
      splitStepsByIndex.values.any((s) => s.waitingForInteraction);

  final Map<String, Map<String, ArtifactSnapshot>> _artifactSnapshotsByConv =
      {};

  static String _normalizeArtifactUriKey(String uri) {
    var clean = uri.trim();
    final hash = clean.indexOf('#');
    if (hash >= 0) clean = clean.substring(0, hash);
    // URI schemes/hosts are case-insensitive, but file path segments are not
    // necessarily so (including Cloud/SSH paths on a Windows client).
    return Uri.tryParse(clean)?.toString() ?? clean;
  }

  /// Applies `artifactSnapshotsUpdate` from `StreamAgentStateUpdates`,
  /// caching artifact metadata and `urlArtifactPayload` URLs even when the
  /// remote VM later stops (`ref_ui/main.js`: `OJ`/`PJ`).
  bool applyArtifactSnapshotsUpdate(String cascadeId, Object? rawUpdate) {
    if (cascadeId.isEmpty || rawUpdate is! Map) return false;
    final list =
        (rawUpdate['artifactSnapshots'] ?? rawUpdate['artifact_snapshots'])
            as List<dynamic>?;
    if (list == null || list.isEmpty) return false;
    final map = _artifactSnapshotsByConv.putIfAbsent(cascadeId, () => {});
    var changed = false;
    for (final raw in list) {
      if (raw is! Map) continue;
      final snap = ArtifactSnapshot.fromJson(
        raw.map((k, v) => MapEntry(k.toString(), v)),
      );
      if (snap == null) continue;
      final key = _normalizeArtifactUriKey(snap.artifactAbsoluteUri);
      final prev = map[key];
      if (prev == null ||
          prev.url != snap.url ||
          prev.title != snap.title ||
          prev.summary != snap.summary ||
          prev.artifactName != snap.artifactName ||
          prev.userFacing != snap.userFacing ||
          prev.requestFeedback != snap.requestFeedback) {
        map[key] = snap;
        changed = true;
      }
    }
    return changed;
  }

  ArtifactSnapshot? artifactSnapshotFor(String? cascadeId, String uri) {
    if (cascadeId == null || cascadeId.isEmpty || uri.isEmpty) return null;
    final map = _artifactSnapshotsByConv[cascadeId];
    if (map == null) return null;
    return map[_normalizeArtifactUriKey(uri)];
  }

  String? artifactSnapshotUrlFor(String? cascadeId, String uri) {
    final snap = artifactSnapshotFor(cascadeId, uri);
    final url = snap?.url.trim() ?? '';
    return url.isNotEmpty ? url : null;
  }

  void clearArtifactSnapshots() {
    _artifactSnapshotsByConv.clear();
  }

  final Map<String, Future<void>> _pendingStartCascades = {};

  /// Returns the in-flight `StartCascade` barrier for [cascadeId], if any
  /// (mirrors `vQb` in `ref_ui/main.js`).
  Future<void>? pendingStartCascade(String cascadeId) =>
      _pendingStartCascades[cascadeId];

  /// Registers a barrier for [cascadeId] so `StreamAgentStateUpdates` and
  /// initial trajectory history loads wait until `StartCascade` settles.
  Completer<void> beginStartCascadeBarrier(String cascadeId) {
    final completer = Completer<void>();
    final future = completer.future;
    _pendingStartCascades[cascadeId] = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_pendingStartCascades[cascadeId], future)) {
          _pendingStartCascades.remove(cascadeId);
        }
      }),
    );
    return completer;
  }

  void clearStartCascadeBarriers() {
    _pendingStartCascades.clear();
  }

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

  List<int> get _activeUserStepIndices => _activeUserStepIndicesCache ??= [
    for (final entry in activeStepsByIndex.entries)
      if (entry.value.kind == ChatStepKind.userInput) entry.key,
  ];

  ({int turnStart, int? nextTurnStart}) _turnBoundsForStep(int stepIndex) {
    final users = _activeUserStepIndices;
    if (users.isEmpty) return (turnStart: -1, nextTurnStart: null);
    // Binary search for the first user step index >= stepIndex.
    var lo = 0;
    var hi = users.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (users[mid] < stepIndex) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final turnStart = lo > 0 ? users[lo - 1] : -1;
    final nextIdx = (lo < users.length && users[lo] == stepIndex) ? lo + 1 : lo;
    final nextTurnStart = nextIdx < users.length ? users[nextIdx] : null;
    return (turnStart: turnStart, nextTurnStart: nextTurnStart);
  }

  /// Aggregates token usage across all LLM calls in the current turn
  /// (from the preceding `userInput` step up to the next `userInput` step).
  StepTokenUsage? turnTokenUsageForStep(int stepIndex) {
    if (genCallUsage.isEmpty) return stepTokenUsage[stepIndex];

    final (:turnStart, :nextTurnStart) = _turnBoundsForStep(stepIndex);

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
  TurnElapsedTiming? turnElapsedForStep(int stepIndex) {
    if (_turnElapsedCache.containsKey(stepIndex)) {
      return _turnElapsedCache[stepIndex];
    }
    final target = activeStepsByIndex[stepIndex];
    if (target == null) {
      _turnElapsedCache[stepIndex] = null;
      return null;
    }
    final (:turnStart, nextTurnStart: _) = _turnBoundsForStep(stepIndex);
    final turnUserStep = turnStart >= 0 ? activeStepsByIndex[turnStart] : null;
    DateTime? inputAt = turnUserStep?.startedAt ?? turnUserStep?.completedAt;
    DateTime? outputAt = target.completedAt ?? target.startedAt;

    // Slice only the steps belonging to this turn using binary search on activeSteps.
    final steps = activeSteps;
    var lo = 0;
    var hi = steps.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      final idx = steps[mid].index;
      if (idx < 0 || idx <= turnStart) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    for (var i = lo; i < steps.length; i++) {
      final s = steps[i];
      if (s.index < 0) continue;
      if (s.index > stepIndex) break;
      if (s.isInternalStep) continue;
      final sStart = s.startedAt ?? s.completedAt;
      final sEnd = s.completedAt ?? s.startedAt;
      if (turnUserStep == null &&
          sStart != null &&
          (inputAt == null || sStart.isBefore(inputAt))) {
        inputAt = sStart;
      } else if (inputAt == null && sStart != null) {
        inputAt = sStart;
      }
      if (sEnd != null && (outputAt == null || sEnd.isAfter(outputAt))) {
        outputAt = sEnd;
      }
    }

    final result = (inputAt == null || outputAt == null)
        ? null
        : TurnElapsedTiming(startedAt: inputAt, completedAt: outputAt);
    _turnElapsedCache[stepIndex] = result;
    return result;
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
    lastTurnCompletedStepCount.clear();
    notifiedWaitingStepKeys.clear();
    initialSeededWaitingStepKeys.clear();
    activeTrackedNotFullyIdleIds.clear();
    seededSummaryStreamIds.clear();
    runningModelLabels.clear();
    clearActiveBackgroundTasks();
    activeExecutionStatus = '';
    activeModelRequestStatus = null;
    activeHook = null;
    splitExecutionStatus = '';
    splitModelRequestStatus = null;
    splitActiveHook = null;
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
