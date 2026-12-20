import 'package:flutter/gestures.dart'
    show PointerScrollEvent, PointerScrollInertiaCancelEvent;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kequi/kequi.dart';

void main() {
  testWidgets('ExpressiveGroup, SmoothScroll, and ShapeLoadingIndicator mount standalone', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          appBar: AppBar(title: const Text('Demo')),
          body: SmoothScroll(
            builder: (_, controller) => ListView(
              controller: controller,
              children: [
                ExpressiveGroup(
                  children: [
                    ExpressiveActionTile(
                      icon: Icons.tune_rounded,
                      title: 'Action',
                      onTap: () {},
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                const Center(child: ShapeLoadingIndicator()),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('Demo'), findsOneWidget);
    expect(find.text('Action'), findsOneWidget);
    expect(find.byType(ShapeLoadingIndicator), findsOneWidget);
  });

  testWidgets('ExpressiveSwitchTile toggles on tap and respects disabled state', (
    tester,
  ) async {
    var value = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => ExpressiveGroup(
              children: [
                ExpressiveSwitchTile(
                  icon: Icons.bolt_rounded,
                  title: 'Enabled tile',
                  subtitle: 'Sub',
                  value: value,
                  onChanged: (v) => setState(() => value = v),
                ),
                const ExpressiveSwitchTile(
                  icon: Icons.block_rounded,
                  title: 'Disabled tile',
                  value: false,
                  onChanged: null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(value, isFalse);
    await tester.tap(find.text('Enabled tile'));
    await tester.pumpAndSettle();
    expect(value, isTrue);

    await tester.tap(find.text('Disabled tile'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('ShapeLoadingIndicator repaints frames without scheduling widget rebuilds', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Center(child: ShapeLoadingIndicator()),
      ),
    );
    await tester.pump();

    expect(
      find.descendant(
        of: find.byType(ShapeLoadingIndicator),
        matching: find.byType(AnimatedBuilder),
      ),
      findsNothing,
    );

    var scheduledBuilds = 0;
    final owner = tester.binding.buildOwner!;
    final prev = owner.onBuildScheduled;
    owner.onBuildScheduled = () {
      scheduledBuilds++;
      prev?.call();
    };
    try {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(scheduledBuilds, 0);
    } finally {
      owner.onBuildScheduled = prev;
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('ShapeMorphCycle asleep stops _morph and restarts without drift', (
    tester,
  ) async {
    await tester.pump();
    final cycle = ShapeMorphCycle(vsync: tester);
    ShapeMorphCycle? fresh;
    try {
      await tester.pump(const Duration(milliseconds: 650));
      await tester.pump(const Duration(milliseconds: 50));
      expect(cycle.progress, greaterThan(0.0));
      expect(cycle.progress, lessThan(1.0));

      cycle.asleep = true;
      final frozenProgress = cycle.progress;
      final frozenDegrees = cycle.degrees;
      var notifications = 0;
      cycle.addListener(() => notifications++);

      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expect(cycle.progress, frozenProgress);
      expect(cycle.degrees, frozenDegrees);
      expect(notifications, 0);

      cycle.asleep = false;
      fresh = ShapeMorphCycle(vsync: tester);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(cycle.progress, closeTo(fresh.progress, 1e-6));
      expect(cycle.degrees, closeTo(fresh.degrees, 1e-6));
      expect(notifications, greaterThan(0));

      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 50));
      expect(cycle.progress, greaterThan(0.0));
      expect(cycle.progress, lessThan(1.0));
    } finally {
      fresh?.dispose();
      cycle.dispose();
    }
  });

  testWidgets(
    'SmoothScroll handles first tick cleanly and cancels inertia on zero-delta event',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 300,
              child: SmoothScroll(
                builder: (_, controller) => ListView.builder(
                  controller: controller,
                  itemCount: 50,
                  itemExtent: 40,
                  itemBuilder: (_, i) => Text('Item $i'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final list = tester.widget<ListView>(find.byType(ListView));
      final controller = list.controller!;
      expect(controller, isA<SmoothScrollController>());
      expect(controller.offset, 0.0);

      final center = tester.getCenter(find.byType(ListView));
      tester.binding.handlePointerEvent(
        PointerScrollEvent(
          position: center,
          scrollDelta: const Offset(0, 180),
        ),
      );
      // First frame after idle pointerScroll receives elapsed == Duration.zero
      // to establish baseline; the next frame scrolls with positive dt.
      await tester.pump(const Duration(milliseconds: 16));
      expect(controller.offset, 0.0);

      await tester.pump(const Duration(milliseconds: 16));
      final afterFirstStep = controller.offset;
      expect(afterFirstStep, greaterThan(0.0));
      expect(afterFirstStep, lessThan(180.0));
      expect(controller.position.isScrollingNotifier.value, isTrue);

      tester.binding.handlePointerEvent(
        PointerScrollInertiaCancelEvent(position: center),
      );
      await tester.pumpAndSettle();
      expect(controller.offset, afterFirstStep);
      expect(controller.position.isScrollingNotifier.value, isFalse);

      // Mid-frame start delivers positive elapsed on the first tick and scrolls immediately.
      SchedulerBinding.instance.scheduleFrameCallback(
        (_) => controller.position.pointerScroll(100),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(controller.offset, greaterThan(afterFirstStep));
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'thumb ownership blocks wheel and inertia from attach until release',
    (tester) async {
      final controller = SmoothScrollController()..setThumbDragActive(true);
      addTearDown(controller.dispose);
      await _mountWheelList(tester, controller);

      _wheel(tester, 180);
      _cancelInertia(tester);
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.offset, 0);
      expect(controller.position.isScrollingNotifier.value, isFalse);

      controller.setThumbDragActive(false);
      _wheel(tester, 180);
      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(180, 0.5));

      _wheel(tester, 180);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      controller.cancelWheel();
      controller.setThumbDragActive(true);
      final frozen = controller.offset;
      _wheel(tester, 180);
      _cancelInertia(tester);
      await tester.pumpAndSettle();
      expect(controller.offset, frozen);
    },
  );

  testWidgets('wheel cancellation leaves a touch drag in control', (
    tester,
  ) async {
    final controller = SmoothScrollController();
    addTearDown(controller.dispose);
    await _mountWheelList(tester, controller);
    final drag = await tester.startGesture(
      tester.getCenter(find.byType(ListView)),
    );
    await drag.moveBy(const Offset(0, -80));
    await tester.pump();
    final before = controller.offset;
    expect(before, greaterThan(0));
    expect(controller.position.isScrollingNotifier.value, isTrue);

    controller.cancelWheel();
    _cancelInertia(tester);
    _wheel(tester, 180);
    await tester.pump(const Duration(milliseconds: 32));
    expect(controller.offset, before);
    expect(controller.position.isScrollingNotifier.value, isTrue);
    await drag.moveBy(const Offset(0, -60));
    await tester.pump();
    expect(controller.offset, closeTo(before + 60, 0.01));
    await drag.up();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'reduced motion applies new and pending wheel deltas without a ticker',
    (tester) async {
      final controller = SmoothScrollController();
      final reducedMotion = ValueNotifier(false);
      addTearDown(controller.dispose);
      addTearDown(reducedMotion.dispose);
      await _mountWheelList(tester, controller, reducedMotion: reducedMotion);

      _wheel(tester, 180);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(controller.offset, inExclusiveRange(0, 180));
      reducedMotion.value = true;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(controller.offset, closeTo(180, 0.01));
      expect(controller.position.isScrollingNotifier.value, isFalse);

      _wheel(tester, 120);
      expect(controller.offset, closeTo(300, 0.01));
      await tester.pump(const Duration(milliseconds: 16));
      expect(controller.offset, closeTo(300, 0.01));
      expect(controller.position.isScrollingNotifier.value, isFalse);
      expect(tester.binding.transientCallbackCount, 0);
    },
  );
}

Future<void> _mountWheelList(
  WidgetTester tester,
  SmoothScrollController controller, {
  ValueNotifier<bool>? reducedMotion,
}) async {
  final list = ListView.builder(
    controller: controller,
    itemCount: 50,
    itemExtent: 40,
    itemBuilder: (_, index) => Text('Item $index'),
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: reducedMotion == null
            ? list
            : ValueListenableBuilder<bool>(
                valueListenable: reducedMotion,
                child: list,
                builder: (context, value, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(disableAnimations: value),
                  child: child!,
                ),
              ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void _wheel(WidgetTester tester, double delta) {
  tester.binding.handlePointerEvent(
    PointerScrollEvent(
      position: tester.getCenter(find.byType(ListView)),
      scrollDelta: Offset(0, delta),
    ),
  );
}

void _cancelInertia(WidgetTester tester) {
  tester.binding.handlePointerEvent(
    PointerScrollInertiaCancelEvent(
      position: tester.getCenter(find.byType(ListView)),
    ),
  );
}
