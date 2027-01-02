import 'dart:async';

import '../models.dart';
import '../session.dart';
import 'history.dart';
import 'queue.dart';
import 'state.dart';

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
    this._loadSplitGeneratorMetadata,
  });

  final NotifyChanges _notify;
  final ConversationState _state;
  final ServerSession _session;
  final void Function({bool includeLiveImages}) _releaseInactiveCaches;
  final MessageQueue _queue;
  final void Function(String, {bool split}) _watchConversation;
  final ConversationHistory _history;
  final ReportCaught _reportCaught;
  final void Function(String) _stopWatch;
  final RpcCall _rpc;
  final ModelOption? Function() _readSplitSelectedModel;
  final Future<void> Function(String, {bool isSideQuestion})
  _callOpenSplitConversation;
  final Future<void> Function(String)? _loadSplitGeneratorMetadata;

  void selectSplitModel(ModelOption model) {
    final cid = _state.splitCascadeId;
    if (cid != null && cid.isNotEmpty) {
      _state.pickModelForConversation(cid, model);
      _notify({
        ChangeSlice.splitConversation,
        if (_state.activeCascadeId == cid) ChangeSlice.mainConversation,
      });
      return;
    }
    _state.splitModelOverride = model;
    _notify({ChangeSlice.splitConversation});
  }

  Future<void> openSplitConversation(
    String cascadeId, {
    bool isSideQuestion = false,
  }) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final revision = ++_state.splitSelectionRevision;
    final switching = _state.splitCascadeId != cascadeId;
    final hydratedSteps = switching && _state.activeCascadeId != cascadeId
        ? _state.conversationCache
              .get(cascadeId, serverContext: context)
              ?.steps
        : null;
    final restoredFromCache =
        hydratedSteps != null && hydratedSteps.isNotEmpty;
    _state.splitCascadeId = cascadeId;
    _state.extraPaneCascadeIds.remove(cascadeId);
    _state.splitIsSideQuestion = isSideQuestion;
    if (switching) {
      _state.splitExecutionStatus = '';
      _state.splitModelRequestStatus = null;
      _state.splitActiveHook = null;
    }
    _state.splitStepsByIndex.clear();
    if (restoredFromCache) {
      _state.splitStepsByIndex.addAll(hydratedSteps);
      _state.observeStepsModel(cascadeId, _state.splitStepsByIndex.values);
    }
    _queue.restoreOptimisticStep(cascadeId, split: true);
    if (switching) _releaseInactiveCaches();
    _notify({ChangeSlice.splitConversation}, shellVisible: true);

    final startEpoch = _queue.agentStateEpochFor(cascadeId);
    _watchConversation(cascadeId, split: true);

    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        _state.splitSelectionRevision == revision;
    final preLoad = restoredFromCache
        ? Map<int, ChatStep>.of(_state.splitStepsByIndex)
        : null;
    try {
      final page = await _history.readTrajectoryHistoryPage(
        cascadeId,
        isCurrent: isCurrent,
        joinPrefetch: switching,
      );
      if (!isCurrent()) {
        return;
      }
      final rawSteps = page.steps;
      final stepOffset = page.stepOffset;
      final hadPendingTurns =
          _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      final bool observedTurn;
      if (preLoad != null) {
        final allowPrune =
            _state.stateFor(cascadeId).idle &&
            _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty != true;
        observedTurn = _history
            .reconcileCachedTrajectoryHistory(
              _state.splitStepsByIndex,
              rawSteps,
              cascadeId: cascadeId,
              preLoad: preLoad,
              isCloud: _state.isCloudConversation(cascadeId),
              allowPruneTrailing: allowPrune,
              stepOffset: stepOffset,
            )
            .observedTurn;
      } else {
        observedTurn = _history.mergeTrajectoryHistory(
          _state.splitStepsByIndex,
          rawSteps,
          cascadeId: cascadeId,
          stepOffset: stepOffset,
        );
      }
      _state.observeStepsModel(cascadeId, _state.splitStepsByIndex.values);
      if (_loadSplitGeneratorMetadata != null) {
        unawaited(_loadSplitGeneratorMetadata(cascadeId));
      }
      if (observedTurn) {
        final observedTurns = _queue.observedPendingTurns(
          cascadeId,
          _state.splitStepsByIndex.values,
        );
        final lastStep = _state.splitStepsByIndex.isNotEmpty
            ? _state.splitStepsByIndex[_state.splitStepsByIndex.keys.last]
            : null;
        final receivedIdleDuringLoad =
            _state.activeCascadeId != cascadeId &&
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
      _notify({
        ChangeSlice.splitConversation,
        if (observedTurn && _state.activeCascadeId == cascadeId)
          ChangeSlice.mainConversation,
        if (pendingChanged) ChangeSlice.sidebar,
      });
    } catch (e) {
      _reportCaught('OPEN_SPLIT', e);
      if (isCurrent()) {
        _session.lastError = 'Failed to load conversation history: $e';
        _notify({ChangeSlice.splitConversation}, shellVisible: true);
      }
    }
  }

  void closeSplitConversation({
    bool notify = true,
    bool promoteExtra = true,
  }) {
    if (promoteExtra && _state.extraPaneCascadeIds.isNotEmpty) {
      final nextId = _state.extraPaneCascadeIds.removeAt(0);
      unawaited(_callOpenSplitConversation(nextId, isSideQuestion: false));
      return;
    }
    _state.splitSelectionRevision++;
    _state.optimisticSplitStep = null;
    _stopWatch('agent_state_split');
    final closing = _state.splitCascadeId != null;
    _state.splitCascadeId = null;
    _state.splitIsSideQuestion = false;
    _state.splitExecutionStatus = '';
    _state.splitModelRequestStatus = null;
    _state.splitActiveHook = null;
    _state.splitModelOverride = null;
    _state.splitStepsByIndex.clear();
    _state.invalidateSteps(split: true);
    if (notify) {
      if (closing) _releaseInactiveCaches();
      _notify({ChangeSlice.splitConversation}, shellVisible: true);
    }
  }

  static const int maxExtraConversationPanes = 2;

  List<String> get extraPaneCascadeIds =>
      List<String>.unmodifiable(_state.extraPaneCascadeIds);

  int get openConversationPaneCount {
    final ids = <String>{};
    if (_state.activeCascadeId != null && _state.activeCascadeId!.isNotEmpty) {
      ids.add(_state.activeCascadeId!);
    }
    if (_state.splitCascadeId != null && _state.splitCascadeId!.isNotEmpty) {
      ids.add(_state.splitCascadeId!);
    }
    ids.addAll(_state.extraPaneCascadeIds);
    return ids.length;
  }

  /// Opens a 3rd+ conversation alongside Main and Split panes in the same window.
  Future<void> pinConversationToMultiPane(String cascadeId) async {
    final id = cascadeId.trim();
    if (id.isEmpty || !_session.serverStatus.isRunning) return;
    if (_state.splitCascadeId == null) {
      await _callOpenSplitConversation(id, isSideQuestion: false);
      return;
    }
    if (_state.splitCascadeId == id || _state.activeCascadeId == id) return;
    if (!_state.extraPaneCascadeIds.contains(id)) {
      if (_state.extraPaneCascadeIds.length >= maxExtraConversationPanes) {
        _state.extraPaneCascadeIds.removeAt(0);
      }
      _state.extraPaneCascadeIds.add(id);
      _notify({ChangeSlice.splitConversation}, shellVisible: true);
    }
    unawaited(_history.prefetchConversation(id));
  }

  void unpinConversationFromMultiPane(String cascadeId) {
    if (_state.extraPaneCascadeIds.remove(cascadeId)) {
      _notify({ChangeSlice.splitConversation}, shellVisible: true);
    }
  }

  void clearExtraConversationPanes({bool notify = true}) {
    if (_state.extraPaneCascadeIds.isEmpty) return;
    _state.extraPaneCascadeIds.clear();
    if (notify) {
      _notify({ChangeSlice.splitConversation}, shellVisible: true);
    }
  }

  /// Swaps an extra multi-pane conversation into the interactive Split pane
  /// while keeping the previous Split conversation pinned in the multi-pane strip.
  Future<void> promoteExtraPaneToSplit(String cascadeId) async {
    final id = cascadeId.trim();
    if (id.isEmpty || !_session.serverStatus.isRunning) return;
    final previousSplit = _state.splitCascadeId;
    _state.extraPaneCascadeIds.remove(id);
    if (previousSplit != null &&
        previousSplit.isNotEmpty &&
        previousSplit != id &&
        previousSplit != _state.activeCascadeId &&
        !_state.extraPaneCascadeIds.contains(previousSplit)) {
      if (_state.extraPaneCascadeIds.length >= maxExtraConversationPanes) {
        _state.extraPaneCascadeIds.removeAt(0);
      }
      _state.extraPaneCascadeIds.add(previousSplit);
    }
    await _callOpenSplitConversation(id, isSideQuestion: false);
  }

  Future<void> cancelSplitRun() async {
    final cid = _state.splitCascadeId;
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
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) async {
    final cid = _state.splitCascadeId;
    if (cid == null) return;
    await _queue.sendSplitMessageForId(
      cid,
      text.trim(),
      _readSplitSelectedModel(),
      attachments: attachments,
      forceImmediate: forceImmediate,
    );
  }

  /// Runs a `/btw` side question without changing the address of the send
  /// if the user picks a different split conversation during hydration.
  Future<bool> askSideQuestion(
    String question, {
    List<PendingAttachment> attachments = const [],
  }) async {
    final trimmed = question.trim();
    if (!_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    final selection = _state.splitSelectionRevision;
    final parentSwitchEpoch = _state.conversationSwitchEpoch;
    final account = _state.conversationAccountRevision;
    try {
      final parentId = _state.activeCascadeId;
      final parentSummary = parentId != null ? _state.summaryFor(parentId) : null;
      if (_state.activeIsCloud || parentSummary?.isCloud == true) {
        _session.lastError =
            'Side questions (/btw) are not supported in Cloud conversations.';
        _notify({ChangeSlice.server}, shellVisible: true);
        return false;
      }
      final selModel =
          _state.splitModelOverride ?? _state.modelForConversation(parentId);
      if (selModel != null &&
          selModel.isCustom &&
          !selModel.hasValidProtocolModel) {
        _session.lastError =
            'Custom model "${selModel.label}" has an unknown or unavailable base model.';
        _notify({ChangeSlice.server});
        return false;
      }
      final lastStepIndex = _state.activeStepsByIndex.isNotEmpty
          ? _state.activeStepsByIndex.keys.last
          : ((parentSummary?.stepCount ?? 0) > 0
                ? parentSummary!.stepCount - 1
                : -1);
      final workspaceUris = <String>[
        if (parentSummary != null && parentSummary.workspaceUris.isNotEmpty)
          ...parentSummary.workspaceUris
        else if (_session.settings.activeWorkspaceUri != null &&
            _session.settings.activeWorkspaceUri!.isNotEmpty)
          _session.settings.activeWorkspaceUri!,
      ];
      final basePayload = <String, dynamic>{
        'source': 'CORTEX_TRAJECTORY_SOURCE_CASCADE_CLIENT',
        'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION',
        if (parentId != null && parentId.isNotEmpty)
          'parentConversationId': parentId,
        if (selModel?.modelEnum != null) 'requestedModel': selModel!.modelEnum,
        if (workspaceUris.isNotEmpty) 'workspaceUris': workspaceUris,
      };
      Map<String, dynamic> resp;
      if (parentId != null && parentId.isNotEmpty) {
        try {
          resp = await _rpc('StartCascade', {
            ...basePayload,
            'baseTrajectoryIdentifier': lastStepIndex >= 0
                ? {
                    'forkFrom': {
                      'cascadeId': parentId,
                      'stepIndex': lastStepIndex,
                      'referenceType': 'CORTEX_TRAJECTORY_REFERENCE_TYPE_FORK',
                    },
                  }
                : {'cascadeId': parentId},
          });
        } catch (e) {
          if (lastStepIndex < 0) rethrow;
          // If the parent step index shifted mid-turn, fall back to direct
          // cascadeId base trajectory so parent context is still inherited.
          resp = await _rpc('StartCascade', {
            ...basePayload,
            'baseTrajectoryIdentifier': {'cascadeId': parentId},
          });
        }
      } else {
        resp = await _rpc('StartCascade', basePayload);
      }
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.conversationAccountRevision != account) {
        return false;
      }
      final newId = resp['cascadeId']?.toString();
      if (newId == null || newId.isEmpty) {
        throw StateError('No side question was created');
      }
      _state.seedConversationModel(
        newId,
        selModel,
        sourceCascadeId: parentId,
      );
      if (selModel != null && lastStepIndex >= 0) {
        // Lock the inherited model across initial fork hydration so cloned
        // parent steps and parent generatorMetadata cannot overwrite it.
        _state.pickModelForConversation(
          newId,
          selModel,
          atStep: lastStepIndex,
          atUserStep: lastStepIndex,
        );
      }
      _state.splitModelOverride = null;
      _state.recordTrajectoryId(newId, extractTrajectoryId(resp));
      final label = trimmed.isNotEmpty
          ? (trimmed.length > 48 ? '${trimmed.substring(0, 48)}…' : trimmed)
          : (attachments.isNotEmpty ? attachments.first.name : 'Side Question');
      _state.sideQuestionEntries.removeWhere((e) => e.cascadeId == newId);
      _state.sideQuestionEntries.insert(0, (cascadeId: newId, title: label));
      if (parentId != null && parentId.isNotEmpty) {
        _state.sideQuestionParentIds[newId] = parentId;
      }
      if (_state.splitSelectionRevision == selection &&
          _state.conversationSwitchEpoch == parentSwitchEpoch) {
        await _callOpenSplitConversation(newId, isSideQuestion: true);
        // Record the forked trajectory's actual initial step count before
        // sending the side question; parent `lastStepIndex + 1` can be larger
        // than the forked trajectory when language_server prunes/compacts steps.
        if (_state.splitCascadeId == newId) {
          final forkCount = _state.splitStepsByIndex.isNotEmpty
              ? _state.splitStepsByIndex.keys.last + 1
              : 0;
          if (forkCount > 0) {
            _state.sideQuestionForkStepCounts[newId] = forkCount;
          }
          if (selModel != null &&
              _state.conversationModels[newId]?.id == selModel.id) {
            _state.pickModelForConversation(
              newId,
              selModel,
              atStep: forkCount > 0 ? forkCount - 1 : -1,
              atUserStep: forkCount > 0
                  ? _state.currentUserStepWatermarkFor(newId)
                  : -1,
            );
          }
        }
      } else {
        _notify({ChangeSlice.splitConversation});
      }
      if (!_session.disposed &&
          context == _session.serverContext &&
          _state.conversationAccountRevision == account &&
          _state.sideQuestionEntries.any((e) => e.cascadeId == newId) &&
          (trimmed.isNotEmpty || attachments.isNotEmpty)) {
        return await _queue.sendSplitMessageForId(
          newId,
          trimmed,
          selModel,
          attachments: attachments,
        );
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
