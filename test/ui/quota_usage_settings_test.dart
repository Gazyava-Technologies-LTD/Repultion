import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/quota.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/pages/settings/usage.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _UsageQuotaBackend extends FakeNativeBackend {
  _UsageQuotaBackend({
    required this.now,
    String uiLanguage = 'en',
  }) : super(
         serverState: 'running',
         nativeLoaded: false,
         supportsEventWakeup: false,
         initialSettings: ClientSettings(
           autoStartServer: false,
           uiLanguage: uiLanguage,
           accounts: const [
             AccountProfile(
               id: 'default',
               appDataDir: 'antigravity',
               email: 'user@example.com',
               isolated: false,
             ),
           ],
         ),
       );

  final DateTime now;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final data = switch (method) {
      'GetAuthStatus' => {
        'authResult': {'hasValidAuth': true},
      },
      'GetUserStatus' => {
        'userStatus': {'email': 'user@example.com'},
      },
      'RetrieveUserQuotaSummary' => {
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'bucketId': 'gemini_5h',
                'window': '5h',
                'displayName': '5-Hour Limit',
                'remainingFraction': 0.68,
                'resetTime': now
                    .add(const Duration(hours: 3, minutes: 20))
                    .toUtc()
                    .toIso8601String(),
              },
              {
                'bucketId': 'gemini_7d',
                'window': 'weekly',
                'displayName': 'Weekly Limit',
                'remainingFraction': 0.82,
                'resetTime': now
                    .add(const Duration(days: 4, hours: 5))
                    .toUtc()
                    .toIso8601String(),
              },
            ],
          },
          {
            'displayName': 'Claude and GPT models',
            'buckets': [
              {
                'bucketId': 'claude_5h',
                'window': '5h',
                'displayName': '5-Hour Limit',
                'remainingFraction': 0.91,
                'resetTime': now
                    .add(const Duration(hours: 4))
                    .toUtc()
                    .toIso8601String(),
              },
            ],
          },
        ],
      },
      _ => <String, dynamic>{},
    };
    enqueueEvent(
      CoreEvent.fromJson({
        'type': 'rpcResult',
        'requestId': requestId,
        'ok': true,
        'data': data,
      }),
    );
  }
}

class _UsageTestController extends HermeticTestController {
  _UsageTestController({
    required super.backend,
    super.quotaNow,
  }) {
    debugSettingsWatcher = (_) => const Stream.empty();
  }

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> loadGeminiUserSettings() async {}

  @override
  Future<void> refreshWslDistros() async {}
}

HermeticTestController _seededUsageController({
  required DateTime now,
  String uiLanguage = 'en',
}) {
  final backend = _UsageQuotaBackend(now: now, uiLanguage: uiLanguage);
  final ctrl = _UsageTestController(
    backend: backend,
    quotaNow: () => now,
  );
  final history = ctrl.quotaUsageHistory;
  void burn(
    DateTime at,
    double pct, {
    String group = 'gemini',
    String win = '5h',
  }) {
    history.addBurn(
      hourEpochMs: QuotaUsageHistory.floorHourMs(at),
      accountId: 'default',
      accountEmail: 'user@example.com',
      groupKey: group,
      window: win,
      burnedPct: pct,
    );
  }

  // Historical baseline across previous days and weeks.
  burn(DateTime(now.year, now.month, now.day - 1, 8), 35);
  burn(DateTime(now.year, now.month, now.day - 1, 16), 45);
  burn(DateTime(now.year, now.month, now.day - 2, 9), 25);
  burn(DateTime(now.year, now.month, now.day - 2, 18), 30);
  burn(DateTime(now.year, now.month, now.day - 7, 9), 40);
  // Today so far.
  burn(DateTime(now.year, now.month, now.day, 8), 18);
  burn(DateTime(now.year, now.month, now.day, 9), 14);
  burn(DateTime(now.year, now.month, now.day, 9), 8, group: 'claude');
  burn(DateTime(now.year, now.month, now.day, 9), 12, win: 'weekly');
  return ctrl;
}

void main() {
  testWidgets('Usage appears under Conversations in Settings and switches ranges/windows', (
    tester,
  ) async {
    final now = DateTime(2026, 5, 20, 9, 41);
    final ctrl = _seededUsageController(now: now);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await tester.pump(const Duration(milliseconds: 450));
    final refreshFuture = ctrl.refreshQuota(forceRefresh: true);
    await tester.pump(const Duration(milliseconds: 450));
    await refreshFuture;

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        supportedLocales: supportedUiLocales,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: buildAgyTheme(
          brightness: Brightness.dark,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: SettingsPage(
            controller: ctrl,
            onBackToChat: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Verify Usage is directly below Conversations in the left nav.
    final conversationsTile = find.text('Conversations').first;
    final usageTile = find.text('Usage').first;
    expect(usageTile, findsOneWidget);
    expect(
      tester.getTopLeft(usageTile).dy,
      greaterThan(tester.getTopLeft(conversationsTile).dy),
    );

    // Navigate to Usage page.
    await tester.tap(usageTile);
    await tester.pumpAndSettle();

    expect(find.byType(QuotaUsageSettings), findsOneWidget);
    expect(find.byKey(const ValueKey('usage_remaining_pct')), findsOneWidget);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('usage_remaining_pct')))
          .data,
      '68',
    );
    expect(find.text('Daily usage'), findsOneWidget);

    // Switch to 7d window -> remaining % updates to 82.
    await tester.tap(find.text('7d'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('usage_remaining_pct')))
          .data,
      '82',
    );

    // Switch back to 5h and switch ranges Hours / Weeks.
    await tester.tap(find.text('5h'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Hours'));
    await tester.pumpAndSettle();
    expect(find.text('Hourly usage (24h)'), findsOneWidget);

    await tester.tap(find.text('Weeks'));
    await tester.pumpAndSettle();
    expect(find.text('Weekly usage'), findsOneWidget);

    // Switch quota group to Claude and GPT models -> remaining % becomes 91.
    final claudeGroup = find.text('Claude and GPT models');
    await Scrollable.ensureVisible(
      tester.element(claudeGroup),
      alignment: 0.5,
    );
    await tester.pumpAndSettle();
    await tester.tap(claudeGroup);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('usage_remaining_pct')))
          .data,
      '91',
    );
  });

  testWidgets('Usage renders cleanly at 920x620 2x scale in en/ru/lv across all ranges', (
    tester,
  ) async {
    final now = DateTime(2026, 5, 20, 9, 41);
    tester.view.physicalSize = const Size(920, 620);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final lang in ['en', 'ru', 'lv']) {
      final ctrl = _seededUsageController(now: now, uiLanguage: lang);
      await ctrl.initialize();
      final refreshFuture = ctrl.refreshQuota(forceRefresh: true);
      await tester.pump(const Duration(milliseconds: 450));
      await refreshFuture;

      await tester.pumpWidget(
        MaterialApp(
          locale: Locale(lang),
          supportedLocales: supportedUiLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(920, 620),
              textScaler: TextScaler.linear(2.0),
            ),
            child: Scaffold(
              body: QuotaUsageSettings(ctrl),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Cycle through Hours, Days, Weeks at 2.0x scale to catch any overflow.
      final rangeSelector = find.byKey(const ValueKey('usage_range_selector'));
      expect(rangeSelector, findsOneWidget);
      await Scrollable.ensureVisible(
        tester.element(rangeSelector),
        alignment: 0.5,
      );
      await tester.pumpAndSettle();
      final labels = find
          .descendant(of: rangeSelector, matching: find.byType(Text))
          .evaluate()
          .map((e) => (e.widget as Text).data!)
          .toList();
      for (final label in labels) {
        final seg = find.descendant(
          of: rangeSelector,
          matching: find.text(label),
        );
        await tester.tap(seg);
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
      ctrl.dispose();
    }
  });

  testWidgets(
    'P2-6: Usage balance card and chart stay aligned on group and window when Claude only has 7d',
    (tester) async {
      final now = DateTime(2026, 5, 20, 9, 41);
      final backend = _MixedWindowQuotaBackend(now: now);
      final ctrl = _UsageTestController(backend: backend, quotaNow: () => now);
      addTearDown(ctrl.dispose);

      ctrl.quotaUsageHistory.addBurn(
        hourEpochMs: QuotaUsageHistory.floorHourMs(now),
        accountId: 'default',
        accountEmail: 'user@example.com',
        groupKey: 'claude',
        window: 'weekly',
        burnedPct: 15,
      );

      await ctrl.initialize();
      await tester.pump(const Duration(milliseconds: 450));
      final refresh = ctrl.refreshQuota(forceRefresh: true);
      await tester.pump(const Duration(milliseconds: 450));
      await refresh;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          locale: const Locale('en'),
          supportedLocales: supportedUiLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: Scaffold(body: QuotaUsageSettings(ctrl)),
        ),
      );
      await tester.pumpAndSettle();

      // Initially Gemini 5h is shown (80%).
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('usage_remaining_pct')))
            .data,
        '80',
      );

      // Tap Claude group chip: Claude only has weekly (42%), never falls back to Gemini 5h (80%).
      final claudeChip = find.text('Claude and GPT models');
      await Scrollable.ensureVisible(
        tester.element(claudeChip),
        alignment: 0.5,
      );
      await tester.pumpAndSettle();
      await tester.tap(claudeChip);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('usage_remaining_pct')))
            .data,
        '42',
      );
      expect(find.textContaining('15%'), findsWidgets);
    },
  );

  testWidgets(
    'Shared / family subscription toggle persists per account and surfaces External burn KPI independently',
    (tester) async {
      final now = DateTime(2026, 5, 15, 14, 30);
      final backend = _MultiAccountQuotaBackend(now: now);
      final ctrl = _UsageTestController(
        backend: backend,
        quotaNow: () => now,
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump(const Duration(milliseconds: 450));

      ctrl.quotaUsageHistory.addExternalBurn(
        hourEpochMs: QuotaUsageHistory.floorHourMs(now),
        accountId: 'default',
        accountEmail: 'family@example.com',
        groupKey: 'gemini',
        window: '5h',
        externalBurnedPct: 24.0,
      );
      ctrl.quotaUsageHistory.addExternalBurn(
        hourEpochMs: QuotaUsageHistory.floorHourMs(now),
        accountId: 'acc-solo',
        accountEmail: 'solo@example.com',
        groupKey: 'gemini',
        window: '5h',
        externalBurnedPct: 11.0,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(0xFF1A73E8),
          ),
          supportedLocales: supportedUiLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: Scaffold(body: QuotaUsageSettings(ctrl)),
        ),
      );
      await tester.pumpAndSettle();

      // Hidden on default account while off.
      expect(ctrl.isSharedQuotaSubscriptionForId('default'), isFalse);
      expect(ctrl.isSharedQuotaSubscriptionForId('acc-solo'), isFalse);
      expect(find.byKey(const ValueKey('usage_external_pct')), findsNothing);

      final toggleLabel = find.text('Shared / family subscription');
      await Scrollable.ensureVisible(
        tester.element(toggleLabel),
        alignment: 0.5,
      );
      await tester.pumpAndSettle();
      await tester.tap(toggleLabel);
      await tester.pumpAndSettle();

      // Enabled ONLY on default account; solo account stays off.
      expect(ctrl.isSharedQuotaSubscriptionForId('default'), isTrue);
      expect(ctrl.isSharedQuotaSubscriptionForId('acc-solo'), isFalse);
      expect(find.byKey(const ValueKey('usage_external_pct')), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('usage_external_pct')))
            .data,
        '24',
      );

      // Switch to solo account -> toggle is off and External KPI is hidden.
      final soloChip = find.text('solo@example.com');
      await Scrollable.ensureVisible(tester.element(soloChip), alignment: 0.2);
      await tester.pumpAndSettle();
      await tester.tap(soloChip);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('usage_external_pct')), findsNothing);
      expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);

      // Switch back to default account -> toggle remains on and External KPI returns.
      final familyChip = find.text('family@example.com');
      await Scrollable.ensureVisible(tester.element(familyChip), alignment: 0.2);
      await tester.pumpAndSettle();
      await tester.tap(familyChip);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      expect(find.byKey(const ValueKey('usage_external_pct')), findsOneWidget);
    },
  );
}

class _MultiAccountQuotaBackend extends FakeNativeBackend {
  _MultiAccountQuotaBackend({required this.now})
    : super(
        serverState: 'running',
        nativeLoaded: false,
        supportsEventWakeup: false,
        initialSettings: const ClientSettings(
          autoStartServer: false,
          accounts: [
            AccountProfile(
              id: 'default',
              appDataDir: 'antigravity',
              email: 'family@example.com',
              isolated: false,
            ),
            AccountProfile(
              id: 'acc-solo',
              appDataDir: 'antigravity-solo',
              email: 'solo@example.com',
              isolated: true,
            ),
          ],
        ),
      );

  final DateTime now;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final data = switch (method) {
      'RetrieveUserQuotaSummary' => {
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'bucketId': 'gemini_5h',
                'window': '5h',
                'displayName': '5-Hour Limit',
                'remainingFraction': 0.72,
                'resetTime': now
                    .add(const Duration(hours: 3))
                    .toUtc()
                    .toIso8601String(),
              },
            ],
          },
        ],
      },
      'GetAuthStatus' => {
        'authResult': {'hasValidAuth': true},
      },
      'GetUserStatus' => {
        'userStatus': {'email': 'family@example.com'},
      },
      _ => <String, dynamic>{},
    };
    enqueueEvent(
      CoreEvent.fromJson({
        'type': 'rpcResult',
        'requestId': requestId,
        'ok': true,
        'data': data,
      }),
    );
  }
}

class _MixedWindowQuotaBackend extends FakeNativeBackend {
  _MixedWindowQuotaBackend({required this.now})
    : super(
        serverState: 'running',
        nativeLoaded: false,
        supportsEventWakeup: false,
        initialSettings: const ClientSettings(
          autoStartServer: false,
          accounts: [
            AccountProfile(
              id: 'default',
              appDataDir: 'antigravity',
              email: 'user@example.com',
              isolated: false,
            ),
          ],
        ),
      );

  final DateTime now;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final data = switch (method) {
      'GetAuthStatus' => {
        'authResult': {'hasValidAuth': true},
      },
      'GetUserStatus' => {
        'userStatus': {'email': 'user@example.com'},
      },
      'RetrieveUserQuotaSummary' => {
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'bucketId': 'gemini_5h',
                'window': '5h',
                'displayName': '5-Hour Limit',
                'remainingFraction': 0.80,
                'resetTime': now
                    .add(const Duration(hours: 4))
                    .toUtc()
                    .toIso8601String(),
              },
              {
                'bucketId': 'gemini_7d',
                'window': 'weekly',
                'displayName': 'Weekly Limit',
                'remainingFraction': 0.90,
                'resetTime': now
                    .add(const Duration(days: 5))
                    .toUtc()
                    .toIso8601String(),
              },
            ],
          },
          {
            'displayName': 'Claude and GPT models',
            'buckets': [
              {
                'bucketId': 'claude_7d',
                'window': 'weekly',
                'displayName': 'Weekly Limit',
                'remainingFraction': 0.42,
                'resetTime': now
                    .add(const Duration(days: 4))
                    .toUtc()
                    .toIso8601String(),
              },
            ],
          },
        ],
      },
      _ => <String, dynamic>{},
    };
    enqueueEvent(
      CoreEvent.fromJson({
        'type': 'rpcResult',
        'requestId': requestId,
        'ok': true,
        'data': data,
      }),
    );
  }
}
