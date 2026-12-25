import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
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

  List<ChatStep> _steps;

  @override
  String activeCascadeId = 'main';

  @override
  ServerStatus get serverStatus => const ServerStatus(state: 'running', port: 7671);

  @override
  List<ChatStep> get activeSteps => _steps;

  void replaceStepText(int stepIndex, String text) {
    final updated = List<ChatStep>.of(_steps);
    final old = updated[stepIndex];
    updated[stepIndex] = ChatStep(
      index: old.index,
      kind: old.kind,
      rawType: old.rawType,
      status: old.status,
      text: text,
      thinking: old.thinking,
      title: old.title,
      codeOrOutput: old.codeOrOutput,
    );
    _steps = updated;
    notifySlices(
      {ChangeSlice.mainConversation},
      shellVisible: false,
      lastError: lastError,
    );
  }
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
  tearDown(() {
    ChatTimelineEntry.debugEstimateComputeCount = 0;
  });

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

  testWidgets('ChatTimelineView handles empty entryIds safely', (tester) async {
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
            scopeId: 'empty_test',
            scrollController: scrollCtrl,
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            entryIds: const [],
            estimateExtent: (_) => 40,
            itemBuilder: (_, _) => const SizedBox(height: 40),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final state = key.currentState!;
    expect(state.offsetForEntryId('any'), isNull);
    expect(state.ensureEntryVisible('any'), isFalse);
  });

  testWidgets(
    'ensureEntryVisible handles missing, unmounted and partially visible ids',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 400);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final scrollCtrl = SmoothScrollController(keepScrollOffset: false);
      addTearDown(scrollCtrl.dispose);
      final key = GlobalKey<ChatTimelineViewState>();
      final ids = [for (var i = 0; i < 40; i++) 'entry_$i'];

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: ChatTimelineView(
              key: key,
              scopeId: 'visibility_test',
              scrollController: scrollCtrl,
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
              separatorExtent: 10,
              entryIds: ids,
              estimateExtent: (_) => 100,
              itemBuilder: (_, index) => SizedBox(
                height: 100,
                child: Text('Item $index'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final state = key.currentState!;
      expect(state.ensureEntryVisible('missing'), isFalse);
      expect(state.ensureEntryVisible('entry_39'), isFalse);

      // In a 400px reverse viewport with padding.bottom = 16 and item stride 110,
      // entry_3 spans [346, 446] from the bottom, so its top edge is clipped.
      final timelineRect = tester.getRect(find.byType(ChatTimelineView));
      final partialRectBefore = tester.getRect(find.text('Item 3'));
      expect(partialRectBefore.top, lessThan(timelineRect.top));
      expect(partialRectBefore.bottom, greaterThan(timelineRect.top));

      expect(
        state.ensureEntryVisible(
          'entry_3',
          alignment: 1.0,
          duration: Duration.zero,
        ),
        isTrue,
      );
      await tester.pumpAndSettle();

      final partialRectAfter = tester.getRect(find.text('Item 3'));
      expect(partialRectAfter.top, greaterThanOrEqualTo(timelineRect.top - 1e-6));
      expect(
        partialRectAfter.bottom,
        lessThanOrEqualTo(timelineRect.bottom + 1e-6),
      );
    },
  );

  testWidgets(
    'turn navigator stays aligned when sibling heights grow across frames after jump',
    (tester) async {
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

      final timelineRect = tester.getRect(find.byType(ChatTimelineView));
      final turn6Dot = find.byTooltip('Turn 6 of 30: Turn 6 prompt');
      await tester.tap(turn6Dot);
      await tester.pump();
      await tester.pump();

      // Grow Turn 6's reply (directly below Turn 6 prompt in reverse order)
      // across two consecutive post-jump frames. Turn 6 is step index 15, its
      // planner response is step index 17.
      ctrl.replaceStepText(
        17,
        List.generate(14, (i) => 'Expanded reply batch 1 line $i').join('\n'),
      );
      await tester.pump();
      ctrl.replaceStepText(
        17,
        List.generate(26, (i) => 'Expanded reply batch 2 line $i').join('\n'),
      );
      await tester.pumpAndSettle();

      final turn6Text = find.text('Turn 6 prompt').hitTestable();
      expect(turn6Text, findsOneWidget);
      final turn6Rect = tester.getRect(turn6Text);
      expect(turn6Rect.top, greaterThanOrEqualTo(timelineRect.top));
      expect(turn6Rect.bottom, lessThanOrEqualTo(timelineRect.bottom));
    },
  );

  test(
    'ChatTimelineEntry.estimateExtent invalidates Expando cache for textScale 1.0 -> 1.1',
    () {
      final step = ChatStep(
        index: 0,
        kind: ChatStepKind.plannerResponse,
        rawType: 'PLANNER_RESPONSE',
        status: 'CORTEX_STEP_STATUS_DONE',
        text: 'Line one\nLine two\nLine three',
      );
      final entry = ChatTimelineEntry.single(step);

      ChatTimelineEntry.debugEstimateComputeCount = 0;
      final scale10 = entry.estimateExtent(
        width: 600,
        textScale: 1.0,
        isActiveTurn: false,
        showActionBar: true,
      );
      expect(ChatTimelineEntry.debugEstimateComputeCount, 1);

      ChatTimelineEntry.debugEstimateComputeCount = 0;
      final scale11 = entry.estimateExtent(
        width: 600,
        textScale: 1.1,
        isActiveTurn: false,
        showActionBar: true,
      );
      expect(
        ChatTimelineEntry.debugEstimateComputeCount,
        1,
        reason: 'Changing textScale from 1.0 to 1.1 must recompute extent',
      );
      expect(scale11, greaterThan(scale10));

      final group = ChatTimelineEntry.workGroup(
        [
          ChatStep(
            index: 1,
            kind: ChatStepKind.mcpTool,
            rawType: 'MCP_TOOL',
            status: 'CORTEX_STEP_STATUS_DONE',
            title: 'Tool call',
          ),
        ],
        focusTitle: 'Working',
      );
      ChatTimelineEntry.debugEstimateComputeCount = 0;
      final group10 = group.estimateExtent(
        width: 600,
        textScale: 1.0,
        isActiveTurn: true,
        showActionBar: false,
      );
      expect(ChatTimelineEntry.debugEstimateComputeCount, 1);

      ChatTimelineEntry.debugEstimateComputeCount = 0;
      final group11 = group.estimateExtent(
        width: 600,
        textScale: 1.1,
        isActiveTurn: true,
        showActionBar: false,
      );
      expect(ChatTimelineEntry.debugEstimateComputeCount, 1);
      expect(group11, greaterThan(group10));
    },
  );
}
