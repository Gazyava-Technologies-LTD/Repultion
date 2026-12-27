import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../agy_ffi.dart';
import '../models.dart';
import '../session.dart';
import '../updates/integrity.dart' show sha256Bytes;
import 'drafts.dart';
import 'state.dart';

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

typedef AttachmentIdentity = ({String mimeType, String data, String uri});

const int _attachmentDigestPrefixLength = 64 * 1024;

AttachmentIdentity _attachmentIdentity(PendingAttachment attachment) {
  final data = attachment.base64Data.trim();
  return (
    mimeType: attachment.mimeType.trim().toLowerCase(),
    data: data,
    uri: data.isEmpty ? (attachment.effectiveUri ?? '') : '',
  );
}

({String name, String mimeType, int length, String uri, String prefixDigest})
_attachmentRetryKey(PendingAttachment attachment) {
  final data = attachment.base64Data.trim();
  final prefix = data.length > _attachmentDigestPrefixLength
      ? data.substring(0, _attachmentDigestPrefixLength)
      : data;
  final uri = data.isEmpty ? (attachment.effectiveUri ?? '') : '';
  return (
    name: attachment.name,
    mimeType: attachment.mimeType.trim().toLowerCase(),
    length: data.length,
    uri: uri,
    prefixDigest: data.isEmpty ? '' : sha256Bytes(utf8.encode(prefix)),
  );
}

bool _attachmentsMatchByContent(
  List<PendingAttachment> a,
  List<PendingAttachment> b,
) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final left = a[i];
    final right = b[i];
    if (_attachmentRetryKey(left) != _attachmentRetryKey(right)) return false;
    final leftData = left.base64Data.trim();
    final rightData = right.base64Data.trim();
    if (leftData.length > _attachmentDigestPrefixLength &&
        !identical(leftData, rightData) &&
        leftData != rightData) {
      return false;
    }
  }
  return true;
}

String? _extractClientMessageId(Map<String, dynamic> raw) {
  final input = raw['userInput'];
  final meta = raw['metadata'];
  final value =
      raw['clientMessageId'] ??
      raw['client_message_id'] ??
      (input is Map
          ? (input['clientMessageId'] ?? input['client_message_id'])
          : null) ??
      (meta is Map
          ? (meta['clientMessageId'] ?? meta['client_message_id'])
          : null);
  final id = value?.toString().trim() ?? '';
  return id.isEmpty ? null : id;
}

class PendingTurn {
  PendingTurn({
    required this.text,
    required this.attachments,
    required this.baselineMatchingUserInputs,
    required this.baselineSummaryStepCount,
    required this.createdAgentStateEpoch,
    this.clientMessageId,
  });

  final String text;
  final List<AttachmentIdentity> attachments;
  final int baselineMatchingUserInputs;
  final int baselineSummaryStepCount;
  final int createdAgentStateEpoch;
  final String? clientMessageId;
  bool confirmed = false;

  bool matchesStep(ChatStep step) =>
      _matchesStep(step, text, attachments, clientMessageId: clientMessageId);

  static bool _matchesStep(
    ChatStep step,
    String text,
    List<AttachmentIdentity> attachments, {
    String? clientMessageId,
  }) {
    if (step.kind != ChatStepKind.userInput) return false;
    final stepClientId = _extractClientMessageId(step.raw);
    if (clientMessageId != null && stepClientId != null) {
      return clientMessageId == stepClientId;
    }
    return step.text.trim() == text &&
        (text.isNotEmpty || attachments.isNotEmpty) &&
        listEquals(_stepAttachments(step), attachments);
  }

  static List<AttachmentIdentity>? _stepAttachments(ChatStep step) {
    // Displayed steps can contain media copied from the optimistic message.
    final input = step.raw['userInput'];
    if (input is! Map) return null;
    final items = input['items'];
    if (items is List &&
        items.any(
          (item) =>
              item is! Map ||
              item.keys.any((key) => key != 'text' && key != 'item'),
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
          final uri = item['uri'];
          final mime = item['mimeType'] ?? 'image/png';
          if (mime is! String) return null;
          final dataStr = data is String ? data.trim() : '';
          final uriStr = dataStr.isEmpty && uri is String ? uri.trim() : '';
          if (dataStr.isEmpty && uriStr.isEmpty) return null;
          media.add((
            mimeType: mime.trim().toLowerCase(),
            data: dataStr,
            uri: uriStr,
          ));
        }
      }
    }
    return media;
  }

  static bool _hasAmbiguousMediaRepresentation(
    List<AttachmentIdentity> expected,
    List<AttachmentIdentity> actual,
  ) {
    if (expected.length != actual.length) return false;
    var hasCrossRepresentation = false;
    for (var i = 0; i < expected.length; i++) {
      final exp = expected[i];
      final act = actual[i];
      if (exp.mimeType != act.mimeType) return false;
      final expInline = exp.data.isNotEmpty;
      final expUri = !expInline && exp.uri.isNotEmpty;
      final actInline = act.data.isNotEmpty;
      final actUri = !actInline && act.uri.isNotEmpty;
      if ((expInline && actUri) || (expUri && actInline)) {
        hasCrossRepresentation = true;
      } else if (exp != act) {
        return false;
      }
    }
    return hasCrossRepresentation;
  }

  bool isObservedInSteps(Iterable<ChatStep> steps) {
    if (confirmed) return true;
    if (clientMessageId != null &&
        steps.any(
          (step) =>
              step.kind == ChatStepKind.userInput &&
              _extractClientMessageId(step.raw) == clientMessageId,
        )) {
      return true;
    }
    return steps.where(matchesStep).length > baselineMatchingUserInputs;
  }
}

class KnownStepSnapshot {
  int stepCount = 0;
  bool authoritativeEmpty = false;
  final Map<int, String> userInputs = {};
}

class ConversationMessageQueue {
  final List<QueuedChatMessage> messages = [];
  bool ready = false;
  final Set<PendingTurn> pendingTurns = {};
  bool readyBeforeSend = false;
  int inFlight = 0;
}

class MessageQueue {
  MessageQueue({
    required this._readActiveAccount,
    required this._session,
    required this._state,
    required this._drafts,
    required this._readActiveRunStatus,
    required this._readActiveBackgroundTaskCount,
    required this._readActiveHasRunningSubagents,
    required this._buildMessageRequest,
    required this._notify,
    required this._captureChatDraft,
    required this._readActiveGenerating,
    required this._readActiveIsCloud,
    required this._readSelectedModelOption,
    required this._createNewConversation,
    required this._readAccounts,
    required this._setDraftText,
    required this._setDraftAttachments,
    required this._callRetryQueuedMessage,
    required this._rpc,
    required this._refreshConversations,
    required this._reportCaught,
    required this._ensureCloudSyncTimer,
    required this._scheduleNextPoll,
  });

  final AccountProfile Function() _readActiveAccount;
  final ServerSession _session;
  final ConversationState _state;
  final ChatDrafts _drafts;
  final String Function() _readActiveRunStatus;
  final int Function() _readActiveBackgroundTaskCount;
  final bool Function() _readActiveHasRunningSubagents;
  final Map<String, dynamic> Function({
    required bool isCloud,
    required ModelOption? model,
  })
  _buildMessageRequest;
  final NotifyChanges _notify;
  final ChatDraftTarget Function() _captureChatDraft;
  final bool Function() _readActiveGenerating;
  final bool Function() _readActiveIsCloud;
  final ModelOption? Function() _readSelectedModelOption;
  final Future<String?> Function({String? workspaceUri}) _createNewConversation;
  final List<AccountProfile> Function() _readAccounts;
  final void Function(String?, String, {bool split}) _setDraftText;
  final void Function(String?, List<PendingAttachment>) _setDraftAttachments;
  final void Function(QueuedChatMessage) _callRetryQueuedMessage;
  final RpcCall _rpc;
  final Future<void> Function() _refreshConversations;
  final ReportCaught _reportCaught;
  final void Function(String) _ensureCloudSyncTimer;
  final void Function({bool onlyIfFaster}) _scheduleNextPoll;

  final _profileMessageQueues =
      <String, Map<String, ConversationMessageQueue>>{};

  Map<String, ConversationMessageQueue> get messageQueues =>
      _profileMessageQueues.putIfAbsent(_readActiveAccount().id, () => {});

  final Map<String, KnownStepSnapshot> knownSteps = {};
  final Map<String, int> agentStateEpochs = {};
  ({ChatStep step, PendingTurn turn})? _optimisticMain;
  ({ChatStep step, PendingTurn turn})? _optimisticSplit;
  int _clientMessageSeq = 0;

  String _generateClientMessageId() =>
      'agy-${DateTime.now().microsecondsSinceEpoch}-${++_clientMessageSeq}';

  bool get splitIsRunning {
    if (!_session.serverStatus.isRunning) return false;
    final id = _state.splitCascadeId;
    if (id == null) return false;
    final run = _state.stateFor(id);
    return messageQueues[id]?.pendingTurns.isNotEmpty == true ||
        !run.idle ||
        (run.status.isEmpty &&
            _state.splitStepsByIndex.values.lastOrNull?.isRunning == true);
  }

  List<QueuedChatMessage> get queuedMessages =>
      _messagesFor(_state.activeCascadeId);

  List<QueuedChatMessage> get splitQueuedMessages =>
      _messagesFor(_state.splitCascadeId);

  List<QueuedChatMessage> _messagesFor(String? id) =>
      List.unmodifiable(messageQueues[id]?.messages ?? const []);

  bool get creatingConversation =>
      _state.activeCascadeId == null &&
      _state.startingConversations.contains(_drafts.draftKey(null));

  /// True while the foreground turn is running or waiting for the user.
  bool get activeGenerating =>
      _session.serverStatus.isRunning &&
      (messageQueues[_state.activeCascadeId]?.pendingTurns.isNotEmpty == true ||
          runStatusIsActive(_readActiveRunStatus()) ||
          _state.activeWaitingForInteraction ||
          (!_state.activeFullyIdle &&
              _readActiveBackgroundTaskCount() == 0 &&
              !_readActiveHasRunningSubagents()));

  /// True when the conversation is busy (generating, running background tasks, or subagents).
  bool get activeIsRunning =>
      _session.serverStatus.isRunning &&
      (messageQueues[_state.activeCascadeId]?.pendingTurns.isNotEmpty == true ||
          !_state.activeFullyIdle ||
          runStatusIsActive(_readActiveRunStatus()) ||
          _readActiveBackgroundTaskCount() > 0 ||
          _readActiveHasRunningSubagents());

  /// Resolves the sidebar indicator for [item] (active, background, or Cloud).
  /// Priority: waitingForUser > generating > backgroundTask > draft > none.
  ConversationIndicator indicatorFor(ConversationSummary item) {
    final id = item.cascadeId;
    final serverRunning = _session.serverStatus.isRunning;
    final liveRun = _state.conversationRunStates[id];
    final summary = _state.summaryFor(id) ?? item;

    final liveStatusUpper = liveRun?.status.trim().toUpperCase() ?? '';
    final isWaiting =
        serverRunning &&
        (summary.isWaitingForUser ||
            liveStatusUpper.contains('WAITING') ||
            (id == _state.activeCascadeId &&
                _state.activeWaitingForInteraction));
    if (isWaiting) return ConversationIndicator.waitingForUser;

    final hasPendingTurn =
        serverRunning &&
        messageQueues[id]?.pendingTurns.isNotEmpty == true;
    final bgCount = summary.backgroundTaskCount;
    final hasSubagents = summary.hasRunningSubagents;
    final liveGenerating =
        liveRun != null &&
        !liveRun.idle &&
        (bgCount == 0 ||
            hasSubagents ||
            summary.isActivelyGenerating ||
            ((id == _state.activeCascadeId || id == _state.splitCascadeId) &&
                runStatusIsActive(liveRun.status) &&
                !(bgCount > 0 && runStatusIsIdle(summary.status))));
    final isGenerating =
        serverRunning &&
        (hasPendingTurn || summary.isActivelyGenerating || liveGenerating);
    if (isGenerating) return ConversationIndicator.generating;

    if (serverRunning && bgCount > 0) {
      return ConversationIndicator.backgroundTask;
    }

    if (_drafts.hasDraft(id)) {
      return ConversationIndicator.draft;
    }

    return ConversationIndicator.none;
  }

  bool isConversationGenerating(String cascadeId) {
    if (messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true) {
      return true;
    }
    final run = _state.stateFor(cascadeId);
    if (runStatusIsActive(run.status)) {
      return true;
    }
    final summary = _state.summaryFor(cascadeId);
    if (!run.idle &&
        (summary?.backgroundTaskCount ?? 0) == 0 &&
        summary?.hasRunningSubagents != true) {
      return true;
    }
    if (run.status.isEmpty) {
      if (cascadeId == _state.activeCascadeId &&
          _state.activeStepsByIndex.values.lastOrNull?.isRunning == true) {
        return true;
      }
      if (cascadeId == _state.splitCascadeId &&
          _state.splitStepsByIndex.values.lastOrNull?.isRunning == true) {
        return true;
      }
    }
    return false;
  }

  Future<void> sendSplitMessageForId(
    String cascadeId,
    String text,
    ModelOption? model, {
    bool forceImmediate = false,
  }) async {
    final trimmed = text.trim();
    if (_session.disposed ||
        _session.switchingProfile ||
        trimmed.isEmpty ||
        !_session.serverStatus.isRunning) {
      return;
    }
    if (_retryUnconfirmedSend(cascadeId, trimmed, const [])) return;
    final request = _buildMessageRequest(
      isCloud: _state.isCloudConversation(cascadeId),
      model: model,
    );
    if (!forceImmediate &&
        _session.settings.queuedMessageDelivery != 'immediate' &&
        (isConversationGenerating(cascadeId) ||
            messageQueues.containsKey(cascadeId))) {
      final queue = messageQueues.putIfAbsent(
        cascadeId,
        ConversationMessageQueue.new,
      );
      queue.messages.add(
        QueuedChatMessage._(cascadeId, trimmed, const [], request),
      );
      _notify({
        ..._state.conversationSlicesFor(cascadeId),
        ChangeSlice.sidebar,
      });
      unawaited(_dispatchQueuedMessage(cascadeId));
      return;
    }
    await _sendDirectMessage(cascadeId, trimmed, const [], request);
  }

  void dismissQueuedMessage(QueuedChatMessage message) {
    final id = message._cascadeId;
    final queue = messageQueues[id];
    if (queue == null ||
        message.sending ||
        message._editing ||
        !queue.messages.remove(message)) {
      return;
    }
    _pruneMessageQueue(id, queue);
    _notify(_state.conversationSlicesFor(id));
    unawaited(_dispatchQueuedMessage(id));
  }

  void retryQueuedMessage(QueuedChatMessage message) {
    final id = message._cascadeId;
    final queue = messageQueues[id];
    if (queue == null ||
        message.sending ||
        message._editing ||
        message.error == null ||
        !queue.messages.contains(message) ||
        !_session.serverStatus.isRunning) {
      return;
    }
    if (!queue.ready &&
        queue.pendingTurns.isEmpty &&
        _state.stateFor(id).idle) {
      queue.ready = true;
    }
    message._error = null;
    _notify(_state.conversationSlicesFor(id));
    unawaited(_dispatchQueuedMessage(id));
  }

  void _pruneMessageQueue(String id, ConversationMessageQueue queue) {
    if (queue.ready &&
        queue.pendingTurns.isEmpty &&
        queue.inFlight == 0 &&
        queue.messages.isEmpty) {
      messageQueues.remove(id);
    }
  }

  int agentStateEpochFor(String cascadeId) => agentStateEpochs[cascadeId] ?? 0;

  void bumpAgentStateEpoch(String cascadeId) {
    agentStateEpochs[cascadeId] = (agentStateEpochs[cascadeId] ?? 0) + 1;
  }

  void markAuthoritativeEmpty(String cascadeId) {
    final snap = knownSteps[cascadeId] ??= KnownStepSnapshot();
    snap.stepCount = 0;
    snap.authoritativeEmpty = true;
    snap.userInputs.clear();
  }

  void recordKnownSteps(String cascadeId, SplayTreeMap<int, ChatStep> steps) {
    final snap = knownSteps[cascadeId] ??= KnownStepSnapshot();
    snap.stepCount = steps.isEmpty ? 0 : steps.keys.last + 1;
    if (steps.isNotEmpty) {
      snap.authoritativeEmpty = false;
    }
    snap.userInputs
      ..clear()
      ..addEntries([
        for (final entry in steps.entries)
          if (entry.value.kind == ChatStepKind.userInput)
            MapEntry(entry.key, entry.value.text.trim()),
      ]);
  }

  void recordKnownStepUpdate(String cascadeId, int stepIdx, ChatStep step) {
    final snap = knownSteps[cascadeId] ??= KnownStepSnapshot();
    snap.authoritativeEmpty = false;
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
    ConversationMessageQueue queue, {
    String? clientMessageId,
  }) {
    final trimmed = text.trim();
    final media = [
      for (final attachment in attachments)
        if (attachment.hasSendableMedia) _attachmentIdentity(attachment),
    ];
    var baselineMatchingUserInputs = 0;
    var knownStepCount = 0;
    final steps =
        cascadeId == _state.activeCascadeId && !_state.loadingConversation
        ? _state.activeStepsByIndex
        : (cascadeId == _state.splitCascadeId &&
                  _state.splitStepsByIndex.isNotEmpty
              ? _state.splitStepsByIndex
              : null);
    if (steps != null) {
      knownStepCount = steps.isEmpty ? 0 : steps.keys.last + 1;
      baselineMatchingUserInputs = steps.values
          .where(
            (step) => PendingTurn._matchesStep(
              step,
              trimmed,
              media,
              clientMessageId: clientMessageId,
            ),
          )
          .length;
    } else {
      final snap = knownSteps[cascadeId];
      if (snap != null) {
        knownStepCount = snap.stepCount;
        baselineMatchingUserInputs = snap.userInputs.values
            .where((text) => text == trimmed)
            .length;
      }
    }

    for (final existing in queue.pendingTurns) {
      if (existing.text == trimmed &&
          listEquals(existing.attachments, media) &&
          (clientMessageId == null || existing.clientMessageId == null)) {
        baselineMatchingUserInputs++;
      }
    }

    final snap = knownSteps[cascadeId];
    final hasAuthoritativeLoadedSteps =
        steps != null &&
        !_state.failedHistoryLoads.contains(cascadeId) &&
        (steps.isNotEmpty ||
            (snap != null && snap.authoritativeEmpty && snap.stepCount == 0));
    final summaryStepCount = _state.summaryFor(cascadeId)?.stepCount ?? 0;
    final baselineSummaryStepCount = hasAuthoritativeLoadedSteps
        ? knownStepCount
        : (summaryStepCount > knownStepCount
              ? summaryStepCount
              : knownStepCount);

    return PendingTurn(
      text: trimmed,
      attachments: media,
      baselineMatchingUserInputs: baselineMatchingUserInputs,
      baselineSummaryStepCount: baselineSummaryStepCount,
      createdAgentStateEpoch: agentStateEpochFor(cascadeId),
      clientMessageId: clientMessageId,
    );
  }

  List<PendingTurn> observedPendingTurns(
    String cascadeId,
    Iterable<ChatStep> steps,
  ) {
    final queue = messageQueues[cascadeId];
    if (queue == null || queue.pendingTurns.isEmpty) return const [];
    return [
      for (final turn in queue.pendingTurns)
        if (turn.isObservedInSteps(steps)) turn,
    ];
  }

  bool hasObservedPendingTurn(String cascadeId, Iterable<ChatStep> steps) =>
      observedPendingTurns(cascadeId, steps).isNotEmpty;

  bool hasObservedIdleAfterPendingTurns(String cascadeId, int startEpoch) {
    final currentEpoch = agentStateEpochFor(cascadeId);
    if (currentEpoch <= startEpoch || !_state.stateFor(cascadeId).idle) {
      return false;
    }
    final queue = messageQueues[cascadeId];
    if (queue == null || queue.pendingTurns.isEmpty) return false;
    for (final turn in queue.pendingTurns) {
      if (currentEpoch <= turn.createdAgentStateEpoch) return false;
    }
    return true;
  }

  bool hasObservedSummaryStepCount(String cascadeId, int stepCount) {
    final queue = messageQueues[cascadeId];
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
    if (cascadeId == _state.activeCascadeId &&
        !_state.loadingConversation &&
        turn.isObservedInSteps(_state.activeStepsByIndex.values)) {
      return true;
    }
    if (cascadeId == _state.splitCascadeId &&
        _state.splitStepsByIndex.isNotEmpty &&
        turn.isObservedInSteps(_state.splitStepsByIndex.values)) {
      return true;
    }
    final summary = _state.summaryFor(cascadeId);
    if (summary != null && summary.stepCount > turn.baselineSummaryStepCount) {
      return true;
    }
    return false;
  }

  void updateQueueReadiness(
    String id, {
    required bool ready,
    bool turnObserved = false,
    Iterable<PendingTurn>? observedTurns,
    int? observedSummaryStepCount,
    int? runningBeforeEpoch,
    String? clientMessageId,
  }) {
    if (_session.switchingProfile) return;
    final profileId = _readActiveAccount().id;
    final queue = messageQueues[id];
    if (queue == null) return;
    if (observedTurns != null) {
      queue.pendingTurns.removeAll(observedTurns);
    }
    if (observedSummaryStepCount != null) {
      queue.pendingTurns.removeWhere(
        (turn) => observedSummaryStepCount > turn.baselineSummaryStepCount,
      );
    }
    if (runningBeforeEpoch != null) {
      queue.pendingTurns.removeWhere(
        (turn) =>
            (clientMessageId == null ||
                turn.clientMessageId == null ||
                turn.clientMessageId == clientMessageId) &&
            turn.createdAgentStateEpoch < runningBeforeEpoch,
      );
    }
    if (turnObserved && clientMessageId != null) {
      queue.pendingTurns.removeWhere(
        (turn) => turn.clientMessageId == clientMessageId,
      );
    }
    if (ready && queue.pendingTurns.isNotEmpty) return;
    queue.ready = ready;
    if (ready) {
      _pruneMessageQueue(id, queue);
      // Apply every event in the current backend batch before sending.
      scheduleMicrotask(() {
        if (profileId == _readActiveAccount().id) {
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
    final queues = messageQueues;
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
    if (!identical(messageQueues, queues)) return;
    _pruneMessageQueue(id, queue);
    _notify(_state.conversationSlicesFor(id));
    if (error == null) unawaited(_dispatchQueuedMessage(id));
  }

  Future<void> sendMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) async {
    final trimmed = text.trim();
    if (_session.disposed ||
        _session.switchingProfile ||
        !_session.serverStatus.isRunning) {
      return;
    }
    final validAttachments = [
      for (final attachment in attachments)
        if (attachment.hasSendableMedia) attachment,
    ];
    if (validAttachments.length != attachments.length) {
      _reportCaught(
        'SEND_MEDIA',
        StateError(
          'Dropped ${attachments.length - validAttachments.length} attachment(s) without inlineData or uri',
        ),
        null,
        'WARN',
      );
    }
    if (trimmed.isEmpty && validAttachments.isEmpty) {
      return;
    }

    final context = _session.serverContext;
    final sourceDraft = _captureChatDraft();
    final selectedId = _state.activeCascadeId;
    final wasActivelyGenerating = selectedId != null && _readActiveGenerating();
    final isCloudConv = _readActiveIsCloud();
    final model = _readSelectedModelOption();
    final request = _buildMessageRequest(isCloud: isCloudConv, model: model);
    final staged = List<PendingAttachment>.unmodifiable(validAttachments);

    var cascadeId = selectedId;
    if (cascadeId == null) {
      if (!_state.startingConversations.add(sourceDraft.key)) return;
      _notify({ChangeSlice.mainConversation});
      try {
        cascadeId = await _createNewConversation();
      } finally {
        _state.startingConversations.remove(sourceDraft.key);
        if (sourceDraft.key.$1 == _readActiveAccount().id) {
          _notify({ChangeSlice.mainConversation});
        }
      }
      if (_session.disposed) return;
      if (cascadeId == null ||
          context != _session.serverContext ||
          sourceDraft.accountRevision != _state.conversationAccountRevision) {
        if ((_drafts.draftRevisions[sourceDraft.key] ?? 0) ==
                sourceDraft.revision &&
            _readAccounts().any(
              (account) => account.id == sourceDraft.key.$1,
            )) {
          final current = _drafts.draftTexts[sourceDraft.key] ?? '';
          _drafts.writeDraftText(
            sourceDraft.key,
            [trimmed, current].where((text) => text.isNotEmpty).join('\n'),
          );
          _drafts.writeDraftAttachments(sourceDraft.key, [
            ...?_drafts.draftAttachments[sourceDraft.key],
            ...staged,
          ]);
        }
        return;
      }
      if (_drafts.newDraftRevision == sourceDraft.newDraftRevision &&
          (_drafts.draftRevisions[sourceDraft.key] ?? 0) ==
              sourceDraft.revision) {
        _drafts.recordCreatedConversation(sourceDraft, cascadeId);
        _drafts.moveDraft(sourceDraft.key, _drafts.draftKey(cascadeId));
      }
    }
    if (_retryUnconfirmedSend(cascadeId, trimmed, staged)) return;

    final cached = _state.sessionCloudConversations[cascadeId];
    if (trimmed.isNotEmpty && cached?.title == 'Cloud Conversation') {
      final shortTitle = trimmed.length > 48
          ? '${trimmed.substring(0, 48)}…'
          : trimmed;
      _state.sessionCloudConversations[cascadeId] = ConversationSummary(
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
        (wasActivelyGenerating || messageQueues.containsKey(cascadeId))) {
      final queue = messageQueues.putIfAbsent(
        cascadeId,
        ConversationMessageQueue.new,
      );
      queue.messages.add(
        QueuedChatMessage._(cascadeId, trimmed, staged, request),
      );
      _notify({
        ..._state.conversationSlicesFor(cascadeId),
        ChangeSlice.sidebar,
      });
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

  static final RegExp _conversationMentionPattern = RegExp(
    r'@\[([^\]]+)\]\(conversation://([^)\s]+)\)',
  );

  /// Converts serialized user text into `TextOrScopeItem` entries so inserted
  /// `/btw` side questions (`@[Title](conversation://<id>)`) are delivered to
  /// `language_server` as structured `ConversationScopeItem` context items.
  @visibleForTesting
  static List<Map<String, dynamic>> buildUserMessageItems(String text) {
    if (text.isEmpty) return const [];
    final matches = _conversationMentionPattern.allMatches(text).toList();
    if (matches.isEmpty) {
      return [
        {'text': text},
      ];
    }
    final items = <Map<String, dynamic>>[];
    var cursor = 0;
    for (final m in matches) {
      if (m.start > cursor) {
        items.add({'text': text.substring(cursor, m.start)});
      }
      final title = m.group(1)!.trim();
      final cid = m.group(2)!.trim();
      items.add({
        'item': {
          'conversation': {'id': cid, 'title': title},
        },
      });
      cursor = m.end;
    }
    if (cursor < text.length) {
      items.add({'text': text.substring(cursor)});
    }
    return items;
  }

  Future<void> _sendDirectMessage(
    String cascadeId,
    String text,
    List<PendingAttachment> attachments,
    Map<String, dynamic> request, {
    ChatDraftTarget? recoveryDraft,
  }) async {
    final queues = messageQueues;
    final queue = queues.putIfAbsent(
      cascadeId,
      () =>
          ConversationMessageQueue()
            ..ready = !isConversationGenerating(cascadeId),
    );
    final message = QueuedChatMessage._(cascadeId, text, attachments, request);
    final error = await _transmitMessage(message, queue);
    if (_session.disposed || !identical(queues[cascadeId], queue)) return;
    final current =
        identical(messageQueues, queues) && !_session.switchingProfile;
    if (error != null) {
      if (current && cascadeId == _state.activeCascadeId) {
        _session.lastError = error.toString();
      }
      if (current &&
          message._unconfirmedTurn == null &&
          recoveryDraft != null &&
          cascadeId == _state.activeCascadeId &&
          queue.messages.isEmpty &&
          _drafts.isCurrentDraft(recoveryDraft) &&
          !_drafts.draftTexts.containsKey(recoveryDraft.key) &&
          !_drafts.draftAttachments.containsKey(recoveryDraft.key)) {
        _setDraftText(cascadeId, text);
        _setDraftAttachments(cascadeId, attachments);
      } else {
        queue.messages.add(message.._error = error.toString());
      }
    }
    if (!current) return;
    _pruneMessageQueue(cascadeId, queue);
    _notify(_state.conversationSlicesFor(cascadeId));
    if (error == null) unawaited(_dispatchQueuedMessage(cascadeId));
  }

  ChatStep _optimisticMessage(
    String text,
    List<PendingAttachment> attachments, {
    String? clientMessageId,
  }) {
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
      raw: clientMessageId == null
          ? const {}
          : {'clientMessageId': clientMessageId},
    );
  }

  static bool _attachmentsMatchForConfirm(ChatStep optimistic, ChatStep step) {
    // LS echo updates can omit media fields, persist inlineData to a file URI,
    // re-encode images, or reorder media. Match by attachment count (without
    // byte-for-byte comparison) while letting empty echo media fall back so
    // confirmUserStep can preserve optimistic previews.
    if (step.mediaBase64.isEmpty) return true;
    return optimistic.mediaBase64.length == step.mediaBase64.length;
  }

  ChatStep confirmUserStep(ChatStep step, {bool split = false}) {
    final optimistic = split
        ? _state.optimisticSplitStep
        : _state.optimisticUserStep;
    if (optimistic == null) return step;
    final tracked = split ? _optimisticSplit : _optimisticMain;
    final activeTurn = (tracked != null && identical(tracked.step, optimistic))
        ? tracked.turn
        : null;
    if (optimistic.text.trim().isNotEmpty && step.text.trim().isEmpty) {
      return step;
    }
    final optClientId =
        _extractClientMessageId(optimistic.raw) ?? activeTurn?.clientMessageId;
    final stepClientId = _extractClientMessageId(step.raw);
    if (optClientId != null && stepClientId != null) {
      if (optClientId != stepClientId) return step;
    } else {
      if (optimistic.text.trim() != step.text.trim() ||
          !_attachmentsMatchForConfirm(optimistic, step)) {
        return step;
      }
      if (activeTurn != null &&
          step.index >= 0 &&
          step.index < activeTurn.baselineSummaryStepCount) {
        return step;
      }
    }
    activeTurn?.confirmed = true;
    if (split) {
      _state.optimisticSplitStep = null;
      _optimisticSplit = null;
    } else {
      _state.optimisticUserStep = null;
      _optimisticMain = null;
    }
    _state.invalidateSteps(split: split);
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
      inlineChecklistItems: step.inlineChecklistItems,
      inlineFocus: step.inlineFocus,
      raw: step.raw,
    );
  }

  bool _retryUnconfirmedSend(
    String cascadeId,
    String text,
    List<PendingAttachment> attachments,
  ) {
    final message = messageQueues[cascadeId]?.messages
        .where(
          (item) =>
              item._unconfirmedTurn?.text == text &&
              _attachmentsMatchByContent(item.attachments, attachments),
        )
        .firstOrNull;
    if (message == null) return false;
    _callRetryQueuedMessage(message);
    return true;
  }

  @visibleForTesting
  Future<bool> reconcileSendForTest(
    String cascadeId,
    PendingTurn turn,
    bool Function() current,
  ) => _reconcileSend(cascadeId, turn, current);

  Future<bool> _reconcileSend(
    String cascadeId,
    PendingTurn turn,
    bool Function() current,
  ) async {
    final params = {'cascadeId': cascadeId};
    Future<Map<String, dynamic>> readSteps() => _rpc(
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
      await _rpc(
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
      final ChatStep step;
      try {
        step = ChatStep.fromJson(index, raw);
      } catch (e, st) {
        _reportCaught('QUEUE_HISTORY_STEP', e, st);
        final couldBeUserInput =
            raw['userInput'] != null ||
            (raw['type']?.toString().toUpperCase().contains('USER_INPUT') ??
                false);
        if (couldBeUserInput && index >= turn.baselineSummaryStepCount) {
          ambiguous = true;
        }
        continue;
      }
      if (step.kind != ChatStepKind.userInput ||
          step.text.trim() != turn.text) {
        continue;
      }
      if (turn.matchesStep(step)) {
        if (index < turn.baselineSummaryStepCount) {
          earlierMatches++;
        } else {
          newMatches++;
        }
      } else if (index >= turn.baselineSummaryStepCount) {
        final stepClientId = _extractClientMessageId(step.raw);
        if (turn.clientMessageId != null &&
            stepClientId != null &&
            turn.clientMessageId != stepClientId) {
          continue;
        }
        final media = PendingTurn._stepAttachments(step);
        ambiguous |=
            media == null ||
            (media.isEmpty && turn.attachments.isNotEmpty) ||
            PendingTurn._hasAmbiguousMediaRepresentation(
              turn.attachments,
              media,
            );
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
    final responseStatus =
        (response['status'] ??
                (trajectory is Map ? trajectory['status'] : null))
            ?.toString();
    if (responseStatus != null && runStatusIsActive(responseStatus)) {
      throw StateError(
        'The conversation is still active. Check the previous send again when it is idle.',
      );
    }
    final runState = _state.conversationRunStates[cascadeId];
    final summary = _state.summaryFor(cascadeId);
    final summaryActive =
        summary != null &&
        (summary.notFullyIdle ||
            summary.isRunning ||
            summary.isWaitingForUser ||
            runStatusIsActive(summary.status));
    if (runState != null) {
      if (!runState.idle || runStatusIsActive(runState.status)) {
        throw StateError(
          'The conversation is still active. Check the previous send again when it is idle.',
        );
      }
    } else if (summaryActive) {
      throw StateError(
        'The conversation is still active. Check the previous send again when it is idle.',
      );
    }
    final hasFreshEpoch =
        agentStateEpochFor(cascadeId) > turn.createdAgentStateEpoch;
    final knownIdle =
        (responseStatus != null && runStatusIsIdle(responseStatus)) ||
        (hasFreshEpoch &&
            ((runState != null &&
                    runState.idle &&
                    runStatusIsIdle(runState.status)) ||
                (runState == null &&
                    summary != null &&
                    !summaryActive &&
                    runStatusIsIdle(summary.status))));
    if (!knownIdle) {
      String? trajStatus;
      var staleContext = false;
      try {
        final trajResp = await _rpc(
          'GetCascadeTrajectory',
          params,
          kLanguageServerService,
          const Duration(seconds: 5),
        );
        if (!current()) {
          staleContext = true;
        } else {
          _state.recordTrajectoryId(cascadeId, extractTrajectoryId(trajResp));
          final nested = trajResp['trajectory'];
          trajStatus =
              (trajResp['status'] ?? (nested is Map ? nested['status'] : null))
                  ?.toString();
        }
      } catch (e) {
        if (!current()) {
          staleContext = true;
        } else {
          _reportCaught('RECONCILE_SEND', e, null, 'DEBUG');
        }
      }
      if (staleContext || !current()) {
        throw StateError('Account changed while checking the previous send.');
      }
      if (trajStatus != null && runStatusIsActive(trajStatus)) {
        throw StateError(
          'The conversation is still active. Check the previous send again when it is idle.',
        );
      }
      if (trajStatus == null || !runStatusIsIdle(trajStatus)) {
        throw StateError(
          'Could not verify whether the conversation is idle before retrying the previous send.',
        );
      }
    }
    return false;
  }

  Future<Object?> _transmitMessage(
    QueuedChatMessage message,
    ConversationMessageQueue queue,
  ) async {
    final cascadeId = message._cascadeId;
    final context = _session.serverContext;
    bool current() =>
        !_session.disposed &&
        !_session.switchingProfile &&
        context == _session.serverContext &&
        identical(messageQueues[cascadeId], queue);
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
          message._unconfirmedTurn = null;
          queue.pendingTurns.remove(unconfirmed);
          queue.ready =
              queue.pendingTurns.isEmpty && _state.stateFor(cascadeId).idle;
          unawaited(_refreshConversations());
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
    final sendableAttachments = [
      for (final attachment in attachments)
        if (attachment.hasSendableMedia) attachment,
    ];
    if (sendableAttachments.length != attachments.length) {
      _reportCaught(
        'SEND_MEDIA',
        StateError(
          'Dropped ${attachments.length - sendableAttachments.length} attachment(s) without inlineData or uri',
        ),
        null,
        'WARN',
      );
    }
    if (text.isEmpty && sendableAttachments.isEmpty) {
      return StateError(
        'Cannot send an empty message without valid attachments.',
      );
    }
    final clientMessageId =
        _extractClientMessageId(message._request) ?? _generateClientMessageId();
    final turn = _createPendingTurn(
      cascadeId,
      text,
      sendableAttachments,
      queue,
      clientMessageId: clientMessageId,
    );
    if (queue.pendingTurns.isEmpty) queue.readyBeforeSend = queue.ready;
    queue.ready = false;
    queue.pendingTurns.add(turn);
    queue.inFlight++;
    final optimistic = _optimisticMessage(
      text,
      sendableAttachments,
      clientMessageId: clientMessageId,
    );
    if (_state.activeCascadeId == cascadeId) {
      _state.optimisticUserStep = optimistic;
      _optimisticMain = (step: optimistic, turn: turn);
      _state.invalidateSteps(split: false);
    }
    if (_state.splitCascadeId == cascadeId) {
      _state.optimisticSplitStep = optimistic;
      _optimisticSplit = (step: optimistic, turn: turn);
      _state.invalidateSteps(split: true);
    }

    try {
      if (_state.activeCascadeId == cascadeId && _readActiveIsCloud()) {
        _ensureCloudSyncTimer(cascadeId);
      }
      final response = _rpc('SendUserCascadeMessage', {
        ...message._request,
        'cascadeId': cascadeId,
        'clientMessageId': clientMessageId,
        'items': buildUserMessageItems(text),
        if (sendableAttachments.isNotEmpty)
          'media': [
            for (final attachment in sendableAttachments)
              attachment.toMediaJson(),
          ],
      });
      _notify({
        ..._state.conversationSlicesFor(cascadeId),
        ChangeSlice.sidebar,
      });
      _scheduleNextPoll();
      final rpcResp = await response;
      if (current()) {
        if (queue.pendingTurns.contains(turn) &&
            _isPendingTurnObservedAfterSend(cascadeId, turn, rpcResp)) {
          updateQueueReadiness(
            cascadeId,
            ready: false,
            observedTurns: [turn],
          );
        }
        unawaited(_refreshConversations());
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
              message._unconfirmedTurn = null;
              queue.pendingTurns.remove(turn);
              queue.ready =
                  queue.pendingTurns.isEmpty && _state.stateFor(cascadeId).idle;
              unawaited(_refreshConversations());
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
      if (identical(_state.optimisticUserStep, optimistic)) {
        _state.optimisticUserStep = null;
        _optimisticMain = null;
        _state.invalidateSteps(split: false);
      }
      if (identical(_state.optimisticSplitStep, optimistic)) {
        _state.optimisticSplitStep = null;
        _optimisticSplit = null;
        _state.invalidateSteps(split: true);
      }
      return e;
    } finally {
      queue.inFlight--;
    }
  }

  bool beginQueuedMessageEdit(QueuedChatMessage message) {
    if (message.sending ||
        message._editing ||
        message._unconfirmedTurn != null ||
        messageQueues[_state.activeCascadeId]?.messages.contains(message) !=
            true) {
      return false;
    }
    message._editing = true;
    _notify(_state.conversationSlicesFor(message._cascadeId));
    return true;
  }

  void finishQueuedMessageEdit(QueuedChatMessage message, String? newText) {
    final id = message._cascadeId;
    final queue = messageQueues[id];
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
    _notify(_state.conversationSlicesFor(id));
    unawaited(_dispatchQueuedMessage(id));
  }

  void removeAccountQueues(String accountId) {
    _profileMessageQueues.remove(accountId)?.clear();
  }

  void resetPendingTurns() {
    for (final entry in messageQueues.entries.toList()) {
      final queue = entry.value;
      queue.pendingTurns.clear();
      queue.ready = false;
      if (queue.inFlight == 0 && queue.messages.isEmpty) {
        messageQueues.remove(entry.key);
      }
    }
  }
}
