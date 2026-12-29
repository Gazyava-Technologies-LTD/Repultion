import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _QueueHistoryTestController extends HermeticTestController {
  _QueueHistoryTestController({
    required super.backend,
    this.rpcHandler,
  });

  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )?
  rpcHandler;

  final List<({String method, Map<String, dynamic> body})> calls = [];

  String draftFor(String? cid) =>
      chatDrafts.draftTexts[chatDrafts.draftKey(cid)] ?? '';

  void setRunState(String cid, {required String status, required bool idle}) {
    conversationState.setRunState(cid, (status: status, idle: idle));
    messageQueue.updateQueueReadiness(cid, ready: idle);
  }

  void seedActiveLiveState() {
    conversationState.activeBackgroundTasksRaw = const [
      BackgroundTaskItem(
        id: 'bg-1',
        label: 'watch',
        command: 'npm run watch',
        stepIndex: 2,
        isRunning: true,
      ),
    ];
    conversationState.activeHasLiveBackgroundTasksUpdate = true;
    conversationState.activeOpenElsewhere = true;
    conversationState.activeContextUsage = const ContextUsage(
      estimatedTokensUsed: 4200,
      maxContextTokens: 100000,
    );
    conversationState.activeExecutionStatus = 'Running tool';
  }

  bool get failedLoadHasActive =>
      activeCascadeId != null &&
      conversationState.failedHistoryLoads.contains(activeCascadeId);

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    final copy = Map<String, dynamic>.from(body);
    calls.add((method: method, body: copy));
    if (rpcHandler != null) return rpcHandler!(method, copy);
    return const {};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PR #23 queue, history & notification fixes (items 14-19)', () {
    test(
      '14. failed Send Now after IDLE arrives does not wedge queue head A',
      () async {
        final sendBCompleter = Completer<Map<String, dynamic>>();
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _QueueHistoryTestController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {'authResult': {'hasValidAuth': true}};
            }
            if (method == 'GetCascadeModelConfigData') {
              return {
                'clientModelConfigs': [
                  {
                    'label': 'Gemini 4 Neon',
                    'modelId': 'MODEL_NEON',
                    'modelOrAlias': {'model': 'MODEL_NEON'},
                    'isRecommended': true,
                  },
                ],
              };
            }
            if (method == 'SendUserCascadeMessage') {
              final items = body['items'] as List<dynamic>? ?? const [];
              final text = items.isNotEmpty
                  ? (items.first as Map)['text']?.toString() ?? ''
                  : '';
              if (text == 'B') return sendBCompleter.future;
              return {};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.refreshModels();
        await ctrl.selectConversation('conv-q');
        ctrl.setRunState(
          'conv-q',
          status: 'CASCADE_RUN_STATUS_RUNNING',
          idle: false,
        );

        // Queue A and B while generating.
        await ctrl.sendMessage('A');
        await ctrl.sendMessage('B');
        expect(ctrl.queuedMessages.map((m) => m.text), ['A', 'B']);

        // Send B immediately; while B is in flight, server transitions to IDLE.
        final msgB = ctrl.queuedMessages[1];
        ctrl.calls.clear();
        final sendBFut = ctrl.sendQueuedMessageNow(msgB);
        ctrl.setRunState(
          'conv-q',
          status: 'CASCADE_RUN_STATUS_IDLE',
          idle: true,
        );

        // Server rejects B.
        sendBCompleter.completeError(Exception('server rejected B'));
        await sendBFut;
        await Future<void>.delayed(const Duration(milliseconds: 20));

        // A must have been dispatched ONCE and B remains with its error.
        final sentTexts = ctrl.calls
            .where((c) => c.method == 'SendUserCascadeMessage')
            .map(
              (c) => ((c.body['items'] as List).first as Map)['text']
                  .toString(),
            )
            .toList();
        expect(sentTexts, ['B', 'A']);
        expect(ctrl.queuedMessages.length, 1);
        expect(ctrl.queuedMessages.first.text, 'B');
        expect(ctrl.queuedMessages.first.error, contains('rejected B'));
      },
    );

    test(
      '15. Best of N failure preserves prompt in new chat and does not clobber newer draft in existing chat',
      () async {
        final battleGate = Completer<Map<String, dynamic>>();
        var failImmediately = true;
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _QueueHistoryTestController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {'authResult': {'hasValidAuth': true}};
            }
            if (method == 'GetCascadeModelConfigData') {
              return {
                'clientModelConfigs': [
                  {
                    'label': 'Model A',
                    'modelId': 'MODEL_A',
                    'modelOrAlias': {'model': 'MODEL_A'},
                    'isRecommended': true,
                  },
                  {
                    'label': 'Model B',
                    'modelId': 'MODEL_B',
                    'modelOrAlias': {'model': 'MODEL_B'},
                  },
                ],
              };
            }
            if (method == 'StartCascade') {
              return {'cascadeId': 'new-bon-cid'};
            }
            if (method == 'StartBattleMode') {
              if (failImmediately) {
                throw Exception('battle unavailable');
              }
              return battleGate.future;
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.refreshModels();

        // Case A: new chat -> StartBattleMode fails -> prompt restored into draft.
        ctrl.setBestOfNEnabled(true);
        for (final m in ctrl.models) {
          if (!ctrl.activeBestOfNModels.any((x) => x.id == m.id)) {
            ctrl.toggleBestOfNModel(m);
          }
        }
        await ctrl.sendMessage('first new prompt');
        expect(ctrl.activeCascadeId, 'new-bon-cid');
        expect(ctrl.draftFor('new-bon-cid'), 'first new prompt');

        // Case B: existing chat where user types "second" while StartBattleMode is in flight.
        failImmediately = false;
        ctrl.setBestOfNEnabled(true);
        for (final m in ctrl.models) {
          if (!ctrl.activeBestOfNModels.any((x) => x.id == m.id)) {
            ctrl.toggleBestOfNModel(m);
          }
        }
        ctrl.setDraftText('new-bon-cid', '');
        final sendFut = ctrl.sendMessage('first');
        ctrl.setDraftText('new-bon-cid', 'second');
        battleGate.completeError(Exception('battle timeout'));
        await sendFut;

        // "second" MUST stay untouched; "first" saved in queue with error for retry!
        expect(ctrl.draftFor('new-bon-cid'), 'second');
        expect(ctrl.queuedMessages, hasLength(1));
        expect(ctrl.queuedMessages.first.text, 'first');
        expect(
          ctrl.queuedMessages.first.error,
          contains('battle timeout'),
        );
      },
    );

    test(
      '16 & 17. failed LoadTrajectory preserves cached steps and re-clicking active chat preserves live state',
      () async {
        var failLoadTrajectory = false;
        var returnEmptySteps = false;
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _QueueHistoryTestController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {'authResult': {'hasValidAuth': true}};
            }
            if (method == 'GetCascadeTrajectorySteps') {
              if (body['cascadeId'] == 'conv-a') {
                if (returnEmptySteps) return {'steps': []};
                return {
                  'steps': [
                    {
                      'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                      'userInput': {'userResponse': 'Q1'},
                    },
                    {
                      'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'plannerResponse': {'response': 'Cached answer'},
                    },
                  ],
                };
              }
              return {
                'steps': [
                  {
                    'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                    'userInput': {'userResponse': 'Other'},
                  },
                ],
              };
            }
            if (method == 'LoadTrajectory' && failLoadTrajectory) {
              throw Exception('LoadTrajectory RPC failed');
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        // Open A, verify steps, seed live state (background task, context, openElsewhere, status).
        await ctrl.selectConversation('conv-a');
        expect(ctrl.activeSteps, hasLength(2));
        ctrl.seedActiveLiveState();

        // Item 17: Re-clicking active chat A preserves background tasks, context usage, openElsewhere, status.
        await ctrl.selectConversation('conv-a');
        expect(ctrl.activeBackgroundTasks, hasLength(1));
        expect(ctrl.activeOpenElsewhere, isTrue);
        expect(ctrl.activeContextUsage?.estimatedTokensUsed, 4200);
        expect(ctrl.activeExecutionStatus, 'Running tool');

        // Item 16: Switch A -> B -> A when GetCascadeTrajectorySteps is empty and LoadTrajectory throws.
        await ctrl.selectConversation('conv-b');
        returnEmptySteps = true;
        failLoadTrajectory = true;
        await ctrl.selectConversation('conv-a');

        // Cached steps must remain intact and failedHistoryLoads must record the failure.
        expect(ctrl.activeSteps, hasLength(2));
        expect(ctrl.failedLoadHasActive, isTrue);
      },
    );

    testWidgets(
      '18 & 19. waiting notification fires when summaries_local arrives before agent_state, and Cancel -> CANCELING -> IDLE suppresses Agent finished',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        const channel = MethodChannel('agy_client/tray');
        final trayCalls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            trayCalls.add(call);
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          );
          debugDefaultTargetPlatformOverride = null;
        });

        var rejectCancel = false;
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(
            autoStartServer: false,
            notifyPermissionPrompt: true,
            notifyTaskComplete: true,
          ),
        );
        final ctrl = _QueueHistoryTestController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {'authResult': {'hasValidAuth': true}};
            }
            if (method == 'CancelCascadeInvocation' && rejectCancel) {
              throw Exception('cancel denied');
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-n');

        // Seed summaries_local so subsequent updates are treated as live.
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'summaries_local',
              'payload': {'updates': <String, dynamic>{}},
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        trayCalls.clear();

        // Item 18: summaries_local arrives FIRST for active chat, THEN agent_state arrives.
        final waitingStepRaw = {
          'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
          'status': 'CORTEX_STEP_STATUS_WAITING',
          'runCommand': {'commandLine': 'git status'},
          'requestedInteraction': {'runCommand': {}},
        };
        backend.enqueueEvent(
          CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'summaries_local',
              'payload': {
                'updates': {
                  'conv-n': {
                    'summary': 'Notify chat',
                    'status': 'CASCADE_RUN_STATUS_WAITING',
                    'notFullyIdle': true,
                    'stepCount': 2,
                    'waitingSteps': [
                      {'stepIndex': 1, 'step': waitingStepRaw},
                    ],
                  },
                },
              },
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        // Active chat skipped in summaries_local and did NOT burn dedupe key.
        expect(
          trayCalls.where((c) => c.method == 'showNotification'),
          isEmpty,
        );

        backend.enqueueEvent(
          CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'conversationId': 'conv-n',
                  'status': 'CASCADE_RUN_STATUS_WAITING',
                  'mainTrajectoryUpdate': {
                    'stepsUpdate': {
                      'steps': [waitingStepRaw],
                      'indices': [1],
                    },
                  },
                },
              },
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        final permNotifs = trayCalls
            .where((c) => c.method == 'showNotification')
            .toList();
        expect(permNotifs, hasLength(1));

        // Item 19: unfocused window + Cancel -> CANCELING -> IDLE must NOT fire "Agent finished".
        ctrl.setWindowFocused(false);
        trayCalls.clear();
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'conversationId': 'conv-n',
                  'status': 'CASCADE_RUN_STATUS_RUNNING',
                  'fullyIdle': false,
                },
              },
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await ctrl.cancelActiveCascade();
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'conversationId': 'conv-n',
                  'status': 'CASCADE_RUN_STATUS_CANCELING',
                  'fullyIdle': false,
                },
              },
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'conversationId': 'conv-n',
                  'status': 'CASCADE_RUN_STATUS_IDLE',
                  'fullyIdle': true,
                },
              },
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          trayCalls.where((c) => c.method == 'showNotification'),
          isEmpty,
        );

        // Rejected Cancel RPC followed by IDLE MUST still fire "Agent finished".
        trayCalls.clear();
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'conversationId': 'conv-n',
                  'status': 'CASCADE_RUN_STATUS_RUNNING',
                  'fullyIdle': false,
                },
              },
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        rejectCancel = true;
        await ctrl.cancelActiveCascade();
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'conversationId': 'conv-n',
                  'status': 'CASCADE_RUN_STATUS_IDLE',
                  'fullyIdle': true,
                },
              },
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          trayCalls.where((c) => c.method == 'showNotification'),
          hasLength(1),
        );
      },
    );
  });
}
