import 'package:agy_client/core/models.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/pages/inspector/review.dart';
import 'package:agy_client/ui/pages/inspector/review_cache.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/shell/layout.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_timeline_view.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _SmoothnessTestController extends HermeticTestController {
  _SmoothnessTestController()
    : super(
        backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
      );

  @override
  String? get activeCascadeId => 'smooth-conv';

  List<FileDiffItem> _diffs = const [];

  @override
  List<FileDiffItem> get activeDiffs => _diffs;

  void setDiffs(List<FileDiffItem> diffs) {
    _diffs = diffs;
    notifyListeners();
  }

  @override
  Future<void> refreshActiveDiffs() async {}
}

String _sampleFile(int index, {required bool modified}) {
  final b = StringBuffer();
  for (var i = 0; i < 400; i++) {
    if (modified && (i == 10 || i == 120)) {
      b.writeln('  final updated_$index = $i + 1;');
    } else {
      b.writeln('  final line_${index}_$i = compute($i);');
    }
  }
  return b.toString();
}

/// Counts how many times its child performs layout.
class _LayoutCounter extends StatefulWidget {
  const _LayoutCounter({
    required this.onLayout,
    required this.child,
  });

  final VoidCallback onLayout;
  final Widget child;

  @override
  State<_LayoutCounter> createState() => _LayoutCounterState();
}

class _LayoutCounterState extends State<_LayoutCounter> {
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      widget.onLayout();
      return widget.child;
    },
  );
}

class _StatefulProbe extends StatefulWidget {
  const _StatefulProbe({super.key, required this.onInit, this.child});

  final VoidCallback onInit;
  final Widget? child;

  @override
  State<_StatefulProbe> createState() => _StatefulProbeState();
}

class _StatefulProbeState extends State<_StatefulProbe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) =>
      widget.child ??
      const ColoredBox(
        color: Colors.teal,
        child: Center(child: Text('Inspector probe')),
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PacedClock and FramePaceGovernor', () {
    test('strideFor aligns 60-180Hz displays cleanly to ~60/72 FPS', () {
      FramePace.instance.reset();
      addTearDown(FramePace.instance.reset);

      expect(
        FramePace.instance.strideFor(const Duration(microseconds: 16667)),
        1,
      ); // 60Hz -> 60fps
      expect(
        FramePace.instance.strideFor(const Duration(microseconds: 11111)),
        1,
      ); // 90Hz -> 90fps
      expect(
        FramePace.instance.strideFor(const Duration(microseconds: 8333)),
        2,
      ); // 120Hz -> 60fps
      expect(
        FramePace.instance.strideFor(const Duration(microseconds: 6944)),
        2,
      ); // 144Hz -> 72fps
      expect(
        FramePace.instance.strideFor(const Duration(microseconds: 5556)),
        3,
      ); // 180Hz -> 60fps
    });

    test('FramePaceGovernor backs off under load and recovers after calm', () {
      final gov = FramePaceGovernor();
      expect(gov.level, 0);

      // 3 consecutive bad 1s windows (>=25% late frames) -> backoff to level 1.
      var t = Duration.zero;
      for (var sec = 0; sec < 4; sec++) {
        for (var f = 0; f < 12; f++) {
          t += const Duration(milliseconds: 85);
          gov.addFrame(
            at: t,
            build: f < 4
                ? const Duration(milliseconds: 25)
                : const Duration(milliseconds: 4),
            raster: const Duration(milliseconds: 4),
          );
        }
      }
      expect(gov.level, 1);

      // 30 consecutive calm windows -> recover to level 0.
      for (var sec = 0; sec < 31; sec++) {
        for (var f = 0; f < 12; f++) {
          t += const Duration(milliseconds: 85);
          gov.addFrame(
            at: t,
            build: const Duration(milliseconds: 4),
            raster: const Duration(milliseconds: 4),
          );
        }
      }
      expect(gov.level, 0);

      // Immediate relapse within 1 minute doubles calmNeeded (30 -> 60).
      for (var sec = 0; sec < 4; sec++) {
        for (var f = 0; f < 12; f++) {
          t += const Duration(milliseconds: 85);
          gov.addFrame(
            at: t,
            build: const Duration(milliseconds: 25),
            raster: const Duration(milliseconds: 4),
          );
        }
      }
      expect(gov.level, 1);
      expect(gov.calmNeeded, 60);
    });
  });

  group('Proactive Review diff warm-up', () {
    test('warmSharedInspectorDiffs populates shared cache up to maxFiles', () async {
      clearReviewDiffSharedCache();
      addTearDown(clearReviewDiffSharedCache);
      addTearDown(disposeReviewDiffWorkers);

      final diffs = [
        for (var i = 0; i < 5; i++)
          FileDiffItem(
            uri: 'file:///D:/repo/lib/w_$i.dart',
            originalContent: _sampleFile(i, modified: false),
            modifiedContent: _sampleFile(i, modified: true),
          ),
      ];

      await warmSharedInspectorDiffs(diffs, maxFiles: 3);

      for (var i = 0; i < 3; i++) {
        final hit = lookupSharedInspectorDiff(
          diffs[i].originalContent,
          diffs[i].modifiedContent,
        );
        expect(hit, isNotNull);
        expect(hit!.addedCount, 2);
        expect(hit.removedCount, 2);
      }
      // File beyond maxFiles was not warmed.
      expect(
        lookupSharedInspectorDiff(
          diffs[3].originalContent,
          diffs[3].modifiedContent,
        ),
        isNull,
      );
    });
  });

  group('WorkspaceSplitAnimator 2-frame pre-warm and spring', () {
    testWidgets(
      'pre-warms inspector behind main workspace for 2 frames and hands off state without remount',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 700);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        WorkspaceSplitAnimator.debugEnablePreWarm = true;
        addTearDown(() => WorkspaceSplitAnimator.debugEnablePreWarm = null);

        var mainInitCount = 0;
        var inspectorInitCount = 0;
        var open = false;
        late StateSetter setHostState;
        final mainScrollCtrl = ScrollController();
        addTearDown(mainScrollCtrl.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 1200,
                height: 700,
                child: StatefulBuilder(
                  builder: (context, setState) {
                    setHostState = setState;
                    return WorkspaceSplitAnimator(
                      widths: (
                        sidebar: 0.0,
                        split: 0.0,
                        inspector: open ? 480.0 : 0.0,
                      ),
                      animate: true,
                      main: _StatefulProbe(
                        key: const ValueKey('main-surface'),
                        onInit: () => mainInitCount++,
                        child: ListView.builder(
                          controller: mainScrollCtrl,
                          itemCount: 40,
                          itemBuilder: (_, i) => SizedBox(
                            height: 60,
                            child: Text('Row $i'),
                          ),
                        ),
                      ),
                      sidebar: null,
                      split: null,
                      inspector: open
                          ? _StatefulProbe(
                              onInit: () => inspectorInitCount++,
                            )
                          : null,
                    );
                  },
                ),
              ),
            ),
          ),
        );

        mainScrollCtrl.jumpTo(240.0);
        await tester.pump();
        expect(mainInitCount, 1);
        expect(mainScrollCtrl.offset, 240.0);
        expect(inspectorInitCount, 0);
        expect(
          tester.getSize(find.byKey(const ValueKey('main-workspace'))).width,
          1200,
        );

        // Open inspector -> Frame 1 is pre-warm frame 1 (inspector mounted behind main).
        setHostState(() => open = true);
        await tester.pump();
        expect(mainInitCount, 1);
        expect(mainScrollCtrl.offset, 240.0);
        expect(inspectorInitCount, 1);
        expect(find.byType(_StatefulProbe), findsNWidgets(2));
        // Main workspace stays at full 1200px during pre-warm!
        expect(
          tester.getSize(find.byKey(const ValueKey('main-workspace'))).width,
          1200,
        );

        // Frame 2 is pre-warm frame 2 (still behind main, no remount).
        await tester.pump(const Duration(milliseconds: 6));
        expect(mainInitCount, 1);
        expect(mainScrollCtrl.offset, 240.0);
        expect(inspectorInitCount, 1);
        expect(
          tester.getSize(find.byKey(const ValueKey('main-workspace'))).width,
          1200,
        );

        // Frame 3 launches spring -> inspector seamlessly moves into WorkspacePanel
        // without recreating either main or inspector State.
        await tester.pump(const Duration(milliseconds: 6));
        await tester.pump(const Duration(milliseconds: 60));
        expect(mainInitCount, 1);
        expect(mainScrollCtrl.offset, 240.0);
        expect(inspectorInitCount, 1);
        final midMainWidth = tester
            .getSize(find.byKey(const ValueKey('main-workspace')))
            .width;
        expect(midMainWidth, lessThan(1200));
        expect(midMainWidth, greaterThan(720));

        // Settle spring -> reaches exact target widths cleanly without remount.
        await tester.pumpAndSettle();
        expect(mainInitCount, 1);
        expect(mainScrollCtrl.offset, 240.0);
        expect(inspectorInitCount, 1);
        expect(
          tester.getSize(find.byKey(const ValueKey('main-workspace'))).width,
          closeTo(720, 0.5),
        );
      },
    );
  });

  group('InspectorPanel tab keep-alive', () {
    testWidgets(
      'switching Review -> Files -> Review keeps VirtualizedReviewDiffList mounted in Offstage without remount',
      (tester) async {
        clearReviewDiffSharedCache();
        addTearDown(clearReviewDiffSharedCache);
        addTearDown(disposeReviewDiffWorkers);

        final ctrl = _SmoothnessTestController();
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        ctrl.setDiffs([
          FileDiffItem(
            uri: 'file:///D:/repo/lib/a.dart',
            originalContent: 'void main() {}\n',
            modifiedContent: 'void main() {\n  print(1);\n}\n',
          ),
        ]);

        var activeTab = InspectorTab.diffs;
        late StateSetter setHostState;

        await tester.pumpWidget(
          MaterialApp(
            supportedLocales: supportedUiLocales,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: Scaffold(
              body: SizedBox(
                width: 600,
                height: 700,
                child: StatefulBuilder(
                  builder: (context, setState) {
                    setHostState = setState;
                    return InspectorPanel(
                      controller: ctrl,
                      activeTab: activeTab,
                      onTabChanged: (t) => setState(() => activeTab = t),
                      onClose: () {},
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final initialReviewState = tester.state<VirtualizedReviewDiffListState>(
          find.byType(VirtualizedReviewDiffList),
        );

        // Switch to Files -> Review goes Offstage (findsNothing with default skipOffstage: true).
        setHostState(() => activeTab = InspectorTab.files);
        await tester.pumpAndSettle();
        expect(find.byType(InspectorReviewTab), findsNothing);
        expect(
          find.byType(InspectorReviewTab, skipOffstage: false),
          findsOneWidget,
        );

        // Switch back to Review -> exact same VirtualizedReviewDiffListState reused!
        setHostState(() => activeTab = InspectorTab.diffs);
        await tester.pumpAndSettle();
        final resumedReviewState = tester.state<VirtualizedReviewDiffListState>(
          find.byType(VirtualizedReviewDiffList),
        );
        expect(identical(initialReviewState, resumedReviewState), isTrue);
      },
    );
  });

  group('ChatTimelineView zero-relayout during panel slide', () {
    testWidgets(
      'shrinking outer width while wider than maxContentWidth triggers zero item relayouts and margin wheel still scrolls',
      (tester) async {
        tester.view.physicalSize = const Size(1920, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final scrollCtrl = SmoothScrollController();
        addTearDown(scrollCtrl.dispose);

        var outerWidth = 1800.0;
        var itemLayoutCount = 0;
        late StateSetter setHostState;

        final ids = [for (var i = 0; i < 40; i++) 'msg_$i'];
        final timeline = ChatTimelineView(
          scopeId: 'conv-1',
          scrollController: scrollCtrl,
          padding: const EdgeInsets.symmetric(horizontal: 24),
          maxContentWidth: 820,
          entryIds: ids,
          estimateExtent: (_) => 80,
          itemBuilder: (context, index) => _LayoutCounter(
            onLayout: () => itemLayoutCount++,
            child: SizedBox(
              height: 80,
              child: Text('Item $index'),
            ),
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  setHostState = setState;
                  return Align(
                    alignment: Alignment.topLeft,
                    child: SizedBox(
                      width: outerWidth,
                      height: 600,
                      child: timeline,
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final baselineLayouts = itemLayoutCount;
        expect(baselineLayouts, greaterThan(0));

        // Simulate 16 frames of an inspector panel sliding open (1800 -> 1000).
        // Because 1000 >= 820 + 48 (868), the centered RepaintBoundary has tight
        // constant width (868) and items must NOT re-layout at all!
        for (var step = 1; step <= 16; step++) {
          setHostState(() => outerWidth = 1800.0 - step * 50.0);
          await tester.pump(const Duration(milliseconds: 6));
        }
        expect(itemLayoutCount, baselineLayouts);

        // Verify wheel scrolling in the empty left margin (x = 12, outside the
        // centered 868px column) still smoothly scrolls the timeline!
        expect(scrollCtrl.offset, 0.0);
        final marginPos = const Offset(12, 300);
        tester.binding.handlePointerEvent(
          PointerScrollEvent(
            position: marginPos,
            scrollDelta: const Offset(0, -120),
          ),
        );
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pumpAndSettle();
        expect(scrollCtrl.offset, greaterThan(0.0));
      },
    );

    testWidgets(
      'Review with >70 expanded small diffs settles cleanly without infinite scheduleVisible loop',
      (tester) async {
        clearReviewDiffSharedCache();
        addTearDown(clearReviewDiffSharedCache);
        addTearDown(disposeReviewDiffWorkers);

        final ctrl = _SmoothnessTestController();
        addTearDown(ctrl.dispose);
        ctrl.setDiffs([
          for (var i = 0; i < 80; i++)
            FileDiffItem(
              uri: 'file:///d:/repo/lib/small_$i.dart',
              originalContent: 'final a$i = $i;\n',
              modifiedContent: 'final a$i = ${i + 1};\n',
            ),
        ]);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildAgyTheme(
              seedColor: const Color(0xFF1A73E8),
              brightness: Brightness.dark,
            ),
            home: Scaffold(
              body: SizedBox(
                width: 640,
                height: 600,
                child: InspectorPanel(
                  controller: ctrl,
                  activeTab: InspectorTab.diffs,
                  onTabChanged: (_) {},
                  onClose: () {},
                ),
              ),
            ),
          ),
        );
        // Must settle in finite frames without hitting pumpAndSettle timeout!
        await tester.pumpAndSettle();
        expect(find.byType(VirtualizedReviewDiffList), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'VirtualizedReviewDiffList wrapLines measures wide CJK/emoji lines without clipping',
      (tester) async {
        const cjkLine =
            '日本語の非常に長いコメント文字列で折り返し高さを正確に計測するためのテスト行🎉🚀🔥日本語テスト';
        final diff = computeUnifiedDiff(
          'const a = 1;\n',
          'const a = "$cjkLine";\n',
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAgyTheme(
              seedColor: const Color(0xFF1A73E8),
              brightness: Brightness.dark,
            ),
            home: Scaffold(
              body: SizedBox(
                width: 260,
                height: 400,
                child: VirtualizedReviewDiffList(
                  files: [
                    ReviewDiffFile(
                      uri: 'file:///d:/repo/cjk.dart',
                      filePath: 'd:/repo/cjk.dart',
                      fileName: 'cjk.dart',
                      displayDir: 'd:/repo',
                      diff: diff,
                      collapsed: false,
                    ),
                  ],
                  fontSize: 13,
                  wrapLines: true,
                  expandAllHunks: true,
                  onToggleFileCollapse: (_) {},
                  onOpenFile: (_) {},
                  onCopyPath: (_) {},
                  onAddLineComment: (_, _, _, _) {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final cjkFinder = find.textContaining('日本語の非常に長い', findRichText: true);
        expect(cjkFinder, findsOneWidget);
        // Narrow 260px viewport forces multi-line wrap; measured row height
        // must exceed single-line height (~22px).
        expect(tester.getSize(cjkFinder).height, greaterThan(34.0));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
