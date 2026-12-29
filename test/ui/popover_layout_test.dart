import 'dart:ui' show PointerDeviceKind;

import 'package:agy_client/core/models.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/ui/widgets/account_switcher_popover.dart';
import 'package:agy_client/ui/widgets/composer_popovers.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:agy_client/ui/widgets/permission_picker_popover.dart';
import 'package:agy_client/ui/widgets/popover_motion.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _AccountsTestController extends HermeticTestController {
  _AccountsTestController(this._testAccounts)
    : super(backend: FakeNativeBackend(nativeLoaded: false));

  final List<AccountProfile> _testAccounts;

  @override
  List<AccountProfile> get accounts => _testAccounts;

  @override
  AccountProfile get activeAccount => _testAccounts.first;

  @override
  List<AccountProfile> get sortedAccounts => _testAccounts;

  @override
  List<AccountProfile> get proAccounts =>
      _testAccounts.where((a) => a.isPro).toList();
}

Future<void> _open(
  WidgetTester tester,
  ValueNotifier<Alignment> alignment,
  Widget trigger, {
  Size size = const Size(920, 620),
  double textScale = 1.5,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(alignment.dispose);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(4),
          child: ValueListenableBuilder<Alignment>(
            valueListenable: alignment,
            child: trigger,
            builder: (context, position, child) =>
                Align(alignment: position, child: child),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byWidget(trigger));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('permissions remain clickable at either edge of the window', (
    tester,
  ) async {
    final position = ValueNotifier(Alignment.bottomLeft);
    final picks = <String>[];
    await _open(
      tester,
      position,
      PermissionPickerButton(
        compact: true,
        effectivePreset: kPresetRequestReview,
        globalPreset: kPresetRequestReview,
        onSelected: picks.add,
      ),
    );
    final trigger = tester.element(find.byTooltip('Request Review'));
    Material triggerSurface() =>
        trigger.findAncestorWidgetOfExactType<Material>()!;
    final scheme = Theme.of(trigger).colorScheme;
    expect(triggerSurface().color, scheme.surfaceContainerHigh);

    final option = find.descendant(
      of: find.byType(PopoverFocus),
      matching: find.text('Auto'),
    );
    expect(option.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);

    position.value = Alignment.bottomRight;
    tester.view.physicalSize = const Size(1100, 620);
    await tester.pumpAndSettle();
    expect(option.hitTestable(), findsOneWidget);
    await tester.tap(option);
    await tester.pumpAndSettle();
    expect(picks, [kPresetAuto]);
    expect(triggerSurface().color, Colors.transparent);
  });

  for (final (label, createTrigger, lastOption)
      in <(String, Widget Function(), String)>[
        (
          'permission picker',
          () => PermissionPickerButton(
            compact: true,
            effectivePreset: kPresetRequestReview,
            globalPreset: kPresetRequestReview,
            onSelected: (_) {},
          ),
          'Turbo',
        ),
        (
          'model picker',
          () => ModelPickerButton(
            compact: true,
            models: [
              for (var index = 0; index < 12; index++)
                ModelOption(label: 'Model $index', id: 'model-$index'),
            ],
            selected: null,
            quotaGroups: const [],
            onSelected: (_) {},
          ),
          'View Usage',
        ),
        (
          'account switcher',
          () {
            final controller = _AccountsTestController([
              for (var index = 0; index < 12; index++)
                AccountProfile(id: 'user-$index', appDataDir: 'user-$index'),
            ]);
            addTearDown(controller.dispose);
            return SizedBox(
              width: 260,
              child: AccountSwitcherPill(
                controller: controller,
                onOpenSettings: () {},
              ),
            );
          },
          'Add account (Pro / Google)',
        ),
      ]) {
    testWidgets('tall $label scrolls without overlapping its trigger', (
      tester,
    ) async {
      final trigger = createTrigger();
      final position = ValueNotifier(const Alignment(0, -0.1));
      await _open(
        tester,
        position,
        trigger,
        size: const Size(440, 300),
        textScale: 2,
      );

      final menu = find.byType(PopoverFocus);
      final card = find.descendant(
        of: menu,
        matching: find.byType(PopoverMotion),
      );
      final anchor = find.byWidget(trigger);
      expect(
        tester.getRect(card).top,
        greaterThan(tester.getRect(anchor).bottom),
      );

      position.value = const Alignment(0, 0.1);
      await tester.pumpAndSettle();
      expect(tester.getRect(card).bottom, lessThan(tester.getRect(anchor).top));

      final option = find.descendant(of: menu, matching: find.text(lastOption));
      await tester.ensureVisible(option);
      await tester.pumpAndSettle();
      expect(option.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('split model menu and Usage stay inside the viewport', (
    tester,
  ) async {
    final position = ValueNotifier(Alignment.bottomRight);
    final picks = <ModelOption>[];
    const model = ModelOption(label: 'Gemini Pro', id: 'one');
    await _open(
      tester,
      position,
      ModelPickerButton(
        compact: true,
        models: const [model],
        selected: model,
        quotaGroups: const [],
        onSelected: picks.add,
      ),
    );
    final menu = find.byType(PopoverFocus);
    final usageTrigger = find.descendant(
      of: menu,
      matching: find.text('View Usage'),
    );
    expect(usageTrigger.hitTestable(), findsOneWidget);
    await tester.tap(usageTrigger);
    await tester.pumpAndSettle();
    final flyout = find.byKey(const ValueKey('usage_flyout'));
    expect(flyout.hitTestable(), findsOneWidget);
    expect(tester.getRect(flyout).right, lessThanOrEqualTo(920));

    position.value = Alignment.bottomLeft;
    await tester.pumpAndSettle();
    expect(flyout.hitTestable(), findsOneWidget);
    final modelOption = find.descendant(
      of: menu,
      matching: find.text('Gemini Pro'),
    );
    await tester.tap(modelOption.first);
    await tester.pumpAndSettle();
    expect(picks, [model]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hovering Usage keeps the model menu in place at the right edge', (
    tester,
  ) async {
    const model = ModelOption(label: 'Gemini Pro', id: 'one');
    await _open(
      tester,
      ValueNotifier(Alignment.bottomRight),
      ModelPickerButton(
        compact: true,
        models: const [model],
        selected: model,
        quotaGroups: const [],
        onSelected: (_) {},
      ),
    );

      final trigger = find.text('View Usage');
      final initial = tester.getCenter(trigger);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: initial);
      addTearDown(mouse.removePointer);
      await tester.pumpAndSettle();

    final flyout = find.byKey(const ValueKey('usage_flyout'));
    expect(tester.getCenter(trigger), initial);
    expect(tester.getRect(flyout).right, lessThan(initial.dx));

      await mouse.moveTo(tester.getCenter(flyout));
      await tester.pumpAndSettle();
      expect(flyout.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('the two model cards fit and align below a top trigger', (
    tester,
  ) async {
    const viewport = Size(456, 620);
    const model = ModelOption(label: 'Gemini Pro', id: 'one');
    final trigger = ModelPickerButton(
      compact: true,
      models: const [model],
      selected: model,
      quotaGroups: const [],
      onSelected: (_) {},
    );
    await _open(
      tester,
      ValueNotifier(Alignment.topRight),
      trigger,
      size: viewport,
      textScale: 1,
    );

    final usage = find.text('View Usage');
    final initial = tester.getCenter(usage);
    await tester.tap(usage);
    await tester.pumpAndSettle();

    final menu = tester.getRect(find.byType(PopoverMotion));
    final flyout = tester.getRect(find.byKey(const ValueKey('usage_flyout')));
    expect(tester.getCenter(usage), initial);
    expect(
      menu.top,
      greaterThan(tester.getRect(find.byWidget(trigger)).bottom),
    );
    expect(flyout.top, menu.top);
    expect(flyout.left, greaterThanOrEqualTo(0));
    expect(flyout.right, menu.left);
    expect(menu.right, lessThanOrEqualTo(viewport.width));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Usage can return to the model list in a narrow window', (
    tester,
  ) async {
    const model = ModelOption(label: 'Gemini Pro', id: 'one');
    await _open(
      tester,
      ValueNotifier(Alignment.bottomLeft),
      ModelPickerButton(
        compact: true,
        models: const [model],
        selected: model,
        quotaGroups: const [],
        onSelected: (_) {},
      ),
      size: const Size(315, 230),
      textScale: 2.5,
    );

    final trigger = find.text('View Usage');
    await tester.ensureVisible(trigger);
    await tester.pumpAndSettle();
    await tester.tap(trigger);
    await tester.pumpAndSettle();

    final flyout = find.byKey(const ValueKey('usage_flyout'));
    final back = find.byTooltip('Back to models');
    expect(flyout.hitTestable(), findsOneWidget);
    final bounds = tester.getRect(flyout);
    expect(bounds.left, greaterThanOrEqualTo(0));
    expect(bounds.right, lessThanOrEqualTo(315));
    expect(trigger, findsNothing);
    expect(back.hitTestable(), findsOneWidget);

    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(flyout, findsNothing);
    expect(trigger, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ProjectPickerButton near top edge stays inside the viewport', (
    tester,
  ) async {
    ProjectItem? selected;
    const projects = [
      ProjectItem(id: 'a', name: 'Alpha'),
      ProjectItem(id: 'b', name: 'Beta'),
    ];
    await _open(
      tester,
      ValueNotifier(Alignment.topLeft),
      ProjectPickerButton(
        projects: projects,
        selected: projects.first,
        onSelected: (p) => selected = p,
        onCreateNewProject: () {},
      ),
    );

    final card = find.descendant(
      of: find.byType(PopoverFocus),
      matching: find.byType(PopoverMotion),
    );
    final rect = tester.getRect(card);
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(rect.bottom, lessThanOrEqualTo(620));
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(920));
    final search = find.widgetWithText(TextField, 'Search Projects');
    expect(search.hitTestable(), findsOneWidget);
    await tester.enterText(search, 'Alpha');
    await tester.pumpAndSettle();
    expect(find.text('Beta'), findsNothing);
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(
        of: find.byType(PopoverFocus),
        matching: find.text('Beta'),
      ),
    );
    await tester.pumpAndSettle();
    expect(selected?.id, 'b');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'AccountSwitcherPill handles 6 accounts, 1.5x text scale, and edge-case initials',
    (tester) async {
      final ctrl = _AccountsTestController(const [
        AccountProfile(
          id: 'default',
          appDataDir: 'a0',
          email: '   ',
          planName: 'Enterprise Custom Subscription Plan',
          isPro: false,
        ),
        AccountProfile(id: 'x', appDataDir: 'a1', isPro: false),
        AccountProfile(
          id: 'emoji',
          appDataDir: 'a2',
          email: '🚀pilot@example.com',
          planName: 'Pro',
          isPro: true,
        ),
        AccountProfile(id: 'empty', appDataDir: 'a3', label: '', isPro: false),
        AccountProfile(
          id: 'u4',
          appDataDir: 'a4',
          email: 'member.four@example.com',
          planName: 'Team',
          isPro: false,
        ),
        AccountProfile(
          id: 'u5',
          appDataDir: 'a5',
          email: 'member.five@example.com',
          planName: 'Ultra',
          isPro: true,
        ),
      ]);
      addTearDown(ctrl.dispose);

      await _open(
        tester,
        ValueNotifier(Alignment.bottomLeft),
        SizedBox(
          width: 260,
          child: AccountSwitcherPill(controller: ctrl, onOpenSettings: () {}),
        ),
        size: const Size(500, 480),
        textScale: 1.5,
      );

      expect(find.byType(PopoverFocus), findsOneWidget);
      final card = find.descendant(
        of: find.byType(PopoverFocus),
        matching: find.byType(PopoverMotion),
      );
      final rect = tester.getRect(card);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(480));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(500));
      expect(
        find.descendant(
          of: find.byType(PopoverFocus),
          matching: find.text('Add account (Pro / Google)'),
        ),
        findsOneWidget,
      );
      expect(
        find
            .descendant(
              of: find.byType(PopoverFocus),
              matching: find.text('Account settings'),
            )
            .hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('ModelPickerButton expanded Usage fits 500px viewport without overflow', (
    tester,
  ) async {
    const model = ModelOption(
      label: 'Claude Opus 4.5 Extended Reasoning (Thinking High)',
      id: 'opus',
      tagTitle: 'Experimental Preview',
      description: 'Long-context reasoning model',
    );
    const quota = [
      QuotaSummaryGroup(
        displayName: 'Gemini & Claude',
        buckets: [
          QuotaBucketInfo(
            bucketId: 'b1',
            window: '5h',
            displayName: '5-Hour Rolling Quota',
            remainingFraction: 0.72,
          ),
          QuotaBucketInfo(
            bucketId: 'b2',
            window: 'weekly',
            displayName: 'Weekly Cap',
            remainingFraction: 0.95,
          ),
        ],
      ),
    ];

    await _open(
      tester,
      ValueNotifier(Alignment.bottomLeft),
      ModelPickerButton(
        models: const [model],
        selected: model,
        quotaGroups: quota,
        planName: 'Antigravity Pro Plan',
        onSelected: (_) {},
      ),
      size: const Size(500, 620),
      textScale: 1.5,
    );

    final menu = find.byType(PopoverFocus);
    expect(find.byIcon(Symbols.keyboard_arrow_up_rounded), findsOneWidget);
    final usageTrigger = find.descendant(
      of: menu,
      matching: find.text('View Usage'),
    );
    await tester.tap(usageTrigger);
    await tester.pumpAndSettle();

    final flyout = find.byKey(const ValueKey('usage_flyout'));
    expect(flyout.hitTestable(), findsOneWidget);
    final flyoutRect = tester.getRect(flyout);
    expect(flyoutRect.left, greaterThanOrEqualTo(0));
    expect(flyoutRect.right, lessThanOrEqualTo(500));
    expect(tester.takeException(), isNull);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(PopoverFocus), findsNothing);
    expect(find.byIcon(Symbols.keyboard_arrow_down_rounded), findsOneWidget);
  });

  testWidgets(
    'PermissionPickerButton stays inside compact height at 1.5x text scale',
    (tester) async {
      final picks = <String>[];
      await _open(
        tester,
        ValueNotifier(Alignment.bottomRight),
        PermissionPickerButton(
          compact: true,
          effectivePreset: kPresetRequestReview,
          globalPreset: kPresetRequestReview,
          onSelected: picks.add,
        ),
        size: const Size(420, 260),
        textScale: 1.5,
      );

      final card = find.descendant(
        of: find.byType(PopoverFocus),
        matching: find.byType(PopoverMotion),
      );
      final rect = tester.getRect(card);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(260));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(420));
      expect(tester.takeException(), isNull);

      final turbo = find.descendant(
        of: find.byType(PopoverFocus),
        matching: find.text('Turbo'),
      );
      await tester.ensureVisible(turbo);
      await tester.pumpAndSettle();
      await tester.tap(turbo);
      await tester.pumpAndSettle();
      expect(picks, [kPresetTurbo]);
      expect(tester.takeException(), isNull);
    },
  );

  test('formatAccountTierSummary separates Ultra, Pro, Plus, Ent, and Team counts', () {
    expect(
      formatAccountTierSummary(const [
        AccountProfile(id: 'u1', appDataDir: 'a', planName: 'Google AI Ultra', isPro: true),
        AccountProfile(id: 'p1', appDataDir: 'a', planName: 'Google AI Pro', isPro: true),
        AccountProfile(id: 'p2', appDataDir: 'a', planName: 'Pro', isPro: true),
        AccountProfile(id: 'pl1', appDataDir: 'a', planName: 'Google AI Plus', isPro: true),
        AccountProfile(id: 'e1', appDataDir: 'a', planName: 'Enterprise', isPro: true),
        AccountProfile(id: 't1', appDataDir: 'a', planName: 'Team', isPro: true),
        AccountProfile(id: 's1', appDataDir: 'a', planName: 'Antigravity Starter Quota', isPro: false),
        AccountProfile(id: 'f1', appDataDir: 'a', planName: 'Free', isPro: false),
      ]),
      '1 Ultra · 2 Pro · 1 Plus · 1 Ent · 1 Team',
    );
    expect(
      formatAccountTierSummary(const [
        AccountProfile(id: 'u1', appDataDir: 'a', planName: 'Google AI Ultra', isPro: true),
      ]),
      '1 Ultra',
    );
    expect(
      formatAccountTierSummary(const [
        AccountProfile(id: 'f1', appDataDir: 'a', planName: '', isPro: false),
      ]),
      '',
    );
  });
}
