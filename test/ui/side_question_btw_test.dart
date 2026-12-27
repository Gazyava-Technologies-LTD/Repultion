import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/chat/queue.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/composer.dart';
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
      },
    );
  });
}
