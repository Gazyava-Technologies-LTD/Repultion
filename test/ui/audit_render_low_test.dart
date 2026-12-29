import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show CheckedState, Tristate;

import 'package:agy_client/core/diag_reporter.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/rich_renderers.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _FeedbackBackend extends FakeNativeBackend {
  _FeedbackBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final List<Map<String, dynamic>> feedbackCalls = [];

  @override
  Future<void> rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) async {
    if (method == 'RecordChatFeedback') {
      feedbackCalls.add(Map<String, dynamic>.from(body));
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'type': 'rpcResult',
            'requestId': requestId,
            'ok': true,
            'data': const <String, dynamic>{},
          },
        ),
      );
      return;
    }
    return super.rpcAsync(requestId, service, method, body);
  }
}

Widget _wrap(
  Widget child, {
  double width = 640,
  Brightness brightness = Brightness.dark,
}) => MaterialApp(
  theme: buildAgyTheme(
    brightness: brightness,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(
    body: Center(
      child: SizedBox(
        width: width,
        child: SingleChildScrollView(child: child),
      ),
    ),
  ),
);

String _latexFlatten(LatexNode node) => switch (node) {
  LatexText(:final text) => text,
  LatexSeq(:final children) => children.map(_latexFlatten).join(),
  LatexFrac(:final numerator, :final denominator) =>
    '(${_latexFlatten(numerator)})/(${_latexFlatten(denominator)})',
  LatexSqrt(:final radicand, :final index) =>
    index == null
        ? '√(${_latexFlatten(radicand)})'
        : '√[${_latexFlatten(index)}](${_latexFlatten(radicand)})',
  LatexScript(:final base, :final sup, :final sub) =>
    '${_latexFlatten(base)}'
        '${sub == null ? '' : '_${_latexFlatten(sub)}'}'
        '${sup == null ? '' : '^${_latexFlatten(sup)}'}',
  LatexBigOp(:final symbol, :final lower, :final upper) =>
    '$symbol'
        '${lower == null ? '' : '_${_latexFlatten(lower)}'}'
        '${upper == null ? '' : '^${_latexFlatten(upper)}'}',
  LatexAccent(:final accent, :final base) => '$accent${_latexFlatten(base)}',
  LatexMatrix(:final rows) =>
    rows.map((r) => r.map(_latexFlatten).join(',')).join(';'),
};

void main() {
  setUp(() {
    clearMarkdownBlockCache();
  });
  tearDown(() {
    clearMarkdownBlockCache();
    debugRelativeAgeNow = null;
  });

  // UR-15
  testWidgets(
    'latex parser caps depth, keeps text after stray brace and supports inline math',
    (tester) async {
      // 1. Over-length input (> 64 KB) returns raw source without throwing.
      final huge = '{' * 200000;
      final hugeNode = parseLatexExpression(huge);
      expect(hugeNode, isA<LatexText>());
      expect((hugeNode as LatexText).text, huge);

      // 2. Deep nesting (> 256) within 64 KB returns raw source without stack overflow.
      final deep = '${'{' * 300}x${'}' * 300}';
      final deepNode = parseLatexExpression(deep);
      expect(deepNode, isA<LatexText>());
      expect((deepNode as LatexText).text, deep);

      // 3. Stray closing brace does not discard trailing terms.
      final stray = _latexFlatten(parseLatexExpression('a } b + c'));
      expect(stray, contains('a'));
      expect(stray, contains('b'));
      expect(stray, contains('c'));

      // 4. \hat, \mathcal, \displaystyle are handled cleanly (no raw command words).
      final cmds = parseLatexExpression(r'\mathcal{A} \hat{x} \displaystyle');
      final cmdText = _latexFlatten(cmds);
      expect(cmdText, isNot(contains('mathcal')));
      expect(cmdText, isNot(contains('hat')));
      expect(cmdText, isNot(contains('displaystyle')));
      expect(cmdText, contains('A'));
      expect(cmdText, contains('x'));

      // 5. \frac12 parses numerator "1" and denominator "2".
      final frac = parseLatexExpression(r'\frac12');
      expect(frac, isA<LatexFrac>());
      final latexFrac = frac as LatexFrac;
      expect(_latexFlatten(latexFrac.numerator), '1');
      expect(_latexFlatten(latexFrac.denominator), '2');

      // 6. Display \[...\] block math parses as math block.
      final displayBlocks = parseBlocksForTest(r'\[' '\nE = mc^2\n' r'\]');
      expect(displayBlocks.single.kind, 'math');
      expect(displayBlocks.single.text, 'E = mc^2');

      // 7. Unclosed $$ does not swallow the rest of the document.
      final unclosed = parseBlocksForTest(
        '\$\$\nE = mc^2\n\n# Heading after\n\nParagraph after',
      );
      expect(unclosed.any((b) => b.kind == 'heading'), isTrue);
      expect(unclosed.any((b) => b.text.contains('Paragraph after')), isTrue);

      // 8. Inline \(...\) and $...$ parse into math widgets and protect * inside.
      final inlineParen = parseInlineForTest(r'Value \(a * b\) end');
      expect(inlineParen.whereType<WidgetSpan>(), hasLength(1));

      final inlineDollar = parseInlineForTest(r'Sum $x * y$ and $z * w$ done');
      expect(inlineDollar.whereType<WidgetSpan>(), hasLength(2));
      expect(
        inlineDollar
            .whereType<TextSpan>()
            .any((s) => s.style?.fontStyle == FontStyle.italic),
        isFalse,
      );

      // Currency like "$5 and $10" stays plain text.
      final currency = parseInlineForTest(r'Price is $5 and $10.');
      expect(currency.whereType<WidgetSpan>(), isEmpty);

      await tester.pumpWidget(
        _wrap(const AgyMarkdownView(data: r'Inline $\frac12$ and \(x^2\).')),
      );
      expect(tester.takeException(), isNull);
    },
  );

  // UR-17
  testWidgets(
    'checklist semantics are not duplicated and icon buttons have labels',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final semantics = tester.ensureSemantics();
      try {
        final checklistStep = const ChatStep(
          index: 1,
          kind: ChatStepKind.updateSteps,
          rawType: 'UPDATE_STEPS',
          status: 'DONE',
          checklistItems: [
            AgentChecklistItem(title: 'Write tests', status: 'done'),
          ],
        );

        final askStep = ChatStep.fromJson(2, {
          'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
          'status': 'CORTEX_STEP_STATUS_WAITING',
          'requestedInteraction': {
            'askQuestion': {
              'questions': [
                {
                  'question': 'Target?',
                  'options': [
                    {'id': 'a', 'text': 'Linux'},
                  ],
                },
              ],
            },
          },
        });

        const toolStep = ChatStep(
          index: 3,
          kind: ChatStepKind.runCommand,
          rawType: 'RUN_COMMAND',
          status: 'DONE',
          title: 'Run tests',
          text: 'echo hi',
          codeOrOutput: 'hi',
        );

        await tester.pumpWidget(
          _wrap(
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ChatStepCard(
                  step: checklistStep,
                  showThinking: false,
                  codeFontSize: 13,
                ),
                ChatStepCard(
                  step: askStep,
                  showThinking: false,
                  codeFontSize: 13,
                  onSubmitAskQuestion: (_, {bool cancelled = false}) {},
                ),
                const ChatStepCard(
                  step: toolStep,
                  showThinking: false,
                  codeFontSize: 13,
                ),
                const WorkStepsGroupCard(
                  steps: [toolStep],
                  showThinking: false,
                  codeFontSize: 13,
                  isActiveTurn: false,
                ),
                const NativeLatexMathView(source: r'\frac{1}{2}'),
                const AgyMarkdownView(
                  data: '```mermaid\nflowchart TD\nA --> B\n```',
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Checklist label must NOT duplicate title.
        final checkNode = tester.getSemantics(
          find.bySemanticsLabel('Done: Write tests'),
        );
        expect(checkNode.label, 'Done: Write tests');

        // AskQuestion option reports button + checked flags.
        final optionNode = tester.getSemantics(find.bySemanticsLabel('Linux'));
        expect(optionNode.flagsCollection.isButton, isTrue);
        expect(optionNode.flagsCollection.isChecked, CheckedState.isFalse);

        // Tool pill header reports expanded state.
        final toolHeaderNode = tester.getSemantics(
          find.ancestor(
            of: find.text('Run tests'),
            matching: find.byType(InkWell),
          ).first,
        );
        expect(toolHeaderNode.flagsCollection.isExpanded, Tristate.isFalse);

        // Work group header reports expanded state.
        final groupHeaderNode = tester.getSemantics(
          find.ancestor(
            of: find.text('Ran 1 command'),
            matching: find.byType(InkWell),
          ).first,
        );
        expect(groupHeaderNode.flagsCollection.isExpanded, Tristate.isFalse);

        // Expand work group and its command step to check Copy command IconButton.
        await tester.tap(find.text('Ran 1 command'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(WorkStepsGroupCard),
            matching: find.text('run tests'),
          ),
        );
        await tester.pumpAndSettle();

        final copyCmdBtn = find.widgetWithIcon(IconButton, Symbols.content_copy_rounded);
        expect(copyCmdBtn, findsNWidgets(2)); // LaTeX + command
        expect(find.byTooltip('Copy LaTeX'), findsOneWidget);
        expect(find.byTooltip('Copy command'), findsOneWidget);

        // Tapping Copy LaTeX gives "Copied" feedback.
        await tester.tap(find.byTooltip('Copy LaTeX'));
        await tester.pump();
        expect(find.byTooltip('Copied'), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));

        // Tapping Copy command gives "Copied" feedback.
        await tester.tap(find.byTooltip('Copy command'));
        await tester.pump();
        expect(find.byTooltip('Copied'), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));

        // Formula and Mermaid expose source semantics.
        expect(find.bySemanticsLabel(r'\frac{1}{2}'), findsOneWidget);
        expect(
          find.bySemanticsLabel('flowchart TD\nA --> B'),
          findsOneWidget,
        );
      } finally {
        semantics.dispose();
      }
    },
  );

  // UR-18
  testWidgets(
    'add to chat survives rebuild and inserts the selection',
    (tester) async {
      final added = <String>[];
      await tester.pumpWidget(
        _wrap(
          AgyMarkdownView(
            data: 'Hello wonderful world',
            onAddToChat: added.add,
          ),
        ),
      );
      await tester.pump();

      final mdText = find.text('Hello wonderful world', findRichText: true);
      final mdRect = tester.getRect(mdText);
      final drag = await tester.startGesture(
        Offset(mdRect.left + 2, mdRect.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveTo(Offset(mdRect.left + 90, mdRect.center.dy));
      await drag.up();
      await tester.pump();

      // Trigger rebuild with identical widget config.
      await tester.pumpWidget(
        _wrap(
          AgyMarkdownView(
            data: 'Hello wonderful world',
            onAddToChat: added.add,
          ),
        ),
      );
      await tester.pump();

      await tester.tapAt(
        Offset(mdRect.left + 40, mdRect.center.dy),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add to Chat'));
      await tester.pumpAndSettle();
      expect(added, hasLength(1));
      expect(added.single, isNotEmpty);
      expect(added.single, isNot('Hello wonderful world'));
      expect('Hello wonderful world', contains(added.single));

      // User bubble inserts only the selected substring, not the whole step text.
      added.clear();
      const userStep = ChatStep(
        index: 5,
        kind: ChatStepKind.userInput,
        rawType: 'USER_INPUT',
        status: 'DONE',
        text: 'Please check foo and bar',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        _wrap(
          ChatStepCard(
            step: userStep,
            showThinking: false,
            codeFontSize: 13,
            onAddToChat: added.add,
          ),
        ),
      );
      await tester.pump();

      final userText = find.text('Please check foo and bar');
      final userRect = tester.getRect(userText);
      final userDrag = await tester.startGesture(
        Offset(userRect.left + 2, userRect.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await userDrag.moveTo(Offset(userRect.left + 84, userRect.center.dy));
      await userDrag.up();
      await tester.pump();

      await tester.tapAt(
        Offset(userRect.left + 40, userRect.center.dy),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add to Chat'));
      await tester.pumpAndSettle();
      expect(added, hasLength(1));
      expect(added.single, isNotEmpty);
      expect(added.single, isNot(userStep.text));
      expect(userStep.text, contains(added.single));
    },
  );

  // UR-19
  testWidgets(
    'relative age refreshes every minute and unknown duration shows Worked',
    (tester) async {
      var now = DateTime.utc(2026, 12, 25, 10, 0, 0);
      debugRelativeAgeNow = () => now;

      final backend = _FeedbackBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final msgStep = ChatStep(
        index: 1,
        kind: ChatStepKind.plannerResponse,
        rawType: 'PLANNER_RESPONSE',
        status: 'DONE',
        text: 'All done.',
        messageId: 'msg-1',
        completedAt: now,
      );

      const unknownStep = ChatStep(
        index: 2,
        kind: ChatStepKind.taskBoundary,
        rawType: 'TASK_BOUNDARY',
        status: 'DONE',
        title: 'Task',
      );

      await tester.pumpWidget(
        _wrap(
          Column(
            children: [
              ChatStepCard(
                step: msgStep,
                showThinking: false,
                codeFontSize: 13,
                controller: ctrl,
                onFeedback: (pos) =>
                    unawaited(ctrl.sendFeedback(msgStep.messageId, positive: pos)),
              ),
              const WorkStepsGroupCard(
                steps: [unknownStep],
                showThinking: false,
                codeFontSize: 13,
                isActiveTurn: false,
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Worked'), findsOneWidget);
      expect(find.text('Worked for 1s'), findsNothing);
      expect(find.text('just now'), findsOneWidget);

      // Advance clock and tick minute timer.
      now = now.add(const Duration(minutes: 2));
      await tester.pump(const Duration(minutes: 1));
      expect(find.text('2m ago'), findsOneWidget);

      // Feedback persists in controller and deduplicates repeat taps across remount.
      await tester.tap(find.byTooltip('Good response'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(backend.feedbackCalls, hasLength(1));
      expect(ctrl.feedbackForMessage('msg-1'), isTrue);

      // Unmount and remount card (simulating scroll past cacheExtent).
      await tester.pumpWidget(_wrap(const SizedBox.shrink()));
      await tester.pumpWidget(
        _wrap(
          ChatStepCard(
            step: msgStep,
            showThinking: false,
            codeFontSize: 13,
            controller: ctrl,
            onFeedback: (pos) =>
                unawaited(ctrl.sendFeedback(msgStep.messageId, positive: pos)),
          ),
        ),
      );
      await tester.pump();

      final thumbUpIcon = tester.widget<Icon>(
        find.byIcon(Symbols.thumb_up_rounded),
      );
      expect(thumbUpIcon.fill, 1.0);
      await tester.tap(find.byTooltip('Good response'));
      await tester.pump();
      expect(backend.feedbackCalls, hasLength(1));
    },
  );

  // UR-20
  testWidgets('long attachment name does not overflow', (tester) async {
    final longName = '${'very_long_filename_' * 20}.txt';
    final step = ChatStep(
      index: 1,
      kind: ChatStepKind.userInput,
      rawType: 'USER_INPUT',
      status: 'DONE',
      text: 'See file',
      mediaBase64: [
        PendingAttachment(
          name: longName,
          mimeType: 'text/plain',
          base64Data: base64Encode(utf8.encode('hello')),
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        ChatStepCard(step: step, showThinking: false, codeFontSize: 13),
        width: 320,
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byTooltip(longName), findsOneWidget);
    final label = tester.widget<Text>(find.text(longName));
    expect(label.maxLines, 1);
    expect(label.overflow, TextOverflow.ellipsis);
  });

  // UR-21
  testWidgets('image dialog closes with its own navigator', (tester) async {
    final dir = Directory.systemTemp.createTempSync('repultion_img_nav_');
    addTearDown(() async {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final imgFile = File('${dir.path}/sample.png')
      ..writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC',
        ),
      );
    final outerKey = GlobalKey<NavigatorState>();
    final innerKey = GlobalKey<NavigatorState>();
    String? opened;

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: outerKey,
          home: Navigator(
            key: innerKey,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: AgyMarkdownView(
                  data: '![Pic](${imgFile.uri})',
                  onOpenFile: (path) => opened = path,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final readyDeadline = DateTime.now().add(const Duration(seconds: 10));
      while ((find.byType(Image).evaluate().isEmpty ||
              tester.getSize(find.byType(ChatImagePreview)).height <= 0) &&
          DateTime.now().isBefore(readyDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
      await tester.tap(find.byType(ChatImagePreview));
      final dialogDeadline = DateTime.now().add(const Duration(seconds: 10));
      while (find.byType(Dialog).evaluate().isEmpty &&
          DateTime.now().isBefore(dialogDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
      expect(find.byType(Dialog), findsOneWidget);

      // Push a marker route inside the nested navigator; closing the root
      // dialog must NOT pop the nested navigator's route.
      innerKey.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => const Text('Nested page')),
      );
      await tester.pump();

      // Also unmount the markdown card before tapping Open in Inspector.
      innerKey.currentState!.pushAndRemoveUntil(
        MaterialPageRoute<void>(builder: (_) => const Text('Replacement')),
        (_) => false,
      );
      await tester.pump();

      await tester.tap(find.widgetWithText(TextButton, 'Open in Inspector'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('Replacement'), findsOneWidget);
      expect(opened, imgFile.uri.toString());

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  // UR-22
  testWidgets(
    'ask question submit needs an answer and other is exclusive in single select',
    (tester) async {
      List<Map<String, dynamic>>? submitted;

      // Single-question schema (no `questions` list).
      final singleQuestionStep = ChatStep.fromJson(1, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'askQuestion': {
            'question': 'Deploy now?',
            'options': [
              {'id': 'yes', 'text': 'Yes'},
              {'id': 'no', 'text': 'No'},
            ],
          },
        },
      });
      final singleSpec = resolveAskQuestionSpec(singleQuestionStep);
      expect(singleSpec, isNotNull);
      expect(singleSpec!.questions, hasLength(1));
      expect(singleSpec.questions.single.question, 'Deploy now?');

      ChatStep makeReorderedStep({required bool reversed}) =>
          ChatStep.fromJson(2, {
            'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
            'status': 'CORTEX_STEP_STATUS_WAITING',
            'requestedInteraction': {
              'askQuestion': {
                'questions': [
                  {
                    'question': 'Pick one',
                    'options': reversed
                        ? [
                            {'id': 'b', 'text': 'Beta'},
                            {'id': 'a', 'text': 'Alpha'},
                          ]
                        : [
                            {'id': 'a', 'text': 'Alpha'},
                            {'id': 'b', 'text': 'Beta'},
                          ],
                  },
                ],
              },
            },
          });

      await tester.pumpWidget(
        _wrap(
          ChatStepCard(
            step: makeReorderedStep(reversed: false),
            showThinking: false,
            codeFontSize: 13,
            onSubmitAskQuestion: (r, {bool cancelled = false}) => submitted = r,
          ),
        ),
      );
      await tester.pump();

      // Submit disabled when nothing answered.
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit'))
            .onPressed,
        isNull,
      );

      // Select Alpha, then reorder options -> Alpha (id 'a') stays selected.
      await tester.tap(find.text('Alpha'));
      await tester.pump();
      await tester.pumpWidget(
        _wrap(
          ChatStepCard(
            step: makeReorderedStep(reversed: true),
            showThinking: false,
            codeFontSize: 13,
            onSubmitAskQuestion: (r, {bool cancelled = false}) => submitted = r,
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
      await tester.pump();
      expect(submitted!.single['selectedOptionIds'], ['a']);

      // In single-select, typing in Other clears selected option, and Enter submits.
      submitted = null;
      await tester.tap(find.text('Alpha'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'Custom choice');
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(submitted, isNotNull);
      expect(submitted!.single['selectedOptionIds'], isEmpty);
      expect(submitted!.single['writeInResponse'], 'Custom choice');
    },
  );

  // UR-23
  test('ask question spec is decoded once per step', () {
    final errors = <String>[];
    void sink(String level, String tag, String msg) {
      if (tag == 'ASK_QUESTION_ARGS') errors.add(msg);
    }

    registerDiagLogSink(sink);
    addTearDown(() => unregisterDiagLogSink(sink));

    final brokenStep = ChatStep.fromJson(99, {
      'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
      'status': 'CORTEX_STEP_STATUS_WAITING',
      'metadata': {
        'toolCall': {
          'name': 'ask_question',
          'argumentsJson': '{broken json-${DateTime.now().microsecondsSinceEpoch}',
        },
      },
    });

    final first = resolveAskQuestionSpec(brokenStep);
    final second = resolveAskQuestionSpec(brokenStep);
    expect(first, isNotNull);
    expect(identical(first, second), isTrue);
    expect(errors, hasLength(1));
  });

  // UR-24
  testWidgets('broken image bytes show an error icon', (tester) async {
    const svg = PendingAttachment(
      name: 'icon.svg',
      mimeType: 'image/svg+xml',
      base64Data: 'PHN2Zy8+',
    );
    expect(svg.isImage, isFalse);

    final brokenBytes = Uint8List.fromList([1, 2, 3, 4]);
    final brokenAtt = PendingAttachment(
      name: 'broken.png',
      mimeType: 'image/png',
      base64Data: base64Encode(brokenBytes),
    );
    expect(brokenAtt.isImage, isTrue);

    final step = ChatStep(
      index: 1,
      kind: ChatStepKind.userInput,
      rawType: 'USER_INPUT',
      status: 'DONE',
      mediaBase64: [brokenAtt],
    );

    await tester.pumpWidget(
      _wrap(ChatStepCard(step: step, showThinking: false, codeFontSize: 13)),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(Symbols.broken_image_rounded), findsOneWidget);
    await tester.tap(find.byType(ChatImagePreview));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.byIcon(Symbols.broken_image_rounded),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  // UR-26
  testWidgets('tool output uses the virtualized box and strips ansi', (
    tester,
  ) async {
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final manyLines = [
      '\x1b[32mPASS\x1b[0m progress 10%\rprogress 100%',
      for (var i = 1; i <= 250; i++) 'line-$i ${'x' * 80}',
    ].join('\n');

    final step = ChatStep(
      index: 1,
      kind: ChatStepKind.mcpTool,
      rawType: 'MCP_TOOL',
      status: 'DONE',
      title: 'Run tool',
      codeOrOutput: manyLines,
    );

    await tester.pumpWidget(
      _wrap(
        ChatStepCard(step: step, showThinking: false, codeFontSize: 13),
        width: 360,
      ),
    );
    await tester.pump();
    // Expand tool pill.
    await tester.tap(find.text('Run tool'));
    await tester.pumpAndSettle();

    // Must use virtualized ListView.builder instead of raw SelectableText.
    expect(find.byType(ListView), findsOneWidget);
    // Raw ANSI escape and overwritten progress must not appear.
    expect(find.textContaining('\x1b['), findsNothing);
    expect(find.textContaining('progress 10%'), findsNothing);
    expect(
      find.textContaining('progress 100%', findRichText: true),
      findsOneWidget,
    );
    // Preview limit shows "Show full" and "Copy all".
    expect(find.text('Show full'), findsOneWidget);
    expect(find.text('Copy all'), findsOneWidget);

    await tester.tap(find.text('Copy all'));
    await tester.pump();
    expect(copied, manyLines);
    await tester.pump(const Duration(seconds: 2));

    await tester.tap(find.text('Show full'));
    await tester.pumpAndSettle();
    expect(find.text('Show full'), findsNothing);
    final list = tester.widget<ListView>(find.byType(ListView));
    expect(list.semanticChildCount, 251);
  });

  // Review round 1 — UR-15 depth bypass via non-braced command chains
  testWidgets(
    'latex depth limit catches non-braced command chains without overflow',
    (tester) async {
      for (final source in [
        r'\hat' * 15000,
        r'\frac' * 12000,
        r'\sqrt' * 12000,
      ]) {
        final node = parseLatexExpression(source);
        expect(node, isA<LatexText>());
        expect((node as LatexText).text, source);
      }

      await tester.pumpWidget(
        _wrap(NativeLatexMathView(source: r'\hat' * 15000)),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  // Review round 1 — UR-15 O(n^2) inline \(...\) scan
  test('inline paren math scan stays linear with newlines before closing', () {
    final input = '${'\\(\n' * 8000}${r'\)'}';
    final sw = Stopwatch()..start();
    final spans = parseInlineForTest(input);
    sw.stop();
    expect(spans.whereType<WidgetSpan>(), isEmpty);
    expect(sw.elapsedMilliseconds, lessThan(500));
  });

  // Review round 1 — UR-15 streaming unclosed math & O(n^2) block math scan
  test(
    'streaming unclosed math promotes cleanly and repeated unclosed blocks stay linear',
    () {
      const partialDollar = '\$\$\na = 1\n\nb = 2\n';
      const fullDollar = '\$\$\na = 1\n\nb = 2\n\$\$\n';
      parseBlocksForTest(partialDollar, streaming: true);
      parseBlocksForTest(fullDollar, streaming: true);
      final promotedDollar = parseBlocksForTest(fullDollar);
      clearMarkdownBlockCache();
      final freshDollar = parseBlocksForTest(fullDollar);
      expect(promotedDollar, freshDollar);
      expect(promotedDollar.single.kind, 'math');

      clearMarkdownBlockCache();
      const partialBracket = '\\[\na = 1\n\nb = 2\n';
      const fullBracket = '\\[\na = 1\n\nb = 2\n\\]\n';
      parseBlocksForTest(partialBracket, streaming: true);
      parseBlocksForTest(fullBracket, streaming: true);
      final promotedBracket = parseBlocksForTest(fullBracket);
      clearMarkdownBlockCache();
      final freshBracket = parseBlocksForTest(fullBracket);
      expect(promotedBracket, freshBracket);
      expect(promotedBracket.single.kind, 'math');

      final repeatedDollar = '\$\$ x\n' * 4000;
      final repeatedBracket = '\\[ x\n' * 4000;
      final sw = Stopwatch()..start();
      parseBlocksForTest(repeatedDollar);
      parseBlocksForTest(repeatedBracket);
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(500));
    },
  );

  // Review round 1 — UR-26 ANSI >4096 chars, rebuild caching, huge single line, CRLF overChars
  testWidgets(
    'virtualized code box preserves >4096-char ansi lines, caches rebuilds, handles huge lines and CRLF boundary',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final longAnsi = '\x1b[32m${'a' * 4993}TAILEND\x1b[0m';
      VirtualizedStepCodeBox.debugAnsiParseCount = 0;

      await tester.pumpWidget(
        _wrap(
          VirtualizedStepCodeBox(
            text: longAnsi,
            fontSize: 13,
            diffMode: false,
            maxHeight: 160,
            maxPreviewChars: 4000,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Show full'), findsOneWidget);
      await tester.tap(find.text('Show full'));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('TAILEND', findRichText: true),
        findsOneWidget,
      );
      final parsesAfterShowFull = VirtualizedStepCodeBox.debugAnsiParseCount;
      expect(parsesAfterShowFull, 2); // preview once + full once

      // Tapping Copy all triggers setState rebuild without re-parsing ANSI.
      await tester.tap(find.text('Copy all'));
      await tester.pump();
      expect(VirtualizedStepCodeBox.debugAnsiParseCount, parsesAfterShowFull);
      await tester.pump(const Duration(seconds: 2));

      // Huge single-line output (250 KB) renders and expands without hang/exception.
      final hugeLine = 'z' * 250000;
      await tester.pumpWidget(
        _wrap(
          VirtualizedStepCodeBox(
            text: hugeLine,
            fontSize: 13,
            diffMode: false,
            maxHeight: 160,
            maxPreviewChars: 20000,
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Show full'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // CRLF boundary: raw length > 2000, normalized length <= 2000 -> no "Show full".
      final crlfAtLimit = '${'a' * 19}\r\n' * 99;
      await tester.pumpWidget(
        _wrap(
          VirtualizedStepCodeBox(
            text: crlfAtLimit,
            fontSize: 13,
            diffMode: false,
            maxHeight: 160,
            maxPreviewChars: 2000,
          ),
        ),
      );
      await tester.pump();
      expect(crlfAtLimit.length, greaterThan(2000));
      expect(crlfAtLimit.replaceAll('\r\n', '\n').length, lessThanOrEqualTo(2000));
      expect(find.text('Show full'), findsNothing);
    },
  );

  // Review round 2 — unbounded maxColumn eviction, cumulative padding, surrogate/CJK tail width
  test('parseAnsiToTextSpans with maxColumn null handles >256K lines and caps padding', () {
    const baseStyle = TextStyle(fontSize: 13);
    final hugeSpans = parseAnsiToTextSpans(
      '${'a' * 260000}\nb',
      liveTerminal: false,
      baseStyle: baseStyle,
      isDark: true,
      maxColumn: null,
    );
    final hugeText = hugeSpans.map((s) => s.text ?? '').join();
    expect(hugeText.length, 260002);
    expect(hugeText, endsWith('\nb'));

    // Second newline evicts the oversized first line cleanly without negative history.
    final evictedSpans = parseAnsiToTextSpans(
      '${'a' * 260000}\nb\nc',
      liveTerminal: false,
      baseStyle: baseStyle,
      isDark: true,
      maxColumn: null,
    );
    expect(evictedSpans.map((s) => s.text ?? '').join(), 'b\nc');

    // Repeated ESC[256Cx cannot blow up a single line past _maxLinePaddingCells (4096) + text.
    final paddedSpans = parseAnsiToTextSpans(
      '\x1b[256Cx' * 500,
      liveTerminal: false,
      baseStyle: baseStyle,
      isDark: true,
      maxColumn: null,
    );
    final paddedText = paddedSpans.map((s) => s.text ?? '').join();
    expect(paddedText.length, lessThanOrEqualTo(4096 + 500));
  });

  testWidgets(
    'virtualized code box preserves surrogate boundary and widens non-ASCII tail estimate',
    (tester) async {
      final asciiLine = 'a' * 4049;
      final cjkLine = '${'a' * 2047}😀${'漢' * 2000}';
      expect(cjkLine.length, asciiLine.length);

      double boxWidth() => tester
          .getSize(
            find.descendant(
              of: find.byType(VirtualizedStepCodeBox),
              matching: find.byType(SelectionArea),
            ),
          )
          .width;

      await tester.pumpWidget(
        _wrap(
          VirtualizedStepCodeBox(
            text: asciiLine,
            fontSize: 13,
            diffMode: false,
            maxHeight: 160,
            maxPreviewChars: 5000,
          ),
        ),
      );
      await tester.pump();
      final asciiWidth = boxWidth();

      await tester.pumpWidget(
        _wrap(
          VirtualizedStepCodeBox(
            text: cjkLine,
            fontSize: 13,
            diffMode: false,
            maxHeight: 160,
            maxPreviewChars: 5000,
          ),
        ),
      );
      await tester.pump();
      final cjkWidth = boxWidth();

      expect(tester.takeException(), isNull);
      expect(cjkWidth, greaterThan(asciiWidth));
    },
  );
}
