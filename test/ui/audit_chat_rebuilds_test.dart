import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/pages/chat/timeline.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/chat_timeline_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/layout_fixtures.dart';

class _RebuildTestController extends LayoutSweepController {
  _RebuildTestController(this._steps, {this.running = false}) {
    showConversation();
  }

  List<ChatStep> _steps;
  final bool running;

  @override
  String activeCascadeId = 'main';

  @override
  ServerStatus get serverStatus => const ServerStatus(state: 'running', port: 7671);

  @override
  List<ChatStep> get activeSteps => _steps;

  @override
  bool get activeIsRunning => running;

  @override
  bool get activeGenerating => running;

  void streamUpdateStep(int stepIndex, String text) {
    final updated = List<ChatStep>.of(_steps);
    final old = updated[stepIndex];
    updated[stepIndex] = ChatStep(
      index: old.index,
      kind: old.kind,
      rawType: old.rawType,
      status: 'CORTEX_STEP_STATUS_RUNNING',
      text: text,
    );
    _steps = updated;
    notifySlices(
      {ChangeSlice.mainConversation},
      shellVisible: false,
      lastError: lastError,
    );
  }
}

List<ChatStep> _buildConversation(int entryCount) {
  return List.generate(entryCount, (index) {
    final isUser = index.isEven;
    return ChatStep(
      index: index,
      kind: isUser ? ChatStepKind.userInput : ChatStepKind.plannerResponse,
      rawType: isUser ? 'USER_INPUT' : 'PLANNER_RESPONSE',
      status: 'CORTEX_STEP_STATUS_DONE',
      text: isUser
          ? 'User turn ${index ~/ 2 + 1}: explain step $index in detail'
          : 'Assistant reply $index line 1\nAssistant reply $index line 2',
    );
  });
}

Widget _wrapPage(_RebuildTestController controller) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: true),
    child: child!,
  ),
  home: Scaffold(
    body: ChatPage(
      controller: controller,
      sidebarCollapsed: false,
      onToggleSidebar: () {},
      inspectorOpen: false,
      inspectorTab: InspectorTab.files,
      onOpenInspectorTab: (_) {},
    ),
  ),
);

void main() {
  tearDown(() {
    ChatTimelineEntry.debugEstimateComputeCount = 0;
  });

  testWidgets('keystroke in long conversation rebuilds only the composer', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1100, 760);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final ctrl = _RebuildTestController(_buildConversation(200));
    addTearDown(ctrl.dispose);

    final rebuilds = <Type, int>{
      ChatTimelineView: 0,
      ConversationTurnNavigator: 0,
      ChatStepCard: 0,
      ChatComposer: 0,
    };
    final previous = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      previous?.call(element, builtOnce);
      final type = element.widget.runtimeType;
      if (rebuilds.containsKey(type)) {
        rebuilds[type] = rebuilds[type]! + 1;
      }
    };
    try {
      await tester.pumpWidget(_wrapPage(ctrl));
      await tester.pumpAndSettle();

      // Confirm observer tracks the mounted widgets before measuring keystroke.
      expect(rebuilds[ChatTimelineView], greaterThan(0));
      expect(rebuilds[ConversationTurnNavigator], greaterThan(0));
      expect(rebuilds[ChatStepCard], greaterThan(0));
      expect(rebuilds[ChatComposer], greaterThan(0));

      rebuilds.updateAll((_, _) => 0);

      // Type the first character (triggers _hasInput false -> true composer rebuild).
      await tester.enterText(find.byType(TextField), 'a');
      await tester.pump();
      expect(ctrl.getDraftText('main'), 'a');
      expect(rebuilds[ChatTimelineView], 0);
      expect(rebuilds[ConversationTurnNavigator], 0);
      expect(rebuilds[ChatStepCard], 0);
      expect(rebuilds[ChatComposer], greaterThan(0));

      rebuilds.updateAll((_, _) => 0);

      // Type a second character on the same line.
      await tester.enterText(find.byType(TextField), 'ab');
      await tester.pump();
      expect(ctrl.getDraftText('main'), 'ab');
      expect(rebuilds[ChatTimelineView], 0);
      expect(rebuilds[ConversationTurnNavigator], 0);
      expect(rebuilds[ChatStepCard], 0);

      // Direct draft update must not rebuild timeline or turn navigator either.
      ctrl.setDraftText('main', 'abc');
      await tester.pump();
      expect(rebuilds[ChatTimelineView], 0);
      expect(rebuilds[ConversationTurnNavigator], 0);
      expect(rebuilds[ChatStepCard], 0);
    } finally {
      debugOnRebuildDirtyWidget = previous;
    }
  });

  testWidgets('stream tick re-estimates only the changed step', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1100, 760);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final steps = _buildConversation(2000);
    final ctrl = _RebuildTestController(steps, running: true);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(_wrapPage(ctrl));
    await tester.pump();
    await tester.pump();

    // Update an offscreen (unmeasured) step to prove the single changed step
    // is recomputed while the other 1999 entries hit the Expando cache.
    const changedIndex = 1000;
    ChatTimelineEntry.debugEstimateComputeCount = 0;
    ctrl.streamUpdateStep(
      changedIndex,
      'Streamed update ${List.filled(10, 'token').join(' ')}',
    );
    await tester.pump();

    expect(
      ChatTimelineEntry.debugEstimateComputeCount,
      1,
      reason: 'Only the changed step should recompute its extent estimate',
    );

    // Changing width bucket or text scale invalidates only when recomputed.
    final entry = ChatTimelineEntry.single(ctrl.activeSteps[changedIndex]);
    ChatTimelineEntry.debugEstimateComputeCount = 0;
    final cachedAgain = entry.estimateExtent(
      width: 600,
      textScale: 1.0,
      isActiveTurn: false,
      showActionBar: true,
    );
    expect(cachedAgain, greaterThan(0));
    expect(ChatTimelineEntry.debugEstimateComputeCount, 1);

    ChatTimelineEntry.debugEstimateComputeCount = 0;
    final sameBucket = ChatTimelineEntry.single(
      ctrl.activeSteps[changedIndex],
    ).estimateExtent(
      width: 603,
      textScale: 1.0,
      isActiveTurn: false,
      showActionBar: true,
    );
    expect(sameBucket, cachedAgain);
    expect(ChatTimelineEntry.debugEstimateComputeCount, 0);

    ChatTimelineEntry.debugEstimateComputeCount = 0;
    final differentWidth = entry.estimateExtent(
      width: 720,
      textScale: 1.0,
      isActiveTurn: false,
      showActionBar: true,
    );
    expect(differentWidth, greaterThan(0));
    expect(ChatTimelineEntry.debugEstimateComputeCount, 1);
  });

  testWidgets(
    'measuring rendered heights updates scrollbar without rebuilding SliverList',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(920, 640);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final scrollCtrl = SmoothScrollController(keepScrollOffset: false);
      addTearDown(scrollCtrl.dispose);
      final key = GlobalKey<ChatTimelineViewState>();
      final rail = find.byKey(const ValueKey('chat_timeline_scrollbar'));
      TimelineScrollbarMetrics scrollbarMetrics() =>
          (tester.widget<CustomPaint>(rail).painter!
                  as TimelineScrollbarPainter)
              .metrics;

      final ids = [for (var i = 0; i < 60; i++) 'entry_$i'];
      double? offset1Before;
      double? offset2Before;
      var timelineStateBuilds = 0;
      var scrollViewRebuilds = 0;
      final previous = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (element, builtOnce) {
        previous?.call(element, builtOnce);
        if (element.widget is ChatTimelineView) timelineStateBuilds++;
        if (element.widget is CustomScrollView) scrollViewRebuilds++;
      };
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAgyTheme(
              brightness: Brightness.dark,
              seedColor: const Color(kAgyDefaultSeedArgb),
            ),
            home: Scaffold(
              body: ChatTimelineView(
                key: key,
                scopeId: 'measure_test',
                scrollController: scrollCtrl,
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                entryIds: ids,
                estimateExtent: (_) => 40,
                itemBuilder: (context, index) {
                  // Captured during frame 1 layout, strictly before the
                  // post-frame measurement callback applies real heights.
                  if (index == 0 && offset1Before == null) {
                    offset1Before = key.currentState?.offsetForEntryId(
                      'entry_1',
                    );
                    offset2Before = key.currentState?.offsetForEntryId(
                      'entry_2',
                    );
                  }
                  return SizedBox(height: index.isEven ? 120 : 80);
                },
              ),
            ),
          ),
        );
        // Frame 1 painted the scrollbar using the estimate-40 prefix sums.
        final metricsBefore = scrollbarMetrics();
        const estimatedTotalExtent = 60 * 40.0 + 59 * 10.0 + 30.0;
        expect(offset1Before, closeTo(16.0 + 40.0 + 10.0, 1e-6));
        expect(offset2Before, closeTo(16.0 + 2 * (40.0 + 10.0), 1e-6));
        expect(
          metricsBefore.thumbRect.height,
          closeTo(metricsBefore.trackRect.height * 640.0 / estimatedTotalExtent, 1e-4),
        );

        final stateBuildsAfterFirstFrame = timelineStateBuilds;
        final scrollRebuildsAfterFirstFrame = scrollViewRebuilds;
        await tester.pump();
        await tester.pump();

        expect(
          timelineStateBuilds,
          stateBuildsAfterFirstFrame,
          reason: 'Measured height updates must not call setState on ChatTimelineView',
        );
        expect(
          scrollViewRebuilds,
          scrollRebuildsAfterFirstFrame,
          reason: 'Measured height updates must not rebuild CustomScrollView/SliverList',
        );

        final state = key.currentState!;
        expect(state.offsetForEntryId('entry_0'), closeTo(16.0, 1e-6));
        expect(state.offsetForEntryId('entry_1'), closeTo(146.0, 1e-6));
        expect(state.offsetForEntryId('entry_2'), closeTo(236.0, 1e-6));
        expect(state.offsetForEntryId('entry_3'), closeTo(366.0, 1e-6));

        final metricsAfter = scrollbarMetrics();
        // entry_59 is far offscreen (unmeasured), so its extent remains 40.0.
        final measuredTotalExtent =
            state.offsetForEntryId('entry_59')! + 40.0 + 14.0;
        expect(measuredTotalExtent, greaterThan(estimatedTotalExtent));
        expect(metricsAfter.thumbRect.height, lessThan(metricsBefore.thumbRect.height));
        expect(metricsAfter.thumbRect.top, greaterThan(metricsBefore.thumbRect.top));
        expect(
          metricsAfter.thumbRect.height,
          closeTo(metricsAfter.trackRect.height * 640.0 / measuredTotalExtent, 1e-4),
        );
      } finally {
        debugOnRebuildDirtyWidget = previous;
      }
    },
  );
}
