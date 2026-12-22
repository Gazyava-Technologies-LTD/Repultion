import 'dart:async';

import '../agy_ffi.dart';
import '../diag_reporter.dart';
import '../models.dart';

import 'host.dart';
import 'models.dart';

class HarnessTurnCancelled implements Exception {
  const HarnessTurnCancelled();

  @override
  String toString() => 'Cascade cancelled';
}

class ClusterTurns {
  ClusterTurns(this._controller);

  final ClusterHost _controller;
  final Set<String> _activeStreams = <String>{};
  final Map<String, Completer<String>> _activeTurnCompleters = {};

  void stopAll() {
    for (final streamId in _activeStreams.toList()) {
      _controller.stopPoolStream(streamId);
    }
    _activeStreams.clear();
    for (final completer in _activeTurnCompleters.values) {
      if (!completer.isCompleted) {
        completer.complete('');
      }
    }
    _activeTurnCompleters.clear();
  }

  Future<void> cancelCascade(String profileId, String cascadeId) async {
    try {
      await _controller.poolRpc(
        profileId,
        'CancelCascadeInvocation',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 6),
      );
    } catch (e) {
      reportCaughtError('HARNESS_CANCEL', e, null, 'DEBUG');
    }
  }

  Future<String> run({
    required HarnessWorkspaceMode workspaceMode,
    required String? workspaceUri,
    required int runId,
    required String streamTag,
    required String profileId,
    required String prompt,
    required String? modelId,
    required String? workspaceUriOverride,
    required bool includeWorkspace,
    required void Function(String cascadeId) onCascadeStarted,
    void Function(String trajectoryId)? onTrajectoryId,
    required void Function(
      String response,
      String thinking,
      int stepCount,
      List<HarnessToolActivity> recentTools,
      ChatStep? waitingStep,
    )
    onProgress,
    required void Function(bool waiting, ChatStep? step) onWaitingChanged,
    required bool Function() isCancelled,
  }) async {
    if (isCancelled()) return '';
    final wsUri =
        workspaceUriOverride ?? (includeWorkspace ? workspaceUri : null);
    final startBody = <String, dynamic>{
      if (wsUri != null && wsUri.isNotEmpty) 'workspaceUris': [wsUri],
      if (modelId != null && modelId.isNotEmpty)
        'requestedModel': {'model': modelId},
    };
    final startResp = await _controller.poolRpc(
      profileId,
      'StartCascade',
      startBody,
    );
    if (isCancelled()) return '';
    final cascadeId = (startResp['cascadeId'] ?? startResp['id'] ?? '')
        .toString();
    if (cascadeId.isEmpty) {
      throw StateError('StartCascade did not return a cascadeId');
    }
    onCascadeStarted(cascadeId);
    String? lastTrajectoryId = extractTrajectoryId(startResp);
    if (lastTrajectoryId != null) {
      onTrajectoryId?.call(lastTrajectoryId);
    }
    void recordTrajectory(Object? payload) {
      final found = extractTrajectoryId(payload);
      if (found != null && found != lastTrajectoryId) {
        lastTrajectoryId = found;
        onTrajectoryId?.call(found);
      }
    }
    if (isCancelled()) return '';

    final streamId = 'harness_${runId}_$streamTag';
    final steps = <int, ChatStep>{};
    final completer = Completer<String>();
    completer.future.ignore();
    _activeStreams.add(streamId);
    _activeTurnCompleters[streamId] = completer;

    String latestOutput() {
      final sorted = steps.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final responses = <String>[];
      for (final entry in sorted) {
        final step = entry.value;
        if (step.kind == ChatStepKind.plannerResponse &&
            step.text.trim().isNotEmpty) {
          responses.add(step.text.trim());
        }
      }
      return responses.isNotEmpty ? responses.last : '';
    }

    String latestThinking() {
      final sorted = steps.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      for (var i = sorted.length - 1; i >= 0; i--) {
        if (sorted[i].value.thinking.trim().isNotEmpty) {
          return sorted[i].value.thinking.trim();
        }
      }
      return '';
    }

    List<HarnessToolActivity> collectRecentTools() {
      final sorted = steps.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final tools = <HarnessToolActivity>[];
      for (final entry in sorted) {
        final step = entry.value;
        if (step.kind == ChatStepKind.userInput ||
            step.kind == ChatStepKind.plannerResponse) {
          continue;
        }
        final title = step.title.isNotEmpty ? step.title : step.kind.name;
        final subtitle = step.subtitle.isNotEmpty
            ? step.subtitle
            : (step.text.isNotEmpty ? step.text.split('\n').first : '');
        tools.add(
          HarnessToolActivity(
            stepIndex: step.index,
            kind: step.kind,
            title: title,
            subtitle: subtitle,
            isRunning: step.isRunning,
            waitingForInteraction: step.waitingForInteraction,
          ),
        );
      }
      return tools.length <= 8 ? tools : tools.sublist(tools.length - 8);
    }

    ChatStep? findWaitingStep() {
      final sorted = steps.entries.toList()
        ..sort((a, b) => b.key.compareTo(a.key));
      for (final entry in sorted) {
        if (entry.value.waitingForInteraction) return entry.value;
      }
      return null;
    }

    bool observedRunningOrResponse = false;

    void handleStepsUpdate(Map<String, dynamic> stepsUpdate) {
      final indices = stepsUpdate['indices'] as List<dynamic>? ?? const [];
      final rawSteps = stepsUpdate['steps'] as List<dynamic>? ?? const [];
      final count = indices.length < rawSteps.length
          ? indices.length
          : rawSteps.length;
      for (var i = 0; i < count; i++) {
        final idx = (indices[i] as num?)?.toInt();
        final raw = rawSteps[i];
        if (idx != null && raw is Map<String, dynamic>) {
          final parsed = ChatStep.fromJson(idx, raw);
          steps[idx] = parsed;
          if (parsed.kind == ChatStepKind.plannerResponse) {
            observedRunningOrResponse = true;
          }
        }
      }
      onProgress(
        latestOutput(),
        latestThinking(),
        steps.length,
        collectRecentTools(),
        findWaitingStep(),
      );
    }

    void finishFromStatus(String status) {
      if (completer.isCompleted || isCancelled()) return;
      final upper = status.toUpperCase();
      if (upper.contains('CANCEL')) {
        completer.completeError(const HarnessTurnCancelled());
      } else if (upper.contains('TIMEOUT') || upper.contains('TIMED_OUT')) {
        completer.completeError(
          TimeoutException('Cascade $cascadeId timed out'),
        );
      } else if (upper.contains('ERROR') || upper.contains('FAIL')) {
        completer.completeError(
          StateError('Cascade $cascadeId ended with $status'),
        );
      } else if ((upper.contains('IDLE') ||
              upper.contains('DONE') ||
              upper.contains('COMPLETED')) &&
          (observedRunningOrResponse || latestOutput().isNotEmpty) &&
          findWaitingStep() == null) {
        completer.complete(latestOutput());
      }
    }

    _controller.startPoolStream(
      streamId,
      profileId,
      kLanguageServerService,
      'StreamAgentStateUpdates',
      {'conversationId': cascadeId, 'subscriberId': 'repultion-$streamId'},
      (payload) {
        if (completer.isCompleted || isCancelled()) return;
        final update = payload['update'] as Map<String, dynamic>? ?? payload;
        final mainTraj =
            update['mainTrajectoryUpdate'] as Map<String, dynamic>?;
        recordTrajectory(mainTraj ?? update);
        final status = (mainTraj?['status'] ?? update['status'] ?? '')
            .toString();
        final upperStatus = status.toUpperCase();
        if (upperStatus.contains('RUNNING')) {
          observedRunningOrResponse = true;
        }
        final stepsUpdate = mainTraj?['stepsUpdate'] as Map<String, dynamic>?;
        if (stepsUpdate != null) {
          handleStepsUpdate(stepsUpdate);
        }
        final waitingStep = findWaitingStep();
        if (upperStatus.contains('WAITING') || waitingStep != null) {
          onWaitingChanged(true, waitingStep);
        } else if (upperStatus.contains('RUNNING')) {
          onWaitingChanged(false, null);
        }
        finishFromStatus(status);
      },
      onClose: (err) {
        if (!completer.isCompleted &&
            !isCancelled() &&
            err != null &&
            err.isNotEmpty) {
          completer.completeError(StateError(err));
        }
      },
    );

    final plannerModeEnum = _controller.plannerMode == 'fast'
        ? 'CONVERSATIONAL_PLANNER_MODE_NO_PLANNING'
        : 'CONVERSATIONAL_PLANNER_MODE_DEFAULT';
    final effectivePreset = workspaceMode == HarnessWorkspaceMode.readOnly
        ? 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW'
        : _controller.effectivePermissionPreset;

    final sendBody = <String, dynamic>{
      'cascadeId': cascadeId,
      'items': [
        {'text': prompt},
      ],
      'cascadeConfig': {
        'plannerConfig': {
          if (modelId != null && modelId.isNotEmpty)
            'requestedModel': {'model': modelId},
          'conversational': {
            'plannerMode': plannerModeEnum,
            'agenticMode': true,
          },
          'toolConfig': {
            'permissionConfig': {'effectivePermissionPreset': effectivePreset},
          },
        },
      },
    };

    try {
      await _controller.poolRpc(profileId, 'SendUserCascadeMessage', sendBody);
      if (isCancelled()) return '';

      var polling = false;
      final pollTimer = Timer.periodic(const Duration(seconds: 3), (_) async {
        if (polling || completer.isCompleted || isCancelled()) return;
        polling = true;
        try {
          final resp = await _controller.poolRpc(
            profileId,
            'GetCascadeTrajectorySteps',
            {'cascadeId': cascadeId},
            kLanguageServerService,
            const Duration(seconds: 12),
          );
          if (completer.isCompleted || isCancelled()) return;
          recordTrajectory(resp);
          final raw = resp['steps'] as List<dynamic>? ?? const [];
          for (var i = 0; i < raw.length; i++) {
            final item = raw[i];
            if (item is Map<String, dynamic>) {
              steps[i] = ChatStep.fromJson(i, item);
            }
          }
          final out = latestOutput();
          final waitingStep = findWaitingStep();
          onProgress(
            out,
            latestThinking(),
            steps.length,
            collectRecentTools(),
            waitingStep,
          );
          final trajectory = resp['trajectory'];
          var status =
              resp['status'] ??
              (trajectory is Map ? trajectory['status'] : null);
          if (status == null) {
            final summaries = await _controller.poolRpc(
              profileId,
              'GetAllCascadeTrajectories',
              {'excludeSubtrajectories': true},
              kLanguageServerService,
              const Duration(seconds: 12),
            );
            final byId = summaries['trajectorySummaries'];
            final summary = byId is Map ? byId[cascadeId] : null;
            if (summary is Map) {
              recordTrajectory(summary);
              status = summary['status'];
            }
          }
          finishFromStatus(status?.toString() ?? '');
        } catch (e) {
          reportCaughtError('HARNESS_POLL', e, null, 'DEBUG');
        } finally {
          polling = false;
        }
      });

      try {
        return await completer.future.timeout(const Duration(minutes: 10));
      } finally {
        pollTimer.cancel();
      }
    } on TimeoutException {
      if (!isCancelled()) await cancelCascade(profileId, cascadeId);
      rethrow;
    } finally {
      final stillActive = _activeStreams.remove(streamId);
      _activeTurnCompleters.remove(streamId);
      if (stillActive) _controller.stopPoolStream(streamId);
    }
  }
}
