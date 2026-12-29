import 'dart:async';
import 'dart:math' as math;

import 'package:agy_client/core/models.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/account_switcher_popover.dart';
import 'package:agy_client/ui/widgets/popover_motion.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _primary = AccountProfile(
  id: 'default',
  appDataDir: 'antigravity',
  email: 'primary-with-a-long-address@example.com',
  planName: 'Google AI Ultra',
  isPro: true,
);
const _secondary = AccountProfile(
  id: 'secondary',
  appDataDir: 'antigravity-secondary',
  email: 'secondary-with-a-long-address@example.com',
  planName: 'Google AI Pro',
  isPro: true,
  isolated: true,
);

class _QuotaController extends HermeticTestController {
  _QuotaController() : super(backend: FakeNativeBackend(nativeLoaded: false));

  final _snapshots = <String, AccountQuotaSnapshot>{};
  final switchedAccounts = <String>[];
  final refreshCalls = <({bool force, bool probeSleeping})>[];
  int get refreshCount => refreshCalls.length;
  bool _refreshing = false;
  Completer<void>? pendingRefresh;
  AccountProfile _activeAccount = _primary;

  @override
  List<AccountProfile> get accounts => const [_primary, _secondary];

  @override
  AccountProfile get activeAccount => _activeAccount;

  @override
  Listenable get serverChanges => this;

  @override
  bool get refreshingAccountQuotas => _refreshing;

  @override
  AccountQuotaSnapshot? quotaForAccount(AccountProfile account) =>
      _snapshots[account.id];

  @override
  Future<void> refreshAccountQuotas({
    bool force = false,
    bool probeSleeping = false,
  }) async {
    refreshCalls.add((force: force, probeSleeping: probeSleeping));
    final pending = pendingRefresh;
    if (pending != null && !pending.isCompleted) {
      _refreshing = true;
      notifyListeners();
      try {
        await pending.future;
      } finally {
        _refreshing = false;
        notifyListeners();
      }
    }
  }

  @override
  Future<void> switchAccount(String accountId) async {
    switchedAccounts.add(accountId);
    _activeAccount = accounts.singleWhere((account) => account.id == accountId);
    notifyListeners();
  }

  void publishQuota(AccountProfile account, List<QuotaSummaryGroup> groups) {
    _snapshots[account.id] = AccountQuotaSnapshot(
      groups: groups,
      fetchedAt: DateTime.now(),
    );
    notifyListeners();
  }
}

QuotaSummaryGroup _group(
  String name, {
  required double fiveHour,
  required double weekly,
  required DateTime now,
  bool expiredFiveHour = false,
}) => QuotaSummaryGroup(
  displayName: name,
  buckets: [
    QuotaBucketInfo(
      bucketId: '$name-5h',
      window: '5h',
      displayName: '5h limit',
      remainingFraction: fiveHour,
      resetTime: now.add(
        Duration(hours: expiredFiveHour ? -1 : 3, seconds: 30),
      ),
    ),
    QuotaBucketInfo(
      bucketId: '$name-weekly',
      window: 'weekly',
      displayName: 'Weekly limit',
      remainingFraction: weekly,
      resetTime: now.add(const Duration(days: 3, hours: 2, minutes: 30)),
    ),
  ],
);

Future<void> _pumpPill(
  WidgetTester tester,
  _QuotaController controller, {
  Brightness brightness = Brightness.light,
  double width = 800,
  TextScaler textScaler = TextScaler.noScaling,
  bool boldText = false,
}) async {
  addTearDown(controller.dispose);
  tester.view.physicalSize = Size(width, 640);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final theme = buildAgyTheme(
    brightness: brightness,
    seedColor: const Color(kAgyDefaultSeedArgb),
  );
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          boldText: boldText,
          disableAnimations: true,
          textScaler: textScaler,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomLeft,
          child: SizedBox(
            width: 268,
            child: AccountSwitcherPill(
              controller: controller,
              onOpenSettings: () {},
            ),
          ),
        ),
      ),
    ),
  );
}

Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.byType(AccountSwitcherPill));
  await tester.pumpAndSettle();
}

Finder _row(AccountProfile account) => find.descendant(
  of: find.byType(PopoverFocus),
  matching: find.widgetWithText(InkWell, account.displayTitle),
);

Finder _textIn(Finder parent, String text) =>
    find.descendant(of: parent, matching: find.text(text));

Finder _check(AccountProfile account) => find.descendant(
  of: _row(account),
  matching: find.byIcon(Symbols.check_rounded),
);

Finder _quotaTooltip(AccountProfile account, String period) => find.descendant(
  of: _row(account),
  matching: find.widgetWithText(Tooltip, period),
);

Finder _gauge(Finder tooltip) => find.descendant(
  of: tooltip,
  matching: find.byType(CircularProgressIndicator),
);

String _expectQuota(
  WidgetTester tester,
  AccountProfile account,
  String period,
  String percentage,
) {
  final tooltip = _quotaTooltip(account, period);
  expect(_textIn(tooltip, percentage).hitTestable(), findsOneWidget);
  final widget = tester.widget<Tooltip>(tooltip);
  return widget.message ?? widget.richMessage!.toPlainText();
}

double _contrast(Color foreground, Color background) {
  final first = Color.alphaBlend(foreground, background).computeLuminance();
  final second = background.computeLuminance();
  return (math.max(first, second) + 0.05) / (math.min(first, second) + 0.05);
}

class _NonlinearTextScaler extends TextScaler {
  const _NonlinearTextScaler();

  @override
  double scale(double fontSize) => fontSize + 18 * (fontSize / 10).clamp(0, 1);

  @override
  double get textScaleFactor => scale(14) / 14;
}

void main() {
  testWidgets('opening refreshes quota once and tapping it switches accounts', (
    tester,
  ) async {
    final controller = _QuotaController();
    await _pumpPill(tester, controller);
    expect(controller.refreshCount, 0);

    await _openMenu(tester);
    expect(controller.refreshCount, 1);
    expect(_check(_primary), findsOneWidget);
    expect(_check(_secondary), findsNothing);
    expect(_textIn(_row(_primary), '—'), findsNWidgets(2));
    expect(_textIn(_row(_secondary), '—'), findsNWidgets(2));

    final group = _group(
      'Gemini',
      fiveHour: 0.7,
      weekly: 0,
      now: DateTime.now(),
    );
    controller.publishQuota(_secondary, [group]);
    await tester.pump();
    // With reduced motion the new balances are visible in the first frame.
    final gauges = find.descendant(
      of: _row(_secondary),
      matching: find.byType(CircularProgressIndicator),
    );
    expect(
      tester.widgetList<CircularProgressIndicator>(gauges).map((g) => g.value),
      [0.7, 0.0],
    );
    expect(controller.refreshCount, 1);
    expect(_check(_primary), findsOneWidget);
    expect(_textIn(_row(_primary), '—'), findsNWidgets(2));
    for (final (index, period, percentage) in [
      (0, '5h', '70%'),
      (1, '7d', '0%'),
    ]) {
      final message = _expectQuota(tester, _secondary, period, percentage);
      expect(message, contains(percentage));
      expect(message, contains(group.displayName));
      expect(message, contains(group.buckets[index].resetRelativeLabel));
      expect(
        message,
        contains('${group.displayName}\n  ${group.buckets[index].resetAbsoluteLabel('en')}'),
      );
    }

    await tester.tap(_textIn(_row(_secondary), '70%'));
    await tester.pumpAndSettle();
    expect(controller.switchedAccounts, [_secondary.id]);
    expect(find.byType(PopoverFocus), findsNothing);
    expect(controller.refreshCount, 1);

    await _openMenu(tester);
    expect(controller.refreshCount, 2);
    expect(_check(_secondary), findsOneWidget);
    expect(_check(_primary), findsNothing);
    final selected = _row(_secondary);
    final scheme = Theme.of(tester.element(selected)).colorScheme;
    expect(
      tester.widget<Text>(_textIn(selected, '70%')).style?.color,
      scheme.onSecondaryContainer,
    );
    expect(
      tester.widget<Text>(_textIn(selected, '0%')).style?.color,
      scheme.error,
    );
  });

  testWidgets(
    'each period prefers Gemini quota and lists details from all groups',
    (tester) async {
      final controller = _QuotaController();
      final now = DateTime.now();
      final gemini = _group(
        'Gemini Models',
        fiveHour: 0.99,
        weekly: 0.99,
        now: now,
      );
      final claude = _group(
        'Claude and GPT models',
        fiveHour: 1.0,
        weekly: 0.0,
        now: now,
      );
      controller.publishQuota(_primary, [claude, gemini]);
      // Without a Gemini group, fall back to the lowest available pool.
      final otherA = _group('Claude', fiveHour: 0.3, weekly: 0.8, now: now);
      final otherB = _group('GPT', fiveHour: 0.9, weekly: 0.2, now: now);
      controller.publishQuota(_secondary, [otherA, otherB]);
      await _pumpPill(tester, controller);
      await _openMenu(tester);

      final fiveHour = _expectQuota(tester, _primary, '5h', '99%');
      final weekly = _expectQuota(tester, _primary, '7d', '99%');
      for (final message in [fiveHour, weekly]) {
        expect(message, contains(gemini.displayName));
        expect(message, contains(claude.displayName));
      }
      expect(fiveHour, allOf(contains('99%'), contains('100%')));
      expect(weekly, allOf(contains('99%'), contains('0%')));

      expect(_expectQuota(tester, _secondary, '5h', '30%'), contains('30%'));
      expect(_expectQuota(tester, _secondary, '7d', '20%'), contains('20%'));
    },
  );

  testWidgets('expired quota is hidden and the menu fits at 2x on 320 pixels', (
    tester,
  ) async {
    final controller = _QuotaController();
    controller.publishQuota(_primary, [
      _group(
        'Gemini',
        fiveHour: 0.85,
        weekly: 0,
        now: DateTime.now(),
        expiredFiveHour: true,
      ),
    ]);
    await _pumpPill(
      tester,
      controller,
      width: 320,
      textScaler: const TextScaler.linear(2),
    );
    await _openMenu(tester);

    final row = _row(_primary);
    expect(_textIn(row, '5h').hitTestable(), findsOneWidget);
    expect(_textIn(row, '—').hitTestable(), findsOneWidget);
    expect(_textIn(row, '85%'), findsNothing);
    expect(
      tester.getCenter(_textIn(row, '5h')).dy,
      tester.getCenter(_textIn(row, '7d')).dy,
    );
    expect(_expectQuota(tester, _primary, '7d', '0%'), contains('0%'));
    expect(_check(_primary).hitTestable(), findsOneWidget);
    final refreshBtn = find.byKey(
      const ValueKey('refresh_account_quotas_button'),
    );
    await tester.ensureVisible(refreshBtn);
    await tester.pumpAndSettle();
    expect(refreshBtn.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'quota text, tracks, and warning contrast in ${brightness.name}',
      (tester) async {
        final controller = _QuotaController();
        const unnamedGroup = QuotaSummaryGroup(
          displayName: '',
          buckets: [
            QuotaBucketInfo(
              bucketId: '5h',
              window: '5h',
              displayName: '5-hour limit',
              remainingFraction: 0.2,
            ),
          ],
        );
        controller.publishQuota(_primary, [unnamedGroup]);
        controller.publishQuota(_secondary, [
          _group('Gemini', fiveHour: 0.2, weekly: 0, now: DateTime.now()),
        ]);
        await _pumpPill(tester, controller, brightness: brightness);
        await _openMenu(tester);

        final selected = _row(_primary);
        final scheme = Theme.of(tester.element(selected)).colorScheme;
        for (final text in ['5h', '7d', '20%', '—']) {
          expect(
            tester.widget<Text>(_textIn(selected, text)).style?.color,
            scheme.onSecondaryContainer,
            reason: 'Selected row text: $text',
          );
        }

        for (final account in [_primary, _secondary]) {
          final warning = _gauge(_quotaTooltip(account, '5h'));
          final weekly = _gauge(_quotaTooltip(account, '7d'));
          final background = account == _primary
              ? scheme.secondaryContainer
              : scheme.surfaceContainerHigh;
          final warningRing = tester.widget<CircularProgressIndicator>(warning);
          expect(
            _contrast(warningRing.color!, background),
            greaterThanOrEqualTo(3),
          );

          for (final gauge in [warning, weekly]) {
            final ring = tester.widget<CircularProgressIndicator>(gauge);
            final theme = ProgressIndicatorTheme.of(tester.element(gauge));
            expect(ring.trackGap ?? theme.trackGap, 0);
            if (account == _primary) {
              expect(
                _contrast(ring.backgroundColor!, background),
                greaterThanOrEqualTo(1.5),
              );
            }
          }

          final emptyRing = tester.widget<CircularProgressIndicator>(weekly);
          expect(emptyRing.value, 0);
          expect(
            emptyRing.strokeCap ??
                ProgressIndicatorTheme.of(tester.element(weekly)).strokeCap,
            StrokeCap.butt,
          );
        }

        final message = _expectQuota(tester, _primary, '5h', '20%');
        expect(
          message.split('\n').map((line) => line.trim()),
          everyElement(isNot(isEmpty)),
        );
      },
    );
  }

  testWidgets(
    'bold period labels fit inside the rings with nonlinear scaling',
    (tester) async {
      final controller = _QuotaController();
      controller.publishQuota(_primary, [
        _group('Gemini', fiveHour: 0.7, weekly: 0, now: DateTime.now()),
      ]);
      await _pumpPill(
        tester,
        controller,
        width: 320,
        textScaler: const _NonlinearTextScaler(),
        boldText: true,
      );
      await _openMenu(tester);

      for (final period in ['5h', '7d']) {
        final tooltip = _quotaTooltip(_primary, period);
        final label = _textIn(tooltip, period);
        final gauge = _gauge(tooltip);
        expect(label.hitTestable(), findsOneWidget);
        expect(tester.widget<Text>(label).maxLines, 1);
        final labelBounds = tester.getRect(label);
        final ring = tester.getRect(gauge);
        final strokeWidth = tester
            .widget<CircularProgressIndicator>(gauge)
            .strokeWidth!;
        final innerRadius = ring.shortestSide / 2 - strokeWidth;
        for (final corner in [labelBounds.topLeft, labelBounds.bottomRight]) {
          expect((corner - ring.center).distance, lessThan(innerRadius));
        }
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'manual Refresh button forces refresh with sleeping probes, stays open, exposes tap semantics, and blocks rapid taps',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        final controller = _QuotaController();
        await _pumpPill(tester, controller);
        await _openMenu(tester);

        expect(controller.refreshCalls, [(force: false, probeSleeping: false)]);

        final refreshBtn = find.byKey(
          const ValueKey('refresh_account_quotas_button'),
        );
        expect(refreshBtn.hitTestable(), findsOneWidget);
        expect(_textIn(refreshBtn, 'Refresh'), findsOneWidget);

        final idleSemantics = tester.getSemantics(refreshBtn);
        expect(idleSemantics.label, 'Refresh account limits');
        expect(
          idleSemantics.getSemanticsData().hasAction(SemanticsAction.tap),
          isTrue,
        );

        // Placed directly between the last account row and the footer actions.
        final lastAccountBottom = tester.getRect(_row(_secondary)).bottom;
        final refreshRect = tester.getRect(refreshBtn);
        final addAccountTop = tester
            .getRect(find.text('Add account (Pro / Google)'))
            .top;
        expect(refreshRect.top, greaterThanOrEqualTo(lastAccountBottom - 1));
        expect(refreshRect.bottom, lessThanOrEqualTo(addAccountTop + 1));

        // Empty inactive account tooltip points users to Refresh or switching.
        final emptyMsg = _expectQuota(tester, _secondary, '5h', '—');
        expect(emptyMsg, contains('Refresh'));

        final pending = controller.pendingRefresh = Completer<void>();
        await tester.tap(refreshBtn);
        await tester.pump();

        expect(controller.refreshCalls, [
          (force: false, probeSleeping: false),
          (force: true, probeSleeping: true),
        ]);
        // Popover remains open while refreshing.
        expect(find.byType(PopoverFocus), findsOneWidget);
        expect(_textIn(refreshBtn, 'Refreshing…'), findsOneWidget);
        expect(tester.widget<InkWell>(refreshBtn).onTap, isNull);
        final busySemantics = tester.getSemantics(refreshBtn);
        expect(busySemantics.label, 'Refreshing account limits…');
        expect(
          busySemantics.getSemanticsData().hasAction(SemanticsAction.tap),
          isFalse,
        );

        // Rapid duplicate tap while refreshing is ignored.
        await tester.tap(refreshBtn, warnIfMissed: false);
        await tester.pump();
        expect(controller.refreshCount, 2);

        // Publishing updated quota updates the rings live inside the open menu.
        controller.publishQuota(_secondary, [
          _group('Gemini', fiveHour: 0.8, weekly: 0.6, now: DateTime.now()),
        ]);
        pending.complete();
        await tester.pumpAndSettle();

        expect(find.byType(PopoverFocus), findsOneWidget);
        expect(_textIn(refreshBtn, 'Refresh'), findsOneWidget);
        expect(tester.widget<InkWell>(refreshBtn).onTap, isNotNull);
        expect(
          tester
              .getSemantics(refreshBtn)
              .getSemanticsData()
              .hasAction(SemanticsAction.tap),
          isTrue,
        );
        expect(_expectQuota(tester, _secondary, '5h', '80%'), contains('80%'));
        expect(_expectQuota(tester, _secondary, '7d', '60%'), contains('60%'));
        expect(tester.takeException(), isNull);
      } finally {
        semantics.dispose();
      }
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      'manual Refresh button shows spinner when animations are enabled and meets contrast in ${brightness.name}',
      (tester) async {
        final controller = _QuotaController();
        addTearDown(controller.dispose);
        tester.view.physicalSize = const Size(800, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final theme = buildAgyTheme(
          brightness: brightness,
          seedColor: const Color(kAgyDefaultSeedArgb),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomLeft,
                child: SizedBox(
                  width: 268,
                  child: AccountSwitcherPill(
                    controller: controller,
                    onOpenSettings: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byType(AccountSwitcherPill));
        await tester.pumpAndSettle();

        final refreshBtn = find.byKey(
          const ValueKey('refresh_account_quotas_button'),
        );
        final scheme = Theme.of(tester.element(refreshBtn)).colorScheme;
        final idleText = tester.widget<Text>(_textIn(refreshBtn, 'Refresh'));
        expect(
          _contrast(idleText.style!.color!, scheme.surfaceContainerHigh),
          greaterThanOrEqualTo(4.5),
          reason: 'Idle Refresh label contrast in ${brightness.name}',
        );

        final pending = controller.pendingRefresh = Completer<void>();
        await tester.tap(refreshBtn);
        await tester.pump();

        expect(
          find.descendant(
            of: refreshBtn,
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );
        final activeText = tester.widget<Text>(
          _textIn(refreshBtn, 'Refreshing…'),
        );
        expect(
          _contrast(activeText.style!.color!, scheme.surfaceContainerHigh),
          greaterThanOrEqualTo(4.5),
          reason: 'Refreshing label contrast in ${brightness.name}',
        );

        pending.complete();
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: refreshBtn,
            matching: find.byIcon(Symbols.refresh_rounded),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'weekly-only plan (AI Plus / Starter) omits 5h ring while non-canonical AICode windows still render both rings',
    (tester) async {
      final controller = _QuotaController();
      final now = DateTime.now();
      controller.publishQuota(_primary, [
        QuotaSummaryGroup(
          displayName: 'Gemini Models',
          buckets: [
            QuotaBucketInfo(
              bucketId: 'gemini-weekly',
              window: 'weekly',
              displayName: 'Weekly Limit Remaining',
              remainingFraction: 0.85,
              resetTime: now.add(const Duration(days: 4)),
            ),
          ],
        ),
      ]);
      controller.publishQuota(_secondary, [
        QuotaSummaryGroup(
          displayName: 'Gemini Models',
          buckets: [
            QuotaBucketInfo(
              bucketId: 'gemini-5h',
              window: '5 hours',
              displayName: 'Five Hour Limit Remaining',
              remainingFraction: 0.45,
              resetTime: now.add(const Duration(hours: 2)),
            ),
            QuotaBucketInfo(
              bucketId: 'gemini-7d',
              window: '7 days',
              displayName: 'Weekly Limit Remaining',
              remainingFraction: 0.75,
              resetTime: now.add(const Duration(days: 6)),
            ),
          ],
        ),
      ]);
      await _pumpPill(tester, controller);
      await _openMenu(tester);

      // Weekly-only snapshot hides the non-existent 5h ring instead of showing "5h —".
      expect(_textIn(_row(_primary), '5h'), findsNothing);
      expect(_expectQuota(tester, _primary, '7d', '85%'), contains('85%'));

      // Non-canonical AICode window labels still populate both 5h and 7d rings.
      expect(_expectQuota(tester, _secondary, '5h', '45%'), contains('45%'));
      expect(_expectQuota(tester, _secondary, '7d', '75%'), contains('75%'));
      expect(tester.takeException(), isNull);
    },
  );
}
