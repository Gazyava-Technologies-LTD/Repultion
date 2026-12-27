import 'package:agy_client/core/chat/history.dart';
import 'package:agy_client/core/chat/queue.dart';
import 'package:agy_client/core/chat/state.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ConfirmController extends HermeticTestController {
  _ConfirmController({required super.backend});

  ConversationState get state => conversationState;
  ConversationHistory get history => conversationHistory;
  MessageQueue get queue => messageQueue;
}

class _ConfirmBackend extends FakeNativeBackend {
  _ConfirmBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final List<Map<String, dynamic>> sentMessages = [];
  bool failNextSendWithTimeout = false;
  List<Map<String, dynamic>> serverSteps = const [];

  void _emitStream(String streamId, Map<String, dynamic> payload) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {'streamId': streamId, 'payload': payload},
      ),
    );
  }

  void emitIdle(String cascadeId) {
    _emitStream('agent_state', {
      'update': {
        'conversationId': cascadeId,
        'status': 'CASCADE_RUN_STATUS_IDLE',
        'mainTrajectoryUpdate': {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'fullyIdle': true,
        },
      },
    });
  }

  void emitMainStepUpdate(
    String cascadeId,
    int stepIndex,
    Map<String, dynamic> stepRaw, {
    String status = 'CASCADE_RUN_STATUS_RUNNING',
  }) {
    _emitStream('agent_state', {
      'update': {
        'conversationId': cascadeId,
        'status': status,
        'mainTrajectoryUpdate': {
          'status': status,
          'fullyIdle': false,
          'stepsUpdate': {
            'indices': [stepIndex],
            'steps': [stepRaw],
          },
        },
      },
    });
  }

  void emitSplitStepUpdate(
    String cascadeId,
    int stepIndex,
    Map<String, dynamic> stepRaw, {
    String status = 'CASCADE_RUN_STATUS_RUNNING',
  }) {
    _emitStream('agent_state_split', {
      'update': {
        'conversationId': cascadeId,
        'status': status,
        'mainTrajectoryUpdate': {
          'status': status,
          'fullyIdle': false,
          'stepsUpdate': {
            'indices': [stepIndex],
            'steps': [stepRaw],
          },
        },
      },
    });
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'SendUserCascadeMessage') {
      sentMessages.add(Map<String, dynamic>.from(body));
      if (failNextSendWithTimeout) {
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
    }
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId,
          'ok': true,
          'data': switch (method) {
            'GetCascadeTrajectorySteps' => <String, dynamic>{
              'steps': serverSteps,
            },
            _ => <String, dynamic>{},
          },
        },
      ),
    );
  }
}

const _imgPng = PendingAttachment(
  name: 'screenshot.png',
  mimeType: 'image/png',
  base64Data: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB',
);

const _imgPng2 = PendingAttachment(
  name: 'screenshot2.png',
  mimeType: 'image/png',
  base64Data: 'R0lGODlhAQABAAAAACwAAAAAAQABAAA=',
);

Map<String, dynamic> _echoStep({
  required String text,
  String? clientMessageId,
  List<Map<String, dynamic>> media = const [],
}) => {
  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'userInput': {
    'items': [
      if (text.isNotEmpty) {'text': text},
    ],
    'clientMessageId': ?clientMessageId,
    if (media.isNotEmpty) 'media': media,
  },
};

void main() {
  group('confirmUserStep deduplication for media attachments', () {
    test(
      'echo without clientMessageId with re-encoded image or URI clears optimistic bubble',
      () async {
        final backend = _ConfirmBackend();
        final ctrl = _ConfirmController(backend: backend);
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.selectConversation('c1');

        // 1. Send text + PNG inlineData; server echoes URI instead of inlineData without clientMessageId.
        await ctrl.sendMessage('как мне проверить работу', attachments: [_imgPng]);
        expect(backend.sentMessages, hasLength(1));
        expect(
          backend.sentMessages.single['clientMessageId'],
          isA<String>().having((s) => s.isNotEmpty, 'non-empty', isTrue),
        );
        expect(ctrl.state.optimisticUserStep, isNotNull);

        backend.emitMainStepUpdate(
          'c1',
          0,
          _echoStep(
            text: 'как мне проверить работу',
            media: const [
              {
                'mimeType': 'image/png',
                'uri': 'file:///C:/Users/test/.gemini/uploaded_media_1.png',
              },
            ],
          ),
        );
        await pumpUntil(() => ctrl.state.activeStepsByIndex.containsKey(0));

        expect(ctrl.state.optimisticUserStep, isNull);
        final userBubbles = ctrl.activeSteps
            .where((s) => s.kind == ChatStepKind.userInput)
            .toList();
        expect(userBubbles, hasLength(1));

        // 2. Re-encoded image (different mimeType + different base64Data) without clientMessageId.
        backend.emitMainStepUpdate(
          'c1',
          1,
          const {
            'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            'status': 'CORTEX_STEP_STATUS_DONE',
            'plannerResponse': {'response': 'ok'},
          },
          status: 'CASCADE_RUN_STATUS_IDLE',
        );
        backend.emitIdle('c1');
        await pumpUntil(() => ctrl.state.activeFullyIdle);

        await ctrl.sendMessage('reencoded check', attachments: [_imgPng]);
        expect(ctrl.state.optimisticUserStep, isNotNull);

        backend.emitMainStepUpdate(
          'c1',
          2,
          _echoStep(
            text: 'reencoded check',
            media: const [
              {
                'mimeType': 'image/webp',
                'inlineData': 'REENCODED_DIFFERENT_BYTES==',
              },
            ],
          ),
        );
        await pumpUntil(() => ctrl.state.activeStepsByIndex.containsKey(2));

        expect(ctrl.state.optimisticUserStep, isNull);
        expect(
          ctrl.activeSteps.where((s) => s.kind == ChatStepKind.userInput),
          hasLength(2),
        );
      },
    );

    test(
      'echo without clientMessageId with reordered media clears optimistic bubble',
      () async {
        final backend = _ConfirmBackend();
        final ctrl = _ConfirmController(backend: backend);
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.selectConversation('c2');

        await ctrl.sendMessage('two images', attachments: [_imgPng, _imgPng2]);
        expect(ctrl.state.optimisticUserStep, isNotNull);

        backend.emitMainStepUpdate(
          'c2',
          0,
          _echoStep(
            text: 'two images',
            media: [
              {
                'mimeType': 'image/jpeg',
                'uri': 'file:///tmp/second.jpg',
              },
              {
                'mimeType': 'image/png',
                'uri': 'file:///tmp/first.png',
              },
            ],
          ),
        );
        await pumpUntil(() => ctrl.state.activeStepsByIndex.containsKey(0));

        expect(ctrl.state.optimisticUserStep, isNull);
        expect(
          ctrl.activeSteps.where((s) => s.kind == ChatStepKind.userInput),
          hasLength(1),
        );
      },
    );

    test(
      'empty-text first echo followed by full echo at the same index clears optimistic bubble (main and split)',
      () async {
        final backend = _ConfirmBackend();
        final ctrl = _ConfirmController(backend: backend);
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.selectConversation('c3');

        // Main conversation: first echo has empty text, second has full text + URI media.
        await ctrl.sendMessage('delayed echo', attachments: [_imgPng]);
        expect(ctrl.state.optimisticUserStep, isNotNull);

        backend.emitMainStepUpdate('c3', 0, _echoStep(text: ''));
        await pumpUntil(() => ctrl.state.activeStepsByIndex.containsKey(0));
        // Empty echo must NOT prematurely clear the optimistic bubble.
        expect(ctrl.state.optimisticUserStep, isNotNull);

        backend.emitMainStepUpdate(
          'c3',
          0,
          _echoStep(
            text: 'delayed echo',
            media: const [
              {'mimeType': 'image/png', 'uri': 'file:///tmp/u1.png'},
            ],
          ),
        );
        await pumpUntil(
          () => ctrl.state.activeStepsByIndex[0]?.text == 'delayed echo',
        );
        expect(ctrl.state.optimisticUserStep, isNull);
        expect(
          ctrl.activeSteps.where((s) => s.kind == ChatStepKind.userInput),
          hasLength(1),
        );

        // Split conversation: same empty-first then full-second echo behavior.
        await ctrl.openSplitConversation('s3', isSideQuestion: true);
        await ctrl.sendSplitMessage('split question');
        expect(ctrl.state.optimisticSplitStep, isNotNull);

        backend.emitSplitStepUpdate('s3', 0, _echoStep(text: ''));
        await pumpUntil(() => ctrl.state.splitStepsByIndex.containsKey(0));
        expect(ctrl.state.optimisticSplitStep, isNotNull);

        backend.emitSplitStepUpdate('s3', 0, _echoStep(text: 'split question'));
        await pumpUntil(
          () => ctrl.state.splitStepsByIndex[0]?.text == 'split question',
        );
        expect(ctrl.state.optimisticSplitStep, isNull);
        expect(
          ctrl.splitSteps.where((s) => s.kind == ChatStepKind.userInput),
          hasLength(1),
        );
      },
    );

    test(
      'two different messages with identical text do not collapse via pre-baseline step or mismatched clientMessageId',
      () async {
        final backend = _ConfirmBackend();
        final ctrl = _ConfirmController(backend: backend);
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        backend.serverSteps = [
          _echoStep(text: 'same text', clientMessageId: 'old-cid'),
        ];
        await ctrl.selectConversation('c4');
        expect(ctrl.state.activeStepsByIndex.length, 1);

        // Sending a second message with identical text creates baseline = 1.
        await ctrl.sendMessage('same text');
        final sentCid = backend.sentMessages.single['clientMessageId'] as String;
        expect(ctrl.state.optimisticUserStep, isNotNull);

        // Re-delivering old step at index 0 (< baseline) must NOT clear new optimistic bubble.
        final preBaseline = ChatStep.fromJson(0, _echoStep(text: 'same text'));
        ctrl.queue.confirmUserStep(preBaseline);
        expect(ctrl.state.optimisticUserStep, isNotNull);

        // Echo at index 1 with a DIFFERENT clientMessageId must NOT clear optimistic bubble.
        final wrongId = ChatStep.fromJson(
          1,
          _echoStep(text: 'same text', clientMessageId: 'different-cid'),
        );
        ctrl.queue.confirmUserStep(wrongId);
        expect(ctrl.state.optimisticUserStep, isNotNull);

        // Echo at index 1 with matching clientMessageId clears it cleanly.
        final rightId = ChatStep.fromJson(
          1,
          _echoStep(text: 'same text', clientMessageId: sentCid),
        );
        ctrl.queue.confirmUserStep(rightId);
        expect(ctrl.state.optimisticUserStep, isNull);
      },
    );

    test(
      'confirmed message with clientMessageId is not resent on retry after timeout',
      () async {
        final backend = _ConfirmBackend()..failNextSendWithTimeout = true;
        final ctrl = _ConfirmController(backend: backend);
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.selectConversation('c5');
        backend.emitIdle('c5');
        await pumpUntil(() => ctrl.state.activeFullyIdle);

        await ctrl.sendMessage('with screenshot', attachments: [_imgPng]);
        final sentCid = backend.sentMessages.single['clientMessageId'] as String;
        await pumpUntil(() => ctrl.queuedMessages.length == 1);

        // Server actually received it and saved media as URI with our clientMessageId.
        backend.serverSteps = [
          _echoStep(
            text: 'with screenshot',
            clientMessageId: sentCid,
            media: const [
              {'mimeType': 'image/png', 'uri': 'file:///tmp/saved.png'},
            ],
          ),
        ];
        ctrl.retryQueuedMessage(ctrl.queuedMessages.single);
        await pumpUntil(() => ctrl.queuedMessages.isEmpty);

        // Must NOT send a second SendUserCascadeMessage.
        expect(backend.sentMessages, hasLength(1));
      },
    );
  });
}
