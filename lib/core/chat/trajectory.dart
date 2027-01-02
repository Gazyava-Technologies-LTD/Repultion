import 'dart:async';
import 'dart:collection';

import '../agy_ffi.dart';
import '../models.dart';
import '../services/desktop.dart';
import '../services/notifications.dart';
import '../session.dart';
import 'history.dart';
import 'queue.dart';
import 'state.dart';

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
    this._refreshSlashCommands,
    this._onTurnCompleted,
  });

  final ServerSession _session;
  final bool Function() _readInTray;
  final ConversationState _state;
  final bool Function() _readActiveIsCloud;
  final bool Function() _readActiveIsRunning;
  final RpcCall _rpc;
  final MessageQueue _queue;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final DesktopService _desktop;
  final Future<void> Function() _refreshConversations;
  final Future<void> Function()? _refreshSlashCommands;
  final void Function(String cascadeId, List<ChatStep> steps, String? title)?
  _onTurnCompleted;
  Timer? _cloudSyncTimer;
  Timer? _cloudIdleRetryTimer;
  int _cloudIdleRetryAttempt = 0;

  static const List<Duration> _cloudIdleRetryDelays = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 6),
  ];

  ({int context, int selection})? _activeSync;
  int _activeSyncSeq = 0;

  void _cancelCloudIdleRetry() {
    _cloudIdleRetryTimer?.cancel();
    _cloudIdleRetryTimer = null;
    _cloudIdleRetryAttempt = 0;
  }

  void _scheduleCloudIdleRetry(
    String cascadeId, {
    required int context,
    required int revision,
  }) {
    if (_session.disposed ||
        _readInTray() ||
        !_session.serverStatus.isRunning ||
        context != _session.serverContext ||
        _state.activeCascadeId != cascadeId ||
        _state.activeSelectionRevision != revision ||
        !_readActiveIsCloud()) {
      _cancelCloudIdleRetry();
      return;
    }
    if (_cloudIdleRetryAttempt >= _cloudIdleRetryDelays.length) {
      return;
    }
    final delay = _cloudIdleRetryDelays[_cloudIdleRetryAttempt++];
    _cloudIdleRetryTimer?.cancel();
    _cloudIdleRetryTimer = Timer(delay, () {
      _cloudIdleRetryTimer = null;
      if (_session.disposed ||
          _readInTray() ||
          !_session.serverStatus.isRunning ||
          context != _session.serverContext ||
          _state.activeCascadeId != cascadeId ||
          _state.activeSelectionRevision != revision ||
          !_readActiveIsCloud()) {
        return;
      }
      unawaited(
        syncActiveTrajectory(
          cascadeId,
          force: true,
          preserveStreamedTailOnLag: true,
        ),
      );
    });
  }

  void ensureCloudSyncTimer(String cascadeId) {
    if (_session.disposed ||
        _readInTray() ||
        !_session.serverStatus.isRunning ||
        _state.activeCascadeId != cascadeId ||
        _cloudSyncTimer?.isActive == true) {
      return;
    }
    final context = _session.serverContext;
    _cloudSyncTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (_session.disposed ||
          _readInTray() ||
          context != _session.serverContext ||
          _state.activeCascadeId != cascadeId ||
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

  Future<void> syncActiveTrajectory(
    String cascadeId, {
    bool force = false,
    bool preserveStreamedTailOnLag = false,
  }) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.activeCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _state.activeSelectionRevision;
    final sync = (context: context, selection: revision);
    if (!force && _activeSync == sync) return;
    _activeSync = sync;
    final seq = ++_activeSyncSeq;
    final previous = Map<int, ChatStep>.of(_state.activeStepsByIndex);
    final requestedOffset = _state.hasOlderSteps
        ? _state.activeEarliestLoadedStepIndex
        : 0;
    try {
      bool isCurrent() =>
          !_session.disposed &&
          context == _session.serverContext &&
          _state.activeSelectionRevision == revision;
      Future<Map<String, dynamic>> fetch(int offset) => _rpc(
        'GetCascadeTrajectorySteps',
        {
          'cascadeId': cascadeId,
          if (offset > 0) 'stepOffset': offset,
          if (offset > 0)
            'trajectoryVerbosity': 'CLIENT_TRAJECTORY_VERBOSITY_PROD_UI',
        },
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      final stepsResp = await fetch(requestedOffset);
      if (!isCurrent()) return;
      _state.recordTrajectoryId(cascadeId, extractTrajectoryId(stepsResp));
      final rawStepsField = stepsResp['steps'];
      final received = rawStepsField is List<dynamic>
          ? rawStepsField
          : (rawStepsField == null ? const <dynamic>[] : null);
      final page = received == null
          ? null
          : await ConversationHistory.verifyTrajectoryPageOffset(
              steps: received,
              requestedOffset: requestedOffset,
              fetch: fetch,
              isCurrent: isCurrent,
            );
      if (!isCurrent()) return;
      final rawSteps = page?.steps;
      final effectiveOffset = page?.stepOffset ?? 0;
      var stepsChanged = false;
      var cloudSnapshotLagsStream = false;
      final isCloud = _readActiveIsCloud();
      if (rawSteps != null) {
        for (var j = 0; j < rawSteps.length; j++) {
          final i = effectiveOffset + j;
          final item = rawSteps[j];
          if (item is Map<String, dynamic> &&
              identical(_state.activeStepsByIndex[i], previous[i]) &&
              !(previous[i]?.matchesRawJson(item) ?? false)) {
            final resolved = _state.resolveIncomingStep(
              cascadeId,
              i,
              item,
              existingStep: previous[i],
            );
            if (resolved == null) continue;
            var step = resolved;
            final prevStep = previous[i];
            if (isCloud &&
                prevStep != null &&
                isCloudStepRegression(prevStep, step)) {
              cloudSnapshotLagsStream = true;
              continue;
            }
            if (step.kind == ChatStepKind.userInput) {
              _queue.recordObservedUserStep(cascadeId, step);
              if (_state.activeStepsByIndex[i]?.kind != ChatStepKind.userInput ||
                  _state.optimisticUserStep != null) {
                step = _queue.confirmUserStep(step);
              }
            }
            _state.activeStepsByIndex[i] = step;
            stepsChanged = true;
          }
        }
        // Cloud `GetCascadeTrajectorySteps` can lag behind `StreamAgentStateUpdates`
        // both while running and shortly after transitioning to idle; never prune
        // streamed trailing steps on a stale Cloud snapshot and retry until caught up.
        final isRunningOrPending =
            !_state.stateFor(cascadeId).idle ||
            _readActiveIsRunning() ||
            _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
        final endExclusive = effectiveOffset + rawSteps.length;
        final trailingIndices = [
          for (final idx in _state.activeStepsByIndex.keys)
            if (idx >= endExclusive &&
                previous.containsKey(idx) &&
                identical(_state.activeStepsByIndex[idx], previous[idx]))
              idx,
        ];
        cloudSnapshotLagsStream =
            cloudSnapshotLagsStream || (isCloud && trailingIndices.isNotEmpty);
        final staleTrailing =
            (isRunningOrPending ||
                preserveStreamedTailOnLag ||
                cloudSnapshotLagsStream)
            ? const <int>[]
            : trailingIndices;
        if (staleTrailing.isNotEmpty) {
          final staleSet = staleTrailing.toSet();
          for (final idx in staleTrailing) {
            _state.activeStepsByIndex.remove(idx);
          }
          _state.stepTokenUsage.removeWhere((idx, _) => staleSet.contains(idx));
          _state.genCallUsage.removeWhere(
            (_, rec) => staleSet.contains(rec.maxStep),
          );
          stepsChanged = true;
        }
        if (cloudSnapshotLagsStream && !isRunningOrPending) {
          _scheduleCloudIdleRetry(
            cascadeId,
            context: context,
            revision: revision,
          );
        } else if (!cloudSnapshotLagsStream) {
          _cancelCloudIdleRetry();
        }
      }
      if (stepsChanged) {
        _state.invalidateSteps(split: false);
        _state.observeStepsModel(cascadeId, _state.activeStepsByIndex.values);
      }
      if (rawSteps != null &&
          (stepsChanged ||
              (rawSteps.isEmpty && !_queue.knownSteps.containsKey(cascadeId)))) {
        _queue.recordKnownSteps(cascadeId, _state.activeStepsByIndex);
      }
      final previousRun = _state.stateFor(cascadeId);
      final previousExecutionStatus = _state.activeExecutionStatus;
      final previousModelRequestStatus = _state.activeModelRequestStatus;
      final previousHook = _state.activeHook;
      final hadPendingTurns =
          _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      final observedTurns = _queue.observedPendingTurns(
        cascadeId,
        _state.activeStepsByIndex.values,
      );
      // Reconcile stuck running/resuming state against streamed summary metadata.
      final summary =
          _state.streamedSummaries[cascadeId] ??
          _state.conversations
              .where((c) => c.cascadeId == cascadeId)
              .firstOrNull;
      final lastStep = _state.activeStepsByIndex.isNotEmpty
          ? _state.activeStepsByIndex[_state.activeStepsByIndex.lastKey()!]
          : null;
      final summaryCoversLastStep =
          lastStep?.kind != ChatStepKind.userInput ||
          (summary != null &&
              summary.stepCount >= _state.activeStepsByIndex.length);
      if (summary != null &&
          !summary.notFullyIdle &&
          !summary.isRunning &&
          !summary.isWaitingForUser &&
          !runStatusIsActive(summary.status) &&
          summaryCoversLastStep &&
          (_readActiveIsRunning() ||
              _queue.messageQueues[cascadeId]?.ready == false) &&
          lastStep?.isRunning != true &&
          lastStep?.waitingForInteraction != true) {
        _state.setRunState(
          cascadeId,
          (status: summary.status, idle: true),
        );
        _state.activeExecutionStatus = '';
        _state.activeModelRequestStatus = null;
        _state.activeHook = null;
        _queue.updateQueueReadiness(
          cascadeId,
          ready: true,
          observedTurns: observedTurns,
        );
      } else if (observedTurns.isNotEmpty) {
        _queue.updateQueueReadiness(
          cascadeId,
          ready: false,
          observedTurns: observedTurns,
        );
      }
      final statusChanged =
          previousRun != _state.stateFor(cascadeId) ||
          hadPendingTurns !=
              (_queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty ==
                  true);
      if (stepsChanged ||
          statusChanged ||
          previousExecutionStatus != _state.activeExecutionStatus ||
          previousModelRequestStatus != _state.activeModelRequestStatus ||
          previousHook != _state.activeHook) {
        _notify({
          ChangeSlice.mainConversation,
          if (statusChanged && _state.splitCascadeId == cascadeId)
            ChangeSlice.splitConversation,
          if (statusChanged) ChangeSlice.sidebar,
        });
      }
      if (stepsChanged) {
        await loadGeneratorMetadata(cascadeId);
      }
    } catch (e) {
      _reportCaught('SYNC_TRAJECTORY', e);
    } finally {
      if (_activeSync == sync && seq == _activeSyncSeq) _activeSync = null;
    }
  }

  Future<void> syncSplitTrajectory(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.splitCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _state.splitSelectionRevision;
    final previous = Map<int, ChatStep>.of(_state.splitStepsByIndex);
    try {
      final stepsResp = await _rpc(
        'GetCascadeTrajectorySteps',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      _state.recordTrajectoryId(cascadeId, extractTrajectoryId(stepsResp));
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.splitSelectionRevision != revision) {
        return;
      }
      final rawStepsField = stepsResp['steps'];
      final rawSteps = rawStepsField is List<dynamic>
          ? rawStepsField
          : (rawStepsField == null ? const [] : null);
      var changed = false;
      if (rawSteps != null) {
        for (var i = 0; i < rawSteps.length; i++) {
          final item = rawSteps[i];
          if (item is Map<String, dynamic> &&
              identical(_state.splitStepsByIndex[i], previous[i]) &&
              !(previous[i]?.matchesRawJson(item) ?? false)) {
            final resolved = _state.resolveIncomingStep(
              cascadeId,
              i,
              item,
              existingStep: previous[i],
            );
            if (resolved == null) continue;
            var step = resolved;
            if (step.kind == ChatStepKind.userInput) {
              _queue.recordObservedUserStep(cascadeId, step);
              if (_state.splitStepsByIndex[i]?.kind != ChatStepKind.userInput ||
                  _state.optimisticSplitStep != null) {
                step = _queue.confirmUserStep(step, split: true);
              }
            }
            _state.splitStepsByIndex[i] = step;
            changed = true;
          }
        }
        final isRunningOrPending =
            !_state.stateFor(cascadeId).idle ||
            _queue.isConversationGenerating(cascadeId) ||
            _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
        final staleTrailing = isRunningOrPending
            ? const <int>[]
            : [
                for (final idx in _state.splitStepsByIndex.keys)
                  if (idx >= rawSteps.length &&
                      previous.containsKey(idx) &&
                      identical(_state.splitStepsByIndex[idx], previous[idx]))
                    idx,
              ];
        if (staleTrailing.isNotEmpty) {
          for (final idx in staleTrailing) {
            _state.splitStepsByIndex.remove(idx);
          }
          changed = true;
        }
      }
      if (changed) {
        _state.invalidateSteps(split: true);
        _state.observeStepsModel(cascadeId, _state.splitStepsByIndex.values);
      }
      if (rawSteps != null &&
          (changed ||
              (rawSteps.isEmpty && !_queue.knownSteps.containsKey(cascadeId)))) {
        _queue.recordKnownSteps(cascadeId, _state.splitStepsByIndex);
      }
      final previousRun = _state.stateFor(cascadeId);
      final hadPendingTurns =
          _queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true;
      final observedTurns = _queue.observedPendingTurns(
        cascadeId,
        _state.splitStepsByIndex.values,
      );
      if (_state.activeCascadeId != cascadeId) {
        final summary = _state.summaryFor(cascadeId);
        final lastStep = _state.splitStepsByIndex.isNotEmpty
            ? _state.splitStepsByIndex[_state.splitStepsByIndex.lastKey()!]
            : null;
        final summaryCoversLastStep =
            lastStep?.kind != ChatStepKind.userInput ||
            (summary != null &&
                summary.stepCount >= _state.splitStepsByIndex.length);
        if (summary != null &&
            !summary.notFullyIdle &&
            !summary.isRunning &&
            !summary.isWaitingForUser &&
            !runStatusIsActive(summary.status) &&
            summaryCoversLastStep &&
            (_queue.isConversationGenerating(cascadeId) ||
                _queue.messageQueues[cascadeId]?.ready == false) &&
            lastStep?.isRunning != true &&
            lastStep?.waitingForInteraction != true) {
          _state.setRunState(
            cascadeId,
            (status: summary.status, idle: true),
          );
          _state.clearRunningModel(cascadeId);
          _queue.updateQueueReadiness(
            cascadeId,
            ready: true,
            observedTurns: observedTurns,
          );
          changed = true;
        } else if (observedTurns.isNotEmpty) {
          _queue.updateQueueReadiness(
            cascadeId,
            ready: false,
            observedTurns: observedTurns,
          );
        }
      } else if (observedTurns.isNotEmpty) {
        _queue.updateQueueReadiness(
          cascadeId,
          ready: false,
          observedTurns: observedTurns,
        );
      }
      final runChanged = previousRun != _state.stateFor(cascadeId);
      final pendingChanged =
          hadPendingTurns !=
          (_queue.messageQueues[cascadeId]?.pendingTurns.isNotEmpty == true);
      if (changed || pendingChanged || runChanged) {
        _notify({
          ChangeSlice.splitConversation,
          if (pendingChanged && _state.activeCascadeId == cascadeId)
            ChangeSlice.mainConversation,
          if (pendingChanged || runChanged) ChangeSlice.sidebar,
        });
      }
    } catch (e) {
      _reportCaught('SYNC_SPLIT', e);
    }
  }

  Future<void> loadGeneratorMetadata(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.activeCascadeId != cascadeId) {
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
      final list = switch (resp['generatorMetadata']) {
        final List<dynamic> l => l,
        _ => const <dynamic>[],
      };
      _ingestGeneratorMetadatas(cascadeId, list, replace: true);
      _notify({ChangeSlice.mainConversation});
    } catch (e) {
      _reportCaught('GEN_METADATA', e, null, 'DEBUG');
    }
  }

  Future<void> loadSplitGeneratorMetadata(String cascadeId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        _state.splitCascadeId != cascadeId) {
      return;
    }
    final context = _session.serverContext;
    final revision = _state.splitSelectionRevision;
    try {
      final resp = await _rpc(
        'GetCascadeTrajectoryGeneratorMetadata',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.splitSelectionRevision != revision) {
        return;
      }
      final list = switch (resp['generatorMetadata']) {
        final List<dynamic> l => l,
        _ => const <dynamic>[],
      };
      final changed = _state.observeGeneratorMetadatasModel(
        cascadeId,
        list,
        isRunning: !_state.stateFor(cascadeId).idle,
      );
      if (changed) {
        _notify({
          ChangeSlice.splitConversation,
          if (_state.activeCascadeId == cascadeId)
            ChangeSlice.mainConversation,
        });
      }
    } catch (e) {
      _reportCaught('SPLIT_GEN_METADATA', e, null, 'DEBUG');
    }
  }

  void _ingestGeneratorMetadatas(
    String cascadeId,
    List<dynamic> list, {
    List<dynamic>? indices,
    bool replace = false,
  }) {
    final modelChanged = _state.observeGeneratorMetadatasModel(
      cascadeId,
      list,
      isRunning: !_state.stateFor(cascadeId).idle || _readActiveIsRunning(),
    );
    if (modelChanged && cascadeId == _state.activeCascadeId) {
      final refreshSlash = _refreshSlashCommands;
      if (refreshSlash != null) unawaited(refreshSlash());
    }
    if (replace && list.isNotEmpty) {
      _state.genCallUsage.clear();
      _state.stepTokenUsage.clear();
    }
    final fallbackMaxStep = _state.activeStepsByIndex.isNotEmpty
        ? _state.activeStepsByIndex.lastKey()!
        : -1;
    for (var i = 0; i < list.length; i++) {
      final item = list[i];
      if (item is! Map<String, dynamic>) continue;
      final chatModel = switch (item['chatModel']) {
        final Map<String, dynamic> m => m,
        _ => null,
      };
      final usageMap = switch (chatModel?['usage']) {
        final Map<String, dynamic> m => m,
        _ => null,
      };
      if (usageMap == null) continue;
      final usage = StepTokenUsage.fromUsageJson(usageMap);
      if (!usage.hasData) continue;
      final rawStepIndices = switch (item['stepIndices']) {
        final List<dynamic> l => l,
        _ => const <dynamic>[],
      };
      final parsedSteps = <int>[];
      var maxIdx = -1;
      for (final rawIdx in rawStepIndices) {
        final idx = switch (rawIdx) {
          final num n when n.isFinite => n.toInt(),
          final Object o => int.tryParse(o.toString()),
          null => null,
        };
        if (idx != null) {
          parsedSteps.add(idx);
          _state.stepTokenUsage[idx] = usage;
          if (idx > maxIdx) maxIdx = idx;
        }
      }
      if (maxIdx < 0) {
        maxIdx = fallbackMaxStep;
      }
      if (maxIdx >= 0) {
        int? metaIndex;
        if (indices != null && i < indices.length) {
          final rawMetaIdx = indices[i];
          metaIndex = switch (rawMetaIdx) {
            final num n when n.isFinite => n.toInt(),
            final Object o => int.tryParse(o.toString()),
            null => null,
          };
        } else if (replace) {
          metaIndex = i;
        }
        final msgId = (usageMap['messageId'] ?? usageMap['message_id'])
                ?.toString()
                .trim() ??
            '';
        // Never key solely by `executionId`: a single turn shares one
        // executionId across all tool/planner LLM calls, which overwrote
        // earlier calls and underreported multi-call turns.
        final String key;
        if (metaIndex != null) {
          key = 'meta:$metaIndex';
        } else if (msgId.isNotEmpty) {
          key = 'msg:$msgId';
        } else if (parsedSteps.isNotEmpty) {
          parsedSteps.sort();
          key = 'steps:${parsedSteps.join(",")}';
        } else {
          key = 'call_${i}_step_$maxIdx';
        }
        _state.genCallUsage[key] = (maxStep: maxIdx, usage: usage);
      }
    }
  }

  static Iterable<({int index, Map<String, dynamic> raw})> _indexedSteps(
    Object? update,
  ) sync* {
    if (update is! Map<String, dynamic>) return;
    final steps = update['steps'];
    final indices = update['indices'] ?? const [];
    if (steps is! List || indices is! List) return;
    for (var i = 0; i < steps.length; i++) {
      final index = i < indices.length ? indices[i] : i;
      final raw = steps[i];
      if (index is num && index.isFinite && raw is Map<String, dynamic>) {
        yield (index: index.toInt(), raw: raw);
      }
    }
  }

  void _mirrorTerminalStep(
    String cascadeId,
    int stepIndex,
    ChatStep step,
    Set<ChangeSlice> slices, {
    required bool fromSplit,
  }) {
    final otherMatches = fromSplit
        ? _state.activeCascadeId == cascadeId
        : _state.splitCascadeId == cascadeId;
    if (!otherMatches) return;
    final otherMap = fromSplit
        ? _state.activeStepsByIndex
        : _state.splitStepsByIndex;
    final otherStep = otherMap[stepIndex];
    if (otherStep == null) return;
    final incomingKey = interactionRequestKey(step.requestedInteraction);
    final otherKey = interactionRequestKey(otherStep.requestedInteraction);
    final otherIsTerminal = ChatStep.isTerminalStepStatus(otherStep.status);
    final shouldMirror =
        (!otherIsTerminal &&
            (incomingKey == null || incomingKey == otherKey)) ||
        (otherIsTerminal &&
            otherStep.codeOrOutput.isEmpty &&
            step.codeOrOutput.isNotEmpty &&
            (incomingKey == null ||
                otherKey == null ||
                incomingKey == otherKey));
    if (!shouldMirror) return;
    otherMap[stepIndex] = step;
    _state.invalidateSteps(split: !fromSplit);
    slices.add(
      fromSplit ? ChangeSlice.mainConversation : ChangeSlice.splitConversation,
    );
  }

  void applySplitEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == 'agent_state_split') {
      final update = payload['update'];
      final splitId = _state.splitCascadeId;
      if (update is! Map<String, dynamic> || splitId == null) return;
      final cid = update['conversationId']?.toString();
      if (cid == null || cid.isEmpty || cid != splitId) return;
      final previousRun = _state.stateFor(splitId);
      final hadPendingTurns =
          _queue.messageQueues[splitId]?.pendingTurns.isNotEmpty == true;
      final rawMainUpdate = update['mainTrajectoryUpdate'];
      final mainUpd = rawMainUpdate is Map<String, dynamic>
          ? rawMainUpdate
          : null;
      _state.recordTrajectoryId(
        splitId,
        extractTrajectoryId(mainUpd) ?? extractTrajectoryId(update),
      );
      if (_state.applyArtifactSnapshotsUpdate(
        splitId,
        update['artifactSnapshotsUpdate'] ??
            update['artifact_snapshots_update'],
      )) {
        slices.add(ChangeSlice.splitConversation);
      }
      final runStatus = (mainUpd?['status'] ?? update['status'])?.toString();
      final fullyIdle = mainUpd?['fullyIdle'] ?? update['fullyIdle'];
      if (update.containsKey('activeHook') ||
          update.containsKey('active_hook')) {
        _state.splitActiveHook = ActiveHookStatus.fromJson(
          update['activeHook'] ?? update['active_hook'],
        );
      } else if (update['status'] != null) {
        // Proto3 omits cleared active_hook on full AgentStateUpdate snapshots
        // (matching Antigravity 2.0's Kda: `c.activeHook = b.activeHook`).
        _state.splitActiveHook = null;
      }
      if (update.containsKey('executionStatus') ||
          update.containsKey('execution_status')) {
        final splitExec = parseExecutionStatus(
          update['executionStatus'] ?? update['execution_status'],
        );
        _state.splitExecutionStatus = splitExec.text;
        _state.splitModelRequestStatus = splitExec.modelRequest;
      } else if (update['status'] != null) {
        _state.splitModelRequestStatus = null;
        if (!_state.splitExecutionStatus.toLowerCase().contains('resuming')) {
          _state.splitExecutionStatus = '';
        }
      }
      var newUserStep = false;
      var userStepUpdated = false;
      var waitingStep = false;
      var splitStepsMutated = false;
      for (final (index: stepIdx, raw: stepMap) in _indexedSteps(
        mainUpd?['stepsUpdate'],
      )) {
        final previousStep = _state.splitStepsByIndex[stepIdx];
        if (previousStep != null && previousStep.matchesRawJson(stepMap)) {
          if (previousStep.waitingForInteraction &&
              !_state.isInteractionAnswered(splitId, stepIdx) &&
              _state.canRespondToInteraction(splitId, stepIdx)) {
            waitingStep = true;
          }
          continue;
        }
        final resolved = _state.resolveIncomingStep(
          splitId,
          stepIdx,
          stepMap,
          existingStep: previousStep,
        );
        if (resolved == null) continue;
        var step = resolved;
        final alreadyKnownUser =
            _queue.knownSteps[splitId]?.userInputs[stepIdx] == step.text.trim();
        if (step.kind == ChatStepKind.userInput) {
          _queue.recordObservedUserStep(splitId, step);
          final isFirstUserAtIndex =
              _state.splitStepsByIndex[stepIdx]?.kind != ChatStepKind.userInput;
          if (isFirstUserAtIndex && !alreadyKnownUser) newUserStep = true;
          userStepUpdated = true;
          if (isFirstUserAtIndex || _state.optimisticSplitStep != null) {
            step = _queue.confirmUserStep(step, split: true);
          }
        }
        _state.splitStepsByIndex[stepIdx] = step;
        splitStepsMutated = true;
        _state.invalidateSteps(split: true);
        _queue.recordKnownStepUpdate(splitId, stepIdx, step);
        if (ChatStep.isTerminalStepStatus(step.status)) {
          _mirrorTerminalStep(splitId, stepIdx, step, slices, fromSplit: true);
        }
        final previousNeedsAttention =
            previousStep != null &&
            previousStep.waitingForInteraction &&
            !_state.isInteractionAnswered(splitId, stepIdx) &&
            _state.canRespondToInteraction(splitId, stepIdx);
        final needsUserAttention =
            step.waitingForInteraction &&
            !_state.isInteractionAnswered(splitId, stepIdx) &&
            _state.canRespondToInteraction(splitId, stepIdx);
        waitingStep |= needsUserAttention;
        if (needsUserAttention && !previousNeedsAttention) {
          final dedupeKey = waitingStepNotificationKey(
            splitId,
            stepIdx,
            stepMap,
          );
          if (_state.claimWaitingStepNotification(dedupeKey)) {
            final copy = formatWaitingStepNotification(
              stepMap,
              parsedStep: step,
            );
            _desktop.triggerNotification(
              isPermission: true,
              title: copy.title,
              titleArgs: copy.titleArgs,
              message: copy.body,
              messageArgs: copy.bodyArgs,
              isConversationInView: true,
            );
          }
        }
      }
      if (splitStepsMutated) {
        _state.observeStepsModel(splitId, _state.splitSteps);
      }
      final splitGenUpd = switch (mainUpd?['generatorMetadatasUpdate']) {
        final Map<String, dynamic> m => m,
        _ => null,
      };
      if (splitGenUpd != null && splitGenUpd['generatorMetadatas'] is List) {
        _state.observeGeneratorMetadatasModel(
          splitId,
          splitGenUpd['generatorMetadatas'] as List<dynamic>,
          isRunning: !_state.stateFor(splitId).idle,
        );
      }
      final detailed = ConversationState.runStateDetailed(
        runStatus,
        fullyIdle,
        waitingStep: waitingStep,
      );
      final state = detailed?.state;
      if (state != null) _queue.bumpAgentStateEpoch(splitId);
      if (state?.idle == true) {
        _state.splitExecutionStatus = '';
        _state.splitModelRequestStatus = null;
        _state.splitActiveHook = null;
        _state.clearRunningModel(splitId);
      }
      if (_state.activeCascadeId != splitId &&
          (state != null || newUserStep || userStepUpdated)) {
        if (detailed != null) {
          _state.setRunState(
            splitId,
            detailed.state,
            inferredFromNotFullyIdle: detailed.inferredFromNotFullyIdle,
          );
        }
        final observedTurns = _queue.observedPendingTurns(
          splitId,
          _state.splitStepsByIndex.values,
        );
        final upperStatus = state?.status.toUpperCase() ?? '';
        final isRunningOrWaiting =
            upperStatus.contains('RUNNING') || upperStatus.contains('WAITING');
        _queue.updateQueueReadiness(
          splitId,
          ready: state?.idle == true,
          observedTurns: observedTurns,
          runningBeforeEpoch:
              isRunningOrWaiting &&
                  previousRun.idle &&
                  !(newUserStep && observedTurns.isEmpty)
              ? _queue.agentStateEpochFor(splitId)
              : null,
        );
      }
      slices.add(ChangeSlice.splitConversation);
      final pendingChanged =
          hadPendingTurns !=
          (_queue.messageQueues[splitId]?.pendingTurns.isNotEmpty == true);
      if (previousRun != _state.stateFor(splitId) || pendingChanged) {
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
      final update = payload['update'];
      if (update is! Map<String, dynamic>) return;
      final cid = update['conversationId']?.toString();
      final activeId = _state.activeCascadeId;
      if (activeId == null || cid == null || cid.isEmpty || cid != activeId) {
        return;
      }
      final previousRun = _state.stateFor(activeId);
      final hadPendingTurns =
          _queue.messageQueues[activeId]?.pendingTurns.isNotEmpty == true;
      final rawMainUpdate = update['mainTrajectoryUpdate'];
      final mainUpd = rawMainUpdate is Map<String, dynamic>
          ? rawMainUpdate
          : null;
      _state.recordTrajectoryId(
        activeId,
        extractTrajectoryId(mainUpd) ?? extractTrajectoryId(update),
      );
      if (_state.applyArtifactSnapshotsUpdate(
        activeId,
        update['artifactSnapshotsUpdate'] ??
            update['artifact_snapshots_update'],
      )) {
        slices.add(ChangeSlice.mainConversation);
      }
      final fullyIdle = mainUpd?['fullyIdle'] ?? update['fullyIdle'];
      final runStatus = (mainUpd?['status'] ?? update['status'])?.toString();
      final nextOpenElsewhere = ConversationState.parseOpenElsewhereUpdate(
        update,
        current: _state.activeOpenElsewhere,
      );
      if (nextOpenElsewhere != _state.activeOpenElsewhere) {
        _state.activeOpenElsewhere = nextOpenElsewhere;
        if (!nextOpenElsewhere) {
          _state.openElsewhereDismissed = false;
        }
      }
      if (update['contextWindowUsage'] is Map<String, dynamic>) {
        _state.activeContextUsage = ContextUsage.fromJson(
          update['contextWindowUsage'] as Map<String, dynamic>,
        );
      }
      if (update.containsKey('activeHook') ||
          update.containsKey('active_hook')) {
        _state.activeHook = ActiveHookStatus.fromJson(
          update['activeHook'] ?? update['active_hook'],
        );
      } else if (update['status'] != null) {
        // Proto3 omits cleared active_hook on full AgentStateUpdate snapshots
        // (matching Antigravity 2.0's Kda: `c.activeHook = b.activeHook`).
        _state.activeHook = null;
      }
      if (update.containsKey('executionStatus') ||
          update.containsKey('execution_status')) {
        final parsedExec = parseExecutionStatus(
          update['executionStatus'] ?? update['execution_status'],
        );
        _state.activeExecutionStatus = parsedExec.text;
        _state.activeModelRequestStatus = parsedExec.modelRequest;
      } else if (update['status'] != null) {
        _state.activeModelRequestStatus = null;
        if (!_state.activeExecutionStatus.toLowerCase().contains('resuming')) {
          _state.activeExecutionStatus = '';
        }
      }

      var newUserStep = false;
      var userStepUpdated = false;
      var waitingStep = false;
      var activeStepsMutated = false;
      final wasLoading = _state.loadingConversation;
      if (mainUpd != null) {
        final stepsUpd = mainUpd['stepsUpdate'];
        if (stepsUpd is Map) {
          final totalLen =
              (stepsUpd['totalLength'] ?? stepsUpd['total_length']) as num?;
          if (totalLen != null && totalLen.toInt() > _state.activeTotalStepCount) {
            _state.activeTotalStepCount = totalLen.toInt();
          }
        }
        for (final (index: stepIdx, raw: stepMap) in _indexedSteps(
          stepsUpd,
        )) {
          final previousStep = _state.activeStepsByIndex[stepIdx];
          if (previousStep != null && previousStep.matchesRawJson(stepMap)) {
            if (previousStep.waitingForInteraction &&
                !_state.isInteractionAnswered(activeId, stepIdx) &&
                _state.canRespondToInteraction(activeId, stepIdx)) {
              waitingStep = true;
            }
            continue;
          }
          final previousNeedsAttention =
              previousStep != null &&
              previousStep.waitingForInteraction &&
              !_state.isInteractionAnswered(activeId, stepIdx) &&
              _state.canRespondToInteraction(activeId, stepIdx);
          final resolved = _state.resolveIncomingStep(
            activeId,
            stepIdx,
            stepMap,
            existingStep: previousStep,
          );
          if (resolved == null) continue;
          var parsedStep = resolved;
          final alreadyKnownUser =
              _queue.knownSteps[activeId]?.userInputs[stepIdx] ==
              parsedStep.text.trim();
          if (parsedStep.kind == ChatStepKind.userInput) {
            _queue.recordObservedUserStep(activeId, parsedStep);
            final isFirstUserAtIndex =
                _state.activeStepsByIndex[stepIdx]?.kind !=
                ChatStepKind.userInput;
            if (isFirstUserAtIndex && !alreadyKnownUser) newUserStep = true;
            userStepUpdated = true;
            if (isFirstUserAtIndex || _state.optimisticUserStep != null) {
              parsedStep = _queue.confirmUserStep(parsedStep);
            }
          }
          _state.activeStepsByIndex[stepIdx] = parsedStep;
          activeStepsMutated = true;
          _state.invalidateSteps(split: false);
          _queue.recordKnownStepUpdate(activeId, stepIdx, parsedStep);
          if (ChatStep.isTerminalStepStatus(parsedStep.status)) {
            _mirrorTerminalStep(
              activeId,
              stepIdx,
              parsedStep,
              slices,
              fromSplit: false,
            );
          }
          final needsUserAttention =
              parsedStep.waitingForInteraction &&
              !_state.isInteractionAnswered(activeId, stepIdx) &&
              _state.canRespondToInteraction(activeId, stepIdx);
          waitingStep |= needsUserAttention;
          if (_state.activeExecutionStatus.toLowerCase().contains('resuming') &&
              parsedStep.kind != ChatStepKind.userInput) {
            _state.activeExecutionStatus = '';
          }
          if (needsUserAttention && stepIdx > _state.lastWaitingStepIndex) {
            _state.lastWaitingStepIndex = stepIdx;
            if (!wasLoading && !previousNeedsAttention) {
              final dedupeKey = waitingStepNotificationKey(
                activeId,
                stepIdx,
                stepMap,
              );
              if (_state.claimWaitingStepNotification(dedupeKey)) {
                final copy = formatWaitingStepNotification(
                  stepMap,
                  parsedStep: parsedStep,
                );
                _desktop.triggerNotification(
                  isPermission: true,
                  title: copy.title,
                  titleArgs: copy.titleArgs,
                  message: copy.body,
                  messageArgs: copy.bodyArgs,
                );
              }
            }
          }
        }
        if (activeStepsMutated) {
          _state.observeStepsModel(activeId, _state.activeSteps);
        }
        final genUpd = switch (mainUpd['generatorMetadatasUpdate']) {
          final Map<String, dynamic> m => m,
          _ => null,
        };
        if (genUpd != null && genUpd['generatorMetadatas'] is List) {
          _ingestGeneratorMetadatas(
            activeId,
            genUpd['generatorMetadatas'] as List<dynamic>,
            indices: genUpd['indices'] is List
                ? genUpd['indices'] as List<dynamic>
                : null,
          );
        }
      }

      final diffsUpd = switch (update['trajectoryFileDiffsUpdate']) {
        final Map<String, dynamic> m => m,
        _ => null,
      };
      if (_state.activeCascadeId != null &&
          diffsUpd != null &&
          diffsUpd['diffs'] is List) {
        _state.diffRequest++;
        _state.activeDiffs = (diffsUpd['diffs'] as List<dynamic>)
            .whereType<Map<String, dynamic>>()
            .map(FileDiffItem.fromJson)
            .where((d) => !d.isNoop)
            .toList();
      }
      final bgTasksUpd = switch (update['backgroundTasksUpdate'] ??
          update['background_tasks_update']) {
        final Map<String, dynamic> m => m,
        _ => null,
      };
      if (bgTasksUpd != null) {
        final rawList = (bgTasksUpd['backgroundTasks'] ??
                bgTasksUpd['background_tasks']) as List<dynamic>? ??
            const <dynamic>[];
        final rawIndices = bgTasksUpd['indices'] as List<dynamic>?;
        final totalLen =
            ((bgTasksUpd['totalLength'] ?? bgTasksUpd['total_length']) as num?)
                ?.toInt();
        _state.activeBackgroundTaskSlots = applySparseIndexedSlots(
          current: _state.activeBackgroundTaskSlots,
          incoming: rawList,
          indices: rawIndices,
          totalLength: totalLen,
          parse: (raw) => raw is Map<String, dynamic>
              ? BackgroundTaskItem.fromRunningProto(raw)
              : null,
        );
        _state.activeHasLiveBackgroundTasksUpdate = true;
      }
      final accSectionsUpd = switch (update['accumulatedSectionsUpdate'] ??
          update['accumulated_sections_update']) {
        final Map<String, dynamic> m => m,
        _ => null,
      };
      if (accSectionsUpd != null) {
        final rawSections = (accSectionsUpd['accumulatedSections'] ??
                accSectionsUpd['accumulated_sections']) as List<dynamic>? ??
            const <dynamic>[];
        for (final sec in rawSections) {
          if (sec is! Map<String, dynamic>) continue;
          final secKey = sec['key']?.toString() ?? '';
          final rawItems = sec['items'] as List<dynamic>? ?? const <dynamic>[];
          final rawIndices = sec['indices'] as List<dynamic>?;
          final totalLen =
              ((sec['totalLength'] ?? sec['total_length']) as num?)?.toInt();
          if (secKey == 'background_tasks') {
            _state.activeAccumulatedBackgroundTaskSlots =
                applySparseIndexedSlots(
                  current: _state.activeAccumulatedBackgroundTaskSlots,
                  incoming: rawItems,
                  indices: rawIndices,
                  totalLength: totalLen,
                  parse: (raw) => raw is Map<String, dynamic>
                      ? BackgroundTaskItem.fromAccumulatedItem(raw)
                      : null,
                );
          } else if (secKey == 'active_goal') {
            _state.activeGoalSlots = applySparseIndexedSlots(
              current: _state.activeGoalSlots,
              incoming: rawItems,
              indices: rawIndices,
              totalLength: totalLen,
              parse: (raw) => raw is Map<String, dynamic>
                  ? ActiveGoalItem.fromAccumulatedItem(raw, forceActive: true)
                  : null,
            );
            _state.activeHasLiveGoalsUpdate = true;
          } else if (secKey == 'all_goals') {
            _state.allGoalSlots = applySparseIndexedSlots(
              current: _state.allGoalSlots,
              incoming: rawItems,
              indices: rawIndices,
              totalLength: totalLen,
              parse: (raw) => raw is Map<String, dynamic>
                  ? ActiveGoalItem.fromAccumulatedItem(raw)
                  : null,
            );
            _state.activeHasLiveGoalsUpdate = true;
          }
        }
      }
      final detailed = ConversationState.runStateDetailed(
        runStatus,
        fullyIdle,
        waitingStep: waitingStep,
      );
      final state = detailed?.state;
      if (detailed != null && state != null) {
        _queue.bumpAgentStateEpoch(activeId);
        final wasBusy =
            !_state.activeFullyIdle ||
            _queue.messageQueues[activeId]?.pendingTurns.isNotEmpty == true;
        _state.setRunState(
          activeId,
          detailed.state,
          inferredFromNotFullyIdle: detailed.inferredFromNotFullyIdle,
        );
        if (state.idle) {
          _state.activeExecutionStatus = '';
          _state.activeModelRequestStatus = null;
          _state.activeHook = null;
          _state.clearRunningModel(activeId);
          final hasPendingTurns =
              _queue.messageQueues[activeId]?.pendingTurns.isNotEmpty == true;
          if (wasBusy && !hasPendingTurns) {
            unawaited(loadGeneratorMetadata(activeId));
            unawaited(_refreshConversations());
            if (_readActiveIsCloud()) {
              _cancelCloudIdleRetry();
              unawaited(
                syncActiveTrajectory(
                  activeId,
                  force: true,
                  preserveStreamedTailOnLag: true,
                ),
              );
            }
            final summary = _state.summaryFor(activeId);
            final userCancelled = _state.userCancelledCascadeIds.contains(
              activeId,
            );
            final termReason =
                summary?.latestExecutorTerminationReason.toUpperCase() ?? '';
            final isCanceledByReason = termReason.contains('USER_CANCELED') ||
                termReason.contains('USER_CANCELLED');
            final hasRunningTasks =
                _state.activeRunningBackgroundTasks.isNotEmpty ||
                _state.activeBackgroundTaskCount > 0;
            final hasRunningSubagents = summary?.hasRunningSubagents == true;
            final stillNotFullyIdle =
                fullyIdle == false ||
                (fullyIdle != true && summary?.notFullyIdle == true);
            final isSubagent = summary?.isSubagent == true;
            final isSideQuestion =
                activeId == _state.splitCascadeId &&
                _state.splitIsSideQuestion;
            final lastIdxCount = _state.activeStepsByIndex.isEmpty
                ? -1
                : _state.activeStepsByIndex.keys.last + 1;
            final summaryCount = summary?.stepCount ?? 0;
            final stepMarker = lastIdxCount >= 0
                ? (summaryCount > lastIdxCount ? summaryCount : lastIdxCount)
                : (summaryCount > 0 ? summaryCount : -1);
            final lastNotified = _state.lastNotifiedCompletionStepCount[activeId];
            final isDuplicate = lastNotified != null &&
                (stepMarker == -1 || stepMarker <= lastNotified);
            final lastTurnCompleted =
                _state.lastTurnCompletedStepCount[activeId];
            final isTurnCompletedDuplicate = lastTurnCompleted != null &&
                (stepMarker == -1 || stepMarker <= lastTurnCompleted);
            final canFinishTurn = !wasLoading &&
                !userCancelled &&
                !isCanceledByReason &&
                !hasRunningTasks &&
                !hasRunningSubagents &&
                !stillNotFullyIdle &&
                !isSubagent &&
                !isSideQuestion;
            if (canFinishTurn && !isDuplicate) {
              _state.lastNotifiedCompletionStepCount[activeId] = stepMarker;
              final copy = formatAgentFinishedNotification(summary?.title);
              _desktop.triggerNotification(
                isPermission: false,
                title: copy.title,
                titleArgs: copy.titleArgs,
                message: copy.body,
                messageArgs: copy.bodyArgs,
                isConversationInView: true,
              );
            }
            if (canFinishTurn && !isTurnCompletedDuplicate) {
              _state.lastTurnCompletedStepCount[activeId] = stepMarker;
              _onTurnCompleted?.call(
                activeId,
                List<ChatStep>.unmodifiable(_state.activeStepsByIndex.values),
                summary?.title,
              );
            }
          }
        } else {
          final nextStatusUpper = state.status.toUpperCase();
          if (previousRun.idle &&
              nextStatusUpper.contains('RUNNING') &&
              !nextStatusUpper.contains('CANCEL')) {
            _state.userCancelledCascadeIds.remove(activeId);
          }
          _cancelCloudIdleRetry();
        }
      }
      if (state != null || newUserStep || userStepUpdated || bgTasksUpd != null) {
        final observedTurns = _queue.observedPendingTurns(
          activeId,
          _state.activeStepsByIndex.values,
        );
        final upperStatus = state?.status.toUpperCase() ?? '';
        final isRunningOrWaiting =
            upperStatus.contains('RUNNING') || upperStatus.contains('WAITING');
        final hasRunningTasksNow =
            _state.activeRunningBackgroundTasks.isNotEmpty ||
            _state.activeBackgroundTaskCount > 0;
        final isIdleNow =
            !hasRunningTasksNow &&
            (state != null
                ? state.idle
                : (bgTasksUpd != null && _state.stateFor(activeId).idle));
        _queue.updateQueueReadiness(
          activeId,
          ready: isIdleNow,
          observedTurns: observedTurns,
          runningBeforeEpoch:
              isRunningOrWaiting &&
                  previousRun.idle &&
                  !(newUserStep && observedTurns.isEmpty)
              ? _queue.agentStateEpochFor(activeId)
              : null,
        );
      }
      slices.add(ChangeSlice.mainConversation);
      final runChanged = previousRun != _state.stateFor(activeId);
      final pendingChanged =
          hadPendingTurns !=
          (_queue.messageQueues[activeId]?.pendingTurns.isNotEmpty == true);
      if (runChanged || pendingChanged) slices.add(ChangeSlice.sidebar);
      if (activeId == _state.splitCascadeId && (runChanged || pendingChanged)) {
        slices.add(ChangeSlice.splitConversation);
      }
      return;
    }
  }

  void cancelCloudSync() {
    _cloudSyncTimer?.cancel();
    _cloudSyncTimer = null;
    _cancelCloudIdleRetry();
  }
}
