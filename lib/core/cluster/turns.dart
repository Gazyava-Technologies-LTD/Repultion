import 'dart:async';

import '../agy_ffi.dart';
import '../diag_reporter.dart';
import '../models.dart';
import '../session.dart' show jsonEquals;

import 'host.dart';
import 'models.dart';

class HarnessTurnCancelled implements Exception {
  const HarnessTurnCancelled();

  @override
  String toString() => 'Cascade cancelled';
}

class ClusterTurns {
  ClusterTurns(
    this._controller, {
    this.inactivityTimeout = const Duration(minutes: 10),
  });

  static final _cancelledStatusRe = RegExp(r'(?:^|[^A-Z])CANCELL?ED(?:$|[^A-Z])');

  final ClusterHost _controller;
  final Duration inactivityTimeout;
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
    ModelOption? modelOption,
    String? existingCascadeId,
    int baselineStepCount = 0,
    required String? workspaceUriOverride,
    required bool includeWorkspace,
    bool isCoordinator = false,
    Duration? waitingTimeout,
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
    final releaseRoute = _controller.pinPoolRoute(profileId);
    try {
      final wsUri =
          workspaceUriOverride ??
          (includeWorkspace && workspaceMode != HarnessWorkspaceMode.readOnly
              ? workspaceUri
              : null);
      ModelOption? resolvedModel = modelOption;
      final trimmedModelId = modelId?.trim() ?? '';
      if (resolvedModel == null && trimmedModelId.isNotEmpty) {
        for (final m in _controller.models) {
          if (m.id == trimmedModelId ||
              m.modelEnum?.toString() == trimmedModelId ||
              m.alias?.toString() == trimmedModelId) {
            resolvedModel = m;
            break;
          }
        }
      }
      final upperModelId = trimmedModelId.toUpperCase();
      final isAliasFallback = upperModelId.startsWith('MODEL_ALIAS_');
      final isValidFallbackEnum =
          trimmedModelId.isNotEmpty &&
          !trimmedModelId.startsWith('custom:') &&
          !isAliasFallback &&
          upperModelId != 'MODEL_UNSPECIFIED' &&
          upperModelId != 'UNSPECIFIED' &&
          trimmedModelId != '0';
      final Object? startModelEnum = resolvedModel != null
          ? resolvedModel.validPlanModelEnum
          : (isValidFallbackEnum ? trimmedModelId : null);
      final Map<String, dynamic>? plannerRequestedModel = resolvedModel != null
          ? resolvedModel.toRequestedModelOrAliasJson()
          : (trimmedModelId.isNotEmpty && !trimmedModelId.startsWith('custom:')
                ? (isAliasFallback
                      ? {'alias': trimmedModelId}
                      : {'model': trimmedModelId})
                : null);

      final String cascadeId;
      String? lastTrajectoryId;
      final reusedCascade = existingCascadeId?.trim() ?? '';
      if (reusedCascade.isNotEmpty) {
        cascadeId = reusedCascade;
        onCascadeStarted(cascadeId);
      } else {
        final startBody = <String, dynamic>{
          'source': 'CORTEX_TRAJECTORY_SOURCE_CASCADE_CLIENT',
          'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_CASCADE',
          if (wsUri != null && wsUri.isNotEmpty) 'workspaceUris': [wsUri],
          'requestedModel': ?startModelEnum,
        };
        final startResp = await _controller.poolRpc(
          profileId,
          'StartCascade',
          startBody,
        );
        if (isCancelled()) return '';
        cascadeId = (startResp['cascadeId'] ?? startResp['id'] ?? '').toString();
        if (cascadeId.isEmpty) {
          throw StateError('StartCascade did not return a cascadeId');
        }
        onCascadeStarted(cascadeId);
        lastTrajectoryId = extractTrajectoryId(startResp);
        if (lastTrajectoryId != null) {
          onTrajectoryId?.call(lastTrajectoryId);
        }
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
      final isReusedCascade = reusedCascade.isNotEmpty;
      var effectiveBaselineStepCount = baselineStepCount;
      if (isReusedCascade) {
        try {
          final initialResp = await _controller.poolRpc(
            profileId,
            'GetCascadeTrajectorySteps',
            {'cascadeId': cascadeId},
            kLanguageServerService,
            const Duration(seconds: 10),
          );
          if (isCancelled()) return '';
          recordTrajectory(initialResp);
          final initialRaw = initialResp['steps'] as List<dynamic>? ?? const [];
          for (var i = 0; i < initialRaw.length; i++) {
            final item = initialRaw[i];
            if (item is Map<String, dynamic>) {
              steps[i] = ChatStep.fromJson(i, item);
            }
          }
          if (initialRaw.length > effectiveBaselineStepCount) {
            effectiveBaselineStepCount = initialRaw.length;
          }
        } catch (e) {
          reportCaughtError('HARNESS_REUSE_BASELINE', e, null, 'DEBUG');
        }
      }
      final postSendStepIndices = <int>{};
      var sendDispatched = !isReusedCascade;
      final completer = Completer<String>();
      completer.future.ignore();
      _activeStreams.add(streamId);
      _activeTurnCompleters[streamId] = completer;

      String latestOutput() {
        final sorted = steps.entries.toList()
          ..sort((a, b) => a.key.compareTo(b.key));
        final responses = <String>[];
        for (final entry in sorted) {
          if (isReusedCascade && !postSendStepIndices.contains(entry.key)) {
            continue;
          }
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

      ChatStep? latestTerminalError() {
        final sorted = steps.entries.toList()
          ..sort((a, b) => a.key.compareTo(b.key));
        var lastResponseKey = -1;
        for (final entry in sorted) {
          if (entry.value.kind == ChatStepKind.plannerResponse &&
              entry.value.text.trim().isNotEmpty) {
            lastResponseKey = entry.key;
          }
        }
        ChatStep? lastError;
        for (final entry in sorted) {
          if (entry.key > lastResponseKey &&
              entry.value.kind == ChatStepKind.error) {
            lastError = entry.value;
          }
        }
        return lastError;
      }

      String formatErrorStep(ChatStep step) {
        final text = step.text.trim();
        final detail = step.codeOrOutput.trim();
        if (text.isEmpty && detail.isEmpty) return 'Error';
        if (text.isEmpty) return detail;
        if (detail.isEmpty || text.contains(detail)) return text;
        return '$text\n$detail';
      }

      bool observedRunningOrResponse = false;
      Timer? inactivityTimer;
      Timer? waitingTimer;
      bool isWaiting = false;
      var waitingEpoch = 0;
      bool turnStarted = false;
      final effectiveWaitingTimeout =
          waitingTimeout ??
          (isCoordinator ? const Duration(seconds: 30) : null);

      void cancelInactivityTimer() {
        inactivityTimer?.cancel();
        inactivityTimer = null;
      }

      void cancelWaitingTimer() {
        waitingTimer?.cancel();
        waitingTimer = null;
      }

      void startWaitingTimer() {
        if (effectiveWaitingTimeout == null ||
            waitingTimer != null ||
            completer.isCompleted ||
            isCancelled()) {
          return;
        }
        waitingTimer = Timer(effectiveWaitingTimeout, () {
          if (isWaiting && !completer.isCompleted && !isCancelled()) {
            completer.completeError(
              TimeoutException(
                'Cascade $cascadeId timed out waiting for interaction',
              ),
            );
          }
        });
      }

      void resetInactivityTimer() {
        cancelInactivityTimer();
        if (!turnStarted ||
            isWaiting ||
            completer.isCompleted ||
            isCancelled()) {
          return;
        }
        inactivityTimer = Timer(inactivityTimeout, () {
          if (!isWaiting && !completer.isCompleted && !isCancelled()) {
            completer.completeError(
              TimeoutException('Cascade $cascadeId timed out'),
            );
          }
        });
      }

      bool stepChanged(ChatStep? prev, ChatStep next) =>
          prev == null ||
          prev.kind != next.kind ||
          prev.status != next.status ||
          prev.text != next.text ||
          prev.thinking != next.thinking ||
          prev.codeOrOutput != next.codeOrOutput ||
          prev.waitingForInteraction != next.waitingForInteraction;

      bool handleStepsUpdate(Map<String, dynamic> stepsUpdate) {
        final indices = stepsUpdate['indices'] as List<dynamic>? ?? const [];
        final rawSteps = stepsUpdate['steps'] as List<dynamic>? ?? const [];
        final count = indices.length < rawSteps.length
            ? indices.length
            : rawSteps.length;
        var updated = false;
        var anyRawChanged = false;
        for (var i = 0; i < count; i++) {
          final idx = (indices[i] as num?)?.toInt();
          final raw = rawSteps[i];
          if (idx != null && raw is Map<String, dynamic>) {
            final prev = steps[idx];
            if (prev != null && jsonEquals(prev.raw, raw)) {
              continue;
            }
            anyRawChanged = true;
            final parsed = ChatStep.fromJson(idx, raw);
            if (stepChanged(prev, parsed)) {
              updated = true;
            }
            steps[idx] = parsed;
            if (sendDispatched) {
              if (!isReusedCascade ||
                  idx >= effectiveBaselineStepCount ||
                  (prev != null && stepChanged(prev, parsed))) {
                postSendStepIndices.add(idx);
                if (parsed.kind == ChatStepKind.plannerResponse) {
                  observedRunningOrResponse = true;
                }
              }
            }
          }
        }
        if (anyRawChanged && sendDispatched) {
          onProgress(
            latestOutput(),
            latestThinking(),
            steps.length,
            collectRecentTools(),
            findWaitingStep(),
          );
        }
        return updated;
      }

      void finishFromStatus(String status) {
        if (completer.isCompleted || isCancelled() || !sendDispatched) return;
        final upper = status.toUpperCase();
        if (_cancelledStatusRe.hasMatch(upper)) {
          completer.completeError(const HarnessTurnCancelled());
        } else if (upper.contains('TIMEOUT') || upper.contains('TIMED_OUT')) {
          completer.completeError(
            TimeoutException('Cascade $cascadeId timed out'),
          );
        } else if (upper.contains('ERROR') || upper.contains('FAIL')) {
          final errorStep = latestTerminalError();
          final msg = errorStep != null
              ? formatErrorStep(errorStep)
              : 'Cascade $cascadeId ended with $status';
          completer.completeError(StateError(msg));
        } else if ((upper.contains('IDLE') ||
                upper.contains('DONE') ||
                upper.contains('COMPLETED')) &&
            findWaitingStep() == null) {
          final errorStep = latestTerminalError();
          if (errorStep != null) {
            completer.completeError(StateError(formatErrorStep(errorStep)));
          } else if (observedRunningOrResponse || latestOutput().isNotEmpty) {
            final output = latestOutput();
            if (output.isEmpty) {
              completer.completeError(
                StateError('Worker finished without output'),
              );
            } else {
              completer.complete(output);
            }
          }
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
          if (sendDispatched && upperStatus.contains('RUNNING')) {
            observedRunningOrResponse = true;
          }
          final prevWaitingStep = findWaitingStep();
          var hadStepUpdate = false;
          final stepsUpdate =
              mainTraj?['stepsUpdate'] as Map<String, dynamic>?;
          if (stepsUpdate != null) {
            hadStepUpdate = handleStepsUpdate(stepsUpdate);
          }
          if (!sendDispatched) return;
          final waitingStep = findWaitingStep();
          if (upperStatus.contains('WAITING') || waitingStep != null) {
            waitingEpoch++;
            isWaiting = true;
            cancelInactivityTimer();
            startWaitingTimer();
            onWaitingChanged(true, waitingStep);
          } else if (upperStatus.contains('RUNNING')) {
            final wasWaiting = isWaiting;
            if (wasWaiting || prevWaitingStep != null) {
              waitingEpoch++;
            }
            isWaiting = false;
            cancelWaitingTimer();
            if (wasWaiting || prevWaitingStep != null) {
              onWaitingChanged(false, null);
            }
            if (wasWaiting || hadStepUpdate) resetInactivityTimer();
          } else if (upperStatus.contains('IDLE') && isWaiting) {
            waitingEpoch++;
            isWaiting = false;
            cancelWaitingTimer();
            onWaitingChanged(false, null);
            finishFromStatus(status);
            if (!completer.isCompleted) resetInactivityTimer();
            return;
          } else if (prevWaitingStep != null && isWaiting) {
            waitingEpoch++;
            isWaiting = false;
            cancelWaitingTimer();
            onWaitingChanged(false, null);
            resetInactivityTimer();
          } else if (hadStepUpdate && !isWaiting) {
            resetInactivityTimer();
          }
          finishFromStatus(status);
        },
        onClose: (err) {
          if (completer.isCompleted || isCancelled()) return;
          final trimmed = err?.trim() ?? '';
          if (trimmed.isEmpty) return;
          final lower = trimmed.toLowerCase();
          final message =
              lower == 'server stopped' || lower == 'server restarted'
              ? 'Worker unavailable: $trimmed'
              : trimmed;
          completer.completeError(StateError(message));
        },
      );

      final effectivePreset = isCoordinator
          ? 'AGENT_PERMISSION_PRESET_AUTO'
          : workspaceMode == HarnessWorkspaceMode.readOnly
          ? 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW'
          : _controller.effectivePermissionPreset;

      final autoExecPolicy = switch (effectivePreset) {
        'AGENT_PERMISSION_PRESET_TURBO' =>
          'CASCADE_COMMANDS_AUTO_EXECUTION_EAGER',
        'AGENT_PERMISSION_PRESET_REQUEST_REVIEW' =>
          'CASCADE_COMMANDS_AUTO_EXECUTION_OFF',
        _ => 'CASCADE_COMMANDS_AUTO_EXECUTION_AUTO',
      };

      final sendBody = <String, dynamic>{
        'cascadeId': cascadeId,
        'items': [
          {'text': prompt},
        ],
        'cascadeConfig': {
          'plannerConfig': {
            'planModel': ?startModelEnum,
            'requestedModel': ?plannerRequestedModel,
            'supportsLatexRendering': true,
            'toolConfig': {
              'permissionConfig': {
                'effectivePermissionPreset': effectivePreset,
              },
              'runCommand': {
                'autoCommandConfig': {
                  'autoExecutionPolicy': autoExecPolicy,
                },
              },
            },
          },
          'conversationHistoryConfig': const <String, dynamic>{},
        },
        'customAgentSpec': {
          'builtinAgent': {
            'defaultAgent': {
              'isGoogle': false,
              'isInteractive': !isCoordinator,
              'surface': 'AGENT_SURFACE_HUB',
            },
          },
        },
      };

      try {
        sendDispatched = true;
        await _controller.poolRpc(profileId, 'SendUserCascadeMessage', sendBody);
        if (isCancelled()) {
          await cancelCascade(profileId, cascadeId);
          return '';
        }
        turnStarted = true;
        if (isWaiting) {
          startWaitingTimer();
        } else {
          resetInactivityTimer();
        }

        var polling = false;
        final pollTimer = Timer.periodic(const Duration(seconds: 3), (_) async {
          if (polling || completer.isCompleted || isCancelled()) return;
          polling = true;
          try {
            final waitingEpochBefore = waitingEpoch;
            final resp = await _controller.poolRpc(
              profileId,
              'GetCascadeTrajectorySteps',
              {'cascadeId': cascadeId},
              kLanguageServerService,
              const Duration(seconds: 12),
            );
            if (completer.isCompleted || isCancelled()) return;
            if (waitingEpoch != waitingEpochBefore) {
              final trajectory = resp['trajectory'];
              final staleStatus =
                  resp['status'] ??
                  (trajectory is Map ? trajectory['status'] : null);
              final upperStale = (staleStatus?.toString() ?? '').toUpperCase();
              if (upperStale.contains('ERROR') ||
                  upperStale.contains('FAIL') ||
                  _cancelledStatusRe.hasMatch(upperStale) ||
                  upperStale.contains('TIMEOUT') ||
                  upperStale.contains('TIMED_OUT')) {
                finishFromStatus(staleStatus?.toString() ?? '');
              }
              return;
            }
            recordTrajectory(resp);
            final prevWaitingStep = findWaitingStep();
            final raw = resp['steps'] as List<dynamic>? ?? const [];
            var stepsChanged = false;
            var anyRawChanged = false;
            for (var i = 0; i < raw.length; i++) {
              final item = raw[i];
              if (item is Map<String, dynamic>) {
                final prev = steps[i];
                if (prev != null && jsonEquals(prev.raw, item)) {
                  continue;
                }
                anyRawChanged = true;
                final parsed = ChatStep.fromJson(i, item);
                if (stepChanged(prev, parsed)) {
                  stepsChanged = true;
                }
                steps[i] = parsed;
                if (sendDispatched &&
                    (!isReusedCascade ||
                        i >= effectiveBaselineStepCount ||
                        (prev != null && stepChanged(prev, parsed)))) {
                  postSendStepIndices.add(i);
                  if (parsed.kind == ChatStepKind.plannerResponse) {
                    observedRunningOrResponse = true;
                  }
                }
              }
            }
            if (anyRawChanged) {
              onProgress(
                latestOutput(),
                latestThinking(),
                steps.length,
                collectRecentTools(),
                findWaitingStep(),
              );
            }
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
              if (completer.isCompleted || isCancelled()) return;
              final byId = summaries['trajectorySummaries'];
              final summary = byId is Map ? byId[cascadeId] : null;
              if (summary is Map) {
                recordTrajectory(summary);
                status = summary['status'];
              }
            }
            final currentWaitingStep = findWaitingStep();
            final upperPollStatus = (status?.toString() ?? '').toUpperCase();
            if (waitingEpoch != waitingEpochBefore) {
              if (upperPollStatus.contains('ERROR') ||
                  upperPollStatus.contains('FAIL') ||
                  _cancelledStatusRe.hasMatch(upperPollStatus) ||
                  upperPollStatus.contains('TIMEOUT') ||
                  upperPollStatus.contains('TIMED_OUT')) {
                finishFromStatus(status?.toString() ?? '');
              }
              return;
            }
            if (upperPollStatus.contains('WAITING') ||
                currentWaitingStep != null) {
              isWaiting = true;
              cancelInactivityTimer();
              startWaitingTimer();
            } else if (upperPollStatus.contains('RUNNING') && isWaiting) {
              isWaiting = false;
              cancelWaitingTimer();
              onWaitingChanged(false, null);
              resetInactivityTimer();
            } else if (upperPollStatus.contains('IDLE') && isWaiting) {
              isWaiting = false;
              cancelWaitingTimer();
              onWaitingChanged(false, null);
              finishFromStatus(status?.toString() ?? '');
              if (!completer.isCompleted) resetInactivityTimer();
              return;
            } else if (prevWaitingStep != null && isWaiting) {
              isWaiting = false;
              cancelWaitingTimer();
              onWaitingChanged(false, null);
              resetInactivityTimer();
            } else if (stepsChanged && !isWaiting) {
              resetInactivityTimer();
            }
            finishFromStatus(status?.toString() ?? '');
          } catch (e) {
            reportCaughtError('HARNESS_POLL', e, null, 'DEBUG');
          } finally {
            polling = false;
          }
        });

        try {
          final output = await completer.future;
          if (output.isEmpty && !isCancelled()) {
            await cancelCascade(profileId, cascadeId);
          }
          return output;
        } finally {
          cancelInactivityTimer();
          cancelWaitingTimer();
          pollTimer.cancel();
        }
      } on TimeoutException {
        if (!isCancelled()) await cancelCascade(profileId, cascadeId);
        rethrow;
      } finally {
        cancelInactivityTimer();
        cancelWaitingTimer();
        final stillActive = _activeStreams.remove(streamId);
        _activeTurnCompleters.remove(streamId);
        if (stillActive) _controller.stopPoolStream(streamId);
      }
    } finally {
      releaseRoute();
    }
  }
}
