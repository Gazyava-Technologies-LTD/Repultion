import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

const _index = 4;
const _waiting = 'CORTEX_STEP_STATUS_WAITING';
const _permission = {
  'permission': {'path': '/synthetic'},
};

Map<String, dynamic> _stepWith({
  String status = _waiting,
  bool requestedInteraction = true,
}) => {
  'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
  'status': status,
  'runCommand': {'commandLine': 'echo test'},
  if (requestedInteraction) 'requestedInteraction': _permission,
};

void main() {
  test(
    'interrupted, cleared and invalid steps are terminal and not waiting',
    () {
      for (final status in [
        'CORTEX_STEP_STATUS_INTERRUPTED',
        'CORTEX_STEP_STATUS_CLEARED',
        'CORTEX_STEP_STATUS_INVALID',
        'CORTEX_STEP_STATUS_HALTED',
      ]) {
        final step = ChatStep.fromJson(_index, _stepWith(status: status));
        expect(step.waitingForInteraction, isFalse, reason: status);
        expect(ChatStep.isTerminalStepStatus(status), isTrue, reason: status);
        expect(step.isRunning, isFalse, reason: status);
      }
    },
  );

  test('listDirectory and error steps keep requestedInteraction', () {
    for (final (payload, kind) in <(Map<String, dynamic>, ChatStepKind)>[
      ({'listDirectory': <String, dynamic>{}}, ChatStepKind.search),
      ({'errorMessage': 'synthetic'}, ChatStepKind.error),
      ({'taskBoundary': <String, dynamic>{}}, ChatStepKind.taskBoundary),
      ({'grepSearch': <String, dynamic>{}}, ChatStepKind.search),
      ({'find': <String, dynamic>{}}, ChatStepKind.search),
      ({'codeSearch': <String, dynamic>{}}, ChatStepKind.search),
      ({'searchWeb': <String, dynamic>{}}, ChatStepKind.search),
      (
        {
          'error': {'userErrorMessage': 'synthetic'},
        },
        ChatStepKind.error,
      ),
      (
        {
          'updateSteps': ['Synthetic step'],
        },
        ChatStepKind.updateSteps,
      ),
      ({'updateFocus': 'Synthetic focus'}, ChatStepKind.updateFocus),
      ({'userInput': <String, dynamic>{}}, ChatStepKind.userInput),
      ({'unknown': <String, dynamic>{}}, ChatStepKind.other),
    ]) {
      final step = ChatStep.fromJson(_index, {
        'status': _waiting,
        'requestedInteraction': _permission,
        ...payload,
      });
      expect(step.kind, kind, reason: payload.keys.single);
      expect(step.waitingForInteraction, isTrue, reason: payload.keys.single);
      expect(
        step.requestedInteraction,
        _permission,
        reason: payload.keys.single,
      );
    }
  });

  test('terminal statuses are matched by name', () {
    for (final status in [
      'CORTEX_STEP_STATUS_DONE',
      ' error ',
      'CANCELED',
      'CANCELLED',
      'FAILED',
      'SKIPPED',
      'COMPLETED',
    ]) {
      final step = ChatStep.fromJson(_index, _stepWith(status: status));
      expect(ChatStep.isTerminalStepStatus(status), isTrue, reason: status);
      expect(step.waitingForInteraction, isFalse, reason: status);
      expect(step.requestedInteraction, _permission, reason: status);
    }

    for (final status in [
      '',
      'CORTEX_STEP_STATUS_UNSPECIFIED',
      'CORTEX_STEP_STATUS_QUEUED',
      'CORTEX_STEP_STATUS_ERROR_RECOVERY',
    ]) {
      final step = ChatStep.fromJson(_index, _stepWith(status: status));
      expect(ChatStep.isTerminalStepStatus(status), isFalse, reason: status);
      expect(step.waitingForInteraction, isTrue, reason: status);
    }
  });

  test('pending steps run only without a request', () {
    const status = 'CORTEX_STEP_STATUS_PENDING';
    final waiting = ChatStep.fromJson(_index, _stepWith(status: status));
    expect(waiting.waitingForInteraction, isTrue);
    expect(waiting.isRunning, isFalse);

    final pending = ChatStep.fromJson(
      _index,
      _stepWith(status: status, requestedInteraction: false),
    );
    expect(pending.waitingForInteraction, isFalse);
    expect(pending.isRunning, isTrue);

    final emptyRequest = ChatStep.fromJson(_index, {
      ..._stepWith(status: status),
      'requestedInteraction': <String, dynamic>{},
    });
    expect(emptyRequest.waitingForInteraction, isFalse);
    expect(emptyRequest.isRunning, isTrue);
  });

  test('running steps wait when the request has no confirmed response', () {
    const status = 'CORTEX_STEP_STATUS_RUNNING';
    final waiting = ChatStep.fromJson(_index, _stepWith(status: status));
    expect(waiting.waitingForInteraction, isTrue);
    expect(waiting.requestedInteraction, _permission);

    final running = ChatStep.fromJson(
      _index,
      _stepWith(status: status, requestedInteraction: false),
    );
    expect(running.waitingForInteraction, isFalse);
    expect(running.isRunning, isTrue);
  });

  test('resumed running steps keep the request without waiting', () {
    final running = ChatStep.fromJson(
      _index,
      _stepWith(status: 'CORTEX_STEP_STATUS_RUNNING'),
      interactionResumed: true,
    );

    expect(running.waitingForInteraction, isFalse);
    expect(running.isRunning, isTrue);
    expect(running.requestedInteraction, _permission);
  });

  test('explicit waiting remains after a confirmed response', () {
    final waiting = ChatStep.fromJson(
      _index,
      _stepWith(),
      interactionResumed: true,
    );
    expect(waiting.waitingForInteraction, isTrue);
    expect(waiting.requestedInteraction, _permission);

    final withoutRequest = ChatStep.fromJson(
      _index,
      _stepWith(requestedInteraction: false),
    );
    expect(withoutRequest.waitingForInteraction, isTrue);
    expect(withoutRequest.requestedInteraction, isNull);
  });
}
