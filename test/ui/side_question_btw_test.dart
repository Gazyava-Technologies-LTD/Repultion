import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/chat/queue.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/chat/attachments.dart';
import 'package:agy_client/ui/pages/chat/composer.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _BtwTestController extends HermeticTestController {
  _BtwTestController({required super.backend, required this.rpcHandler});

  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
    String service,
    Duration timeout,
  )
  rpcHandler;

  final List<({String method, Map<String, dynamic> body})> rpcCalls = [];

  void markIdle(String cascadeId) {
    conversationState.setRunState(cascadeId, (
      status: 'CASCADE_RUN_STATUS_IDLE',
      idle: true,
    ));
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    rpcCalls.add((method: method, body: Map<String, dynamic>.from(body)));
    return rpcHandler(method, body, service, timeout);
  }
}

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

void main() {
  group('/btw side question parent context inheritance', () {
    test(
      'askSideQuestion forks active conversation via parentConversationId and baseTrajectoryIdentifier.forkFrom',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _BtwTestController(
          backend: backend,
          rpcHandler: (method, body, _, _) async {
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'parent-1': {
                    'summary': 'Main Task',
                    'stepCount': 2,
                    'workspaces': [
                      {'workspaceFolderAbsoluteUri': 'file:///d:/repo'},
                    ],
                  },
                },
              };
            }
            if (method == 'GetCascadeTrajectorySteps') {
              if (body['cascadeId'] == 'parent-1') {
                return {
                  'steps': [
                    {
                      'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'userInput': {
                        'items': [
                          {'text': 'Build project'},
                        ],
                      },
                    },
                    {
                      'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'plannerResponse': {'response': 'All done.'},
                    },
                  ],
                };
              }
              return {'steps': const []};
            }
            if (method == 'StartCascade') {
              return {'cascadeId': 'sq-child-1'};
            }
            return const {};
          },
        );
        try {
          await ctrl.initialize();
          await ctrl.refreshConversations();
          await ctrl.selectConversation('parent-1');
          final ok = await ctrl.askSideQuestion('is that everything?');
          expect(ok, isTrue);

          final startCall = ctrl.rpcCalls
              .where((c) => c.method == 'StartCascade')
              .single;
          expect(
            startCall.body['trajectoryType'],
            'CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION',
          );
          expect(startCall.body['parentConversationId'], 'parent-1');
          expect(startCall.body['workspaceUris'], ['file:///d:/repo']);
          expect(startCall.body['baseTrajectoryIdentifier'], {
            'forkFrom': {
              'cascadeId': 'parent-1',
              'stepIndex': 1,
              'referenceType': 'CORTEX_TRAJECTORY_REFERENCE_TYPE_FORK',
            },
          });
        } finally {
          ctrl.dispose();
        }
      },
    );

    test(
      'buildUserMessageItems serializes /btw links as ConversationScopeItem and ChatStep.fromJson round-trips them',
      () {
        const raw =
            '@[Is That Everything](conversation://sq-1) continue please';
        final items = MessageQueue.buildUserMessageItems(raw);
        expect(items, [
          {
            'item': {
              'conversation': {
                'id': 'sq-1',
                'title': 'Is That Everything',
              },
            },
          },
          {'text': ' continue please'},
        ]);

        final parsed = ChatStep.fromJson(0, {
          'type': 'CORTEX_STEP_TYPE_USER_INPUT',
          'status': 'CORTEX_STEP_STATUS_DONE',
          'userInput': {'items': items},
        });
        expect(parsed.text, raw);
      },
    );
  });

  group('Antigravity 1:1 /btw mention chip & Started from banner', () {
    testWidgets(
      'ComposerTextEditingController renders 1:1 inline pill chip with snippet and keeps cursor/backspace 1:1',
      (tester) async {
        final controller = ComposerTextEditingController(
          resolveCommandIcon: (_) => null,
          resolveConversationChip: (cid, fallback) => (
            title: 'Is That Everything',
            snippet: 'Да, из безопасного и глоб…',
          ),
        );
        addTearDown(controller.dispose);

        controller.setSerializedText(
          '@[это всё?](conversation://sq-1) next step',
        );
        expect(controller.text, '$kConversationMentionPlaceholder next step');
        expect(
          controller.serializedText,
          '@[это всё?](conversation://sq-1) next step',
        );

        await tester.pumpWidget(
          _wrap(
            Padding(
              padding: const EdgeInsets.all(16),
              child: TextField(controller: controller),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(InlineSideQuestionMentionChip), findsOneWidget);
        expect(
          find.textContaining('Is That Everything', findRichText: true),
          findsOneWidget,
        );
        expect(
          find.textContaining('Да, из безопасного и глоб…', findRichText: true),
          findsOneWidget,
        );

        final editable = tester.state<EditableTextState>(
          find.byType(EditableText),
        );
        final span = controller.buildTextSpan(
          context: editable.context,
          style: const TextStyle(fontSize: 14),
          withComposing: false,
        );
        expect(span.toPlainText().length, controller.text.length);

        // Deleting the single placeholder removes the whole mention cleanly.
        controller.value = const TextEditingValue(
          text: ' next step',
          selection: TextSelection.collapsed(offset: 0),
        );
        expect(controller.mentions, isEmpty);
        expect(controller.serializedText, ' next step');
      },
    );

    testWidgets(
      'SplitChatPane collapses inherited fork steps behind Started from banner and toggles Show/Hide',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _BtwTestController(
          backend: backend,
          rpcHandler: (method, body, _, _) async {
            if (method == 'GetCascadeTrajectorySteps') {
              return {
                'steps': [
                  {
                    'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'metadata': {
                      'sourceTrajectoryStepInfo': {'cascadeId': 'parent-1'},
                    },
                    'userInput': {
                      'items': [
                        {'text': 'Original parent task prompt'},
                      ],
                    },
                  },
                  {
                    'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'metadata': {
                      'sourceTrajectoryStepInfo': {'cascadeId': 'parent-1'},
                    },
                    'plannerResponse': {'response': 'Parent response body'},
                  },
                  {
                    'type': 'CORTEX_STEP_TYPE_EPHEMERAL_MESSAGE',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'ephemeralMessage': {
                      'content': 'This is a side question from the user.',
                      'metadata': {'side_question_boundary': 'true'},
                    },
                  },
                  {
                    'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'userInput': {
                      'items': [
                        {'text': 'это всё?'},
                      ],
                    },
                  },
                  {
                    'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'plannerResponse': {'response': 'Да, всё готово.'},
                  },
                ],
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.openSplitConversation('sq-fork-1', isSideQuestion: true);

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 440,
              height: 600,
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.text('Started from "Original parent task prompt"'),
          findsOneWidget,
        );
        expect(find.text('Show'), findsOneWidget);
        expect(find.text('это всё?'), findsOneWidget);
        expect(find.text('Да, всё готово.'), findsOneWidget);
        expect(find.text('Parent response body'), findsNothing);

        // Expanding reveals the inherited parent steps.
        await tester.tap(find.text('Show'));
        await tester.pump();
        expect(find.text('Hide'), findsOneWidget);
        expect(find.text('Parent response body'), findsOneWidget);
      },
    );

    testWidgets(
      'ChatStepCard renders inserted /btw mention as clickable InlineSideQuestionMentionChip inside user bubble',
      (tester) async {
        String? openedId;
        await tester.pumpWidget(
          _wrap(
            ChatStepCard(
              step: const ChatStep(
                index: 0,
                kind: ChatStepKind.userInput,
                rawType: 'USER_INPUT',
                status: 'DONE',
                text: '@[Is That Everything](conversation://sq-9) please finish',
              ),
              showThinking: false,
              codeFontSize: 13,
              onOpenConversation: (id) => openedId = id,
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(InlineSideQuestionMentionChip), findsOneWidget);
        await tester.tap(find.byType(InlineSideQuestionMentionChip));
        expect(openedId, 'sq-9');
      },
    );

    test(
      'partitionSideQuestionSteps handles both boundary orders, missing boundary, and optimistic step',
      () {
        ChatStep mkUser(int idx, String text, {bool forked = false}) =>
            ChatStep.fromJson(idx, {
              'type': 'CORTEX_STEP_TYPE_USER_INPUT',
              'status': 'CORTEX_STEP_STATUS_DONE',
              if (forked)
                'metadata': {
                  'sourceTrajectoryStepInfo': {'cascadeId': 'parent-1'},
                },
              'userInput': {
                'items': [
                  {'text': text},
                ],
              },
            });
        ChatStep mkReply(int idx, String text, {bool forked = false}) =>
            ChatStep.fromJson(idx, {
              'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
              'status': 'CORTEX_STEP_STATUS_DONE',
              if (forked)
                'metadata': {
                  'sourceTrajectoryStepInfo': {'cascadeId': 'parent-1'},
                },
              'plannerResponse': {'response': text},
            });
        ChatStep mkBoundary(int idx) => ChatStep.fromJson(idx, {
          'type': 'CORTEX_STEP_TYPE_EPHEMERAL_MESSAGE',
          'status': 'CORTEX_STEP_STATUS_DONE',
          'ephemeralMessage': {
            'content': 'Side question boundary',
            'metadata': {'side_question_boundary': 'true'},
          },
        });

        // 1. Forked parent + boundary BEFORE question.
        final allBefore = [
          mkUser(0, 'Parent Q', forked: true),
          mkReply(1, 'Parent A', forked: true),
          mkBoundary(2),
          mkUser(3, 'Side Q'),
          mkReply(4, 'Side A'),
        ];
        final visBefore = allBefore.where((s) => !s.isInternalStep).toList();
        final p1 = partitionSideQuestionSteps(allBefore, visBefore);
        expect(p1.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p1.own.map((s) => s.index).toList(), [3, 4]);

        // 2. Forked parent + boundary AFTER question.
        final allAfter = [
          mkUser(0, 'Parent Q', forked: true),
          mkReply(1, 'Parent A', forked: true),
          mkUser(2, 'Side Q'),
          mkBoundary(3),
          mkReply(4, 'Side A'),
        ];
        final visAfter = allAfter.where((s) => !s.isInternalStep).toList();
        final p2 = partitionSideQuestionSteps(allAfter, visAfter);
        expect(p2.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p2.own.map((s) => s.index).toList(), [2, 4]);

        // 3. No fork metadata, boundary AFTER question.
        final noForkAfter = [
          mkUser(0, 'Parent Q'),
          mkReply(1, 'Parent A'),
          mkUser(2, 'Side Q'),
          mkBoundary(3),
          mkReply(4, 'Side A'),
        ];
        final visNoForkAfter =
            noForkAfter.where((s) => !s.isInternalStep).toList();
        final p3 = partitionSideQuestionSteps(noForkAfter, visNoForkAfter);
        expect(p3.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p3.own.map((s) => s.index).toList(), [2, 4]);

        // 4. No explicit boundary, fork metadata present.
        final noBoundary = [
          mkUser(0, 'Parent Q', forked: true),
          mkReply(1, 'Parent A', forked: true),
          mkUser(2, 'Side Q'),
          mkReply(3, 'Side A'),
        ];
        final p4 = partitionSideQuestionSteps(noBoundary, noBoundary);
        expect(p4.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p4.own.map((s) => s.index).toList(), [2, 3]);

        // 5. Optimistic step (index -1) is always in own, never inherited.
        final optimistic = mkUser(-1, 'тест');
        final whileGenerating = [
          mkUser(0, 'Parent Q', forked: true),
          mkReply(1, 'Parent A', forked: true),
          mkBoundary(2),
          optimistic,
        ];
        final visGen = whileGenerating.where((s) => !s.isInternalStep).toList();
        final p5 = partitionSideQuestionSteps(whileGenerating, visGen);
        expect(p5.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p5.own.map((s) => s.text).toList(), ['тест']);

        // 6. No fork metadata, boundary AFTER first question, then 2nd local (-1) and confirmed (5) question:
        //    First question (index 2) must stay in own history!
        final withLocalSecond = [
          mkUser(0, 'Parent Q'),
          mkReply(1, 'Parent A'),
          mkUser(2, 'Side Q1'),
          mkBoundary(3),
          mkReply(4, 'Side A1'),
          mkUser(-1, 'Side Q2 local'),
        ];
        final visLocal2 =
            withLocalSecond.where((s) => !s.isInternalStep).toList();
        final p6 = partitionSideQuestionSteps(withLocalSecond, visLocal2);
        expect(p6.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p6.own.map((s) => s.index).toList(), [2, 4, -1]);

        final withConfirmedSecond = [
          mkUser(0, 'Parent Q'),
          mkReply(1, 'Parent A'),
          mkUser(2, 'Side Q1'),
          mkBoundary(3),
          mkReply(4, 'Side A1'),
          mkUser(5, 'Side Q2'),
        ];
        final visConf2 =
            withConfirmedSecond.where((s) => !s.isInternalStep).toList();
        final p7 = partitionSideQuestionSteps(withConfirmedSecond, visConf2);
        expect(p7.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p7.own.map((s) => s.index).toList(), [2, 4, 5]);

        // 7. Empty fork (e.g. opened via Overview): [parent Q 0, parent A 1, boundary 2]
        //    must classify parent steps as inherited and own as empty.
        final emptyFork = [
          mkUser(0, 'Parent Q'),
          mkReply(1, 'Parent A'),
          mkBoundary(2),
        ];
        final visEmptyFork = emptyFork.where((s) => !s.isInternalStep).toList();
        final p8 = partitionSideQuestionSteps(emptyFork, visEmptyFork);
        expect(p8.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p8.own, isEmpty);

        // 8. Explicit forkStepCount overrides heuristics cleanly when no boundary exists.
        final p9 = partitionSideQuestionSteps(
          noBoundary.map((s) => ChatStep.fromJson(s.index, {
            ...s.raw,
            'metadata': <String, dynamic>{},
          })).toList(),
          noBoundary.map((s) => ChatStep.fromJson(s.index, {
            ...s.raw,
            'metadata': <String, dynamic>{},
          })).toList(),
          forkStepCount: 2,
        );
        expect(p9.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p9.own.map((s) => s.index).toList(), [2, 3]);

        // 9. Stale/oversized forkStepCount (parent longer than compacted fork)
        //    must NEVER swallow own side-question steps when explicit boundary exists.
        final p10 = partitionSideQuestionSteps(
          allBefore,
          visBefore,
          forkStepCount: 50,
        );
        expect(p10.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p10.own.map((s) => s.index).toList(), [3, 4]);

        // 10. Self-referencing or empty sourceTrajectoryStepInfo on own steps
        //     must NOT collapse own question/tool/reply into inherited history.
        final selfProvenanceSteps = [
          ChatStep.fromJson(0, {
            'type': 'CORTEX_STEP_TYPE_USER_INPUT',
            'status': 'CORTEX_STEP_STATUS_DONE',
            'metadata': {
              'sourceTrajectoryStepInfo': {
                'cascadeId': 'parent-1',
                'trajectoryId': 'traj-parent',
              },
            },
            'userInput': {'items': [{'text': 'Parent Q'}]},
          }),
          ChatStep.fromJson(1, {
            'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            'status': 'CORTEX_STEP_STATUS_DONE',
            'metadata': {
              'sourceTrajectoryStepInfo': {
                'cascadeId': 'parent-1',
                'trajectoryId': 'traj-parent',
              },
            },
            'plannerResponse': {'response': 'Parent A'},
          }),
          ChatStep.fromJson(2, {
            'type': 'CORTEX_STEP_TYPE_USER_INPUT',
            'status': 'CORTEX_STEP_STATUS_DONE',
            'metadata': {
              'sourceTrajectoryStepInfo': {
                'cascadeId': 'sq-1',
                'trajectoryId': 'traj-sq-1',
              },
            },
            'userInput': {'items': [{'text': 'Own Q'}]},
          }),
          ChatStep.fromJson(3, {
            'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            'status': 'CORTEX_STEP_STATUS_DONE',
            'metadata': {
              'sourceTrajectoryStepInfo': <String, dynamic>{},
            },
            'plannerResponse': {'response': 'Own A'},
          }),
        ];
        final p11 = partitionSideQuestionSteps(
          selfProvenanceSteps,
          selfProvenanceSteps,
          currentCascadeId: 'sq-1',
          currentTrajectoryId: 'traj-sq-1',
        );
        expect(p11.inherited.map((s) => s.index).toList(), [0, 1]);
        expect(p11.own.map((s) => s.index).toList(), [2, 3]);
      },
    );

    testWidgets(
      'SplitChatPane shows Side Question: <parent title> header, inline Started from chip inside user bubble, and question visible without Show',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _BtwTestController(
          backend: backend,
          rpcHandler: (method, body, _, _) async {
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'parent-1': {'summary': 'Test Conversation', 'stepCount': 2},
                },
              };
            }
            if (method == 'GetCascadeTrajectorySteps') {
              // Simulate boundary arriving AFTER the side question userInput.
              return {
                'steps': [
                  {
                    'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'metadata': {
                      'sourceTrajectoryStepInfo': {'cascadeId': 'parent-1'},
                    },
                    'userInput': {
                      'items': [
                        {'text': 'Parent message snippet'},
                      ],
                    },
                  },
                  {
                    'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'metadata': {
                      'sourceTrajectoryStepInfo': {'cascadeId': 'parent-1'},
                    },
                    'plannerResponse': {'response': 'Parent hidden answer'},
                  },
                  {
                    'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'userInput': {
                      'items': [
                        {'text': 'тест'},
                      ],
                    },
                  },
                  {
                    'type': 'CORTEX_STEP_TYPE_EPHEMERAL_MESSAGE',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'ephemeralMessage': {
                      'content': 'Side question boundary',
                      'metadata': {'side_question_boundary': 'true'},
                    },
                  },
                  {
                    'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'plannerResponse': {'response': 'На связи.'},
                  },
                ],
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.refreshConversations();
        await ctrl.openSplitConversation('sq-after-1', isSideQuestion: true);

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 480,
              height: 600,
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
          ),
        );
        await tester.pump();

        // Header shows "Side Question: <parent title>".
        expect(find.text('Side Question: Test Conversation'), findsOneWidget);
        // No extra bottom "Insert to main conversation" text button.
        expect(find.text('Insert to main conversation'), findsNothing);
        // Question is visible immediately without pressing Show.
        expect(find.text('тест'), findsOneWidget);
        expect(find.text('На связи.'), findsOneWidget);
        expect(find.text('Parent hidden answer'), findsNothing);
        // Started from chip uses parent snippet and sits inside the user's ChatStepCard.
        final userCard = find.ancestor(
          of: find.text('тест'),
          matching: find.byType(ChatStepCard),
        );
        expect(
          find.descendant(
            of: userCard,
            matching: find.text('Started from "Parent message snippet"'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: userCard, matching: find.text('Show')),
          findsOneWidget,
        );

        // Tapping Show reveals only the inherited parent history.
        await tester.tap(find.text('Show'));
        await tester.pump();
        expect(find.text('Parent hidden answer'), findsOneWidget);
        expect(find.text('Hide'), findsOneWidget);
        // Inherited parent answer must NOT expose step_insert_to_main, only own reply does.
        expect(find.byKey(const ValueKey('step_insert_to_main')), findsOneWidget);

        // Tapping Hide collapses inherited history again.
        await tester.tap(find.text('Hide'));
        await tester.pump();
        expect(find.text('Parent hidden answer'), findsNothing);
        expect(find.text('тест'), findsOneWidget);
      },
    );

    testWidgets(
      'Side Question header preserves parent A across switch to B, stays neutral when parent unknown, and supports media-only reply insert',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _BtwTestController(
          backend: backend,
          rpcHandler: (method, body, _, _) async {
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'parent-A': {
                    'summary': 'Chat A',
                    'trajectoryId': 'traj-a',
                    'stepCount': 2,
                  },
                  'parent-B': {
                    'summary': 'Chat B',
                    'trajectoryId': 'traj-b',
                    'stepCount': 2,
                  },
                  // Hidden child summary with parentConversationId must still record its parent.
                  'sq-child-A': {
                    'summary': 'Child Q',
                    'trajectoryId': 'traj-sq-a',
                    'parentConversationId': 'parent-A',
                    'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION',
                    'stepCount': 4,
                  },
                },
              };
            }
            if (method == 'GetCascadeTrajectorySteps') {
              final cid = body['cascadeId']?.toString();
              if (cid == 'sq-child-A') {
                return {
                  'steps': [
                    {
                      'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'userInput': {
                        'items': [
                          {'text': 'Parent A prompt'},
                        ],
                      },
                    },
                    {
                      'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'plannerResponse': {'response': 'Parent A secret answer'},
                    },
                    {
                      'type': 'CORTEX_STEP_TYPE_EPHEMERAL_MESSAGE',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'ephemeralMessage': {
                        'content': 'Side question boundary',
                        'metadata': {'side_question_boundary': 'true'},
                      },
                    },
                    {
                      'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'userInput': {
                        'items': [
                          {'text': 'Show image'},
                        ],
                      },
                    },
                    // Own media-only reply (image, empty text).
                    {
                      'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'plannerResponse': {
                        'response': '',
                        'media': [
                          {
                            'mimeType': 'image/png',
                            'inlineData':
                                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
                          },
                        ],
                      },
                    },
                  ],
                };
              }
              return {'steps': const []};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.refreshConversations();

        // 1. Switch main active conversation to Chat B, then open sq-child-A:
        //    Header MUST still say "Side Question: Chat A", not Chat B.
        await ctrl.selectConversation('parent-B');
        await ctrl.openSplitConversation('sq-child-A', isSideQuestion: true);

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 480,
              height: 600,
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Side Question: Chat A'), findsOneWidget);

        // Own media-only reply shows step_insert_to_main and hides Copy response.
        expect(find.byKey(const ValueKey('step_insert_to_main')), findsOneWidget);
        expect(find.byTooltip('Copy response'), findsNothing);

        // Header insert must NOT record inherited parent answer under sq-child-A.
        await tester.tap(find.byKey(const ValueKey('split_header_insert_to_main')));
        await tester.pump();
        final chipInfo = ctrl.conversationChipInfo('sq-child-A');
        expect(chipInfo.snippet, isNot(contains('Parent A secret answer')));

        // 2. Side question with unknown parent stays neutral "Side Question" even when Chat B is active.
        await ctrl.openSplitConversation('sq-orphan', isSideQuestion: true);
        await tester.pump();
        expect(find.text('Side Question'), findsOneWidget);
        expect(find.text('Side Question: Chat B'), findsNothing);
      },
    );

    test(
      'askSideQuestion records actual forked step count when fork is shorter than parent',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _BtwTestController(
          backend: backend,
          rpcHandler: (method, body, _, _) async {
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'parent-long': {'summary': 'Long Parent', 'stepCount': 20},
                },
              };
            }
            if (method == 'GetCascadeTrajectorySteps') {
              if (body['cascadeId'] == 'parent-long') {
                return {
                  'steps': [
                    for (var i = 0; i < 20; i++)
                      i.isEven
                          ? {
                              'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                              'status': 'CORTEX_STEP_STATUS_DONE',
                              'userInput': {
                                'items': [
                                  {'text': 'Parent Q $i'},
                                ],
                              },
                            }
                          : {
                              'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                              'status': 'CORTEX_STEP_STATUS_DONE',
                              'plannerResponse': {'response': 'Parent A $i'},
                            },
                  ],
                };
              }
              if (body['cascadeId'] == 'sq-compact') {
                // Server compacted the 20-step parent into 3 initial forked steps.
                return {
                  'steps': [
                    {
                      'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'userInput': {
                        'items': [
                          {'text': 'Parent Q 18'},
                        ],
                      },
                    },
                    {
                      'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'plannerResponse': {'response': 'Parent A 19'},
                    },
                    {
                      'type': 'CORTEX_STEP_TYPE_EPHEMERAL_MESSAGE',
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'ephemeralMessage': {
                        'content':
                            'Above is the conversation history from the parent conversation; what follows is a side question (/btw).',
                        'metadata': {'side_question_boundary': 'true'},
                      },
                    },
                  ],
                };
              }
              return {'steps': const []};
            }
            if (method == 'StartCascade') {
              return {'cascadeId': 'sq-compact', 'trajectoryId': 'traj-sq-compact'};
            }
            return const {};
          },
        );
        try {
          await ctrl.initialize();
          await ctrl.refreshConversations();
          await ctrl.selectConversation('parent-long');
          final ok = await ctrl.askSideQuestion('can we improve ui?');
          expect(ok, isTrue);

          // Must record the forked trajectory's actual initial length (3),
          // not the parent's 20.
          expect(ctrl.sideQuestionForkStepCountFor('sq-compact'), 3);
        } finally {
          ctrl.dispose();
        }
      },
    );

    testWidgets(
      'askSideQuestion and SplitChatPane support media attachments (including image-only sends)',
      (tester) async {
        const tinyPng = PendingAttachment(
          name: 'shot.png',
          mimeType: 'image/png',
          base64Data:
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=',
        );
        final ctrl = _BtwTestController(
          backend: FakeNativeBackend(
            nativeLoaded: false,
            serverState: 'running',
            supportsEventWakeup: true,
            initialSettings: const ClientSettings(autoStartServer: false),
          ),
          rpcHandler: (method, body, _, _) async {
            if (method == 'StartCascade') {
              return {'cascadeId': 'sq-media', 'trajectoryId': 'traj-media'};
            }
            if (method == 'GetCascadeTrajectorySteps') {
              return {'steps': const []};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        final ok = await ctrl.askSideQuestion(
          'check this screenshot',
          attachments: const [tinyPng],
        );
        expect(ok, isTrue);

        final firstSend = ctrl.rpcCalls
            .where((c) => c.method == 'SendUserCascadeMessage')
            .toList();
        expect(firstSend, hasLength(1));
        expect(firstSend.first.body['cascadeId'], 'sq-media');
        final firstMedia = firstSend.first.body['media'] as List?;
        expect(firstMedia, isNotNull);
        expect(firstMedia, hasLength(1));
        expect((firstMedia!.first as Map)['mimeType'], 'image/png');

        // Open a fresh /btw pane with no pending turn and send an image-only
        // message directly through SplitChatPane's composer.
        await ctrl.openSplitConversation('sq-media-2', isSideQuestion: true);

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 440,
              height: 600,
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey('split_attach_media_button')),
          findsOneWidget,
        );

        ctrl.setDraftAttachments('sq-media-2', const [tinyPng], split: true);
        await tester.pump();
        expect(find.byType(ComposerAttachments), findsOneWidget);

        // Sending image-only message in /btw works and clears split attachments.
        await tester.tap(find.byTooltip('Send (Enter)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final sends = ctrl.rpcCalls
            .where((c) => c.method == 'SendUserCascadeMessage')
            .toList();
        expect(sends, hasLength(2));
        expect(sends[1].body['cascadeId'], 'sq-media-2');
        final secondMedia = sends[1].body['media'] as List?;
        expect(secondMedia, isNotNull);
        expect(secondMedia, hasLength(1));
        expect(ctrl.getDraftAttachments('sq-media-2', split: true), isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'switching conversations collapses inspector side panel and closes previous /btw side question',
      (tester) async {
        final ctrl = _BtwTestController(
          backend: FakeNativeBackend(
            nativeLoaded: false,
            serverState: 'running',
            supportsEventWakeup: true,
            initialSettings: const ClientSettings(autoStartServer: false),
          ),
          rpcHandler: (method, body, _, _) async {
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'conv-a': {
                    'summary': 'Chat A',
                    'stepCount': 1,
                    'lastModifiedTime': '2026-12-29T10:00:00Z',
                  },
                  'conv-b': {
                    'summary': 'Chat B',
                    'stepCount': 1,
                    'lastModifiedTime': '2026-12-29T10:05:00Z',
                  },
                },
              };
            }
            if (method == 'GetCascadeTrajectorySteps') {
              return {'steps': const []};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.refreshConversations();
        await ctrl.selectConversation('conv-a');
        await ctrl.openSplitConversation('sq-from-a', isSideQuestion: true);

        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(_wrap(AgyAppShell(controller: ctrl)));
        await tester.pump();

        // Both /btw pane and inspector panel can be open on conv-a.
        expect(find.byType(SplitChatPane), findsOneWidget);
        final shellState =
            tester.state(find.byType(AgyAppShell)) as dynamic;
        shellState.openInspectorTab(InspectorTab.files);
        await tester.pump();
        expect(find.byType(InspectorPanel), findsOneWidget);

        // Switching to conv-b closes both the inspector side panel and old /btw.
        await ctrl.selectConversation('conv-b');
        await tester.pumpAndSettle();
        expect(ctrl.splitCascadeId, isNull);
        expect(find.byType(SplitChatPane), findsNothing);
        expect(find.byType(InspectorPanel), findsNothing);

        // Re-opening inspector and /btw on conv-b, then starting a new draft
        // also collapses both.
        await ctrl.openSplitConversation('sq-from-b', isSideQuestion: true);
        shellState.openInspectorTab(InspectorTab.files);
        await tester.pumpAndSettle();
        expect(find.byType(SplitChatPane), findsOneWidget);
        expect(find.byType(InspectorPanel), findsOneWidget);

        ctrl.startNewDraft(preserveDraft: false);
        await tester.pumpAndSettle();
        expect(ctrl.splitCascadeId, isNull);
        expect(find.byType(SplitChatPane), findsNothing);
        expect(find.byType(InspectorPanel), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    test(
      'askSideQuestion rejects invalid custom model before StartCascade and delayed StartCascade does not open beside another chat',
      () async {
        const tinyPng = PendingAttachment(
          name: 'shot.png',
          mimeType: 'image/png',
          base64Data:
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=',
        );
        final startGate = Completer<Map<String, dynamic>>();
        final ctrl = _BtwTestController(
          backend: FakeNativeBackend(
            nativeLoaded: false,
            serverState: 'running',
            supportsEventWakeup: true,
            initialSettings: const ClientSettings(autoStartServer: false),
          ),
          rpcHandler: (method, body, _, _) async {
            if (method == 'StartCascade') {
              return startGate.future;
            }
            if (method == 'GetCascadeTrajectorySteps') {
              return {'steps': const []};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.selectConversation('conv-a');

        // 1. Invalid custom model fails before creating a fork so draft/attachments are preserved.
        ctrl.selectSplitModel(
          const ModelOption(
            id: 'custom:broken',
            label: 'Broken Custom',
            isCustom: true,
          ),
        );
        final rejected = await ctrl.askSideQuestion(
          'check media',
          attachments: const [tinyPng],
        );
        expect(rejected, isFalse);
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'StartCascade'),
          isEmpty,
        );

        // 2. Delayed StartCascade while user switches from conv-a to conv-b
        // must NOT open conv-a's fork beside conv-b, while still sending the question.
        ctrl.selectSplitModel(
          const ModelOption(
            id: 'gemini-pro',
            label: 'Gemini Pro',
            modelEnum: 'MODEL_PLACEHOLDER_M26',
          ),
        );
        final asking = ctrl.askSideQuestion('delayed side question');
        await Future<void>.delayed(Duration.zero);
        await ctrl.selectConversation('conv-b');
        startGate.complete({'cascadeId': 'sq-delayed', 'trajectoryId': 't-del'});
        final ok = await asking;
        expect(ok, isTrue);
        expect(ctrl.activeCascadeId, 'conv-b');
        expect(ctrl.splitCascadeId, isNull);
        expect(
          ctrl.rpcCalls.any(
            (c) =>
                c.method == 'SendUserCascadeMessage' &&
                c.body['cascadeId'] == 'sq-delayed',
          ),
          isTrue,
        );
      },
    );

    testWidgets(
      'SplitChatPane keeps markdown content clear of the 14px right scrollbar rail without overflow',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _BtwTestController(
          backend: backend,
          rpcHandler: (method, body, _, _) async {
            if (method == 'GetCascadeTrajectorySteps') {
              return {
                'steps': [
                  {
                    'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'userInput': {'userResponse': 'что осталось?'},
                  },
                  {
                    'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'plannerResponse': {
                      'response':
                          '- **Документация:** [README.ru.md](file:///d:/repo/README.ru.md) и '
                          '[docs/ARCHITECTURE.md](file:///d:/repo/docs/ARCHITECTURE.md) не обновлялись с `e845d60` — '
                          '(новая система обновлений, семейный режим `Usage`, `About`, `SSH`-ключ через файловый пикер).\n\n'
                          '<sub>Не проверялось: точечное поэкранное сравнение всех виджетов с `ref_ui/` '
                          'и живой запуск на Linux/macOS — отвечал по результатам локального аудита и `git log`.</sub>',
                    },
                  },
                ],
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.openSplitConversation('sq-layout', isSideQuestion: true);

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 480,
              height: 520,
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final paneRect = tester.getRect(find.byType(SplitChatPane));
        final mdRect = tester.getRect(find.byType(ChatStepCard).last);
        expect(mdRect.right, lessThanOrEqualTo(paneRect.right - 14));
        expect(find.textContaining('<sub>', findRichText: true), findsNothing);
        expect(
          find.textContaining('Не проверялось:', findRichText: true),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}
