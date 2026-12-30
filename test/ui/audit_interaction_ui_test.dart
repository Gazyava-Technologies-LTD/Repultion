import 'dart:async';
import 'dart:convert';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/chat/interaction_decision.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _UiBackend extends FakeNativeBackend {
  _UiBackend() : super(serverState: 'running', supportsEventWakeup: true);

  void emitSplitStep(String cascadeId, Map<String, dynamic> step) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'agent_state_split',
          'payload': {
            'update': {
              'conversationId': cascadeId,
              'mainTrajectoryUpdate': {
                'stepsUpdate': {
                  'indices': [step['index'] ?? 3],
                  'steps': [step],
                },
              },
            },
          },
        },
      ),
    );
  }
}

class _UiController extends HermeticTestController {
  _UiController({
    required _UiBackend backend,
    required this.gate,
  }) : super(backend: backend);

  final Completer<Map<String, dynamic>> gate;
  int interactionCalls = 0;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'GetCascadeTrajectory') {
      return const {'trajectoryId': 'traj-ui-1'};
    }
    if (method == 'HandleCascadeUserInteraction') {
      interactionCalls++;
      return gate.future;
    }
    return const {};
  }
}

ThemeData _theme() => buildAgyTheme(
  brightness: Brightness.light,
  seedColor: const Color(kAgyDefaultSeedArgb),
);

void main() {
  testWidgets(
    'answered approval card shows Response sent and disables Allow and Deny',
    (tester) async {
      final gate = Completer<Map<String, dynamic>>();
      final ctrl = _UiController(backend: _UiBackend(), gate: gate);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      const step = ChatStep(
        index: 3,
        kind: ChatStepKind.runCommand,
        rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
        status: 'CORTEX_STEP_STATUS_WAITING',
        title: 'Run Command',
        text: 'git status',
        waitingForInteraction: true,
        requestedInteraction: {'runCommand': <String, dynamic>{}},
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: ctrl.conversationChanges,
              builder: (context, _) => ChatStepCard(
                step: step,
                showThinking: false,
                codeFontSize: 13,
                cascadeId: 'cid-ui',
                interactionBusy: ctrl.isInteractionPending('cid-ui', step.index),
                interactionAnswered: ctrl.isInteractionAnswered(
                  'cid-ui',
                  step.index,
                ),
                onApproveInteraction: () => unawaited(
                  ctrl.respondToInteraction(
                    cascadeId: 'cid-ui',
                    stepIndex: step.index,
                    interactionPayload: {
                      'runCommand': {'confirm': true},
                    },
                  ),
                ),
                onRejectInteraction: () => unawaited(
                  ctrl.respondToInteraction(
                    cascadeId: 'cid-ui',
                    stepIndex: step.index,
                    interactionPayload: {
                      'runCommand': {'confirm': false},
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(FilledButton, 'Allow'));
      await tester.pump();
      expect(ctrl.interactionCalls, 1);

      gate.complete(const {});
      await tester.pumpAndSettle();

      expect(ctrl.isInteractionAnswered('cid-ui', step.index), isTrue);
      expect(find.textContaining('Response sent'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Allow')).onPressed,
        isNull,
      );
      expect(
        tester.widget<TextButton>(find.widgetWithText(TextButton, 'Deny')).onPressed,
        isNull,
      );

      await tester.tap(find.widgetWithText(TextButton, 'Deny'));
      await tester.pump();
      expect(ctrl.interactionCalls, 1);
    },
  );

  testWidgets(
    'answered AskQuestion card shows Response sent and disables Submit and Skip',
    (tester) async {
      final gate = Completer<Map<String, dynamic>>();
      final ctrl = _UiController(backend: _UiBackend(), gate: gate);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final step = ChatStep.fromJson(4, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'askQuestion': {
            'questions': [
              {
                'question': 'Continue?',
                'options': [
                  {'id': 'yes', 'text': 'Yes'},
                ],
              },
            ],
          },
        },
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: ctrl.conversationChanges,
              builder: (context, _) => ChatStepCard(
                step: step,
                showThinking: false,
                codeFontSize: 13,
                cascadeId: 'cid-ask',
                interactionBusy: ctrl.isInteractionPending(
                  'cid-ask',
                  step.index,
                ),
                interactionAnswered: ctrl.isInteractionAnswered(
                  'cid-ask',
                  step.index,
                ),
                onSubmitAskQuestion: (responses, {bool cancelled = false}) =>
                    unawaited(
                      ctrl.submitAskQuestion(
                        step.index,
                        responses,
                        cancelled: cancelled,
                        cascadeId: 'cid-ask',
                      ),
                    ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Yes'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
      await tester.pump();
      expect(find.text('Sending response…'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit'))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, 'Skip'))
            .onPressed,
        isNull,
      );
      expect(ctrl.interactionCalls, 1);

      gate.complete(const {});
      await tester.pumpAndSettle();

      expect(ctrl.isInteractionAnswered('cid-ask', step.index), isTrue);
      expect(find.textContaining('Response sent'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit'))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, 'Skip'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.widgetWithText(TextButton, 'Skip'));
      await tester.pump();
      expect(ctrl.interactionCalls, 1);
    },
  );

  testWidgets(
    'split_chat_pane keeps Allow and Deny disabled with Response sent after RPC success',
    (tester) async {
      final gate = Completer<Map<String, dynamic>>();
      final backend = _UiBackend();
      final ctrl = _UiController(backend: backend, gate: gate);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.openSplitConversation('split-1');

      backend.emitSplitStep('split-1', {
        'index': 3,
        'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'runCommand': {'commandLine': 'echo split'},
        'requestedInteraction': {'runCommand': <String, dynamic>{}},
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 600,
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
          ),
        ),
      );
      final sw = Stopwatch()..start();
      while (find.widgetWithText(FilledButton, 'Allow').evaluate().isEmpty) {
        if (sw.elapsed > const Duration(seconds: 10)) {
          fail('Timed out waiting for Allow button in SplitChatPane');
        }
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
      }
      expect(find.widgetWithText(FilledButton, 'Allow'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, 'Allow'));
      await tester.pump();
      expect(find.text('Sending response…'), findsOneWidget);
      expect(ctrl.interactionCalls, 1);

      gate.complete(const {});
      await tester.pumpAndSettle();

      expect(find.textContaining('Response sent'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Allow')).onPressed,
        isNull,
      );
      expect(
        tester.widget<TextButton>(find.widgetWithText(TextButton, 'Deny')).onPressed,
        isNull,
      );
      await tester.tap(find.widgetWithText(TextButton, 'Deny'));
      await tester.pump();
      expect(ctrl.interactionCalls, 1);
    },
  );

  testWidgets(
    'supports filePermission, sendCommandInput, browserAction, deploy, elicitation, and artifact Proceed',
    (tester) async {
      // 1. New binary interaction keys render Allow/Deny and map to valid payloads.
      final binaryCases = <(String, Map<String, dynamic>, Map<String, dynamic>)>[
        (
          'filePermission',
          {
            'filePermission': {'absolutePathUri': 'file:///tmp/out.txt'},
          },
          {
            'filePermission': {
              'allow': true,
              'scope': 'PERMISSION_SCOPE_ONCE',
              'absolutePathUri': 'file:///tmp/out.txt',
            },
          },
        ),
        (
          'sendCommandInput',
          {'sendCommandInput': <String, dynamic>{}},
          {
            'sendCommandInput': {'confirm': true},
          },
        ),
        (
          'browserAction',
          {'browserAction': <String, dynamic>{}},
          {
            'browserAction': {'confirm': true},
          },
        ),
        (
          'deploy',
          {'deploy': <String, dynamic>{}},
          {
            'deploy': {'cancel': false},
          },
        ),
      ];
      for (final (name, req, expectedAllow) in binaryCases) {
        final step = ChatStep(
          index: 1,
          kind: ChatStepKind.runCommand,
          rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
          status: 'CORTEX_STEP_STATUS_WAITING',
          title: name,
          waitingForInteraction: true,
          requestedInteraction: req,
        );
        expect(canBinaryApproveInteraction(step), isTrue, reason: name);
        expect(
          interactionDecision(step, allow: true),
          expectedAllow,
          reason: name,
        );
      }

      // 2. ElicitationCard renders schema fields and submits JSON payload.
      String? elicitationAction;
      String? elicitationJson;
      final elicitationStep = ChatStep(
        index: 5,
        kind: ChatStepKind.mcpTool,
        rawType: 'CORTEX_STEP_TYPE_MCP_TOOL',
        status: 'CORTEX_STEP_STATUS_WAITING',
        title: 'MCP Tool',
        waitingForInteraction: true,
        requestedInteraction: {
          'elicitation': {
            'serverName': 'github',
            'message': 'Enter target branch name',
            'requestedSchemaJson':
                '{"type":"object","properties":{"branch":{"type":"string","title":"Branch"}},"required":["branch"]}',
          },
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: ChatStepCard(
              step: elicitationStep,
              showThinking: false,
              codeFontSize: 13,
              onSubmitElicitation: ({required action, contentJson}) {
                elicitationAction = action;
                elicitationJson = contentJson;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Enter target branch name'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'main');
      await tester.tap(find.widgetWithText(FilledButton, 'Accept'));
      await tester.pump();
      expect(elicitationAction, 'accept');
      expect(elicitationJson, '{"branch":"main"}');

      // 3. Artifact with RequestFeedback: true renders summary and Proceed button.
      var proceeded = false;
      final artifactStep = ChatStep.fromJson(6, {
        'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'codeAction': {
          'isArtifactFile': true,
          'actionSpec': {
            'targetFileUri': 'file:///workspace/implementation_plan.md',
          },
          'artifactMetadata': {
            'requestFeedback': true,
            'summary': 'Plan for migrating the database schema.',
          },
        },
      });
      expect(artifactStep.isArtifact, isTrue);
      expect(artifactStep.requestFeedback, isTrue);
      expect(
        artifactStep.artifactSummary,
        'Plan for migrating the database schema.',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: ChatStepCard(
              step: artifactStep,
              showThinking: false,
              codeFontSize: 13,
              showProceedArtifact: true,
              onProceedArtifact: () async {
                proceeded = true;
                return true;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Plan for migrating the database schema.'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('artifact_proceed_6')));
      await tester.pump();
      expect(proceeded, isTrue);

      // 4. Proceed re-enables on RPC failure so the user can retry.
      var attempts = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: ChatStepCard(
              key: const ValueKey('artifact_retry_card'),
              step: artifactStep,
              showThinking: false,
              codeFontSize: 13,
              showProceedArtifact: true,
              onProceedArtifact: () async {
                attempts++;
                return attempts >= 2;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final proceedBtn = find.byKey(const ValueKey('artifact_proceed_6'));
      await tester.tap(proceedBtn);
      await tester.pumpAndSettle();
      expect(attempts, 1);
      // Button must still be enabled after failure.
      expect(tester.widget<FilledButton>(proceedBtn).onPressed, isNotNull);
      await tester.tap(proceedBtn);
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(tester.widget<FilledButton>(proceedBtn).onPressed, isNull);

      // 5. Elicitation validates required integer/constraints and omits unset optional boolean.
      String? validatedJson;
      final strictElicitationStep = ChatStep.fromJson(7, {
        'type': 'CORTEX_STEP_TYPE_MCP_TOOL',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'elicitation': {
            'serverName': 'forms',
            'message': 'Provide details',
            'requestedSchemaJson': jsonEncode({
              'type': 'object',
              'required': ['age'],
              'properties': {
                'age': {'type': 'integer', 'title': 'Age', 'minimum': 1},
                'optFlag': {'type': 'boolean', 'title': 'Optional flag'},
              },
            }),
          },
        },
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: ChatStepCard(
              step: strictElicitationStep,
              showThinking: false,
              codeFontSize: 13,
              onSubmitElicitation: ({required action, contentJson}) {
                validatedJson = contentJson;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Invalid integer must show error and NOT submit.
      await tester.enterText(find.byType(TextField), 'abc');
      await tester.tap(find.widgetWithText(FilledButton, 'Accept'));
      await tester.pump();
      expect(validatedJson, isNull);
      expect(find.text('Enter a valid integer'), findsOneWidget);

      // Valid integer submits without fabricating false for unset optional boolean.
      await tester.enterText(find.byType(TextField), '25');
      await tester.tap(find.widgetWithText(FilledButton, 'Accept'));
      await tester.pump();
      expect(validatedJson, '{"age":25}');
    },
  );

  testWidgets(
    'split_chat_pane shows Proceed only on latest pending requestFeedback after latest own userInput',
    (tester) async {
      final gate = Completer<Map<String, dynamic>>();
      final backend = _UiBackend();
      final ctrl = _UiController(backend: backend, gate: gate);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.openSplitConversation('split-proceed');

      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'agent_state_split',
            'payload': {
              'update': {
                'conversationId': 'split-proceed',
                'mainTrajectoryUpdate': {
                  'stepsUpdate': {
                    'indices': [0, 1, 2, 3],
                    'steps': [
                      {
                        'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
                        'status': 'CORTEX_STEP_STATUS_DONE',
                        'codeAction': {
                          'isArtifactFile': true,
                          'actionSpec': {
                            'targetFileUri': 'file:///workspace/old_plan.md',
                          },
                          'artifactMetadata': {
                            'requestFeedback': true,
                            'summary': 'Old plan already answered.',
                          },
                        },
                      },
                      {
                        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                        'status': 'CORTEX_STEP_STATUS_DONE',
                        'userInput': {'userResponse': 'Proceed'},
                      },
                      {
                        'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
                        'status': 'CORTEX_STEP_STATUS_DONE',
                        'codeAction': {
                          'isArtifactFile': true,
                          'actionSpec': {
                            'targetFileUri': 'file:///workspace/mid_plan.md',
                          },
                          'artifactMetadata': {
                            'requestFeedback': true,
                            'summary': 'Superseded plan.',
                          },
                        },
                      },
                      {
                        'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
                        'status': 'CORTEX_STEP_STATUS_DONE',
                        'codeAction': {
                          'isArtifactFile': true,
                          'actionSpec': {
                            'targetFileUri': 'file:///workspace/latest_plan.md',
                          },
                          'artifactMetadata': {
                            'requestFeedback': true,
                            'summary': 'Latest plan awaiting approval.',
                          },
                        },
                      },
                    ],
                  },
                },
              },
            },
          },
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('artifact_proceed_0')), findsNothing);
      expect(find.byKey(const ValueKey('artifact_proceed_2')), findsNothing);
      expect(find.byKey(const ValueKey('artifact_proceed_3')), findsOneWidget);
    },
  );

  test(
    'approveArtifactFeedback reuses clientMessageId across timeout retry and skips duplicate send once cascade is running',
    () async {
      final sentMessageIds = <String>[];
      var shouldTimeout = true;
      final backend = _UiBackend();
      final ctrl = _ProceedRetryController(
        backend: backend,
        onSendProceed: (clientMessageId) async {
          sentMessageIds.add(clientMessageId);
          if (shouldTimeout) {
            throw TimeoutException('RPC timed out');
          }
          return const {};
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.selectConversation('c-proceed');

      // 1. First click times out -> returns false.
      final first = await ctrl.approveArtifactFeedback(
        artifactUri: 'file:///workspace/plan.md',
        cascadeId: 'c-proceed',
      );
      expect(first, isFalse);
      expect(sentMessageIds, hasLength(1));

      // 2. Retry while cascade is still idle -> reuses the exact same clientMessageId.
      shouldTimeout = false;
      final second = await ctrl.approveArtifactFeedback(
        artifactUri: 'file:///workspace/plan.md',
        cascadeId: 'c-proceed',
      );
      expect(second, isTrue);
      expect(sentMessageIds, hasLength(2));
      expect(sentMessageIds[1], sentMessageIds[0]);

      // 3. Ambiguous timeout where the server actually accepted and cascade is now running:
      //    retry returns true WITHOUT sending a duplicate SendUserCascadeMessage.
      shouldTimeout = true;
      final third = await ctrl.approveArtifactFeedback(
        artifactUri: 'file:///workspace/plan2.md',
        cascadeId: 'c-proceed',
      );
      expect(third, isFalse);
      expect(sentMessageIds, hasLength(3));

      ctrl.markRunning('c-proceed');
      final fourth = await ctrl.approveArtifactFeedback(
        artifactUri: 'file:///workspace/plan2.md',
        cascadeId: 'c-proceed',
      );
      expect(fourth, isTrue);
      expect(sentMessageIds, hasLength(3));
    },
  );
}

class _ProceedRetryController extends HermeticTestController {
  _ProceedRetryController({
    required super.backend,
    required this.onSendProceed,
  });

  final Future<Map<String, dynamic>> Function(String clientMessageId)
  onSendProceed;

  void markRunning(String cascadeId) {
    conversationState.setRunState(cascadeId, (
      status: 'CASCADE_RUN_STATUS_RUNNING',
      idle: false,
    ));
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    if (method == 'SendUserCascadeMessage') {
      return onSendProceed(body['clientMessageId']?.toString() ?? '');
    }
    return const {};
  }
}
