import 'dart:async';

import '../models.dart';

import '../session.dart';
import 'state.dart';
import 'queue.dart';
import 'history.dart';

class SplitChatController {
  SplitChatController({
    required this._notify,
    required this._state,
    required this._session,
    required this._releaseInactiveCaches,
    required this._queue,
    required this._watchConversation,
    required this._history,
    required this._reportCaught,
    required this._stopWatch,
    required this._rpc,
    required this._readSplitSelectedModel,
    required this._callOpenSplitConversation,
  });

  final void Function(Set<ChangeSlice>, {bool shellVisible}) _notify;
  final ConversationState _state;
  final ServerSession _session;
  final void Function({bool includeLiveImages}) _releaseInactiveCaches;
  final MessageQueue _queue;
  final void Function(String, {bool split}) _watchConversation;
  final ConversationHistory _history;
  final void Function(String, Object, [StackTrace?, String]) _reportCaught;
  final void Function(String) _stopWatch;
  final Future<Map<String, dynamic>> Function(
    String, [
    Map<String, dynamic>,
    String,
    Duration,
  ])
  _rpc;
  final ModelOption? Function() _readSplitSelectedModel;
  final Future<void> Function(String, {bool isSideQuestion})
  _callOpenSplitConversation;

  void selectSplitModel(ModelOption model) {
    _state.currentSplitSelectedModel = model;
    _notify({ChangeSlice.splitConversation});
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
    if (switching) _releaseInactiveCaches();
    _notify({ChangeSlice.splitConversation}, shellVisible: true);

    final startEpoch = _queue.agentStateEpochFor(cascadeId);
    _watchConversation(cascadeId, split: true);

    try {
      final rawSteps = await _history.readTrajectoryHistory(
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
      final observedTurn = _history.mergeTrajectoryHistory(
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
      if (closing) _releaseInactiveCaches();
      _notify({ChangeSlice.splitConversation}, shellVisible: true);
    }
  }

  Future<void> cancelSplitRun() async {
    final cid = _state.currentSplitCascadeId;
    if (cid == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await _rpc('CancelCascadeInvocation', {'cascadeId': cid});
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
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
      _readSplitSelectedModel(),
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
      final selModel = _readSplitSelectedModel();
      final resp = await _rpc('StartCascade', {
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
        await _callOpenSplitConversation(newId, isSideQuestion: true);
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
}
