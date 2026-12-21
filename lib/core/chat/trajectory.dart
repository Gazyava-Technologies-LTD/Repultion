import 'dart:async';
import 'dart:collection';

import '../agy_ffi.dart';
import '../models.dart';

import '../session.dart';
import '../services/desktop.dart';
import 'state.dart';
import 'queue.dart';

class TrajectoryController {
  TrajectoryController({
    required this._session,
    required this._readInTray,
    required this._state,
    required this._readActiveIsCloud,
    required this._readActiveIsRunning,
    required this._rpc,
    required this._queue,
    required this._notify,
    required this._reportCaught,
    required this._desktop,
    required this._refreshConversations,
  });

  final ServerSession _session;
  final bool Function() _readInTray;
  final ConversationState _state;
  final bool Function() _readActiveIsCloud;
  final bool Function() _readActiveIsRunning;
  final Future<Map<String, dynamic>> Function(
    String, [
    Map<String, dynamic>,
    String,
    Duration,
  ])
  _rpc;
  final MessageQueue _queue;
  final void Function(Set<ChangeSlice>, {bool shellVisible}) _notify;
  final void Function(String, Object, [StackTrace?, String]) _reportCaught;
  final DesktopService _desktop;
  final Future<void> Function() _refreshConversations;

  Timer? cloudSyncTimer;

  ({int context, int selection})? _activeSync;

  void ensureCloudSyncTimer(String cascadeId) {
    if (_session.disposed ||
        _readInTray() ||
        !_session.serverStatus.isRunning ||
        _state.currentActiveCascadeId != cascadeId ||
        cloudSyncTimer?.isActive == true) {
      return;
    }
    final context = _session.serverContext;
    cloudSyncTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (_session.disposed ||
          _readInTray() ||
          context != _session.serverContext ||
          _state.currentActiveCascadeId != cascadeId ||
          !_session.serverStatus.isRunning) {
        timer.cancel();
        return;
      }
      if (!_readActiveIsCloud()) {
        timer.cancel();
        return;
      }
      if (_activeSync != null || !_readActiveIsRunning()) return;
      unawaited(syncActiveTrajectory(cascadeId));
    });
  }

  Future<void> syncActiveTrajectory(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.currentActiveCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _state.activeSelectionRevision;
    final sync = (context: context, selection: revision);
    if (_activeSync == sync) return;
    _activeSync = sync;
    final previous = Map<int, ChatStep>.of(_state.currentActiveSteps);
    try {
      final stepsResp = await _rpc(
        'GetCascadeTrajectorySteps',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeSelectionRevision != revision) {
        return;
      }
      final rawSteps = stepsResp['steps'] as List<dynamic>? ?? const [];
      var stepsChanged = false;
      var newUserStep = false;
      for (var i = 0; i < rawSteps.length; i++) {
        final item = rawSteps[i];
        if (item is Map<String, dynamic> &&
            identical(_state.currentActiveSteps[i], previous[i]) &&
            !jsonEquals(previous[i]?.raw, item)) {
          var step = ChatStep.fromJson(i, item);
          if (step.kind == ChatStepKind.userInput &&
              _state.currentActiveSteps[i]?.kind != ChatStepKind.userInput) {
            newUserStep = true;
            step = _queue.confirmUserStep(step);
          }
          _state.currentActiveSteps[i] = step;
          stepsChanged = true;
        }
      }
      if (stepsChanged) {
        _state.invalidateSteps(split: false);
      }
      if (stepsChanged ||
          (rawSteps.isEmpty && !_queue.knownSteps.containsKey(cascadeId))) {
        _queue.recordKnownSteps(cascadeId, _state.currentActiveSteps);
      }
      final previousRun = _state.stateFor(cascadeId);
      final previousExecutionStatus = _state.currentActiveExecutionStatus;
      final hadPendingTurns =
          _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      final turnObserved =
          _queue.hasObservedPendingTurn(
            cascadeId,
            _state.currentActiveSteps.values,
          ) ||
          (newUserStep && previous.isNotEmpty);
      // Reconcile stuck running/resuming state against streamed summary metadata.
      final summary =
          _state.streamedSummaries[cascadeId] ??
          _state.currentConversations
              .where((c) => c.cascadeId == cascadeId)
              .firstOrNull;
      final lastStep = _state.currentActiveSteps.isNotEmpty
          ? _state.currentActiveSteps[_state.currentActiveSteps.keys.reduce(
              (a, b) => a > b ? a : b,
            )]
          : null;
      final summaryCoversLastStep =
          lastStep?.kind != ChatStepKind.userInput ||
          (summary != null &&
              summary.stepCount >= _state.currentActiveSteps.length);
      if (summary != null &&
          !summary.notFullyIdle &&
          !summary.isRunning &&
          !summary.isWaitingForUser &&
          summaryCoversLastStep &&
          (_readActiveIsRunning() ||
              _queue.messageQueues[cascadeId]?.ready == false) &&
          lastStep?.isRunning != true &&
          lastStep?.waitingForInteraction != true) {
        _state.conversationRunStates[cascadeId] = (
          status: summary.status,
          idle: true,
        );
        _state.currentActiveExecutionStatus = '';
        _queue.updateQueueReadiness(
          cascadeId,
          ready: true,
          turnObserved: turnObserved,
        );
      } else if (turnObserved) {
        _queue.updateQueueReadiness(
          cascadeId,
          ready: false,
          turnObserved: true,
        );
      }
      final statusChanged =
          previousRun != _state.stateFor(cascadeId) ||
          hadPendingTurns !=
              (_queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty ==
                  true);
      if (stepsChanged ||
          statusChanged ||
          previousExecutionStatus != _state.currentActiveExecutionStatus) {
        _notify({
          ChangeSlice.mainConversation,
          if (statusChanged && _state.currentSplitCascadeId == cascadeId)
            ChangeSlice.splitConversation,
        });
      }
      if (stepsChanged) {
        await loadGeneratorMetadata(cascadeId);
      }
    } catch (e) {
      _reportCaught('SYNC_TRAJECTORY', e);
    } finally {
      if (_activeSync == sync) _activeSync = null;
    }
  }

  Future<void> syncSplitTrajectory(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.currentSplitCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _state.splitSelectionRevision;
    final previous = Map<int, ChatStep>.of(_state.currentSplitSteps);
    try {
      final stepsResp = await _rpc(
        'GetCascadeTrajectorySteps',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.splitSelectionRevision != revision) {
        return;
      }
      final rawSteps = stepsResp['steps'] as List<dynamic>? ?? const [];
      var changed = false;
      var newUserStep = false;
      for (var i = 0; i < rawSteps.length; i++) {
        final item = rawSteps[i];
        if (item is Map<String, dynamic> &&
            identical(_state.currentSplitSteps[i], previous[i]) &&
            !jsonEquals(previous[i]?.raw, item)) {
          var step = ChatStep.fromJson(i, item);
          if (step.kind == ChatStepKind.userInput &&
              _state.currentSplitSteps[i]?.kind != ChatStepKind.userInput) {
            newUserStep = true;
            step = _queue.confirmUserStep(step, split: true);
          }
          _state.currentSplitSteps[i] = step;
          changed = true;
        }
      }
      if (changed) {
        _state.invalidateSteps(split: true);
      }
      if (changed ||
          (rawSteps.isEmpty && !_queue.knownSteps.containsKey(cascadeId))) {
        _queue.recordKnownSteps(cascadeId, _state.currentSplitSteps);
      }
      final hadPendingTurns =
          _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      final turnObserved =
          _queue.hasObservedPendingTurn(
            cascadeId,
            _state.currentSplitSteps.values,
          ) ||
          (newUserStep && previous.isNotEmpty);
      if (_state.currentActiveCascadeId != cascadeId) {
        final summary =
            _state.streamedSummaries[cascadeId] ??
            _state.currentConversations
                .where((c) => c.cascadeId == cascadeId)
                .firstOrNull;
        final lastStep = _state.currentSplitSteps.isNotEmpty
            ? _state.currentSplitSteps[_state.currentSplitSteps.keys.reduce(
                (a, b) => a > b ? a : b,
              )]
            : null;
        final summaryCoversLastStep =
            lastStep?.kind != ChatStepKind.userInput ||
            (summary != null &&
                summary.stepCount >= _state.currentSplitSteps.length);
        if (summary != null &&
            !summary.notFullyIdle &&
            !summary.isRunning &&
            !summary.isWaitingForUser &&
            summaryCoversLastStep &&
            (_queue.isConversationGenerating(cascadeId) ||
                _queue.messageQueues[cascadeId]?.ready == false) &&
            lastStep?.isRunning != true &&
            lastStep?.waitingForInteraction != true) {
          _state.conversationRunStates[cascadeId] = (
            status: summary.status,
            idle: true,
          );
          _queue.updateQueueReadiness(
            cascadeId,
            ready: true,
            turnObserved: turnObserved,
          );
          changed = true;
        } else if (turnObserved) {
          _queue.updateQueueReadiness(
            cascadeId,
            ready: false,
            turnObserved: true,
          );
        }
      } else if (turnObserved) {
        _queue.updateQueueReadiness(
          cascadeId,
          ready: false,
          turnObserved: true,
        );
      }
      final pendingChanged =
          hadPendingTurns !=
          (_queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true);
      if (changed || pendingChanged) {
        _notify({
          ChangeSlice.splitConversation,
          if (pendingChanged && _state.currentActiveCascadeId == cascadeId)
            ChangeSlice.mainConversation,
        });
      }
    } catch (e) {
      _reportCaught('SYNC_SPLIT', e);
    }
  }

  Future<void> loadGeneratorMetadata(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.currentActiveCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _state.activeSelectionRevision;
    try {
      final resp = await _rpc(
        'GetCascadeTrajectoryGeneratorMetadata',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeSelectionRevision != revision) {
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
    final fallbackMaxStep = _state.currentActiveSteps.isNotEmpty
        ? _state.currentActiveSteps.keys.reduce((a, b) => a > b ? a : b)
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
          _state.stepTokenUsage[idx] = usage;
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
        _state.genCallUsage[key] = (maxStep: maxIdx, usage: usage);
      }
    }
  }

  void applySplitEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == 'agent_state_split') {
      final update = payload['update'] as Map<String, dynamic>?;
      final splitId = _state.currentSplitCascadeId;
      if (update == null || splitId == null) return;
      final cid = update['conversationId']?.toString();
      if (cid != null && cid != splitId) return;
      final previousRun = _state.stateFor(splitId);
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
          final previousStep = _state.currentSplitSteps[stepIdx];
          if (previousStep != null && jsonEquals(previousStep.raw, stepMap)) {
            waitingStep |= previousStep.waitingForInteraction;
            continue;
          }
          var step = ChatStep.fromJson(stepIdx, stepMap);
          final alreadyKnownUser =
              _queue.knownSteps[splitId]?.userInputs[stepIdx] ==
              step.text.trim();
          if (step.kind == ChatStepKind.userInput &&
              _state.currentSplitSteps[stepIdx]?.kind !=
                  ChatStepKind.userInput) {
            if (!alreadyKnownUser) newUserStep = true;
            step = _queue.confirmUserStep(step, split: true);
          }
          _state.currentSplitSteps[stepIdx] = step;
          _state.invalidateSteps(split: true);
          _queue.recordKnownStepUpdate(splitId, stepIdx, step);
          waitingStep |= step.waitingForInteraction;
        }
      }
      final state = ConversationState.runState(
        runStatus,
        fullyIdle,
        waitingStep: waitingStep,
      );
      if (state != null) _queue.bumpAgentStateEpoch(splitId);
      if (_state.currentActiveCascadeId != splitId &&
          (state != null || newUserStep)) {
        if (state != null) _state.conversationRunStates[splitId] = state;
        _queue.updateQueueReadiness(
          splitId,
          ready: state?.idle == true,
          turnObserved:
              newUserStep ||
              state?.idle == false ||
              _queue.hasObservedPendingTurn(
                splitId,
                _state.currentSplitSteps.values,
              ),
        );
      }
      slices.add(ChangeSlice.splitConversation);
      if (previousRun != _state.stateFor(splitId)) {
        slices.add(ChangeSlice.sidebar);
      }
      return;
    }
  }

  void applyMainEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == 'agent_state') {
      final update = payload['update'] as Map<String, dynamic>?;
      if (update == null) return;
      final cid = update['conversationId']?.toString();
      final activeId = _state.currentActiveCascadeId;
      if (activeId == null || (cid != null && cid != activeId)) {
        return;
      }
      final previousRun = _state.stateFor(activeId);
      final hadPendingTurns =
          _queue.messageQueues[activeId]?.pendingTurns.isNotEmpty == true;
      final mainUpd = update['mainTrajectoryUpdate'] as Map<String, dynamic>?;
      final fullyIdle = mainUpd?['fullyIdle'] ?? update['fullyIdle'];
      final runStatus = (mainUpd?['status'] ?? update['status'])?.toString();
      final nextOpenElsewhere = ConversationState.parseOpenElsewhereUpdate(
        update,
        current: _state.currentActiveOpenElsewhere,
      );
      if (nextOpenElsewhere != _state.currentActiveOpenElsewhere) {
        _state.currentActiveOpenElsewhere = nextOpenElsewhere;
        if (!nextOpenElsewhere) {
          _state.openElsewhereDismissed = false;
        }
      }
      if (update['contextWindowUsage'] is Map<String, dynamic>) {
        _state.currentActiveContextUsage = ContextUsage.fromJson(
          update['contextWindowUsage'] as Map<String, dynamic>,
        );
      }
      if (update['executionStatus'] is Map<String, dynamic>) {
        final es = update['executionStatus'] as Map<String, dynamic>;
        final initText = es['initialization']?.toString().trim() ?? '';
        if (initText.isNotEmpty) {
          _state.currentActiveExecutionStatus = initText;
        } else if (es['modelRequest'] != null) {
          _state.currentActiveExecutionStatus = 'Generating response…';
        } else if (es['toolExecution'] != null) {
          _state.currentActiveExecutionStatus = 'Running tool…';
        } else {
          _state.currentActiveExecutionStatus = '';
        }
      } else if (_state.activeFullyIdle) {
        _state.currentActiveExecutionStatus = '';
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
              final previousStep = _state.currentActiveSteps[stepIdx];
              if (previousStep != null &&
                  jsonEquals(previousStep.raw, stepMap)) {
                waitingStep |= previousStep.waitingForInteraction;
                continue;
              }
              var parsedStep = ChatStep.fromJson(stepIdx, stepMap);
              final alreadyKnownUser =
                  _queue.knownSteps[activeId]?.userInputs[stepIdx] ==
                  parsedStep.text.trim();
              if (parsedStep.kind == ChatStepKind.userInput &&
                  _state.currentActiveSteps[stepIdx]?.kind !=
                      ChatStepKind.userInput) {
                if (!alreadyKnownUser) newUserStep = true;
                parsedStep = _queue.confirmUserStep(parsedStep);
              }
              _state.currentActiveSteps[stepIdx] = parsedStep;
              _state.invalidateSteps(split: false);
              _queue.recordKnownStepUpdate(activeId, stepIdx, parsedStep);
              waitingStep |= parsedStep.waitingForInteraction;
              if (_state.currentLoadingConversation) {
                _state.currentLoadingConversation = false;
              }
              if (_state.currentActiveExecutionStatus.toLowerCase().contains(
                    'resuming',
                  ) &&
                  parsedStep.kind != ChatStepKind.userInput) {
                _state.currentActiveExecutionStatus = '';
              }
              if (parsedStep.waitingForInteraction &&
                  stepIdx > _state.lastWaitingStepIndex) {
                _state.lastWaitingStepIndex = stepIdx;
                _desktop.triggerNotification(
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
      if (_state.currentActiveCascadeId != null &&
          diffsUpd != null &&
          diffsUpd['diffs'] is List) {
        _state.diffRequest++;
        _state.currentActiveDiffs = (diffsUpd['diffs'] as List<dynamic>)
            .whereType<Map<String, dynamic>>()
            .map(FileDiffItem.fromJson)
            .where((d) => !d.isNoop)
            .toList();
      }
      final state = ConversationState.runState(
        runStatus,
        fullyIdle,
        waitingStep: waitingStep,
      );
      if (state != null) {
        _queue.bumpAgentStateEpoch(activeId);
        final wasBusy =
            !_state.activeFullyIdle ||
            _queue.messageQueues[activeId]?.pendingTurns.isNotEmpty == true;
        _state.conversationRunStates[activeId] = state;
        if (state.idle) {
          _state.currentActiveExecutionStatus = '';
          if (wasBusy &&
              !(_queue.messageQueues[activeId]?.pendingTurns.isNotEmpty ==
                  true)) {
            unawaited(_refreshConversations());
            _desktop.triggerNotification(
              isPermission: false,
              message: 'Agent completed response',
            );
          }
        }
      }
      if (state != null || newUserStep) {
        _queue.updateQueueReadiness(
          activeId,
          ready: state?.idle == true,
          turnObserved:
              newUserStep ||
              state?.idle == false ||
              _queue.hasObservedPendingTurn(
                activeId,
                _state.currentActiveSteps.values,
              ),
        );
      }
      slices.add(ChangeSlice.mainConversation);
      final runChanged = previousRun != _state.stateFor(activeId);
      if (runChanged) slices.add(ChangeSlice.sidebar);
      if (activeId == _state.currentSplitCascadeId &&
          (runChanged ||
              hadPendingTurns !=
                  (_queue.messageQueues[activeId]?.pendingTurns.isNotEmpty ==
                      true))) {
        slices.add(ChangeSlice.splitConversation);
      }
      return;
    }
  }
}
