import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/widgets/account_switcher_popover.dart';
import 'package:agy_client/ui/widgets/popover_motion.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';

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

class _QuotaController extends AgyController {
  _QuotaController() : super(backend: FakeNativeBackend(nativeLoaded: false));

  final _snapshots = <String, AccountQuotaSnapshot>{};
  final switchedAccounts = <String>[];
  int refreshCount = 0;
  AccountProfile _activeAccount = _primary;

  @override
  List<AccountProfile> get accounts => const [_primary, _secondary];

  @override
  AccountProfile get activeAccount => _activeAccount;

  @override
  Listenable get serverChanges => this;

  @override
  AccountQuotaSnapshot? quotaForAccount(AccountProfile account) =>
      _snapshots[account.id];

  @override
  Future<void> refreshAccountQuotas() async => refreshCount++;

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
  double width = 800,
  double textScale = 1,
}) async {
  addTearDown(controller.dispose);
  tester.view.physicalSize = Size(width, 640);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(fontFamily: 'Ahem'),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: true,
          textScaler: TextScaler.linear(textScale),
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
  matching: find.byIcon(Icons.check_rounded),
);

String _expectQuota(
  WidgetTester tester,
  AccountProfile account,
  String period,
  String percentage,
) {
  final tooltip = find.descendant(
    of: _row(account),
    matching: find.widgetWithText(Tooltip, period),
  );
  expect(_textIn(tooltip, percentage).hitTestable(), findsOneWidget);
  final widget = tester.widget<Tooltip>(tooltip);
  return widget.message ?? widget.richMessage!.toPlainText();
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
  });

  testWidgets(
    'each period shows the lowest quota and details from both groups',
    (tester) async {
      final controller = _QuotaController();
      final now = DateTime.now();
      final gemini = _group('Gemini', fiveHour: 0.9, weekly: 0.2, now: now);
      final claude = _group('Claude', fiveHour: 0.3, weekly: 0.8, now: now);
      controller.publishQuota(_primary, [gemini, claude]);
      await _pumpPill(tester, controller);
      await _openMenu(tester);

      final fiveHour = _expectQuota(tester, _primary, '5h', '30%');
      final weekly = _expectQuota(tester, _primary, '7d', '20%');
      for (final message in [fiveHour, weekly]) {
        expect(message, contains(gemini.displayName));
        expect(message, contains(claude.displayName));
      }
      expect(fiveHour, allOf(contains('90%'), contains('30%')));
      expect(weekly, allOf(contains('20%'), contains('80%')));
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
    await _pumpPill(tester, controller, width: 320, textScale: 2);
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
    expect(tester.takeException(), isNull);
  });
}
