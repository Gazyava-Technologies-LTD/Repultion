import 'package:agy_client/core/chat/history.dart';
import 'package:agy_client/core/chat/queue.dart';
import 'package:agy_client/core/chat/state.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _QueueTestController extends HermeticTestController {
  _QueueTestController({required super.backend});

  ConversationState get state => conversationState;
  ConversationHistory get history => conversationHistory;
  MessageQueue get queue => messageQueue;
}

Map<String, dynamic> _response(String text) => {
  'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'plannerResponse': {'response': text},
};

Map<String, dynamic> _userStep(
  String text, {
  String? clientMessageId,
  List<PendingAttachment> media = const [],
}) => {
  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'userInput': {
    'items': [
      if (text.isNotEmpty) {'text': text},
    ],
    'clientMessageId': ?clientMessageId,
    if (media.isNotEmpty) 'media': [for (final item in media) item.toMediaJson()],
  },
};

const _attA = PendingAttachment(
  name: 'a.txt',
  mimeType: 'text/plain',
  base64Data: 'YQ==',
);

const _attB = PendingAttachment(
  name: 'b.txt',
  mimeType: 'text/plain',
  base64Data: 'Yg==',
);

void main() {
  test('queue continues after reconcile confirms the message landed', () async {
    final backend = _QueueAuditBackend()..failNextSendWithTimeout = true;
    final controller = _QueueTestController(backend: backend);
    try {
      await controller.initialize();
      await controller.selectConversation('a');
      backend.emitRunUpdate('a', {
        'status': 'CASCADE_RUN_STATUS_IDLE',
        'fullyIdle': true,
      });
      await pumpUntil(() => controller.activeRunStatus == 'CASCADE_RUN_STATUS_IDLE');

      await controller.sendMessage('M1');
      await pumpUntil(
        () =>
            controller.queuedMessages.length == 1 &&
            controller.queuedMessages.single.error != null,
      );
      expect(controller.queuedMessages.single.text, 'M1');
      expect(backend.calls('SendUserCascadeMessage'), hasLength(1));

      await controller.sendMessage('M2');
      expect(controller.queuedMessages.map((m) => m.text), ['M1', 'M2']);

      // M1 actually landed on the server and the conversation is already IDLE.
      backend.stepsById['a'] = [_userStep('M1'), _response('M1 reply')];
      backend.emitRunUpdate('a', {
        'status': 'CASCADE_RUN_STATUS_IDLE',
        'fullyIdle': true,
      });
      await pumpUntil(() => controller.state.activeFullyIdle);

      controller.retryQueuedMessage(controller.queuedMessages.first);
      await pumpUntil(
        () =>
            backend.calls('SendUserCascadeMessage').length == 2 &&
            controller.queuedMessages.isEmpty,
      );

      expect(
        backend.calls('SendUserCascadeMessage').last['items'],
        [
          {'text': 'M2'},
        ],
      );
      expect(controller.queuedMessages, isEmpty);
    } finally {
      controller.dispose();
    }
  });

  test('reconcile landed while not idle keeps queue waiting', () async {
    final backend = _QueueAuditBackend()..failNextSendWithTimeout = true;
    final controller = _QueueTestController(backend: backend);
    try {
      await controller.initialize();
      await controller.selectConversation('a');
      backend.emitRunUpdate('a', {
        'status': 'CASCADE_RUN_STATUS_IDLE',
        'fullyIdle': true,
      });
      await pumpUntil(() => controller.activeRunStatus == 'CASCADE_RUN_STATUS_IDLE');

      await controller.sendMessage('M1');
      await pumpUntil(
        () =>
            controller.queuedMessages.length == 1 &&
            controller.queuedMessages.single.error != null,
      );
      await controller.sendMessage('M2');

      // Start reconcile while ready=true, then transition to RUNNING before it resolves.
      final holdReconcile = backend.hold('GetCascadeTrajectorySteps', 'a');
      controller.retryQueuedMessage(controller.queuedMessages.first);
      await pumpUntil(() => holdReconcile.rpc != null);

      backend.emitRunUpdate('a', {
        'status': 'CASCADE_RUN_STATUS_RUNNING',
        'fullyIdle': false,
      });
      await pumpUntil(() => !controller.state.activeFullyIdle);

      holdReconcile.finish(data: {'steps': [_userStep('M1')]});
      await pumpUntil(
        () => controller.queuedMessages.map((m) => m.text).join(',') == 'M2',
      );
      expect(controller.queue.messageQueues['a']?.ready, isFalse);
      expect(backend.calls('SendUserCascadeMessage'), hasLength(1));

      backend.emitRunUpdate('a', {
        'status': 'CASCADE_RUN_STATUS_IDLE',
        'fullyIdle': true,
      });
      await pumpUntil(
        () =>
            backend.calls('SendUserCascadeMessage').length == 2 &&
            controller.queuedMessages.isEmpty,
      );
      expect(controller.queuedMessages, isEmpty);
    } finally {
      controller.dispose();
    }
  });

  test('canceling run status is not idle', () async {
    for (final activeStatus in [
      'CASCADE_RUN_STATUS_CANCELING',
      'CASCADE_RUN_STATUS_CANCELLING',
      'CASCADE_RUN_STATUS_STOPPING',
      'CASCADE_RUN_STATUS_RUNNING',
      'CASCADE_RUN_STATUS_WAITING',
      'CASCADE_RUN_STATUS_WAITING_FOR_USER',
      'CASCADE_RUN_STATUS_PENDING',
      'CASCADE_RUN_STATUS_STARTING',
      'CASCADE_RUN_STATUS_RESUMING',
      'CASCADE_RUN_STATUS_FINISHING',
      'CASCADE_RUN_STATUS_UNSPECIFIED',
      '',
    ]) {
      expect(runStatusIsIdle(activeStatus), isFalse, reason: activeStatus);
    }
    for (final idleStatus in [
      'CASCADE_RUN_STATUS_IDLE',
      'IDLE',
      'CASCADE_RUN_STATUS_DONE',
      'CASCADE_RUN_STATUS_COMPLETED',
      'CASCADE_RUN_STATUS_CANCELED',
      'CASCADE_RUN_STATUS_CANCELLED',
      'CASCADE_RUN_STATUS_FAILED',
      'CASCADE_RUN_STATUS_ERROR',
    ]) {
      expect(runStatusIsIdle(idleStatus), isTrue, reason: idleStatus);
    }
    expect(
      ConversationState.runState('CASCADE_RUN_STATUS_CANCELING', null)?.idle,
      isFalse,
    );
    expect(
      ConversationState.runState('CASCADE_RUN_STATUS_CANCELING', true)?.idle,
      isFalse,
    );
    expect(
      ConversationState.runState('CASCADE_RUN_STATUS_CANCELLING', null)?.idle,
      isFalse,
    );
    expect(
      ConversationState.runState('CASCADE_RUN_STATUS_STOPPING', null)?.idle,
      isFalse,
    );

    final backend = _QueueAuditBackend();
    final controller = _QueueTestController(backend: backend);
    try {
      await controller.initialize();
      controller.state.streamedSummaries['bg'] =
          const ConversationSummary(
            cascadeId: 'bg',
            trajectoryId: 'bg',
            title: 'Background',
            status: 'CASCADE_RUN_STATUS_CANCELING',
          );
      expect(controller.state.stateFor('bg').idle, isFalse);
      controller.state.markConversationsIdle();
      expect(
        controller.state.streamedSummaries['bg']?.status,
        'CASCADE_RUN_STATUS_IDLE',
      );
      expect(controller.state.stateFor('bg').idle, isTrue);

      await controller.selectConversation('a');
      backend.emitRunUpdate('a', {
        'status': 'CASCADE_RUN_STATUS_RUNNING',
        'fullyIdle': false,
      });
      await pumpUntil(() => !controller.state.activeFullyIdle);
      await controller.sendMessage('queued during cancel');

      backend.emitRunUpdate('a', {'status': 'CASCADE_RUN_STATUS_CANCELING'});
      await pumpUntil(
        () => controller.activeRunStatus == 'CASCADE_RUN_STATUS_CANCELING',
      );
      expect(controller.activeGenerating, isTrue);
      expect(controller.queuedMessages.map((m) => m.text), [
        'queued during cancel',
      ]);
      expect(backend.calls('SendUserCascadeMessage'), isEmpty);

      backend.emitRunUpdate('a', {'status': 'CASCADE_RUN_STATUS_CANCELED'});
      await pumpUntil(
        () =>
            backend.calls('SendUserCascadeMessage').length == 1 &&
            controller.queuedMessages.isEmpty,
      );
      expect(controller.queuedMessages, isEmpty);
    } finally {
      controller.dispose();
    }
  });

  test(
    'history arriving before stream does not duplicate the optimistic bubble',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();
        await controller.selectConversation('n1');
        await controller.openSplitConversation('s1');

        final holdMain = backend.hold('SendUserCascadeMessage', 'n1');
        final sendMain = controller.sendMessage('hello');
        await pumpUntil(
          () => controller.state.optimisticUserStep != null,
        );

        controller.history.mergeTrajectoryHistory(
          controller.state.activeStepsByIndex,
          [_userStep('hello')],
          cascadeId: 'n1',
        );
        expect(controller.state.optimisticUserStep, isNull);
        final mainUserBubbles = controller.activeSteps
            .where((step) => step.kind == ChatStepKind.userInput)
            .map((step) => step.index)
            .toList();
        expect(mainUserBubbles, [0]);

        final holdSplit = backend.hold('SendUserCascadeMessage', 's1');
        final sendSplit = controller.sendSplitMessage('hello split');
        await pumpUntil(
          () => controller.state.optimisticSplitStep != null,
        );

        controller.history.mergeTrajectoryHistory(
          controller.state.splitStepsByIndex,
          [_userStep('hello split')],
          cascadeId: 's1',
        );
        expect(controller.state.optimisticSplitStep, isNull);
        final splitUserBubbles = controller.splitSteps
            .where((step) => step.kind == ChatStepKind.userInput)
            .map((step) => step.index)
            .toList();
        expect(splitUserBubbles, [0]);

        holdMain.finish();
        holdSplit.finish();
        await Future.wait([sendMain, sendSplit]);
        backend.emitRunUpdate('n1', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
        });
        await pumpUntil(
          () => controller.queue.messageQueues['n1'] == null,
        );

        // Foreign single attachment (_attB) AND mismatched attachment count must not clear the optimistic bubble.
        final holdMedia = backend.hold('SendUserCascadeMessage', 'n1');
        final sendMedia = controller.sendMessage('same', attachments: [_attA]);
        await pumpUntil(
          () => controller.state.optimisticUserStep?.text == 'same',
        );
        controller.history.mergeTrajectoryHistory(
          controller.state.activeStepsByIndex,
          [_userStep('hello'), _userStep('same', media: [_attB])],
          cascadeId: 'n1',
        );
        expect(controller.state.optimisticUserStep, isNotNull);
        controller.history.mergeTrajectoryHistory(
          controller.state.activeStepsByIndex,
          [
            _userStep('hello'),
            _userStep('same', media: [_attB]),
            _userStep('same', media: [_attA, _attB]),
          ],
          cascadeId: 'n1',
        );
        expect(controller.state.optimisticUserStep, isNotNull);
        controller.history.mergeTrajectoryHistory(
          controller.state.activeStepsByIndex,
          [
            _userStep('hello'),
            _userStep('same', media: [_attB]),
            _userStep('same', media: [_attA, _attB]),
            _userStep('same', media: [_attA]),
          ],
          cascadeId: 'n1',
        );
        expect(controller.state.optimisticUserStep, isNull);

        // Matching/mismatching clientMessageId overrides text equality.
        final optimisticWithId = ChatStep(
          index: -1,
          kind: ChatStepKind.userInput,
          rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
          status: 'CORTEX_STEP_STATUS_DONE',
          text: 'dup',
          raw: const {'clientMessageId': 'cid-1'},
        );
        controller.state.optimisticUserStep = optimisticWithId;
        controller.state.invalidateSteps(split: false);
        controller.history.mergeTrajectoryHistory(
          controller.state.activeStepsByIndex,
          [
            _userStep('hello'),
            _userStep('same', media: [_attB]),
            _userStep('same', media: [_attA]),
            _userStep('dup', clientMessageId: 'cid-2'),
          ],
          cascadeId: 'n1',
        );
        expect(controller.state.optimisticUserStep, same(optimisticWithId));
        controller.history.mergeTrajectoryHistory(
          controller.state.activeStepsByIndex,
          [
            _userStep('hello'),
            _userStep('same', media: [_attB]),
            _userStep('same', media: [_attA]),
            _userStep('dup', clientMessageId: 'cid-2'),
            _userStep('dup', clientMessageId: 'cid-1'),
          ],
          cascadeId: 'n1',
        );
        expect(controller.state.optimisticUserStep, isNull);

        holdMedia.finish();
        await sendMedia;
      } finally {
        controller.dispose();
      }
    },
  );

  test(
    'historical user step before baseline does not clear optimistic bubble',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();
        controller.state.streamedSummaries['h1'] = const ConversationSummary(
          cascadeId: 'h1',
          trajectoryId: 'h1',
          title: 'History',
          stepCount: 1,
        );
        await controller.selectConversation('h1');

        final holdSend = backend.hold('SendUserCascadeMessage', 'h1');
        final sending = controller.sendMessage('hello');
        await pumpUntil(
          () => controller.state.optimisticUserStep?.text == 'hello',
        );

        controller.history.mergeTrajectoryHistory(
          controller.state.activeStepsByIndex,
          [_userStep('hello')],
          cascadeId: 'h1',
        );
        expect(controller.state.optimisticUserStep, isNotNull);

        controller.history.mergeTrajectoryHistory(
          controller.state.activeStepsByIndex,
          [_userStep('hello'), _userStep('hello')],
          cascadeId: 'h1',
        );
        expect(controller.state.optimisticUserStep, isNull);

        holdSend.finish();
        await sending;
      } finally {
        controller.dispose();
      }
    },
  );

  test('server stop removes the optimistic bubble of a failed send', () async {
    final backend = _QueueAuditBackend();
    backend.stepsById['a'] = [_response('loaded')];
    final controller = _QueueTestController(backend: backend);
    try {
      await controller.initialize();
      await controller.selectConversation('a');
      await controller.openSplitConversation('a');
      expect(controller.activeSteps.map((s) => s.text), ['loaded']);

      backend.hold('SendUserCascadeMessage', 'a');
      final sending = controller.sendMessage('hello');
      await pumpUntil(
        () =>
            controller.state.optimisticUserStep != null &&
            controller.state.optimisticSplitStep != null,
      );

      controller.stopServer();
      await sending;

      expect(controller.state.optimisticUserStep, isNull);
      expect(controller.state.optimisticSplitStep, isNull);
      expect(controller.activeSteps.map((s) => s.text), ['loaded']);
      expect(controller.splitSteps.map((s) => s.text), ['loaded']);
      expect(controller.queuedMessages, hasLength(1));
      expect(controller.queuedMessages.single.text, 'hello');
      expect(controller.queuedMessages.single.error, contains('Server stopped'));
    } finally {
      controller.dispose();
    }
  });

  test('foreign user step does not clear pending turns', () async {
    final backend = _QueueAuditBackend();
    backend.stepsById['a'] = [_response('loaded')];
    final controller = _QueueTestController(backend: backend);
    try {
      await controller.initialize();
      await controller.selectConversation('a');
      backend.emitRunUpdate('a', {
        'status': 'CASCADE_RUN_STATUS_IDLE',
        'fullyIdle': true,
      });
      await pumpUntil(() => controller.activeRunStatus == 'CASCADE_RUN_STATUS_IDLE');

      final sendHold = backend.hold('SendUserCascadeMessage', 'a');
      final sending = controller.sendMessage('my turn');
      await pumpUntil(
        () => controller.queue.messageQueues['a']?.pendingTurns.length == 1,
      );

      // Foreign user step without status change.
      backend.emitRunUpdate('a', {
        'mainTrajectoryUpdate': {
          'stepsUpdate': {
            'indices': [1],
            'steps': [_userStep('foreign turn')],
          },
        },
      });
      await pumpUntil(
        () => controller.activeSteps.any((s) => s.text == 'foreign turn'),
      );
      expect(
        controller.queue.messageQueues['a']!.pendingTurns,
        hasLength(1),
      );

      // Foreign user step arriving with RUNNING status transition.
      backend.emitRunUpdate('a', {
        'status': 'CASCADE_RUN_STATUS_RUNNING',
        'fullyIdle': false,
        'mainTrajectoryUpdate': {
          'stepsUpdate': {
            'indices': [2],
            'steps': [_userStep('another foreign')],
          },
        },
      });
      await pumpUntil(
        () => controller.activeSteps.any((s) => s.text == 'another foreign'),
      );
      expect(
        controller.queue.messageQueues['a']!.pendingTurns,
        hasLength(1),
      );

      // Reconnect sync seeing a foreign user step must not clear pendingTurns.
      backend.stepsById['a'] = [
        _response('loaded'),
        _userStep('foreign turn'),
        _userStep('another foreign'),
        _userStep('synced foreign'),
      ];
      backend.enqueueEvent(
        const CoreEvent(
          type: 'streamClosed',
          raw: {'streamId': 'agent_state', 'error': 'EOF'},
        ),
      );
      await pumpUntil(
        () => controller.activeSteps.any((s) => s.text == 'synced foreign'),
      );
      expect(
        controller.queue.messageQueues['a']!.pendingTurns,
        hasLength(1),
      );

      // A second immediate turn created while already RUNNING must survive another RUNNING event.
      final holdSecond = backend.hold('SendUserCascadeMessage', 'a');
      final sendSecond = controller.sendMessage('second turn', forceImmediate: true);
      await pumpUntil(
        () => controller.queue.messageQueues['a']?.pendingTurns.length == 2,
      );
      backend.emitRunUpdate('a', {
        'status': 'CASCADE_RUN_STATUS_RUNNING',
        'fullyIdle': false,
      });
      await pumpUntil(
        () => controller.activeRunStatus == 'CASCADE_RUN_STATUS_RUNNING',
      );
      expect(
        controller.queue.messageQueues['a']!.pendingTurns,
        hasLength(2),
      );

      // Observing our own first turn removes only that turn.
      backend.emitRunUpdate('a', {
        'mainTrajectoryUpdate': {
          'stepsUpdate': {
            'indices': [4],
            'steps': [_userStep('my turn')],
          },
        },
      });
      await pumpUntil(
        () => controller.activeSteps.any((s) => s.text == 'my turn'),
      );
      final remaining = controller.queue.messageQueues['a']!.pendingTurns;
      expect(remaining, hasLength(1));
      expect(remaining.single.text, 'second turn');

      // Direct turnObserved with clientMessageId clears only matching turn.
      final idTurn = PendingTurn(
        text: 'id-turn',
        attachments: const [],
        baselineMatchingUserInputs: 0,
        baselineSummaryStepCount: 0,
        createdAgentStateEpoch: 0,
        clientMessageId: 'msg-1',
      );
      controller.queue.messageQueues['a']!.pendingTurns.add(idTurn);
      controller.queue.updateQueueReadiness(
        'a',
        ready: false,
        turnObserved: true,
        clientMessageId: 'msg-2',
      );
      expect(controller.queue.messageQueues['a']!.pendingTurns, contains(idTurn));
      controller.queue.updateQueueReadiness(
        'a',
        ready: false,
        turnObserved: true,
      );
      expect(controller.queue.messageQueues['a']!.pendingTurns, contains(idTurn));
      controller.queue.updateQueueReadiness(
        'a',
        ready: false,
        turnObserved: true,
        clientMessageId: 'msg-1',
      );
      expect(controller.queue.messageQueues['a']!.pendingTurns, isNot(contains(idTurn)));

      sendHold.finish();
      holdSecond.finish();
      await Future.wait([sending, sendSecond]);
    } finally {
      controller.dispose();
    }
  });

  test(
    'turnObserved without clientMessageId and hydration keep unobserved pending turns',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();

        // Bare turnObserved: true without clientMessageId must not clear null-id turns.
        final bareTurn = PendingTurn(
          text: 'pending',
          attachments: const [],
          baselineMatchingUserInputs: 0,
          baselineSummaryStepCount: 0,
          createdAgentStateEpoch: 0,
        );
        final bareQueue = controller.queue.messageQueues['bare'] =
            ConversationMessageQueue()..pendingTurns.add(bareTurn);
        controller.queue.updateQueueReadiness(
          'bare',
          ready: false,
          turnObserved: true,
        );
        expect(bareQueue.pendingTurns, contains(bareTurn));

        // Main hydration via selectConversation clears only observed turns.
        final mainObserved = PendingTurn(
          text: 'observed',
          attachments: const [],
          baselineMatchingUserInputs: 0,
          baselineSummaryStepCount: 0,
          createdAgentStateEpoch: 0,
        );
        final mainUnobserved = PendingTurn(
          text: 'unobserved',
          attachments: const [],
          baselineMatchingUserInputs: 0,
          baselineSummaryStepCount: 0,
          createdAgentStateEpoch: 0,
        );
        controller.queue.messageQueues['h-main'] = ConversationMessageQueue()
          ..pendingTurns.addAll([mainObserved, mainUnobserved]);
        backend.stepsById['h-main'] = [
          _userStep('observed'),
          _userStep('foreign'),
        ];
        await controller.selectConversation('h-main');
        expect(
          controller.queue.messageQueues['h-main']!.pendingTurns,
          unorderedEquals([mainUnobserved]),
        );

        // Split hydration via openSplitConversation clears only observed turns.
        final splitObserved = PendingTurn(
          text: 'observed',
          attachments: const [],
          baselineMatchingUserInputs: 0,
          baselineSummaryStepCount: 0,
          createdAgentStateEpoch: 0,
        );
        final splitUnobserved = PendingTurn(
          text: 'unobserved',
          attachments: const [],
          baselineMatchingUserInputs: 0,
          baselineSummaryStepCount: 0,
          createdAgentStateEpoch: 0,
        );
        controller.queue.messageQueues['h-split'] = ConversationMessageQueue()
          ..pendingTurns.addAll([splitObserved, splitUnobserved]);
        backend.stepsById['h-split'] = [
          _userStep('observed'),
          _userStep('foreign'),
        ];
        await controller.openSplitConversation('h-split');
        expect(
          controller.queue.messageQueues['h-split']!.pendingTurns,
          unorderedEquals([splitUnobserved]),
        );
      } finally {
        controller.dispose();
      }
    },
  );

  test(
    'one server USER_INPUT without ID confirms at most one pending turn and blocks premature 3rd send',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();
        await controller.selectConversation('dup-1');
        backend.emitRunUpdate('dup-1', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
        });
        await pumpUntil(() => controller.state.activeFullyIdle);

        final h1 = backend.hold('SendUserCascadeMessage', 'dup-1');
        final s1 = controller.sendMessage('same', forceImmediate: true);
        await pumpUntil(() => h1.rpc != null);
        h1.finish();
        await s1;

        final h2 = backend.hold('SendUserCascadeMessage', 'dup-1');
        final s2 = controller.sendMessage('same', forceImmediate: true);
        await pumpUntil(() => h2.rpc != null);
        h2.finish();
        await s2;

        expect(
          controller.queue.messageQueues['dup-1']!.pendingTurns,
          hasLength(2),
        );

        // Queue a 3rd message; it must NOT send until server is ready and both turns are observed.
        await controller.sendMessage('third');
        expect(backend.calls('SendUserCascadeMessage'), hasLength(2));
        expect(controller.queuedMessages.map((m) => m.text), ['third']);

        // Single USER_INPUT without clientMessageId or status drops pendingTurns 2 -> 1.
        backend.emitRunUpdate('dup-1', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [_userStep('same')],
            },
          },
        });
        await pumpUntil(
          () =>
              controller.queue.messageQueues['dup-1']!.pendingTurns.length == 1,
        );
        expect(backend.calls('SendUserCascadeMessage'), hasLength(2));

        // Re-emitting the SAME index 0 (even with updated metadata) must NOT clear the 2nd pending turn.
        backend.emitRunUpdate('dup-1', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [
                {
                  ..._userStep('same'),
                  'metadata': {'rev': 2},
                },
              ],
            },
          },
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          controller.queue.messageQueues['dup-1']!.pendingTurns,
          hasLength(1),
        );

        // Even IDLE before 2nd turn is observed must NOT dispatch the 3rd queued message.
        backend.emitRunUpdate('dup-1', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(backend.calls('SendUserCascadeMessage'), hasLength(2));

        // Second distinct server step at index 1 confirms the 2nd turn.
        backend.emitRunUpdate('dup-1', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
          'mainTrajectoryUpdate': {
            'status': 'CASCADE_RUN_STATUS_IDLE',
            'fullyIdle': true,
            'stepsUpdate': {
              'indices': [1],
              'steps': [_userStep('same')],
            },
          },
        });
        await pumpUntil(
          () => backend.calls('SendUserCascadeMessage').length == 3,
        );
        expect(
          backend.calls('SendUserCascadeMessage').last['items'],
          [
            {'text': 'third'},
          ],
        );
      } finally {
        controller.dispose();
      }
    },
  );

  test(
    'media-only send rejects empty echo without ID, and identical texts with different files do not match',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();
        await controller.selectConversation('media-only');

        final h1 = backend.hold('SendUserCascadeMessage', 'media-only');
        final s1 = controller.sendMessage('', attachments: [_attA]);
        await pumpUntil(() => h1.rpc != null);
        expect(controller.state.optimisticUserStep, isNotNull);

        // Empty USER_INPUT echo without ID must NOT clear optimistic or confirm pending turn.
        backend.emitRunUpdate('media-only', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [_userStep('')],
            },
          },
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(controller.state.optimisticUserStep, isNotNull);
        expect(
          controller.queue.messageQueues['media-only']!.pendingTurns,
          hasLength(1),
        );

        // Foreign file _attB with empty text also must NOT match _attA.
        backend.emitRunUpdate('media-only', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [_userStep('', media: [_attB])],
            },
          },
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(controller.state.optimisticUserStep, isNotNull);
        expect(
          controller.queue.messageQueues['media-only']!.pendingTurns,
          hasLength(1),
        );

        // Exact file _attA clears optimistic and confirms pending turn.
        backend.emitRunUpdate('media-only', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [_userStep('', media: [_attA])],
            },
          },
        });
        await pumpUntil(() => controller.state.optimisticUserStep == null);
        expect(
          controller.queue.messageQueues['media-only']!.pendingTurns,
          isEmpty,
        );
        h1.finish();
        await s1;
      } finally {
        controller.dispose();
      }
    },
  );

  test(
    'confirmed clientMessageId prevents resend after timeout even with lagging empty IDLE history and preserves ID on true retry',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();
        await controller.selectConversation('t-id');
        backend.emitRunUpdate('t-id', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
        });
        await pumpUntil(() => controller.state.activeFullyIdle);

        // 1. Hold RPC -> stream echoes matching clientMessageId -> RPC times out -> history lags empty + IDLE.
        final hold = backend.hold('SendUserCascadeMessage', 't-id');
        final sendFuture = controller.sendMessage('important');
        await pumpUntil(() => hold.rpc != null);
        final sentCid =
            backend.calls('SendUserCascadeMessage').single['clientMessageId']
                as String;

        // Stream confirms delivery with matching clientMessageId (even with normalized text).
        backend.emitRunUpdate('t-id', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [
                _userStep('important  ', clientMessageId: sentCid),
              ],
            },
          },
        });
        await pumpUntil(() => controller.state.optimisticUserStep == null);

        // History lags empty and status is IDLE; now RPC times out.
        backend.stepsById['t-id'] = const [];
        backend.emitRunUpdate('t-id', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
        });
        hold.finish(ok: false, error: 'Send timed out');
        await sendFuture;

        // Must treat message as landed — no queued retry error and exactly 1 SendUserCascadeMessage.
        expect(controller.queuedMessages, isEmpty);
        expect(backend.calls('SendUserCascadeMessage'), hasLength(1));

        // 2. Foreign clientMessageId does NOT confirm our send; true retry reuses the same clientMessageId.
        final hold2 = backend.hold('SendUserCascadeMessage', 't-id');
        final send2 = controller.sendMessage('second msg');
        await pumpUntil(() => hold2.rpc != null);
        final cid2 =
            backend.calls('SendUserCascadeMessage').last['clientMessageId']
                as String;
        backend.emitRunUpdate('t-id', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [1],
              'steps': [_userStep('second msg', clientMessageId: 'foreign-id')],
            },
          },
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        backend.stepsById['t-id'] = [
          _userStep('important', clientMessageId: sentCid),
          _userStep('second msg', clientMessageId: 'foreign-id'),
        ];
        hold2.finish(ok: false, error: 'Send timed out');
        await send2;
        await pumpUntil(() => controller.queuedMessages.length == 1);

        // Retry truly unlanded message: must reuse the exact same clientMessageId.
        backend.emitRunUpdate('t-id', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
        });
        await pumpUntil(() => controller.state.activeFullyIdle);
        controller.retryQueuedMessage(controller.queuedMessages.single);
        await pumpUntil(
          () => backend.calls('SendUserCascadeMessage').length == 3,
        );
        expect(
          backend.calls('SendUserCascadeMessage').last['clientMessageId'],
          cid2,
        );
      } finally {
        controller.dispose();
      }
    },
  );

  test(
    'late echo (empty USER_INPUT then full update without status) clears pendingTurns in main/split without setting IDLE and upgrades cached empty step in history',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();
        await controller.selectConversation('late-main');

        await controller.sendMessage('hello late');
        expect(controller.state.optimisticUserStep, isNotNull);
        expect(
          controller.queue.messageQueues['late-main']!.pendingTurns,
          hasLength(1),
        );

        // 1. Empty USER_INPUT without status/fullyIdle.
        backend.emitRunUpdate('late-main', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [_userStep('')],
            },
          },
        });
        await pumpUntil(
          () => controller.state.activeStepsByIndex.containsKey(0),
        );
        expect(controller.state.optimisticUserStep, isNotNull);
        expect(
          controller.queue.messageQueues['late-main']!.pendingTurns,
          hasLength(1),
        );

        // 2. Full update at the SAME index 0, still without status/fullyIdle.
        backend.emitRunUpdate('late-main', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [_userStep('hello late')],
            },
          },
        });
        await pumpUntil(
          () => controller.state.activeStepsByIndex[0]?.text == 'hello late',
        );
        expect(controller.state.optimisticUserStep, isNull);
        expect(
          controller.queue.messageQueues['late-main']!.pendingTurns,
          isEmpty,
        );
        // Delivery confirmation alone must NOT flip queue to ready/IDLE.
        expect(controller.queue.messageQueues['late-main']!.ready, isFalse);

        // 3. Same flow in split conversation.
        await controller.openSplitConversation('late-split');
        await controller.sendSplitMessage('split late');
        expect(
          controller.queue.messageQueues['late-split']!.pendingTurns,
          hasLength(1),
        );
        backend.emitSplitRunUpdate('late-split', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [_userStep('')],
            },
          },
        });
        await pumpUntil(
          () => controller.state.splitStepsByIndex.containsKey(0),
        );
        expect(
          controller.queue.messageQueues['late-split']!.pendingTurns,
          hasLength(1),
        );
        backend.emitSplitRunUpdate('late-split', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [_userStep('split late')],
            },
          },
        });
        await pumpUntil(
          () => controller.state.splitStepsByIndex[0]?.text == 'split late',
        );
        expect(controller.state.optimisticSplitStep, isNull);
        expect(
          controller.queue.messageQueues['late-split']!.pendingTurns,
          isEmpty,
        );
        expect(controller.queue.messageQueues['late-split']!.ready, isFalse);

        // 4. History merge upgrades an already-cached empty USER_INPUT step.
        await controller.selectConversation('late-hist');
        await controller.sendMessage('from history');
        backend.emitRunUpdate('late-hist', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [_userStep('')],
            },
          },
        });
        await pumpUntil(
          () => controller.state.activeStepsByIndex.containsKey(0),
        );
        final observed = controller.history.mergeTrajectoryHistory(
          controller.state.activeStepsByIndex,
          [_userStep('from history')],
          cascadeId: 'late-hist',
        );
        expect(observed, isTrue);
        expect(controller.state.activeStepsByIndex[0]?.text, 'from history');
        expect(controller.state.optimisticUserStep, isNull);
      } finally {
        controller.dispose();
      }
    },
  );

  test(
    'IDLE summary with backgroundTaskCount=1 and notFullyIdle=false does not block reconcileSend',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();
        await controller.selectConversation('bg-idle');
        controller.state.conversationRunStates.remove('bg-idle');
        controller.state.streamedSummaries['bg-idle'] =
            const ConversationSummary(
              cascadeId: 'bg-idle',
              trajectoryId: 'bg-idle',
              title: 'BG Task',
              status: 'CASCADE_RUN_STATUS_IDLE',
              notFullyIdle: false,
              backgroundTaskCount: 1,
            );
        backend.stepsById['bg-idle'] = const [];
        final turn = PendingTurn(
          text: 'check',
          attachments: const [],
          baselineMatchingUserInputs: 0,
          baselineSummaryStepCount: 0,
          createdAgentStateEpoch: -1,
        );
        final landed = await controller.queue.reconcileSendForTest(
          'bg-idle',
          turn,
          () => true,
        );
        expect(landed, isFalse);
      } finally {
        controller.dispose();
      }
    },
  );

  test(
    'queues messages while a background task is running and dispatches once task finishes',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();
        await controller.selectConversation('bg-run');
        backend.emitRunUpdate('bg-run', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
          'backgroundTasksUpdate': {
            'backgroundTasks': [
              {
                'taskSnapshot': {
                  'taskId': 't-1',
                  'stepIndex': 3,
                  'toolSummary': 'Run full tests',
                  'status': 'RUNNING',
                },
                'status': 'RUNNING',
              },
            ],
            'totalLength': 1,
          },
        });
        await pumpUntil(() => controller.activeBackgroundTaskCount == 1);

        await controller.sendMessage('follow-up after tests');
        expect(backend.calls('SendUserCascadeMessage'), isEmpty);
        expect(controller.queuedMessages.map((m) => m.text), [
          'follow-up after tests',
        ]);

        // Re-entering the conversation preserves the queued message.
        await controller.selectConversation('other');
        await controller.selectConversation('bg-run');
        expect(controller.queuedMessages.map((m) => m.text), [
          'follow-up after tests',
        ]);

        // Background task completes -> queued message dispatches automatically.
        backend.emitRunUpdate('bg-run', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
          'backgroundTasksUpdate': {
            'backgroundTasks': const <dynamic>[],
            'totalLength': 0,
          },
        });
        await pumpUntil(
          () =>
              backend.calls('SendUserCascadeMessage').length == 1 &&
              controller.queuedMessages.isEmpty,
        );
        expect(
          backend.calls('SendUserCascadeMessage').single['items'],
          [
            {'text': 'follow-up after tests'},
          ],
        );
      } finally {
        controller.dispose();
      }
    },
  );

  test(
    're-entering a conversation restores unconfirmed optimistic user bubble',
    () async {
      final backend = _QueueAuditBackend();
      final controller = _QueueTestController(backend: backend);
      try {
        await controller.initialize();
        await controller.selectConversation('a');
        backend.emitRunUpdate('a', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
        });
        await pumpUntil(
          () => controller.activeRunStatus == 'CASCADE_RUN_STATUS_IDLE',
        );

        await controller.sendMessage(
          'please use repultion icon',
          attachments: const [_attA],
        );
        expect(
          controller.state.optimisticUserStep?.text,
          'please use repultion icon',
        );
        expect(controller.state.optimisticUserStep?.mediaBase64, hasLength(1));

        // Switch away and back before the server echoes the USER_INPUT step.
        await controller.selectConversation('b');
        expect(controller.state.optimisticUserStep, isNull);

        await controller.selectConversation('a');
        expect(
          controller.state.optimisticUserStep?.text,
          'please use repultion icon',
        );
        expect(controller.state.optimisticUserStep?.mediaBase64, hasLength(1));
      } finally {
        controller.dispose();
      }
    },
  );
}

class _HeldRpc {
  _HeldRpc(this._backend, this.requestId);
  final _QueueAuditBackend _backend;
  final String requestId;
  bool _completed = false;

  void finish({
    Map<String, dynamic> data = const {},
    bool ok = true,
    String error = 'test rejection',
  }) {
    if (_completed) return;
    _completed = true;
    _backend.enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId,
          'ok': ok,
          'data': data,
          if (!ok) 'error': error,
        },
      ),
    );
  }
}

class _HeldSlot {
  _HeldRpc? rpc;
  bool finished = false;
  Map<String, dynamic> data = const {};
  bool ok = true;
  String error = 'test rejection';

  void finish({
    Map<String, dynamic> data = const {},
    bool ok = true,
    String error = 'test rejection',
  }) {
    finished = true;
    this.data = data;
    this.ok = ok;
    this.error = error;
    rpc?.finish(data: data, ok: ok, error: error);
  }
}

class _QueueAuditBackend extends FakeNativeBackend {
  _QueueAuditBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final Map<String, List<Map<String, dynamic>>> _calls = {};
  final Map<String, List<Map<String, dynamic>>> stepsById = {};
  final Map<({String method, String? id}), List<_HeldSlot>> _held = {};
  bool failNextSendWithTimeout = false;

  List<Map<String, dynamic>> calls(String method) =>
      List.unmodifiable(_calls[method] ?? const []);

  _HeldSlot hold(String method, [String? id]) {
    final slot = _HeldSlot();
    (_held[(method: method, id: id)] ??= []).add(slot);
    return slot;
  }

  void emitRunUpdate(String id, Map<String, dynamic> update) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'agent_state',
          'payload': {
            'update': {'conversationId': id, ...update},
          },
        },
      ),
    );
  }

  void emitSplitRunUpdate(String id, Map<String, dynamic> update) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'agent_state_split',
          'payload': {
            'update': {'conversationId': id, ...update},
          },
        },
      ),
    );
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    (_calls[method] ??= []).add(body);
    final slots = _held[(method: method, id: body['cascadeId'] as String?)];
    if (slots != null && slots.isNotEmpty) {
      final slot = slots.removeAt(0);
      slot.rpc = _HeldRpc(this, requestId);
      if (slot.finished) {
        slot.rpc!.finish(data: slot.data, ok: slot.ok);
      }
      return;
    }
    if (method == 'SendUserCascadeMessage' && failNextSendWithTimeout) {
      failNextSendWithTimeout = false;
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'requestId': requestId,
            'ok': false,
            'error': 'Send timed out',
            'data': <String, dynamic>{},
          },
        ),
      );
      return;
    }
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId,
          'ok': true,
          'data': switch (method) {
            'GetCascadeTrajectorySteps' => <String, dynamic>{
              'steps': stepsById[body['cascadeId']] ?? const [],
            },
            _ => <String, dynamic>{},
          },
        },
      ),
    );
  }
}
