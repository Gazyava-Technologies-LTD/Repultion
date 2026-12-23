import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_timeline_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/layout_fixtures.dart';

class _TurnNavTestController extends LayoutSweepController {
  _TurnNavTestController(this._steps) {
    showConversation();
  }

  final List<ChatStep> _steps;

  @override
  String activeCascadeId = 'main';

  @override
  ServerStatus get serverStatus => const ServerStatus(state: 'running', port: 7671);

  @override
  List<ChatStep> get activeSteps => _steps;
}

List<ChatStep> _buildThirtyTurns() {
  final steps = <ChatStep>[];
  var index = 0;
  for (var turn = 1; turn <= 30; turn++) {
    steps.add(
      ChatStep(
        index: index++,
        kind: ChatStepKind.userInput,
        rawType: 'USER_INPUT',
        status: 'CORTEX_STEP_STATUS_DONE',
        text: 'Turn $turn prompt',
      ),
    );
    // Realistic tool work group between user prompt and reply creates extra
    // entries whose separators and real heights cause large cumulative drift
    // when the navigator ignores separators, padding, or measured heights.
    steps.add(
      ChatStep(
        index: index++,
        kind: ChatStepKind.mcpTool,
        rawType: 'MCP_TOOL',
        status: 'CORTEX_STEP_STATUS_DONE',
        title: 'Inspect files for turn $turn',
        codeOrOutput: '{"ok": true}',
      ),
    );
    steps.add(
      ChatStep(
        index: index++,
        kind: ChatStepKind.plannerResponse,
        rawType: 'PLANNER_RESPONSE',
        status: 'CORTEX_STEP_STATUS_DONE',
        thinking: turn.isEven ? 'Reasoning about turn $turn\n${List.filled(6, 'detail line').join('\n')}' : '',
        text: turn.isOdd
            ? 'Turn $turn reply header\n\n```dart\n${List.filled(14, 'final v$turn = compute();').join('\n')}\n```'
            : 'Turn $turn short reply.',
      ),
    );
  }
  return steps;
}

void main() {
  testWidgets('turn navigator lands on the requested turn', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1100, 620);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final ctrl = _TurnNavTestController(_buildThirtyTurns());
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.dark,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: ChatPage(
            controller: ctrl,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            inspectorOpen: false,
            inspectorTab: InspectorTab.files,
            onOpenInspectorTab: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Initially at newest turn (Turn 30).
    expect(find.text('Turn 30 prompt').hitTestable(), findsOneWidget);
    expect(find.text('Turn 1 prompt').hitTestable(), findsNothing);
    expect(find.text('Turn 6 prompt').hitTestable(), findsNothing);

    final turn1Dot = find.byTooltip('Turn 1 of 30: Turn 1 prompt');
    final turn6Dot = find.byTooltip('Turn 6 of 30: Turn 6 prompt');
    expect(turn1Dot, findsOneWidget);
    expect(turn6Dot, findsOneWidget);

    final timelineRect = tester.getRect(find.byType(ChatTimelineView));

    // Click Turn 1 (oldest turn at top of conversation).
    await tester.tap(turn1Dot);
    await tester.pumpAndSettle();
    final turn1Text = find.text('Turn 1 prompt').hitTestable();
    expect(
      turn1Text,
      findsOneWidget,
      reason: 'Clicking Turn 1 must display Turn 1 prompt in the viewport',
    );
    final turn1Rect = tester.getRect(turn1Text);
    expect(turn1Rect.top, greaterThanOrEqualTo(timelineRect.top));
    expect(turn1Rect.bottom, lessThanOrEqualTo(timelineRect.bottom));

    // Click Turn 6 (middle turn requiring separators, padding and measured heights).
    await tester.tap(turn6Dot);
    await tester.pumpAndSettle();
    final turn6Text = find.text('Turn 6 prompt').hitTestable();
    expect(
      turn6Text,
      findsOneWidget,
      reason: 'Clicking Turn 6 must display Turn 6 prompt in the viewport',
    );
    final turn6Rect = tester.getRect(turn6Text);
    expect(turn6Rect.top, greaterThanOrEqualTo(timelineRect.top));
    expect(turn6Rect.bottom, lessThanOrEqualTo(timelineRect.bottom));
  });

  testWidgets(
    'ChatTimelineViewState.offsetForEntryId includes padding, separators and measured heights',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final scrollCtrl = SmoothScrollController(keepScrollOffset: false);
      addTearDown(scrollCtrl.dispose);
      final key = GlobalKey<ChatTimelineViewState>();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: ChatTimelineView(
              key: key,
              scopeId: 'offset_test',
              scrollController: scrollCtrl,
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
              separatorExtent: 10,
              entryIds: const ['newest', 'middle', 'oldest'],
              estimateExtent: (_) => 40,
              itemBuilder: (context, index) => SizedBox(
                height: switch (index) {
                  0 => 100, // newest (measured)
                  1 => 200, // middle (measured)
                  _ => 50, // oldest (measured)
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final state = key.currentState!;
      // padding.bottom = 16
      // newest: 16
      // middle: 16 + 100 + 10 = 126
      // oldest: 126 + 200 + 10 = 336
      expect(state.offsetForEntryId('newest'), closeTo(16.0, 1e-6));
      expect(state.offsetForEntryId('middle'), closeTo(126.0, 1e-6));
      expect(state.offsetForEntryId('oldest'), closeTo(336.0, 1e-6));
      expect(state.offsetForEntryId('missing'), isNull);
    },
  );
}
