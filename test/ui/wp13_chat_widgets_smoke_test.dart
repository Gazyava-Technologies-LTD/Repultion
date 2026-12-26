import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:agy_client/ui/widgets/swarm_panel.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/layout_fixtures.dart';
import '../helpers/test_controller.dart';

class _ConversationController extends LayoutSweepController {
  @override
  List<ChatStep> get activeSteps => [
    ...super.activeSteps,
    const ChatStep(
      index: 6,
      kind: ChatStepKind.plannerResponse,
      rawType: 'PLANNER_RESPONSE',
      status: 'DONE',
      text: 'Viewport settings updated.',
    ),
  ];
}

class _SwarmController extends LayoutSweepController {
  _SwarmController(this.directory);

  final String directory;

  @override
  String get activeCascadeId => directory;
}

const _command = ChatStep(
  index: 1,
  kind: ChatStepKind.runCommand,
  rawType: 'RUN_COMMAND',
  status: 'DONE',
  title: 'Run the desktop tests',
  text: 'flutter test --no-pub test/ui',
  subtitle: 'Desktop integration tests in the current workspace',
  exitCode: 2,
  thinkingDuration: Duration(seconds: 12),
  waitingForInteraction: true,
  requestedInteraction: {'runCommand': <String, dynamic>{}},
);

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  double scale = 1,
  Size size = const Size(1340, 860),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAgyTheme(
        brightness: Brightness.light,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: child,
    ),
  );
  await tester.pump();
}

Widget _panel(Widget child, {double width = 340, double height = 220}) =>
    Scaffold(
      body: Center(
        child: SizedBox(width: width, height: height, child: child),
      ),
    );

void main() {
  testWidgets('start chat shows the welcome at 920x620 and scale 2', (
    tester,
  ) async {
    final controller = LayoutSweepController();
    addTearDown(controller.dispose);
    controller.startServer();
    await pumpUntilRunning(tester, controller);
    await _pump(
      tester,
      AgyAppShell(controller: controller),
      scale: 2,
      size: const Size(920, 620),
    );

    expect(find.byType(ChatPage), findsOneWidget);
    expect(find.textContaining('Good to see you'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('active chat shows steps and expands changed files', (
    tester,
  ) async {
    final controller = _ConversationController();
    addTearDown(controller.dispose);
    controller.startServer();
    await pumpUntilRunning(tester, controller);
    controller.showConversation();
    await _pump(tester, AgyAppShell(controller: controller));

    expect(
      find.text('Viewport settings updated.', findRichText: true),
      findsOneWidget,
    );
    expect(find.text('Action requires approval'), findsOneWidget);
    final summary = find.text('1 file changed');
    final changedFile = find.widgetWithText(
      InkWell,
      'desktop_layout_preview.dart',
    );
    expect(summary, findsOneWidget);
    expect(changedFile, findsNothing);
    await tester.tap(summary);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(changedFile, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final (width, scale) in [
    (640.0, 1.0),
    (340.0, 1.0),
    (340.0, 1.3),
    (340.0, 2.0),
    (180.0, 2.0),
  ]) {
    testWidgets('command and approval fit at width $width and scale $scale', (
      tester,
    ) async {
      final decisions = <bool>[];
      await _pump(
        tester,
        _panel(
          SingleChildScrollView(
            child: ChatStepCard(
              step: _command,
              showThinking: true,
              codeFontSize: 13,
              onApproveInteraction: () => decisions.add(true),
              onRejectInteraction: () => decisions.add(false),
            ),
          ),
          width: width,
          height: 300,
        ),
        scale: scale,
        size: const Size(920, 620),
      );

      expect(find.text(_command.title), findsOneWidget);
      expect(find.text('Action requires approval'), findsOneWidget);
      expect(tester.takeException(), isNull);
      final deny = find.text('Deny');
      await tester.ensureVisible(deny);
      await tester.tap(deny);
      final allow = find.text('Allow');
      await tester.ensureVisible(allow);
      Focus.of(tester.element(allow)).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(decisions, [false, true]);
    });
  }

  for (final (width, scale) in [(640.0, 1.0), (340.0, 1.3), (340.0, 2.0)]) {
    testWidgets('work group expands at width $width and scale $scale', (
      tester,
    ) async {
      const step = ChatStep(
        index: 1,
        kind: ChatStepKind.codeAction,
        rawType: 'CODE_ACTION',
        status: 'DONE',
        title: 'Update the viewport defaults for the desktop application',
        text: 'desktop_layout_preview.dart',
        subtitle: '+123 -456',
        thinkingDuration: Duration(seconds: 4),
      );
      await _pump(
        tester,
        _panel(
          WorkStepsGroupCard(
            steps: const [step],
            showThinking: true,
            codeFontSize: 13,
            isActiveTurn: false,
          ),
          width: width,
        ),
        scale: scale,
        size: const Size(920, 620),
      );

      await tester.tap(find.textContaining('Worked for'));
      await tester.pumpAndSettle();
      expect(find.text(step.title), findsOneWidget);
      expect(find.text(step.text), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('swarm empty state fits a short 340px panel at scale 2', (
    tester,
  ) async {
    final controller = LayoutSweepController();
    addTearDown(controller.dispose);
    await _pump(
      tester,
      _panel(SwarmPanel(controller: controller), height: 150),
      scale: 2,
      size: const Size(920, 620),
    );

    expect(find.text('No active swarm in this conversation'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Refresh'));
    expect(find.text('Refresh').hitTestable(), findsOneWidget);
  });

  testWidgets('swarm overview shows the loaded goal and worker at scale 2', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('wp13_swarm_');
    addTearDown(() {
      File(p.join(directory.path, 'swarm', 'swarm.json')).deleteSync();
      File(p.join(directory.path, 'swarm', 'plan.json')).deleteSync();
      Directory(p.join(directory.path, 'swarm')).deleteSync();
      directory.deleteSync();
    });
    Directory(p.join(directory.path, 'swarm')).createSync();
    File(p.join(directory.path, 'swarm', 'swarm.json')).writeAsStringSync(
      '{"title":"Layout swarm","members":[{"name":"reviewer","state":"working"}]}',
    );
    File(p.join(directory.path, 'swarm', 'plan.json'))
        .writeAsStringSync('{"goal":{"title":"Review layouts"}}');
    debugSwarmBrainRoot = p.dirname(directory.path);
    addTearDown(() => debugSwarmBrainRoot = null);
    final controller = _SwarmController(p.basename(directory.path));
    addTearDown(controller.dispose);
    await tester.runAsync(() async {
      await _pump(
        tester,
        _panel(SwarmPanel(controller: controller), height: 550),
        scale: 2,
        size: const Size(920, 620),
      );
      final goal = find.text('Review layouts');
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (goal.evaluate().isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
      expect(goal, findsOneWidget);
      expect(find.text('Layout swarm'), findsOneWidget);
      expect(find.text('reviewer'), findsOneWidget);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('Review keeps scaled glyphs inside each code row', (tester) async {
    final file = ReviewDiffFile(
      uri: 'file:///workspace/layout.dart',
      filePath: 'layout.dart',
      fileName: 'layout.dart',
      displayDir: '',
      diff: computeUnifiedDiff('before\n', 'after\n'),
      collapsed: false,
    );
    for (final scale in [1.0, 1.3, 2.0]) {
      await _pump(
        tester,
        Scaffold(
          body: VirtualizedReviewDiffList(
            files: [file],
            fontSize: 12.5,
            expandAllHunks: true,
            onToggleFileCollapse: (_) {},
            onOpenFile: (_) {},
            onCopyPath: (_) {},
            onAddLineComment: (_, _, _, _) {},
          ),
        ),
        scale: scale,
      );
      for (final line in ['before', 'after']) {
        final code = find.text(line, findRichText: true);
        final paragraph = tester.renderObject<RenderParagraph>(code);
        final clip = tester.getRect(
          find.ancestor(of: code, matching: find.byType(ClipRect)).first,
        );
        final boxes = paragraph.getBoxesForSelection(
          TextSelection(baseOffset: 0, extentOffset: line.length),
        );
        expect(boxes, isNotEmpty);
        for (final box in boxes) {
          expect(paragraph.localToGlobal(box.toRect().topLeft).dy,
              greaterThanOrEqualTo(clip.top));
          expect(paragraph.localToGlobal(box.toRect().bottomRight).dy,
              lessThanOrEqualTo(clip.bottom));
        }
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('code is highlighted and review diff shows edited lines', (
    tester,
  ) async {
    final file = ReviewDiffFile(
      uri: 'file:///workspace/layout.dart',
      filePath: '/workspace/layout.dart',
      fileName: 'layout.dart',
      displayDir: 'lib',
      diff: computeUnifiedDiff('final before = 1;\n', 'final after = 2;\n'),
      collapsed: false,
    );
    await _pump(
      tester,
      Scaffold(
        body: Column(
          children: [
            const Expanded(
              child: HighlightedCodeViewer(
                content: 'final count = 42;',
                filePath: 'layout.dart',
                fontSize: 13,
              ),
            ),
            Expanded(
              child: VirtualizedReviewDiffList(
                files: [file],
                fontSize: 13,
                expandAllHunks: true,
                onToggleFileCollapse: (_) {},
                onOpenFile: (_) {},
                onCopyPath: (_) {},
                onAddLineComment: (_, _, _, _) {},
              ),
            ),
          ],
        ),
      ),
    );

    final code = find.textContaining('final count = 42;', findRichText: true);
    expect(code, findsOneWidget);
    final span = tester.widget<RichText>(code).text as TextSpan;
    final colors = <Color>{};
    span.visitChildren((child) {
      final color = child.style?.color;
      if (color != null) colors.add(color);
      return true;
    });
    expect(colors.length, greaterThan(1));
    expect(find.text('layout.dart'), findsOneWidget);
    expect(
      find.textContaining('final before = 1;', findRichText: true),
      findsOneWidget,
    );
    expect(
      find.textContaining('final after = 2;', findRichText: true),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
