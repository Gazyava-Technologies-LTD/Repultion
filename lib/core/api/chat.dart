import 'dart:async';

import 'package:flutter/foundation.dart';

import '../chat/drafts.dart';
import '../chat/history.dart';
import '../chat/queue.dart';
import '../chat/split.dart';
import '../chat/state.dart';
import '../controllers/chat.dart';
import '../models.dart';

mixin ChatApi {
  @protected
  ConversationState get conversationState;

  @protected
  ChatDrafts get chatDrafts;

  @protected
  MessageQueue get messageQueue;

  @protected
  ChatController get chatController;

  @protected
  SplitChatController get splitChat;

  @protected
  ConversationHistory get conversationHistory;

  ProjectItem? get draftProject => conversationState.draftProject;

  List<ProjectItem> get projects => conversationState.projects;

  List<ProjectItem> get visibleProjects => conversationState.visibleProjects;

  List<ConversationSummary> get conversations =>
      conversationState.conversations;

  String? get activeCascadeId => conversationState.activeCascadeId;
  int get conversationSwitchEpoch => conversationState.conversationSwitchEpoch;

  String? get splitCascadeId => conversationState.splitCascadeId;

  bool get splitIsSideQuestion => conversationState.splitIsSideQuestion;

  /// Selected model for the active conversation (or global/remote default on a new draft).
  ModelOption? get selectedModelOption =>
      conversationState.activeSelectedModelOption;

  ModelOption? modelForConversation(String? cascadeId) =>
      conversationState.modelForConversation(cascadeId);

  ModelOption? get activeOrchestratorExecutor =>
      conversationState.orchestratorExecutorFor(activeCascadeId);

  ModelOption? get splitOrchestratorExecutor =>
      conversationState.orchestratorExecutorFor(splitCascadeId);

  ({String reason, String? modelLabel})? get activeModelSelectorLock =>
      conversationState.modelSelectorLockFor(activeCascadeId);

  ({String reason, String? modelLabel})? get splitModelSelectorLock =>
      conversationState.modelSelectorLockFor(splitCascadeId);

  void selectOrchestratorExecutor(
    ModelOption? executor, {
    bool split = false,
  }) {
    final cid = split ? splitCascadeId : activeCascadeId;
    conversationState.setOrchestratorExecutor(cid, executor);
    chatController.notifyConversationSlices(
      split: split,
      cascadeId: cid,
    );
    if (!split) {
      chatController.syncSlashCommands();
    }
  }

  bool get canSendWithActiveModel => messageQueue.canSendWithActiveModel;

  bool get canSendWithSplitModel =>
      messageQueue.canSendWithModel(conversationState.splitSelectedModel);

  /// Client-local model selector lock API mirroring Antigravity 2.0's
  /// `inputComponent.modelSelectorLock`. Confirmed against `ref_ui/main.js`
  /// to be a host/UI-driven lock (no `language_server` RPC currently emits it).
  void setModelSelectorLock(
    String? cascadeId, {
    required String reason,
    String? modelLabel,
  }) {
    conversationState.setModelSelectorLock(
      cascadeId,
      reason: reason,
      modelLabel: modelLabel,
    );
    chatController.notifyConversationSlices(
      split: cascadeId != null && cascadeId == splitCascadeId,
      cascadeId: cascadeId,
    );
  }

  void clearModelSelectorLock(String? cascadeId) {
    conversationState.clearModelSelectorLock(cascadeId);
    chatController.notifyConversationSlices(
      split: cascadeId != null && cascadeId == splitCascadeId,
      cascadeId: cascadeId,
    );
  }

  ModelOption? get splitSelectedModel => conversationState.splitSelectedModel;

  /// Display label of the model currently executing the active conversation's
  /// live turn, or `null` when idle.
  String? get activeRunningModelLabel =>
      (activeGenerating ||
              activeHasExecutionStatus ||
              activeIsCompacting ||
              activeIsCanceling)
          ? conversationState.runningModelLabelFor(
              activeCascadeId,
              steps: activeSteps,
            )
          : null;

  bool get splitWaitingForInteraction =>
      conversationState.splitWaitingForInteraction;

  /// Display label of the model currently executing the split / `/btw`
  /// conversation's live turn, or `null` when idle or awaiting user approval.
  String? get splitRunningModelLabel =>
      (splitIsRunning && !splitWaitingForInteraction)
          ? conversationState.runningModelLabelFor(
              splitCascadeId,
              steps: splitSteps,
            )
          : null;

  List<({String cascadeId, String title})> get sideQuestions =>
      conversationState.sideQuestions;

  String? parentConversationIdFor(String? cascadeId) {
    if (cascadeId == null || cascadeId.isEmpty) return null;
    final recorded = conversationState.sideQuestionParentIds[cascadeId];
    if (recorded != null && recorded.isNotEmpty) return recorded;
    final summaryParent = conversationState
        .summaryFor(cascadeId)
        ?.parentConversationId
        .trim();
    if (summaryParent != null && summaryParent.isNotEmpty) {
      return summaryParent;
    }
    if (cascadeId == conversationState.splitCascadeId) {
      for (final step in conversationState.splitSteps) {
        final src = step.forkSourceCascadeId;
        if (src != null && src.isNotEmpty && src != cascadeId) {
          return src;
        }
      }
    }
    return null;
  }

  int? sideQuestionForkStepCountFor(String? cascadeId) {
    if (cascadeId == null || cascadeId.isEmpty) return null;
    return conversationState.sideQuestionForkStepCounts[cascadeId];
  }

  String? knownTrajectoryIdFor(String? cascadeId) {
    if (cascadeId == null || cascadeId.isEmpty) return null;
    return conversationState.knownTrajectoryIdFor(cascadeId);
  }

  bool isConversationActiveForFilter(ConversationSummary item) =>
      messageQueue.isConversationActiveForFilter(item);

  void recordConversationSnippet(String cascadeId, String rawText) =>
      conversationState.recordConversationSnippet(cascadeId, rawText);

  ({String title, String snippet}) conversationChipInfo(
    String cascadeId, {
    String fallbackTitle = '',
  }) => conversationState.conversationChipInfo(
    cascadeId,
    fallbackTitle: fallbackTitle,
  );

  List<ChatStep> get splitSteps => conversationState.splitSteps;

  List<ChatStep> get splitVisibleSteps => conversationState.splitVisibleSteps;

  bool get loadingConversation => conversationState.loadingConversation;

  bool get loadingOlderSteps => conversationState.loadingOlderSteps;

  bool get hasOlderSteps => conversationState.hasOlderSteps;

  int get activeEarliestLoadedStepIndex =>
      conversationState.activeEarliestLoadedStepIndex;

  int get activeTotalStepCount => conversationState.activeTotalStepCount;

  List<ChatStep> get activeSteps => conversationState.activeSteps;

  List<ChatStep> get activeVisibleSteps => conversationState.activeVisibleSteps;

  String get activeRunStatus => conversationState.activeRunStatus;

  ConversationSummary? get activeConversationSummary =>
      conversationState.activeConversationSummary;

  int get activeBackgroundTaskCount =>
      conversationState.activeBackgroundTaskCount;

  int get activeGoalCount => conversationState.activeGoalCount;

  List<ActiveGoalItem> get activeGoals => conversationState.activeGoals;

  List<BackgroundTaskItem> get activeBackgroundTasks =>
      conversationState.activeBackgroundTasks;

  List<BackgroundTaskItem> get activeRunningBackgroundTasks =>
      conversationState.activeRunningBackgroundTasks;

  Future<String> readBackgroundTaskOutput(BackgroundTaskItem task) =>
      chatController.readBackgroundTaskOutput(task);

  Future<bool> stopBackgroundTask(BackgroundTaskItem task) =>
      chatController.stopBackgroundTask(task);

  Future<bool> stopAllBackgroundTasks() =>
      chatController.stopAllBackgroundTasks();

  bool get activeHasRunningSubagents =>
      conversationState.activeHasRunningSubagents;

  bool get activeIsCloud => conversationState.activeIsCloud;

  bool get activeOpenElsewhere => conversationState.activeOpenElsewhere;

  bool get showOpenElsewhereBanner => conversationState.showOpenElsewhereBanner;

  ContextUsage? get activeContextUsage => conversationState.activeContextUsage;

  StepTokenUsage? tokenUsageForStep(int stepIndex) =>
      conversationState.tokenUsageForStep(stepIndex);

  /// Aggregates token usage across all LLM calls in the current turn
  /// (from the preceding `userInput` step up to the next `userInput` step).
  StepTokenUsage? turnTokenUsageForStep(int stepIndex) =>
      conversationState.turnTokenUsageForStep(stepIndex);

  /// Aggregates token usage across all LLM calls in the active conversation.
  StepTokenUsage? get conversationTokenUsage =>
      conversationState.conversationTokenUsage;

  /// Wall-clock elapsed time for the single turn ending at [stepIndex]
  /// (from its preceding `userInput` to the output step).
  TurnElapsedTiming? turnElapsedForStep(int stepIndex) =>
      conversationState.turnElapsedForStep(stepIndex);

  @visibleForTesting
  int get debugSessionCloudConversationCount =>
      conversationState.debugSessionCloudConversationCount;

  String get activeExecutionStatus => conversationState.activeExecutionStatus;

  ModelRequestStatus? get activeModelRequestStatus =>
      conversationState.activeModelRequestStatus;

  bool get activeHasExecutionStatus =>
      conversationState.activeHasExecutionStatus;

  bool get activeIsCanceling => conversationState.activeIsCanceling;

  ActiveHookStatus? get activeHook => conversationState.activeHook;

  bool get activeIsCheckpointCompacting =>
      conversationState.activeIsCheckpointCompacting;

  bool get activeIsCompacting => conversationState.activeIsCompacting;

  String get splitExecutionStatus => conversationState.splitExecutionStatus;

  ModelRequestStatus? get splitModelRequestStatus =>
      conversationState.splitModelRequestStatus;

  bool get splitHasExecutionStatus => conversationState.splitHasExecutionStatus;

  bool get splitIsCanceling => conversationState.splitIsCanceling;

  ActiveHookStatus? get splitActiveHook => conversationState.splitActiveHook;

  bool get splitIsCheckpointCompacting =>
      conversationState.splitIsCheckpointCompacting;

  bool get splitIsCompacting => conversationState.splitIsCompacting;

  List<FileDiffItem> get activeDiffs => conversationState.activeDiffs;

  bool get busy => conversationState.busy;

  int get newDraftRevision => chatDrafts.newDraftRevision;

  Listenable get draftChanges => chatDrafts.draftChanges;

  Listenable get draftPresenceChanges => chatDrafts.draftPresenceChanges;

  bool hasDraft(String? cascadeId, {bool split = false}) =>
      chatDrafts.hasDraft(cascadeId, split: split);

  ConversationIndicator indicatorFor(ConversationSummary item) =>
      messageQueue.indicatorFor(item);

  String getDraftText(String? cascadeId, {bool split = false}) =>
      chatDrafts.getDraftText(cascadeId, split: split);

  void setDraftText(String? cascadeId, String text, {bool split = false}) =>
      chatDrafts.setDraftText(cascadeId, text, split: split);

  List<PendingAttachment> getDraftAttachments(
    String? cascadeId, {
    bool split = false,
  }) => chatDrafts.getDraftAttachments(cascadeId, split: split);

  void setDraftAttachments(
    String? cascadeId,
    List<PendingAttachment> items, {
    bool split = false,
  }) => chatDrafts.setDraftAttachments(cascadeId, items, split: split);

  void clearDraft(String? cascadeId, {bool split = false}) =>
      chatDrafts.clearDraft(cascadeId, split: split);

  ChatDraftTarget captureChatDraft() => chatDrafts.captureChatDraft();

  ChatDraftTarget? captureSplitDraft(String? cascadeId) =>
      chatDrafts.captureSplitDraft(cascadeId);

  void addChatDraftAttachments(
    ChatDraftTarget target,
    List<PendingAttachment> items,
  ) => chatDrafts.addChatDraftAttachments(target, items);

  bool appendToChatDraft(String snippet, {ChatDraftTarget? target}) =>
      chatDrafts.appendToChatDraft(snippet, target: target);

  bool get splitIsRunning => messageQueue.splitIsRunning;

  List<QueuedChatMessage> get queuedMessages => messageQueue.queuedMessages;

  List<QueuedChatMessage> get splitQueuedMessages =>
      messageQueue.splitQueuedMessages;

  bool get creatingConversation => messageQueue.creatingConversation;

  /// True while the foreground turn is running or waiting for the user.
  bool get activeGenerating => messageQueue.activeGenerating;

  /// True when the conversation is busy (generating, running background tasks, or subagents).
  bool get activeIsRunning => messageQueue.activeIsRunning;

  void dismissQueuedMessage(QueuedChatMessage message) =>
      messageQueue.dismissQueuedMessage(message);

  void retryQueuedMessage(QueuedChatMessage message) =>
      messageQueue.retryQueuedMessage(message);

  Future<void> sendQueuedMessageNow(QueuedChatMessage message) =>
      messageQueue.sendQueuedMessageNow(message);

  Future<void> sendMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) => messageQueue.sendMessage(
    text,
    attachments: attachments,
    forceImmediate: forceImmediate,
  );

  bool beginQueuedMessageEdit(QueuedChatMessage message) =>
      messageQueue.beginQueuedMessageEdit(message);

  void finishQueuedMessageEdit(QueuedChatMessage message, String? newText) =>
      messageQueue.finishQueuedMessageEdit(message, newText);

  void setDraftProject(ProjectItem? proj) =>
      chatController.setDraftProject(proj);

  Future<void> createProjectFromFolder(
    String folderPathOrUri, {
    String? name,
  }) => chatController.createProjectFromFolder(folderPathOrUri, name: name);

  Future<({bool ok, ProjectItem? project, String? error})> createProject({
    List<String> folderPathsOrUris = const [],
    String? name,
    bool isRemote = false,
    bool reportError = true,
  }) => chatController.createProject(
    folderPathsOrUris: folderPathsOrUris,
    name: name,
    isRemote: isRemote,
    reportError: reportError,
  );

  bool Function() captureConversationContext() =>
      chatController.captureConversationContext();

  Future<bool> deleteProject(String projectId) =>
      chatController.deleteProject(projectId);

  void startNewConversationInProject(ProjectItem proj) =>
      chatController.startNewConversationInProject(proj);

  Future<void> selectConversation(String cascadeId) =>
      chatController.selectConversation(cascadeId);

  Future<void> prefetchConversation(String cascadeId) =>
      chatController.prefetchConversation(cascadeId);

  void dismissOpenElsewhereBanner() =>
      chatController.dismissOpenElsewhereBanner();

  Future<void> reloadActiveConversation() =>
      chatController.reloadActiveConversation();

  Future<bool> loadOlderTrajectorySteps({
    int pageSize = 50,
    bool split = false,
  }) => chatController.loadOlderTrajectorySteps(
    pageSize: pageSize,
    split: split,
  );

  void startNewDraft({ProjectItem? project, bool preserveDraft = false}) =>
      chatController.startNewDraft(
        project: project,
        preserveDraft: preserveDraft,
      );

  Future<String?> createNewConversation({String? workspaceUri}) =>
      chatController.createNewConversation(workspaceUri: workspaceUri);

  Future<List<RevertFilePreview>> getRevertPreview(int stepIndex) =>
      chatController.getRevertPreview(stepIndex);

  Future<bool> revertToStep(int stepIndex, {bool conversationOnly = false}) =>
      chatController.revertToStep(
        stepIndex,
        conversationOnly: conversationOnly,
      );

  Future<bool> editAndResendMessage({
    required String cascadeId,
    required int stepIndex,
    required String text,
    List<PendingAttachment> attachments = const [],
  }) => chatController.editAndResendMessage(
    cascadeId: cascadeId,
    stepIndex: stepIndex,
    text: text,
    attachments: attachments,
  );

  bool? feedbackForMessage(String messageId) =>
      chatController.feedbackForMessage(messageId);

  Future<void> sendFeedback(String messageId, {required bool positive}) =>
      chatController.sendFeedback(messageId, positive: positive);

  Future<void> updateConversationAnnotations(
    String cascadeId, {
    String? title,
    bool? pinned,
    bool? starred,
    bool? archived,
  }) => chatController.updateConversationAnnotations(
    cascadeId,
    title: title,
    pinned: pinned,
    starred: starred,
    archived: archived,
  );

  Future<void> submitAskQuestion(
    int stepIndex,
    List<Map<String, dynamic>> responses, {
    bool cancelled = false,
    String? cascadeId,
  }) => chatController.submitAskQuestion(
    stepIndex,
    responses,
    cancelled: cancelled,
    cascadeId: cascadeId,
  );

  Future<void> submitElicitation(
    int stepIndex, {
    required String action,
    String? contentJson,
    String? cascadeId,
  }) => chatController.submitElicitation(
    stepIndex,
    action: action,
    contentJson: contentJson,
    cascadeId: cascadeId,
  );

  Future<bool> approveArtifactFeedback({
    required String artifactUri,
    String artifactName = '',
    String? cascadeId,
  }) => chatController.approveArtifactFeedback(
    artifactUri: artifactUri,
    artifactName: artifactName,
    cascadeId: cascadeId,
  );

  Future<void> cancelActiveCascade() => chatController.cancelActiveCascade();

  Future<List<String>> forceStopCascadeTree({String? cascadeId}) =>
      chatController.forceStopCascadeTree(cascadeId: cascadeId);

  Future<void> deleteConversation(String cascadeId) =>
      chatController.deleteConversation(cascadeId);

  Future<void> forkActiveConversation() =>
      chatController.forkActiveConversation();

  Future<void> forkConversation(String cascadeId) =>
      chatController.forkConversation(cascadeId);

  Future<String?> exportActiveMarkdown() =>
      chatController.exportActiveMarkdown();

  Future<String?> exportConversationMarkdown(String cascadeId) =>
      chatController.exportConversationMarkdown(cascadeId);

  bool isInteractionPending(String? cascadeId, int stepIndex) =>
      conversationState.isInteractionPending(cascadeId, stepIndex);

  bool isInteractionAnswered(String? cascadeId, int stepIndex) =>
      conversationState.isInteractionAnswered(cascadeId, stepIndex);

  @visibleForTesting
  Future<void> checkExpiredAnsweredInteractions() =>
      chatController.checkExpiredAnsweredInteractions();

  @visibleForTesting
  Completer<void> beginStartCascadeBarrier(String cascadeId) =>
      conversationState.beginStartCascadeBarrier(cascadeId);

  Future<void> warmUpCloudEnvironment(
    String cascadeId, {
    String? projectId,
    bool force = false,
  }) => chatController.warmUpCloudEnvironment(
    cascadeId,
    projectId: projectId,
    force: force,
  );

  Future<void> prepareSpareEnvironment({bool force = false}) =>
      chatController.prepareSpareEnvironment(force: force);

  Future<void> respondToInteraction({
    required int stepIndex,
    required Map<String, dynamic> interactionPayload,
    String? cascadeId,
  }) => chatController.respondToInteraction(
    stepIndex: stepIndex,
    interactionPayload: interactionPayload,
    cascadeId: cascadeId,
  );

  Future<void> refreshActiveDiffs() => chatController.refreshActiveDiffs();

  Future<TurnDiffResult?> getTurnDiff(
    int stepIndex, {
    String? cascadeId,
    bool statsOnly = false,
    List<String>? fileUris,
  }) => chatController.getTurnDiff(
    stepIndex,
    cascadeId: cascadeId,
    statsOnly: statsOnly,
    fileUris: fileUris,
  );

  Future<bool> endBattleMode({
    required String sourceConversationId,
    String winnerConversationId = '',
    String endType = 'BATTLE_END_TYPE_WINNER',
    String mergeStrategy = 'MERGE_STRATEGY_SAFE_MERGE',
    bool forceStopRunning = true,
  }) => chatController.endBattleMode(
    sourceConversationId: sourceConversationId,
    winnerConversationId: winnerConversationId,
    endType: endType,
    mergeStrategy: mergeStrategy,
    forceStopRunning: forceStopRunning,
  );

  Future<BattleModeInfo?> eliminateBattleModeArm({
    required String sourceConversationId,
    required String eliminatedConversationId,
  }) => chatController.eliminateBattleModeArm(
    sourceConversationId: sourceConversationId,
    eliminatedConversationId: eliminatedConversationId,
  );

  Future<List<VcsChangeItem>> getBattleWorktreeDiff({
    required String armWorkspaceUri,
    required String parentWorkspaceUri,
  }) => chatController.getBattleWorktreeDiff(
    armWorkspaceUri: armWorkspaceUri,
    parentWorkspaceUri: parentWorkspaceUri,
  );

  Future<ImportedProjectResult?> importProjectFromUrl({
    required String blobId,
    required String signature,
    String gcpGroupName = '',
  }) => chatController.importProjectFromUrl(
    blobId: blobId,
    signature: signature,
    gcpGroupName: gcpGroupName,
  );

  Future<String?> createTrajectoryShare(
    String cascadeId, {
    String? shareStatus,
  }) => chatController.createTrajectoryShare(
    cascadeId,
    shareStatus: shareStatus,
  );

  Future<String?> loadSharedTrajectory(
    String path, {
    bool openAfterLoad = true,
  }) => chatController.loadSharedTrajectory(
    path,
    openAfterLoad: openAfterLoad,
  );

  Future<SuggestedUserInput?> getSuggestedUserInput({String? cascadeId}) =>
      chatController.getSuggestedUserInput(cascadeId: cascadeId);

  Future<InputCompletionResult?> getInputCompletion({
    required String content,
    required int cursor,
    String? cascadeId,
    String? completionId,
  }) => chatController.getInputCompletion(
    content: content,
    cursor: cursor,
    cascadeId: cascadeId,
    completionId: completionId,
  );

  Future<void> sendInputCompletionFeedback({
    required String completionId,
    required int feedback,
    int durationMs = 0,
    String outputTextId = '',
  }) => chatController.sendInputCompletionFeedback(
    completionId: completionId,
    feedback: feedback,
    durationMs: durationMs,
    outputTextId: outputTextId,
  );

  List<ConversationChapter> get activeChapters =>
      chatController.chaptersForConversation(activeCascadeId);

  List<ConversationChapter> chaptersForConversation(String? cascadeId) =>
      chatController.chaptersForConversation(cascadeId);

  Future<List<ConversationChapter>> getChapterTitles(
    List<({int startStepIndex, int endStepIndexExclusive})> ranges, {
    String? cascadeId,
  }) => chatController.getChapterTitles(ranges, cascadeId: cascadeId);

  Future<List<TrajectoryTurnSummary>> getTrajectoryTurns({
    List<int> stepIndices = const [],
    String? cascadeId,
  }) => chatController.getTrajectoryTurns(
    stepIndices: stepIndices,
    cascadeId: cascadeId,
  );

  Future<bool> sendAgentMessage({
    required String recipient,
    required String content,
    String? senderId,
    String displayTitle = '',
    Map<String, dynamic>? sourceMetadata,
  }) => chatController.sendAgentMessage(
    recipient: recipient,
    content: content,
    senderId: senderId,
    displayTitle: displayTitle,
    sourceMetadata: sourceMetadata,
  );

  Future<bool> cancelAgentTurn({
    required String agentId,
    required String sessionId,
    String threadId = '',
    String? queueAction,
  }) => chatController.cancelAgentTurn(
    agentId: agentId,
    sessionId: sessionId,
    threadId: threadId,
    queueAction: queueAction,
  );

  Future<bool> deleteAgentMessage({
    required String conversationId,
    required String messageId,
  }) => chatController.deleteAgentMessage(
    conversationId: conversationId,
    messageId: messageId,
  );

  Future<FileDiffItem?> getCodeActionDiff(int stepIndex, {String? cascadeId}) =>
      chatController.getCodeActionDiff(stepIndex, cascadeId: cascadeId);

  Future<List<BackgroundTaskItem>> refreshBackgroundTasks({
    String? cascadeId,
  }) => chatController.refreshBackgroundTasks(cascadeId: cascadeId);

  Future<String?> saveMediaAsArtifact({
    required String mimeType,
    String inlineDataBase64 = '',
    String uri = '',
    String description = '',
  }) => chatController.saveMediaAsArtifact(
    mimeType: mimeType,
    inlineDataBase64: inlineDataBase64,
    uri: uri,
    description: description,
  );

  Future<bool> deleteMediaArtifact(String uri) =>
      chatController.deleteMediaArtifact(uri);

  void selectSplitModel(ModelOption model) => splitChat.selectSplitModel(model);

  Future<void> openSplitConversation(
    String cascadeId, {
    bool isSideQuestion = false,
  }) => splitChat.openSplitConversation(
    cascadeId,
    isSideQuestion: isSideQuestion,
  );

  void closeSplitConversation({bool notify = true}) =>
      splitChat.closeSplitConversation(notify: notify);

  List<String> get extraPaneCascadeIds => splitChat.extraPaneCascadeIds;

  int get openConversationPaneCount => splitChat.openConversationPaneCount;

  Future<void> pinConversationToMultiPane(String cascadeId) =>
      splitChat.pinConversationToMultiPane(cascadeId);

  void unpinConversationFromMultiPane(String cascadeId) =>
      splitChat.unpinConversationFromMultiPane(cascadeId);

  Future<void> promoteExtraPaneToSplit(String cascadeId) =>
      splitChat.promoteExtraPaneToSplit(cascadeId);

  void clearExtraConversationPanes() => splitChat.clearExtraConversationPanes();

  Future<void> cancelSplitRun() => splitChat.cancelSplitRun();

  Future<void> sendSplitMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) => splitChat.sendSplitMessage(
    text,
    attachments: attachments,
    forceImmediate: forceImmediate,
  );

  /// Runs a `/btw` side question without changing the address of the send
  /// if the user picks a different split conversation during hydration.
  Future<bool> askSideQuestion(
    String question, {
    List<PendingAttachment> attachments = const [],
  }) => splitChat.askSideQuestion(question, attachments: attachments);

  Future<void> refreshConversations() =>
      conversationHistory.refreshConversations();
}
