import 'dart:async';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';

class _InteractionRpcController extends AgyController {
  _InteractionRpcController({
    required super.backend,
    Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
    handlers,
  }) : _handlers = handlers ?? {};

  final Map<
    String,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>)
  >
  _handlers;
  final List<(String method, Map<String, dynamic> body)> calls = [];

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    calls.add((method, Map<String, dynamic>.from(body)));
    final handler = _handlers[method];
    if (handler != null) return handler(body);
    return const {};
  }
}

Future<_InteractionRpcController> _createRunningController({
  Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
  handlers,
}) async {
  final ctrl = _InteractionRpcController(
    backend: FakeNativeBackend(serverState: 'running'),
    handlers: handlers,
  );
  addTearDown(ctrl.dispose);
  await ctrl.initialize();
  return ctrl;
}

void main() {
  test('ChatStep.fromJson clears waitingForInteraction on terminal statuses', () {
    for (final status in [
      'CORTEX_STEP_STATUS_DONE',
      'DONE',
      'CORTEX_STEP_STATUS_ERROR',
      'ERROR',
      'CORTEX_STEP_STATUS_CANCELED',
      'CANCELED',
      'CANCELLED',
      'FAILED',
      'SKIPPED',
      'COMPLETED',
    ]) {
      final step = ChatStep.fromJson(4, {
        'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
        'status': status,
        'runCommand': {'commandLine': 'echo hi'},
        'requestedInteraction': {'runCommand': <String, dynamic>{}},
      });
      expect(step.waitingForInteraction, isFalse, reason: 'status=$status');
    }

    final waitingByStatus = ChatStep.fromJson(5, {
      'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
      'status': 'CORTEX_STEP_STATUS_WAITING',
      'runCommand': {'commandLine': 'echo hi'},
    });
    expect(waitingByStatus.waitingForInteraction, isTrue);

    final waitingByPayload = ChatStep.fromJson(6, {
      'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
      'status': 'CORTEX_STEP_STATUS_RUNNING',
      'runCommand': {'commandLine': 'echo hi'},
      'requestedInteraction': {'runCommand': <String, dynamic>{}},
    });
    expect(waitingByPayload.waitingForInteraction, isTrue);
  });

  test('respondToInteraction uses trajectoryId cached from conversation summary', () async {
    final ctrl = await _createRunningController(
      handlers: {
        'GetAllCascadeTrajectories': (_) async => {
          'trajectorySummaries': {
            'cascade-1': {'trajectoryId': 'traj-1', 'summary': 'Main'},
          },
        },
      },
    );
    await ctrl.refreshConversations();
    await ctrl.respondToInteraction(
      cascadeId: 'cascade-1',
      stepIndex: 7,
      interactionPayload: {'permission': {'allow': true}},
    );

    final interactionCall = ctrl.calls.singleWhere(
      (c) => c.$1 == 'HandleCascadeUserInteraction',
    );
    expect(interactionCall.$2['cascadeId'], 'cascade-1');
    expect(
      (interactionCall.$2['interaction'] as Map)['trajectoryId'],
      'traj-1',
    );
    expect((interactionCall.$2['interaction'] as Map)['stepIndex'], 7);
    expect(ctrl.calls.where((c) => c.$1 == 'GetCascadeTrajectory'), isEmpty);
  });

  test('respondToInteraction fetches trajectoryId from GetCascadeTrajectory and falls back to GetAllCascadeTrajectories then cascadeId', () async {
    // 1. Resolved from GetCascadeTrajectory
    final ctrl1 = await _createRunningController(
      handlers: {
        'GetCascadeTrajectory': (_) async => {
          'trajectory': {'trajectoryId': 'traj-from-detail'},
        },
      },
    );
    await ctrl1.respondToInteraction(
      cascadeId: 'split-1',
      stepIndex: 2,
      interactionPayload: {'permission': {'allow': false}},
    );
    final call1 = ctrl1.calls.singleWhere(
      (c) => c.$1 == 'HandleCascadeUserInteraction',
    );
    expect((call1.$2['interaction'] as Map)['trajectoryId'], 'traj-from-detail');

    // 2. Fallback to GetAllCascadeTrajectories when GetCascadeTrajectory fails
    final ctrl2 = await _createRunningController(
      handlers: {
        'GetCascadeTrajectory': (_) async => throw StateError('unimplemented'),
        'GetAllCascadeTrajectories': (_) async => {
          'trajectorySummaries': {
            'split-2': {'trajectoryId': 'traj-from-list'},
          },
        },
      },
    );
    await ctrl2.respondToInteraction(
      cascadeId: 'split-2',
      stepIndex: 3,
      interactionPayload: {'permission': {'allow': true}},
    );
    final call2 = ctrl2.calls.singleWhere(
      (c) => c.$1 == 'HandleCascadeUserInteraction',
    );
    expect((call2.$2['interaction'] as Map)['trajectoryId'], 'traj-from-list');

    // 3. Final fallback to cascadeId when server returns no trajectoryId
    final ctrl3 = await _createRunningController(
      handlers: {
        'GetCascadeTrajectory': (_) async => const {},
        'GetAllCascadeTrajectories': (_) async => const {},
      },
    );
    await ctrl3.respondToInteraction(
      cascadeId: 'split-3',
      stepIndex: 4,
      interactionPayload: {'permission': {'allow': true}},
    );
    final call3 = ctrl3.calls.singleWhere(
      (c) => c.$1 == 'HandleCascadeUserInteraction',
    );
    expect((call3.$2['interaction'] as Map)['trajectoryId'], 'split-3');
  });

  test('respondToInteraction deduplicates concurrent submissions and surfaces errors to shell', () async {
    final gate = Completer<Map<String, dynamic>>();
    var shellNotified = 0;
    final ctrl = await _createRunningController(
      handlers: {
        'GetCascadeTrajectory': (_) async => {'trajectoryId': 'traj-live'},
        'HandleCascadeUserInteraction': (_) => gate.future,
      },
    );
    ctrl.shellChanges.addListener(() => shellNotified++);

    final first = ctrl.respondToInteraction(
      cascadeId: 'cid-live',
      stepIndex: 9,
      interactionPayload: {'permission': {'allow': true}},
    );
    expect(ctrl.isInteractionPending('cid-live', 9), isTrue);

    await ctrl.respondToInteraction(
      cascadeId: 'cid-live',
      stepIndex: 9,
      interactionPayload: {'permission': {'allow': false}},
    );
    gate.completeError(StateError('input not registered for step 9'));
    await first;

    expect(
      ctrl.calls.where((c) => c.$1 == 'HandleCascadeUserInteraction'),
      hasLength(1),
    );
    expect(ctrl.isInteractionPending('cid-live', 9), isFalse);
    expect(ctrl.lastError, contains('input not registered for step 9'));
    expect(shellNotified, greaterThan(0));
  });
}
