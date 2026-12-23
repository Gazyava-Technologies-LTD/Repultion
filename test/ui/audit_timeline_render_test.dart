import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/rich_renderers.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

double _mermaidScale(WidgetTester tester) {
  final transform = tester.widget<Transform>(
    find
        .descendant(
          of: find.byType(InteractiveViewer),
          matching: find.byType(Transform),
        )
        .first,
  );
  return transform.transform.getMaxScaleOnAxis();
}

void main() {
  testWidgets('running step in history does not keep the group live', (
    tester,
  ) async {
    expect(formatThoughtDuration(const Duration(hours: 72)), '3d');
    expect(formatThoughtDuration(const Duration(minutes: 125)), '2h 5m');
    expect(formatThoughtDuration(const Duration(hours: 2)), '2h');
    expect(formatThoughtDuration(const Duration(hours: 25)), '1d 1h');

    final threeDaysAgo = DateTime.now().subtract(const Duration(hours: 72));
    final staleRun = ChatStep(
      index: 1,
      kind: ChatStepKind.runCommand,
      rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
      status: 'CORTEX_STEP_STATUS_RUNNING',
      title: 'Run Command',
      text: 'sleep 10',
      startedAt: threeDaysAgo,
    );
    final staleThinking = ChatStep(
      index: 2,
      kind: ChatStepKind.plannerResponse,
      rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
      status: 'CORTEX_STEP_STATUS_RUNNING',
      thinking: 'Considering options',
      startedAt: threeDaysAgo,
    );

    final timers = <Timer>[];
    await runZoned(
      () async {
        await tester.pumpWidget(
          _wrap(
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                WorkStepsGroupCard(
                  steps: [staleRun],
                  showThinking: true,
                  codeFontSize: 13,
                  isActiveTurn: false,
                  conversationRunning: false,
                ),
                ChatStepCard(
                  step: staleThinking,
                  showThinking: true,
                  codeFontSize: 13,
                  conversationRunning: false,
                ),
                ChatStepCard(
                  step: staleRun,
                  showThinking: true,
                  codeFontSize: 13,
                  conversationRunning: false,
                ),
              ],
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(ChatRunningIndicator), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.textContaining('Working…'), findsNothing);
        expect(find.textContaining('4320m'), findsNothing);
        expect(find.textContaining('Thinking'), findsNothing);
        expect(find.text('Thought process'), findsOneWidget);
        expect(timers.where((t) => t.isActive), isEmpty);

        // Expand the stale group and verify inner step rows do not spin either.
        await tester.tap(find.byType(InkWell).first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(ChatRunningIndicator), findsNothing);

        // A genuinely running conversation keeps the running step group live.
        await tester.pumpWidget(
          _wrap(
            WorkStepsGroupCard(
              steps: [staleRun],
              showThinking: true,
              codeFontSize: 13,
              isActiveTurn: false,
              conversationRunning: true,
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(ChatRunningIndicator), findsOneWidget);
      },
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createPeriodicTimer(zone, duration, callback);
          timers.add(timer);
          return timer;
        },
      ),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('mouse wheel over mermaid scrolls the timeline and does not zoom', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final graph = parseMermaidDiagram(
      'flowchart TD\nA[Start] --> B[Middle] --> C[End]',
    );

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 600,
          height: 500,
          child: ListView(
            controller: controller,
            children: [
              const SizedBox(height: 120),
              NativeMermaidCanvas(graph: graph),
              const SizedBox(height: 800),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final viewerCenter = tester.getCenter(find.byType(InteractiveViewer));
    expect(_mermaidScale(tester), closeTo(1.0, 1e-6));
    expect(controller.offset, 0.0);

    // Plain mouse wheel scrolls the timeline and leaves Mermaid scale unchanged.
    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        position: viewerCenter,
        scrollDelta: const Offset(0, 120),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.offset, greaterThan(0.0));
    expect(_mermaidScale(tester), closeTo(1.0, 1e-6));

    final offsetAfterPlainWheel = controller.offset;

    // Ctrl + mouse wheel zooms Mermaid without scrolling the timeline.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    addTearDown(() async {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    });
    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        position: viewerCenter,
        scrollDelta: const Offset(0, -100),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.offset, closeTo(offsetAfterPlainWheel, 1e-6));
    expect(_mermaidScale(tester), greaterThan(1.0));
  });
}
