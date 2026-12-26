import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/chat/drafts.dart';
import 'package:agy_client/core/chat/history.dart';
import 'package:agy_client/core/chat/interaction_decision.dart';
import 'package:agy_client/core/chat/queue.dart';
import 'package:agy_client/core/chat/state.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _R13Backend extends FakeNativeBackend {
  _R13Backend() : super(serverState: 'running', supportsEventWakeup: true);

  void emitSummaries(Map<String, dynamic> updates) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'summaries_local',
          'payload': {'updates': updates},
        },
      ),
    );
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
}

class _R13Controller extends HermeticTestController {
  _R13Controller({required _R13Backend backend})
    : _r13Backend = backend,
      super(backend: backend);

  final _R13Backend _r13Backend;
  final Map<String, List<Map<String, dynamic>>> stepsById = {};
  final Map<String, Map<String, dynamic>> summariesById = {};
  final List<Map<String, dynamic>> handleCalls = [];
  Completer<Map<String, dynamic>>? holdTrajectory;
  Completer<Map<String, dynamic>>? holdHandle;
  Completer<Map<String, dynamic>>? holdSend;
  int sendCount = 0;
  bool failNextSendTimeout = false;

  ConversationState get state => conversationState;
  ConversationHistory get history => conversationHistory;
  MessageQueue get queue => messageQueue;
  ChatDrafts get drafts => chatDrafts;

  void restartServerForTest() {
    _r13Backend.serverState = 'running';
    startServer();
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 15),
  ]) async {
    final id = body['cascadeId']?.toString() ?? '';
    switch (method) {
      case 'GetAllCascadeTrajectories':
        return {'trajectorySummaries': summariesById};
      case 'GetCascadeTrajectory':
        return const {'status': 'CASCADE_RUN_STATUS_IDLE'};
      case 'GetCascadeTrajectorySteps':
        if (holdTrajectory != null) {
          final completer = holdTrajectory!;
          holdTrajectory = null;
          return completer.future;
        }
        return {'steps': stepsById[id] ?? const []};
      case 'GetCascadeTrajectoryGeneratorMetadata':
        return {
          'generatorMetadata': [
            'bad-entry',
            {'chatModel': 'not-a-map'},
            {
              'chatModel': {'usage': 'not-a-map'},
            },
            {
              'chatModel': {
                'usage': {
                  'inputTokens': 10,
                  'outputTokens': 5,
                  'messageId': 'm1',
                },
              },
              'stepIndices': 'not-a-list',
            },
            {
              'chatModel': {
                'usage': {
                  'inputTokens': 12,
                  'outputTokens': 6,
                  'messageId': 'm2',
                },
              },
              'stepIndices': [1, double.nan, null, '2'],
            },
          ],
        };
      case 'HandleCascadeUserInteraction':
        handleCalls.add(Map<String, dynamic>.of(body));
        if (holdHandle != null) {
          final completer = holdHandle!;
          holdHandle = null;
          return completer.future;
        }
        return const {};
      case 'SendUserCascadeMessage':
        sendCount++;
        if (holdSend != null) {
          final completer = holdSend!;
          holdSend = null;
          return completer.future;
        }
        if (failNextSendTimeout) {
          failNextSendTimeout = false;
          throw TimeoutException('deadline exceeded');
        }
        return {'stepIndex': 0};
      default:
        return const {};
    }
  }
}

Map<String, dynamic> _userStep(
  String text, {
  String? clientMessageId,
  List<Map<String, dynamic>> media = const [],
}) => {
  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'userInput': {
    'items': [
      {'text': text},
    ],
    'clientMessageId': ?clientMessageId,
    if (media.isNotEmpty) 'media': media,
  },
};

void main() {
  test('R1-2-1: malformed fields in ChatStep.fromJson do not throw', () {
    final rc = ChatStep.fromJson(0, {
      'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
      'runCommand': {'commandLine': 'echo ok', 'exitCode': 'bad'},
    });
    expect(rc.exitCode, isNull);

    final rcNumStr = ChatStep.fromJson(0, {
      'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
      'runCommand': {'commandLine': 'echo ok', 'exitCode': '7'},
    });
    expect(rcNumStr.exitCode, 7);

    final vf = ChatStep.fromJson(1, {
      'type': 'CORTEX_STEP_TYPE_VIEW_FILE',
      'viewFile': {
        'absolutePathUri': 'file:///tmp/a.dart',
        'startLine': double.nan,
        'endLine': 'nope',
      },
    });
    expect(vf.subtitle, isEmpty);

    final ca = ChatStep.fromJson(2, {
      'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
      'codeAction': {
        'actionSpec': {
          'command': {
            'codeContext': 'bad',
            'replacementChunks': 'not-a-list',
          },
          'createFile': 123,
          'deleteFile': false,
          'sed': [],
        },
        'actionResult': {
          'edit': {
            'diff': {
              'unifiedDiff': {'lines': 'not-a-list'},
            },
          },
        },
        'diffStats': {'linesAdded': '3', 'linesRemoved': double.infinity},
      },
    });
    expect(ca.kind, ChatStepKind.codeAction);
    expect(ca.subtitle, '+3 -0');

    final pr = ChatStep.fromJson(3, {
      'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
      'plannerResponse': {
        'response': 'hi',
        'thinkingDuration': {'seconds': '2', 'nanos': 'bad'},
      },
    });
    expect(pr.thinkingDuration, const Duration(seconds: 2));
  });

  test('R1-2-1: malformed generatorMetadata fields do not throw', () async {
    final backend = _R13Backend();
    final ctrl = _R13Controller(backend: backend);
    ctrl.stepsById['a'] = [
      {'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE', 'plannerResponse': {}},
    ];
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.selectConversation('a');
    await pumpUntil(() => ctrl.state.stepTokenUsage.containsKey(1));

    expect(ctrl.state.stepTokenUsage.containsKey(1), isTrue);
    expect(ctrl.state.stepTokenUsage.containsKey(2), isTrue);

    backend.enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'agent_state',
          'payload': {
            'update': {
              'conversationId': 'a',
              'mainTrajectoryUpdate': {'generatorMetadatasUpdate': 'invalid'},
              'trajectoryFileDiffsUpdate': 42,
            },
          },
        },
      ),
    );
    await pumpUntil(() => ctrl.activeCascadeId == 'a');
  });

  test('R1-2-1 & R1-2-11: queue history isolates bad step and skips mismatched clientMessageId', () async {
    final backend = _R13Backend();
    final ctrl = _R13Controller(backend: backend)..failNextSendTimeout = true;
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.selectConversation('a');
    backend.emitRunUpdate('a', {
      'status': 'CASCADE_RUN_STATUS_IDLE',
      'fullyIdle': true,
    });
    await pumpUntil(() => ctrl.activeRunStatus == 'CASCADE_RUN_STATUS_IDLE');

    await ctrl.sendMessage(
      'hello',
      attachments: const [
        PendingAttachment(
          name: 'img.png',
          mimeType: '  IMAGE/PNG ',
          base64Data: 'YQ==',
        ),
      ],
    );
    await pumpUntil(
      () =>
          ctrl.queuedMessages.length == 1 &&
          ctrl.queuedMessages.single.error != null,
    );

    final brokenNonUserStep = <String, dynamic>{
      'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
      'runCommand': {'commandLine': _ThrowingToString()},
    };
    final actualStep = _userStep(
      'hello',
      media: const [
        {'mimeType': 'image/png  ', 'inlineData': 'YQ=='},
      ],
    );
    ctrl.stepsById['a'] = [brokenNonUserStep, actualStep];

    ctrl.retryQueuedMessage(ctrl.queuedMessages.single);
    await pumpUntil(() => ctrl.queuedMessages.isEmpty);
    expect(ctrl.sendCount, 1);

    // Explicitly verify mismatched clientMessageId is excluded from both
    // _matchesStep (with matching media) and ambiguity checks (without media).
    final otherClientStepWithMedia = _userStep(
      'hello',
      clientMessageId: 'other-client-id',
      media: const [
        {'mimeType': '  IMAGE/PNG', 'inlineData': 'YQ=='},
      ],
    );
    final otherClientStepNoMedia = _userStep(
      'hello',
      clientMessageId: 'other-client-id-no-media',
    );
    final matchingCidStep = _userStep(
      'hello',
      clientMessageId: 'cid-expected',
      media: const [
        {'mimeType': '  IMAGE/PNG', 'inlineData': 'YQ=='},
      ],
    );
    ctrl.stepsById['a'] = [
      brokenNonUserStep,
      otherClientStepWithMedia,
      otherClientStepNoMedia,
      matchingCidStep,
    ];
    final landed = await ctrl.queue.reconcileSendForTest(
      'a',
      PendingTurn(
        text: 'hello',
        attachments: const [
          (mimeType: 'image/png', data: 'YQ==', uri: ''),
        ],
        baselineMatchingUserInputs: 0,
        baselineSummaryStepCount: 0,
        createdAgentStateEpoch: 0,
        clientMessageId: 'cid-expected',
      ),
      () => true,
    );
    expect(landed, isTrue);
  });

  test('R1-2-2: stale pending interaction token is rejected before RPC and in catch', () async {
    final backend = _R13Backend();
    final ctrl = _R13Controller(backend: backend);
    ctrl.stepsById['a'] = [
      {
        'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'runCommand': {'commandLine': 'ls'},
        },
      },
    ];
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.selectConversation('a');

    // Part A: token invalidated while _resolveTrajectoryId is awaiting.
    final holdTid = Completer<Map<String, dynamic>>();
    ctrl.holdTrajectory = holdTid;
    final staleBeforeRpc = ctrl.respondToInteraction(
      cascadeId: 'a',
      stepIndex: 0,
      interactionPayload: {
        'runCommand': {'confirm': true},
      },
    );
    expect(ctrl.state.isInteractionPending('a', 0), isTrue);
    expect(ctrl.state.isPendingInteractionCurrent('a', 0, 1), isTrue);
    ctrl.state.clearInteractionsFor('a');
    expect(ctrl.state.isPendingInteractionCurrent('a', 0, 1), isFalse);
    holdTid.complete({'trajectoryId': 'traj-1', 'steps': ctrl.stepsById['a']});
    await staleBeforeRpc;
    expect(ctrl.handleCalls, isEmpty);

    // Part B: token invalidated while HandleCascadeUserInteraction is in flight and throws.
    final holdHandle = Completer<Map<String, dynamic>>();
    ctrl.holdHandle = holdHandle;
    final staleInCatch = ctrl.respondToInteraction(
      cascadeId: 'a',
      stepIndex: 0,
      interactionPayload: {
        'runCommand': {'confirm': true},
      },
    );
    await pumpUntil(() => ctrl.handleCalls.length == 1);
    ctrl.state.clearInteractionsFor('a');
    ctrl.clearError();
    holdHandle.completeError(StateError('stale error'));
    await staleInCatch;
    expect(ctrl.lastError, isNull);
  });

  test('R1-2-2: mergeTrajectoryHistory strips WAITING when resolveIncomingStep returns null', () async {
    final backend = _R13Backend();
    final ctrl = _R13Controller(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.selectConversation('a');

    final reqA = {
      'runCommand': {'commandLine': 'echo a'},
    };
    final reqKey = interactionRequestKey(reqA)!;
    final track = ctrl.state.ensureInteractionTrack('a', 2);
    track.retireRequestKey(reqKey);

    final rawWaiting = {
      'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
      'status': 'CORTEX_STEP_STATUS_WAITING',
      'requestedInteraction': reqA,
    };
    ctrl.history.mergeTrajectoryHistory(
      ctrl.state.activeStepsByIndex,
      [
        {'type': 'CORTEX_STEP_TYPE_USER_INPUT', 'userInput': {}},
        {'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE', 'plannerResponse': {}},
        rawWaiting,
      ],
      cascadeId: 'a',
    );
    final step2 = ctrl.state.activeStepsByIndex[2];
    expect(step2, isNotNull);
    expect(step2!.waitingForInteraction, isFalse);
    expect(step2.requestedInteraction, isNull);
  });

  test('R1-2-3: submitAskQuestion uses askQuestionDecision and fallback detects askQuestion', () async {
    final backend = _R13Backend();
    final ctrl = _R13Controller(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.selectConversation('a');

    await ctrl.submitAskQuestion(
      0,
      const [
        {'id': 'q1', 'answer': 'yes'},
      ],
      cancelled: true,
      cascadeId: 'a',
    );
    expect(ctrl.handleCalls, hasLength(1));
    final interaction = ctrl.handleCalls.single['interaction'] as Map<String, dynamic>;
    expect(
      interaction['askQuestion'],
      askQuestionDecision(
        const [
          {'id': 'q1', 'answer': 'yes'},
        ],
        cancelled: true,
      )['askQuestion'],
    );

    final fromRawField = ChatStep.fromJson(1, {
      'type': 'CORTEX_STEP_TYPE_OTHER',
      'askQuestion': {'questions': []},
    });
    expect(isAskQuestionInteraction(fromRawField), isTrue);

    final fromToolCall = ChatStep.fromJson(2, {
      'type': 'CORTEX_STEP_TYPE_OTHER',
      'metadata': {
        'toolCall': {'name': 'ask_question'},
      },
    });
    expect(isAskQuestionInteraction(fromToolCall), isTrue);
  });

  test('R1-2-6: CANCELING isRunning and retryQueuedMessage handles stopped/unready queue', () async {
    expect(
      const ConversationSummary(
        cascadeId: 'c1',
        trajectoryId: 't1',
        title: 'Canceling',
        status: 'CASCADE_RUN_STATUS_CANCELING',
      ).isRunning,
      isTrue,
    );

    final backend = _R13Backend();
    final ctrl = _R13Controller(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.selectConversation('a');
    backend.emitRunUpdate('a', {
      'status': 'CASCADE_RUN_STATUS_IDLE',
      'fullyIdle': true,
    });
    await pumpUntil(() => ctrl.activeRunStatus == 'CASCADE_RUN_STATUS_IDLE');

    final sendHold = Completer<Map<String, dynamic>>();
    ctrl.holdSend = sendHold;
    final sending = ctrl.sendMessage('queued');
    await pumpUntil(() => ctrl.sendCount == 1);

    // Stopping server while send is in flight cancels send and leaves queue.ready=false.
    ctrl.stopServer();
    sendHold.completeError(StateError('Server stopped'));
    await sending;
    await pumpUntil(() => ctrl.queuedMessages.length == 1);
    final msg = ctrl.queuedMessages.single;
    expect(msg.error, isNotNull);

    // While server is still stopped, retryQueuedMessage must keep error intact.
    ctrl.retryQueuedMessage(msg);
    expect(msg.error, isNotNull);
    expect(ctrl.sendCount, 1);

    // After server restarts with queue.ready=false, idle state, and no pendingTurns, retry sends.
    ctrl.restartServerForTest();
    await pumpUntil(() => ctrl.serverStatus.isRunning);
    expect(ctrl.queue.messageQueues['a']!.ready, isFalse);
    ctrl.retryQueuedMessage(msg);
    await pumpUntil(() => ctrl.queuedMessages.isEmpty && ctrl.sendCount == 2);
  });

  test('R1-2-7: hidden conversation stays hidden unless explicitly unhidden', () async {
    final backend = _R13Backend();
    final ctrl = _R13Controller(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    ctrl.state.hiddenConversationIds.add('h1');
    backend.emitSummaries({
      'h1': {'summary': 'Partial update', 'stepCount': 3},
    });
    await pumpUntil(() => ctrl.state.streamedSummaries.containsKey('h1'));
    expect(ctrl.state.hiddenConversationIds.contains('h1'), isTrue);

    backend.emitSummaries({
      'h1': {
        'summary': 'Unarchived',
        'annotations': {'archived': false},
      },
    });
    await pumpUntil(() => !ctrl.state.hiddenConversationIds.contains('h1'));

    ctrl.state.hiddenConversationIds.add('h2');
    backend.emitSummaries({
      'h2': {
        'summary': 'Still unspecified',
        'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_UNSPECIFIED',
      },
    });
    await pumpUntil(() => ctrl.state.streamedSummaries.containsKey('h2'));
    expect(ctrl.state.hiddenConversationIds.contains('h2'), isTrue);

    backend.emitSummaries({
      'h2': {
        'summary': 'Now cascade',
        'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_CASCADE',
      },
    });
    await pumpUntil(() => !ctrl.state.hiddenConversationIds.contains('h2'));
  });

  test('R1-2-8: writeToFile populates codeOrOutput from codeContent or content', () {
    final withCodeContent = ChatStep.fromJson(0, {
      'type': 'CORTEX_STEP_TYPE_WRITE_TO_FILE',
      'writeToFile': {
        'targetFileUri': 'file:///tmp/a.dart',
        'fileCreated': true,
        'codeContent': 'void main() {}',
        'content': 'fallback',
      },
    });
    expect(withCodeContent.codeOrOutput, 'void main() {}');

    final withContent = ChatStep.fromJson(1, {
      'type': 'CORTEX_STEP_TYPE_WRITE_TO_FILE',
      'writeToFile': {
        'targetFileUri': 'file:///tmp/b.dart',
        'codeContent': '',
        'content': 'hello world',
      },
    });
    expect(withContent.codeOrOutput, 'hello world');
  });

  test('R1-2-15: moveDraft deduplicates attachments with mergeUniqueAttachments', () {
    final backend = _R13Backend();
    final ctrl = _R13Controller(backend: backend);
    addTearDown(ctrl.dispose);

    const a1 = PendingAttachment(
      name: 'a.txt',
      mimeType: 'text/plain',
      base64Data: 'YQ==',
      filePath: '/tmp/dir/../a.txt',
    );
    const a2 = PendingAttachment(
      name: 'a-copy.txt',
      mimeType: 'text/plain',
      base64Data: '',
      filePath: '/tmp/a.txt',
    );
    const b1 = PendingAttachment(
      name: 'b.txt',
      mimeType: 'text/plain',
      base64Data: 'Yg==',
    );

    final fromKey = ctrl.drafts.draftKey(null);
    final toKey = ctrl.drafts.draftKey('conv-1');
    ctrl.drafts.writeDraftAttachments(toKey, const [a1]);
    ctrl.drafts.writeDraftAttachments(fromKey, const [a2, b1]);
    ctrl.drafts.moveDraft(fromKey, toKey);

    expect(ctrl.drafts.draftAttachments[toKey], hasLength(2));
    expect(
      ctrl.drafts.draftAttachments[toKey]!.map((a) => a.name),
      ['a.txt', 'b.txt'],
    );
  });

  test('R1-2-18: ModelOption parses string quota remainingFraction safely', () {
    final parsed = ModelOption.fromJson({
      'modelId': 'm1',
      'quotaInfo': {'remainingFraction': ' 0.42 '},
    });
    expect(parsed.quotaRemainingFraction, closeTo(0.42, 1e-9));

    final invalid = ModelOption.fromJson({
      'modelId': 'm2',
      'quotaInfo': {'remainingFraction': 'NaN'},
    });
    expect(invalid.quotaRemainingFraction, isNull);

    final garbage = ModelOption.fromJson({
      'modelId': 'm3',
      'quotaInfo': {'remainingFraction': 'not-a-number'},
    });
    expect(garbage.quotaRemainingFraction, isNull);

    final omitted = ModelOption.fromJson({
      'modelId': 'm4',
      'quotaInfo': <String, dynamic>{},
    });
    expect(omitted.quotaRemainingFraction, isNull);

    final activeWindow = ModelOption.fromJson({
      'modelId': 'm5',
      'quotaInfo': {'resetTime': '2026-12-27T00:00:00Z'},
    }, now: DateTime.utc(2026, 12, 26, 0, 0));
    expect(activeWindow.quotaRemainingFraction, 0.0);
  });
}

class _ThrowingToString {
  @override
  String toString() => throw StateError('boom in toString');
}
