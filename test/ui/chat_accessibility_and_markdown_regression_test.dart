import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/rich_renderers.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/layout_fixtures.dart';

ThemeData _theme(Brightness brightness) => buildAgyTheme(
  brightness: brightness,
  seedColor: const Color(kAgyDefaultSeedArgb),
);

Widget _app(
  Widget child, {
  double scale = 1,
  Brightness brightness = Brightness.light,
  bool disableAnimations = true,
}) => MaterialApp(
  theme: _theme(brightness),
  builder: (context, navigator) => MediaQuery(
    data: MediaQuery.of(context).copyWith(
      textScaler: TextScaler.linear(scale),
      disableAnimations: disableAnimations,
    ),
    child: navigator!,
  ),
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

Widget _card(
  ChatStep step, {
  VoidCallback? onEditMessage,
  bool conversationRunning = false,
}) => ChatStepCard(
  step: step,
  showThinking: true,
  codeFontSize: 13,
  conversationRunning: conversationRunning,
  onEditMessage: onEditMessage,
);

const _running = ChatStep(
  index: 1,
  kind: ChatStepKind.plannerResponse,
  rawType: 'PLANNER_RESPONSE',
  status: 'RUNNING',
  thinking: 'Considering the next step',
);

Future<void> _tabTo(WidgetTester tester, Finder target) async {
  final element = tester.element(target);
  bool hasFocus() =>
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<InkWell>() ==
      element.widget;
  for (var i = 0; i < 12 && !hasFocus(); i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  expect(hasFocus(), isTrue);
}

void main() {
  testWidgets('CHAT-11 streams an incomplete table row safely', (tester) async {
    for (final row in [
      '|',
      '| cell',
      '| cell |',
      '| cell | value',
      '| cell | value |',
    ]) {
      await tester.pumpWidget(
        _app(AgyMarkdownView(data: '| One | Two |\n| --- | --- |\n$row')),
      );
      expect(tester.takeException(), isNull, reason: row);
    }
    expect(find.text('value', findRichText: true), findsOneWidget);
  });

  for (final brightness in Brightness.values) {
    testWidgets('CHAT-12 scaled chat headers and list marker in $brightness', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(920, 620);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final long = List.filled(24, 'A long notification').join(' ');
      await tester.pumpWidget(
        _app(
          _card(
            ChatStep(
              index: 1,
              kind: ChatStepKind.notifyUser,
              rawType: 'NOTIFY_USER',
              status: 'DONE',
              title: long,
              text: '1000. List item\n\n```dart $long\nreturn 1;\n```',
            ),
          ),
          scale: 2,
          brightness: brightness,
        ),
      );
      expect(tester.takeException(), isNull);
      final marker = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.text('1000.'),
          matching: find.byType(RichText),
        ),
      );
      expect(
        marker
            .getBoxesForSelection(
              const TextSelection(baseOffset: 0, extentOffset: 5),
            )
            .map((box) => box.top)
            .toSet(),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
    });

    test('CHAT-14 all syntax token colors meet AA in $brightness', () {
      final scheme = _theme(brightness).colorScheme;
      const line = 'return Example call() 42 "text" @annotation // comment';
      final spans = highlightCodeLine(line, brightness: brightness);
      final colors = spans.map((span) => span.style!.color!).toSet();
      expect(colors, hasLength(8));
      for (final background in [scheme.surface, scheme.surfaceContainerLow]) {
        for (final color in colors) {
          final a = color.computeLuminance();
          final b = background.computeLuminance();
          expect(
            (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05),
            greaterThanOrEqualTo(4.5),
            reason: '$color on $background',
          );
        }
      }
    });
  }

  testWidgets('CHAT-13 hidden message action ignores taps and reveals on Tab', (
    tester,
  ) async {
    var edits = 0;
    await tester.pumpWidget(
      _app(
        _card(
          const ChatStep(
            index: 1,
            kind: ChatStepKind.userInput,
            rawType: 'USER_INPUT',
            status: 'DONE',
            text: 'Message',
          ),
          onEditMessage: () => edits++,
        ),
      ),
    );
    final editAction = find.descendant(
      of: find.byTooltip('Edit & resend message'),
      matching: find.byType(InkWell),
    );
    final opacity = find.ancestor(
      of: editAction,
      matching: find.byType(AnimatedOpacity),
    );
    expect(tester.widget<AnimatedOpacity>(opacity).opacity, 0);
    await tester.tapAt(
      tester.getCenter(find.byTooltip('Edit & resend message')),
    );
    await tester.pump();
    expect(edits, 0);
    await _tabTo(tester, editAction);
    expect(tester.widget<AnimatedOpacity>(opacity).opacity, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(edits, 1);
  });

  testWidgets(
    'CHAT-13 Markdown file link and image preview activate from keyboard',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'repultion-markdown-',
      );
      addTearDown(() async {
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        PathAccessException? lastError;
        final cleanupDeadline = Stopwatch()..start();
        while (cleanupDeadline.elapsed < const Duration(seconds: 10)) {
          try {
            if (directory.existsSync()) directory.deleteSync(recursive: true);
            return;
          } on PathAccessException catch (e) {
            lastError = e;
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
        }
        if (lastError != null) {
          throw PathAccessException(
            directory.path,
            lastError.osError ?? const OSError(),
            'Failed to delete temp dir within 10s: ${lastError.message}',
          );
        }
      });
      final image = File('${directory.path}/preview.png')
        ..writeAsBytesSync(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC',
          ),
        );
      String? opened;
      await tester.runAsync(() async {
        await tester.pumpWidget(
          _app(
            AgyMarkdownView(
              data:
                  '[Open file](file:///src/example.dart)\n\n![Preview](${image.uri})',
              onOpenFile: (value) => opened = value,
            ),
          ),
        );
        await _tabTo(tester, find.widgetWithText(InkWell, 'Open file'));
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        expect(opened, 'file:///src/example.dart');
        final imgStopwatch = Stopwatch()..start();
        while (find.byType(Image).evaluate().isEmpty) {
          if (imgStopwatch.elapsed >= const Duration(seconds: 10)) {
            throw TimeoutException(
              'Local image verification did not complete within 10s',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        await _tabTo(
          tester,
          find.descendant(
            of: find.byWidgetPredicate(
              (widget) =>
                  widget is Semantics && widget.properties.label == 'Preview',
            ),
            matching: find.byType(InkWell),
          ),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        final dialogStopwatch = Stopwatch()..start();
        while (find.byType(Dialog).evaluate().isEmpty) {
          if (dialogStopwatch.elapsed >= const Duration(seconds: 10)) {
            throw TimeoutException(
              'Image preview dialog did not open within 10s',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
    },
  );

  testWidgets('CHAT-13 closing chat search restores composer focus', (
    tester,
  ) async {
    final controller = LayoutSweepController();
    addTearDown(controller.dispose);
    controller.startServer();
    controller.showConversation();
    tester.view.physicalSize = const Size(1340, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: _theme(Brightness.light),
        home: AgyAppShell(controller: controller),
      ),
    );
    final composer = find.widgetWithText(
      TextField,
      'Ask anything, @ to mention, / for actions',
    );
    await tester.tap(composer);
    await tester.pump();
    final composerFocus = tester
        .widget<EditableText>(
          find.descendant(of: composer, matching: find.byType(EditableText)),
        )
        .focusNode;
    expect(composerFocus.hasPrimaryFocus, isTrue);

    for (final useEscape in [true, false]) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Search in conversation…'), findsOneWidget);
      expect(composerFocus.hasPrimaryFocus, isFalse);
      if (useEscape) {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      } else {
        await tester.tap(find.byTooltip('Close search (Esc)'));
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Search in conversation…'), findsNothing);
      expect(composerFocus.hasPrimaryFocus, isTrue);
    }
  });

  testWidgets('CHAT-15 reduced motion stops continuous spinner frames', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        Column(
          children: [
            _card(_running, conversationRunning: true),
            const WorkStepsGroupCard(
              steps: [_running],
              showThinking: true,
              codeFontSize: 13,
              isActiveTurn: true,
            ),
          ],
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('CHAT-16 chained Mermaid edges and scaled canvas', (
    tester,
  ) async {
    final graph = parseMermaidDiagram('flowchart TD\nA --> B --> C');
    expect(graph.edges.map((edge) => '${edge.from}->${edge.to}'), [
      'A->B',
      'B->C',
    ]);
    final labeled = parseMermaidDiagram(
      'flowchart LR\nA[Start] -->|next| B{Choice} ==> C((End))',
    );
    expect(labeled.edges.map((edge) => edge.label), ['next', '']);
    expect(labeled.edges.last.thick, isTrue);
    expect(labeled.nodes.map((node) => node.label), ['Start', 'Choice', 'End']);
    double previousHeight = 0;
    for (final scale in [1.0, 1.3, 2.0]) {
      await tester.pumpWidget(
        _app(NativeMermaidCanvas(graph: graph), scale: scale),
      );
      final canvas = find
          .descendant(
            of: find.byType(NativeMermaidCanvas),
            matching: find.byType(CustomPaint),
          )
          .last;
      final height = tester.getSize(canvas).height;
      expect(height, greaterThan(previousHeight));
      previousHeight = height;
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('CHAT-17 elapsed timers pause and resume with TickerMode', (
    tester,
  ) async {
    final timers = <Timer>[];
    final step = ChatStep(
      index: 1,
      kind: ChatStepKind.plannerResponse,
      rawType: 'PLANNER_RESPONSE',
      status: 'RUNNING',
      thinking: 'Thinking',
      startedAt: DateTime.now(),
    );
    Future<void> pump(bool enabled) => tester.pumpWidget(
      _app(
        TickerMode(
          enabled: enabled,
          child: Column(
            children: [
              _card(step, conversationRunning: true),
              WorkStepsGroupCard(
                steps: [step],
                showThinking: true,
                codeFontSize: 13,
                isActiveTurn: true,
                focusTitle: 'Investigating',
              ),
            ],
          ),
        ),
      ),
    );
    await runZoned(
      () async {
        await pump(true);
        expect(timers.where((timer) => timer.isActive), hasLength(2));
        await pump(false);
        expect(timers.where((timer) => timer.isActive), isEmpty);
        await tester.pump(const Duration(seconds: 2));
        await pump(true);
        expect(timers.where((timer) => timer.isActive), hasLength(2));
        await tester.pumpWidget(const SizedBox.shrink());
        expect(timers.where((timer) => timer.isActive), isEmpty);
      },
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createPeriodicTimer(zone, duration, callback);
          timers.add(timer);
          return timer;
        },
      ),
    );
  });

  testWidgets(
    'CHAT-17 Copy feedback restarts on repeat and cancels on disposal',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        _app(const AgyMarkdownView(data: '```dart\nreturn 1;\n```')),
      );
      await tester.tap(find.text('Copy'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Copied'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.text('Copied'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 900));
      expect(find.text('Copy'), findsOneWidget);
      await tester.tap(find.text('Copy'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Inline code spans use translucent background so selection highlight stays visible',
    (tester) async {
      for (final brightness in [Brightness.dark, Brightness.light]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(brightness),
            home: const Scaffold(
              body: AgyMarkdownView(
                data: 'Call `CreateCitcWorkspace` and `Cog*` here.',
              ),
            ),
          ),
        );
        final richTexts = tester.widgetList<RichText>(find.byType(RichText));
        TextStyle? codeStyle;
        for (final rt in richTexts) {
          rt.text.visitChildren((span) {
            if (span is TextSpan && span.text == 'CreateCitcWorkspace') {
              codeStyle = span.style;
              return false;
            }
            return true;
          });
          if (codeStyle != null) break;
        }
        expect(codeStyle, isNotNull);
        expect(codeStyle!.backgroundColor, isNotNull);
        expect(
          codeStyle!.backgroundColor!.a,
          lessThan(0.3),
          reason:
              'Opaque TextStyle.backgroundColor paints over RenderParagraph selection highlight ($brightness)',
        );
      }
    },
  );
}
