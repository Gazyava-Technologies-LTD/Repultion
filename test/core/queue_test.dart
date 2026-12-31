import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const attachment = PendingAttachment(
  name: 'note.txt',
  mimeType: 'text/plain',
  base64Data: 'bm90ZQ==',
);

void main() {
  testWidgets('queued edits and cancellations precede the RPC', (tester) async {
    final backend = _QueueBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await _open(tester, controller, 'a');
      backend.runState('a', idle: false);
      await _poll(tester);

      await controller.sendMessage('original', attachments: [attachment]);
      await controller.sendMessage('cancel me');
      expect(backend.sent, isEmpty);
      final edited = controller.queuedMessages.first;
      controller.dismissQueuedMessage(controller.queuedMessages.last);
      expect(controller.beginQueuedMessageEdit(edited), isTrue);
      backend.runState('a', idle: true);
      await _poll(tester);
      expect(backend.sent, isEmpty);

      controller.finishQueuedMessageEdit(edited, 'replacement');
      await _poll(tester);
      expect(backend.sent, hasLength(1));
      expect(backend.sent.single['items'], [
        {'text': 'replacement'},
      ]);
      expect(backend.sent.single['media'], [attachment.toMediaJson()]);
      expect(controller.queuedMessages, isEmpty);
    } finally {
      controller.dispose();
    }
  });

  testWidgets('queues stay with their chat and drain in the background', (
    tester,
  ) async {
    final backend = _QueueBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await _open(tester, controller, 'a');
      backend.runState('a', idle: false);
      await _poll(tester);
      await controller.sendMessage('in a');

      await _open(tester, controller, 'b');
      expect(controller.queuedMessages, isEmpty);
      backend.runState('b', idle: true);
      await _poll(tester);
      expect(backend.sent, isEmpty);

      backend.summary('a', idle: true);
      await _poll(tester);
      expect(backend.sent.single['cascadeId'], 'a');
      expect(controller.activeCascadeId, 'b');
      expect(controller.activeSteps, isEmpty);
      await _open(tester, controller, 'a');
      expect(controller.queuedMessages, isEmpty);
    } finally {
      controller.dispose();
    }
  });

  testWidgets(
    'failed sends wait for explicit retry and duplicate idle is safe',
    (tester) async {
      final backend = _QueueBackend()..failNextSend = true;
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await _open(tester, controller, 'a');
        backend.runState('a', idle: false);
        await _poll(tester);
        await controller.sendMessage('same');
        await controller.sendMessage('same');
        backend.runState('a', idle: true);
        await _poll(tester);

        expect(backend.sent, hasLength(1));
        expect(controller.queuedMessages, hasLength(2));
        final failed = controller.queuedMessages.first;
        expect(failed.error, contains('send failed'));
        backend.runState('a', idle: true);
        await _poll(tester);
        expect(backend.sent, hasLength(1));

        controller.retryQueuedMessage(failed);
        controller.retryQueuedMessage(failed);
        backend.runState('a', idle: true);
        await _poll(tester);
        expect(backend.sent, hasLength(2));
        expect(controller.queuedMessages, hasLength(1));

        backend.runState('a', idle: false);
        backend.runState('a', idle: true);
        await _poll(tester);
        expect(backend.sent, hasLength(3));
        expect(controller.queuedMessages, isEmpty);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets('status-only IDLE restores immediate sending', (tester) async {
    final backend = _QueueBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await _open(tester, controller, 'a');
      backend.runState('a', idle: false);
      await _poll(tester);

      backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_IDLE'});
      await _poll(tester);
      expect(controller.activeGenerating, isFalse);

      final sending = controller.sendMessage('after idle');
      await _poll(tester);
      await sending;
      expect(backend.sent.single['items'], [
        {'text': 'after idle'},
      ]);
    } finally {
      controller.dispose();
    }
  });

  testWidgets('active WAITING blocks sending even without waiting steps', (
    tester,
  ) async {
    final backend = _QueueBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await _open(tester, controller, 'a');
      backend.runState('a', idle: false);
      await _poll(tester);
      await controller.sendMessage('wait for approval');

      backend.runUpdate('a', {
        'mainTrajectoryUpdate': {
          'status': 'CASCADE_RUN_STATUS_WAITING',
          'fullyIdle': true,
        },
      });
      await _poll(tester);
      expect(backend.sent, isEmpty);

      backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_IDLE'});
      await _poll(tester);
      expect(backend.sent, hasLength(1));
    } finally {
      controller.dispose();
    }
  });

  testWidgets('background WAITING without waitingSteps never signals idle', (
    tester,
  ) async {
    final backend = _QueueBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await _open(tester, controller, 'a');
      backend.runState('a', idle: false);
      await _poll(tester);
      await controller.sendMessage('while waiting');
      await _open(tester, controller, 'b');

      backend.summaryUpdate('a', {'status': 'CASCADE_RUN_STATUS_WAITING'});
      await _poll(tester);
      expect(backend.sent, isEmpty);

      backend.summaryUpdate('a', {'status': 'CASCADE_RUN_STATUS_IDLE'});
      await _poll(tester);
      expect(backend.sent.single['cascadeId'], 'a');
    } finally {
      controller.dispose();
    }
  });

  for (final background in [false, true]) {
    testWidgets(
      'WAITING then IDLE advances FIFO once (background=$background)',
      (tester) async {
        final backend = _QueueBackend();
        final controller = createHermeticController(backend: backend);
        try {
          await controller.initialize();
          await _open(tester, controller, 'a');
          backend.runState('a', idle: false);
          await _poll(tester);
          await controller.sendMessage('first');
          await controller.sendMessage('second', attachments: [attachment]);
          if (background) await _open(tester, controller, 'b');

          void status(String state) {
            final update = {'status': 'CASCADE_RUN_STATUS_$state'};
            if (background) {
              backend.summaryUpdate('a', update);
            } else {
              backend.runUpdate('a', update);
            }
          }

          status('IDLE');
          await _poll(tester);
          expect(backend.sent, hasLength(1));
          expect(backend.sent.first['items'], [
            {'text': 'first'},
          ]);
          status('IDLE');
          status('IDLE');
          await _poll(tester);
          expect(backend.sent, hasLength(1));
          status('WAITING');
          await _poll(tester);
          expect(backend.sent, hasLength(1));

          status('IDLE');
          status('IDLE');
          await _poll(tester);
          expect(backend.sent, hasLength(2));
          expect(backend.sent.last['items'], [
            {'text': 'second'},
          ]);
          expect(backend.sent.last['media'], [attachment.toMediaJson()]);
        } finally {
          controller.dispose();
        }
      },
    );
  }

  test('starting a new conversation only clears the new composer draft', () {
    final controller = createHermeticController(backend: _QueueBackend());
    addTearDown(controller.dispose);

    controller.setDraftText('a', 'saved draft');
    controller.setDraftAttachments('a', [attachment]);
    controller.setDraftText(null, 'new draft');
    controller.setDraftAttachments(null, [attachment]);
    controller.startNewDraft();

    expect(controller.getDraftText('a'), 'saved draft');
    expect(controller.getDraftAttachments('a'), [attachment]);
    expect(controller.getDraftText(null), isEmpty);
    expect(controller.getDraftAttachments(null), isEmpty);
  });

  testWidgets(
    'P2-3: retryQueuedMessage waits while background tasks are running and dispatches once idle',
    (tester) async {
      final backend = _QueueBackend()..failNextSend = true;
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await _open(tester, controller, 'a');
        backend.runState('a', idle: false);
        await _poll(tester);

        await controller.sendMessage('queued follow-up');
        backend.runState('a', idle: true);
        await _poll(tester);

        expect(backend.sent, hasLength(1));
        final failed = controller.queuedMessages.single;
        expect(failed.error, contains('send failed'));

        // Background task starts while chat is otherwise IDLE.
        backend.summaryUpdate('a', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'notFullyIdle': false,
          'backgroundTaskCount': 1,
        });
        await _poll(tester);

        // Retrying clears the error but must NOT dispatch while background task runs.
        controller.retryQueuedMessage(failed);
        await _poll(tester);
        expect(backend.sent, hasLength(1));
        expect(controller.queuedMessages.single.error, isNull);

        // Once the background task finishes, the queued message dispatches automatically.
        backend.summaryUpdate('a', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'notFullyIdle': false,
          'backgroundTaskCount': 0,
        });
        backend.runState('a', idle: true);
        await _poll(tester);
        expect(backend.sent, hasLength(2));
        expect(controller.queuedMessages, isEmpty);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'P2-4: turn completion callback still fires when summary stream arrives before agent_state',
    (tester) async {
      final backend = _QueueBackend();
      final controller = _TurnCompletionTestController(backend: backend);
      try {
        await controller.initialize();
        await _open(tester, controller, 'a');

        // Start turn in both summary and agent_state.
        backend.summaryUpdate('a', {
          'status': 'CASCADE_RUN_STATUS_RUNNING',
          'notFullyIdle': true,
          'stepCount': 2,
          'title': 'Turn test',
        });
        backend.runUpdate('a', {
          'status': 'CASCADE_RUN_STATUS_RUNNING',
          'fullyIdle': false,
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0, 1],
              'steps': [
                {
                  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                  'status': 'CORTEX_STEP_STATUS_DONE',
                  'userInput': {'userResponse': 'Hello'},
                },
                {
                  'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                  'status': 'CORTEX_STEP_STATUS_DONE',
                  'plannerResponse': {'response': 'World'},
                },
              ],
            },
          },
        });
        await _poll(tester);

        // Summary finishes first and marks lastNotifiedCompletionStepCount.
        backend.summaryUpdate('a', {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'notFullyIdle': false,
          'stepCount': 2,
          'title': 'Turn test',
        });
        await _poll(tester);
        expect(controller.lastNotifiedStep('a'), 2);
        expect(controller.lastCompletedStep('a'), isNull);

        // agent_state finishes second -> must still advance lastTurnCompletedStepCount.
        backend.runState('a', idle: true);
        await _poll(tester);
        expect(controller.lastCompletedStep('a'), 2);
      } finally {
        controller.dispose();
      }
    },
  );
}

class _TurnCompletionTestController extends HermeticTestController {
  _TurnCompletionTestController({required super.backend});

  int? lastNotifiedStep(String id) =>
      conversationState.lastNotifiedCompletionStepCount[id];

  int? lastCompletedStep(String id) =>
      conversationState.lastTurnCompletedStepCount[id];
}

Future<void> _poll(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 250));
  }
}

Future<void> _open(
  WidgetTester tester,
  AgyController controller,
  String id,
) async {
  final opened = controller.selectConversation(id);
  await _poll(tester);
  await opened;
}

class _QueueBackend extends FakeNativeBackend {
  _QueueBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final List<CoreEvent> _events = [];
  final List<Map<String, dynamic>> sent = [];
  bool failNextSend = false;

  void runState(String id, {required bool idle}) {
    runUpdate(id, {
      'status': idle ? 'CASCADE_RUN_STATUS_IDLE' : 'CASCADE_RUN_STATUS_RUNNING',
      'fullyIdle': idle,
    });
  }

  void runUpdate(String id, Map<String, dynamic> update) {
    _events.add(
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

  void summary(String id, {required bool idle}) {
    summaryUpdate(id, {
      'status': idle ? 'CASCADE_RUN_STATUS_IDLE' : 'CASCADE_RUN_STATUS_RUNNING',
      'notFullyIdle': !idle,
    });
  }

  void summaryUpdate(String id, Map<String, dynamic> update) {
    _events.add(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'summaries_local',
          'payload': {
            'updates': {id: update},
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
    var failed = false;
    if (method == 'SendUserCascadeMessage') {
      sent.add(body);
      failed = failNextSend;
      failNextSend = false;
    }
    _events.add(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId,
          'ok': !failed,
          if (failed) 'error': 'send failed',
          'data': <String, dynamic>{},
        },
      ),
    );
  }

  @override
  List<CoreEvent> pollEvents() {
    final events = List<CoreEvent>.of(_events);
    _events.clear();
    return events;
  }
}
