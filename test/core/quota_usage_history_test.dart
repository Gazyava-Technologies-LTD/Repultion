import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/quota.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

AccountQuotaSnapshot _snap({
  required DateTime fetchedAt,
  double gemini5h = 1.0,
  DateTime? gemini5hReset,
  double gemini7d = 1.0,
  DateTime? gemini7dReset,
  double claude5h = 1.0,
  DateTime? claude5hReset,
}) => AccountQuotaSnapshot(
  fetchedAt: fetchedAt,
  groups: [
    QuotaSummaryGroup(
      displayName: 'Gemini Models',
      buckets: [
        QuotaBucketInfo(
          bucketId: 'gemini_5h',
          window: '5h',
          displayName: '5-Hour Limit',
          remainingFraction: gemini5h,
          resetTime: gemini5hReset ?? fetchedAt.add(const Duration(hours: 4)),
        ),
        QuotaBucketInfo(
          bucketId: 'gemini_7d',
          window: 'weekly',
          displayName: 'Weekly Limit',
          remainingFraction: gemini7d,
          resetTime: gemini7dReset ?? fetchedAt.add(const Duration(days: 5)),
        ),
      ],
    ),
    QuotaSummaryGroup(
      displayName: 'Claude and GPT models',
      buckets: [
        QuotaBucketInfo(
          bucketId: 'claude_5h',
          window: '5h',
          displayName: '5-Hour Limit',
          remainingFraction: claude5h,
          resetTime: claude5hReset ?? fetchedAt.add(const Duration(hours: 4)),
        ),
      ],
    ),
  ],
);

class _TestQuotaController extends HermeticTestController {
  _TestQuotaController({
    required super.backend,
    super.quotaCacheFile,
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

  void flushQuotaCache() => quotaService.flushPersistedQuotasSync();
}

class _SingleQuotaBackend extends FakeNativeBackend {
  _SingleQuotaBackend({
    required this.groupsPayload,
    this.email = 'user@example.com',
  }) : super(
         serverState: 'running',
         nativeLoaded: false,
         supportsEventWakeup: false,
         initialSettings: ClientSettings(
           autoStartServer: false,
           accounts: [
             AccountProfile(
               id: 'default',
               appDataDir: 'antigravity',
               email: email,
               isolated: false,
             ),
           ],
         ),
       );

  final List<Map<String, dynamic>> groupsPayload;
  final String email;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final data = switch (method) {
      'RetrieveUserQuotaSummary' => {'groups': groupsPayload},
      'GetAuthStatus' => {
        'authResult': {'hasValidAuth': true},
      },
      'GetUserStatus' => {
        'userStatus': {'email': email},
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

void main() {
  group('QuotaUsageHistory', () {
    // Run these with TZ=Europe/Riga flutter test ... to exercise both DST
    // transitions. Dart's local timezone comes from the test process.
    final rigaDst =
        DateTime.utc(2026, 3, 29, 0).toLocal().hour == 2 &&
        DateTime.utc(2026, 3, 29, 1).toLocal().hour == 4 &&
        DateTime.utc(2026, 10, 25, 0).toLocal().hour == 3 &&
        DateTime.utc(2026, 10, 25, 1).toLocal().hour == 3;

    test('spring DST gap is counted once and next day retains its bar', () {
      final history = QuotaUsageHistory();
      final at = DateTime.utc(2026, 3, 29, 1, 15);
      final hourMs = QuotaUsageHistory.floorHourMs(at);
      history.addBurn(
        hourEpochMs: hourMs,
        accountId: 'default',
        groupKey: 'gemini',
        window: '5h',
        burnedPct: 10,
      );
      history.addExternalBurn(
        hourEpochMs: hourMs,
        accountId: 'default',
        groupKey: 'gemini',
        window: '5h',
        externalBurnedPct: 5,
      );
      final now = DateTime(2026, 3, 29, 14);
      for (final range in QuotaUsageRange.values) {
        final chart = history.buildChart(range: range, now: now, window: '5h');
        expect(chart.bars.fold<double>(0, (v, b) => v + b.totalPct), 10);
        if (range != QuotaUsageRange.hours) {
          expect(chart.currentPct, 10);
          expect(chart.currentExternalPct, 5);
        }
      }
      final nextDay = history.buildChart(
        range: QuotaUsageRange.days,
        now: DateTime(2026, 3, 30, 14),
        window: '5h',
      );
      expect(nextDay.bars[6].fullLabel, endsWith('29.03'));
      expect(nextDay.bars[6].totalPct, 10);
      final nextWeek = history.buildChart(
        range: QuotaUsageRange.weeks,
        now: DateTime(2026, 3, 30, 14),
        window: '5h',
      );
      expect(nextWeek.bars[2].fullLabel, contains('23.03'));
      expect(nextWeek.bars[2].totalPct, 10);
    }, skip: rigaDst ? false : 'Run with TZ=Europe/Riga.');

    test(
      'autumn DST fold preserves both real occurrences of the same hour',
      () {
        final history = QuotaUsageHistory();
        final first = DateTime.utc(2026, 10, 25, 0, 15);
        final second = DateTime.utc(2026, 10, 25, 1, 15);
        final firstHour = QuotaUsageHistory.floorHourMs(first);
        final secondHour = QuotaUsageHistory.floorHourMs(second);
        expect(secondHour - firstHour, const Duration(hours: 1).inMilliseconds);
        for (final (hour, burn) in [(firstHour, 10.0), (secondHour, 20.0)]) {
          history.addBurn(
            hourEpochMs: hour,
            accountId: 'default',
            groupKey: 'gemini',
            window: '5h',
            burnedPct: burn,
          );
          history.addExternalBurn(
            hourEpochMs: hour,
            accountId: 'default',
            groupKey: 'gemini',
            window: '5h',
            externalBurnedPct: burn / 2,
          );
        }
        final now = DateTime(2026, 10, 25, 14);
        for (final range in QuotaUsageRange.values) {
          final chart = history.buildChart(
            range: range,
            now: now,
            window: '5h',
          );
          expect(chart.bars.fold<double>(0, (v, b) => v + b.totalPct), 30);
          if (range == QuotaUsageRange.hours) {
            final foldBars = chart.bars.where((b) => b.fullLabel == '03:00');
            expect(foldBars.map((b) => b.totalPct), [10, 20]);
          } else {
            expect(chart.currentPct, 30);
            expect(chart.currentExternalPct, 15);
          }
        }
        // During the first occurrence of 03:00, the second is still in the future.
        final firstNow = history.buildChart(
          range: QuotaUsageRange.days,
          now: first,
          window: '5h',
        );
        expect(firstNow.currentPct, 10);
      },
      skip: rigaDst ? false : 'Run with TZ=Europe/Riga.',
    );

    test('canonicalQuotaGroupKey normalizes common and custom group names', () {
      expect(canonicalQuotaGroupKey('Gemini Models'), 'gemini');
      expect(canonicalQuotaGroupKey('Claude and GPT models'), 'claude');
      expect(canonicalQuotaGroupKey('Custom Pro-2'), 'custom_pro_2');
      expect(canonicalQuotaGroupKey('   '), 'default');
    });

    test('tracks cold start, incremental burn, and window rollovers', () {
      final history = QuotaUsageHistory();
      final t0 = DateTime(2026, 5, 10, 10, 5);
      final reset1 = DateTime(2026, 5, 10, 15, 0);
      final reset2 = DateTime(2026, 5, 10, 20, 0);

      // Cold start at 80% remaining seeds 20% burn in hour 10.
      final s0 = _snap(fetchedAt: t0, gemini5h: 0.80, gemini5hReset: reset1);
      expect(
        history.recordTransition(
          accountId: 'default',
          previous: null,
          current: s0,
        ),
        isTrue,
      );

      // Second cold start in the same hour does not double-count.
      expect(
        history.recordTransition(
          accountId: 'default',
          previous: null,
          current: s0,
        ),
        isFalse,
      );

      // Incremental burn from 80% -> 65% adds +15% (total 35% in hour 10).
      final s1 = _snap(
        fetchedAt: DateTime(2026, 5, 10, 10, 35),
        gemini5h: 0.65,
        gemini5hReset: reset1,
      );
      expect(
        history.recordTransition(
          accountId: 'default',
          previous: s0,
          current: s1,
        ),
        isTrue,
      );

      // Window rollover to reset2 with 90% remaining counts only 10% burned in
      // the new window (never negative).
      final s2 = _snap(
        fetchedAt: DateTime(2026, 5, 10, 11, 10),
        gemini5h: 0.90,
        gemini5hReset: reset2,
      );
      expect(
        history.recordTransition(
          accountId: 'default',
          previous: s1,
          current: s2,
        ),
        isTrue,
      );

      final hour10 = history.samples.firstWhere(
        (s) =>
            s.hourLocal.hour == 10 &&
            s.groupKey == 'gemini' &&
            s.window == '5h',
      );
      final hour11 = history.samples.firstWhere(
        (s) =>
            s.hourLocal.hour == 11 &&
            s.groupKey == 'gemini' &&
            s.window == '5h',
      );
      expect(hour10.burnedPct, closeTo(35.0, 0.01));
      expect(hour11.burnedPct, closeTo(10.0, 0.01));
    });

    test('prunes samples older than retention and round-trips JSON safely', () {
      final now = DateTime(2026, 5, 20, 14, 0);
      final history = QuotaUsageHistory();
      history.addBurn(
        hourEpochMs: QuotaUsageHistory.floorHourMs(
          now.subtract(const Duration(days: 40)),
        ),
        accountId: 'default',
        groupKey: 'gemini',
        window: '5h',
        burnedPct: 25,
      );
      history.addBurn(
        hourEpochMs: QuotaUsageHistory.floorHourMs(
          now.subtract(const Duration(days: 2)),
        ),
        accountId: 'default',
        groupKey: 'gemini',
        window: '5h',
        burnedPct: 42.5,
      );
      history.prune(now);
      expect(history.samples, hasLength(1));
      expect(history.samples.single.burnedPct, closeTo(42.5, 0.01));

      final reloaded = QuotaUsageHistory();
      reloaded.loadFromJsonList([
        ...history.toJsonList(),
        'bad-entry',
        {'h': 123, 'a': '', 'g': 'gemini', 'w': '5h', 'p': 10},
        {'h': 123, 'a': 'default', 'g': 'gemini', 'w': '5h', 'p': -5},
      ], now);
      expect(reloaded.samples, hasLength(1));
      expect(reloaded.samples.single.burnedPct, closeTo(42.5, 0.01));
    });

    test('buildChart computes hours, days (full vs cutoff), and weeks accurately', () {
      final now = DateTime(2026, 5, 20, 10, 30); // Wednesday 10:30
      final history = QuotaUsageHistory();

      void burn(DateTime at, double pct) {
        history.addBurn(
          hourEpochMs: QuotaUsageHistory.floorHourMs(at),
          accountId: 'default',
          groupKey: 'gemini',
          window: '5h',
          burnedPct: pct,
        );
      }

      // Yesterday: 30% before 10:30, 50% after -> total 80%, cutoff 30%.
      burn(DateTime(2026, 5, 19, 9, 0), 30);
      burn(DateTime(2026, 5, 19, 15, 0), 50);
      // Two days ago: 40% before 10:30, 20% after -> total 60%, cutoff 40%.
      burn(DateTime(2026, 5, 18, 8, 0), 40);
      burn(DateTime(2026, 5, 18, 18, 0), 20);
      // Last week Monday (before Wed 10:30 cutoff): 45%, Friday (after): 30%.
      burn(DateTime(2026, 5, 11, 9, 0), 45);
      burn(DateTime(2026, 5, 15, 14, 0), 30);
      // Today before 10:30: 15% at 09:00, 5% at 10:00 -> total 20%.
      burn(DateTime(2026, 5, 20, 9, 0), 15);
      burn(DateTime(2026, 5, 20, 10, 0), 5);

      final days = history.buildChart(
        range: QuotaUsageRange.days,
        now: now,
        window: '5h',
        accountId: 'default',
        groupKey: 'gemini',
      );
      expect(days.bars, hasLength(8));
      expect(days.hasHistoricalBaseline, isTrue);
      // Active prior days in last 7 days: May 15 (0% by 10:30, 30% full day),
      // May 18 (40% by 10:30), May 19 (30% by 10:30) => average 70/3 = 23.33%.
      expect(days.averagePct, closeTo(70.0 / 3.0, 0.01));
      expect(days.currentPct, closeTo(20.0, 0.01));
      expect(days.trend, QuotaComparisonTrend.lower);
      // Yesterday is bars[6]: full 80%, cutoff 30%.
      expect(days.bars[6].totalPct, closeTo(80.0, 0.01));
      expect(days.bars[6].toCurrentCutoffPct, closeTo(30.0, 0.01));

      final hours = history.buildChart(
        range: QuotaUsageRange.hours,
        now: now,
        window: '5h',
        accountId: 'default',
        groupKey: 'gemini',
      );
      expect(hours.bars, hasLength(24));
      expect(hours.bars.last.isCurrent, isTrue);
      expect(hours.currentPct, closeTo(5.0, 0.01));
      // Active prior hours within last 24h: yesterday 15:00 (50%) + today 09:00 (15%) => avg 32.5%.
      expect(hours.averagePct, closeTo(32.5, 0.01));
      expect(hours.trend, QuotaComparisonTrend.lower);

      final weeks = history.buildChart(
        range: QuotaUsageRange.weeks,
        now: now,
        window: '5h',
        accountId: 'default',
        groupKey: 'gemini',
      );
      expect(weeks.bars, hasLength(4));
      expect(weeks.hasHistoricalBaseline, isTrue);
      // Prior week (bars[2]): total 75%, to Wed 10:30 cutoff = 45%.
      expect(weeks.bars[2].totalPct, closeTo(75.0, 0.01));
      expect(weeks.bars[2].toCurrentCutoffPct, closeTo(45.0, 0.01));
      // This week (Mon 18 + Tue 19 + Wed 20 to 10:30): 60 + 80 + 20 = 160%.
      expect(weeks.currentPct, closeTo(160.0, 0.01));
      expect(weeks.trend, QuotaComparisonTrend.higher);
    });

    testWidgets('persists usageHistory in account_quotas_cache.json across restarts', (
      tester,
    ) async {
      final tmp = Directory.systemTemp.createTempSync('agy_quota_hist_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final cacheFile = File('${tmp.path}/account_quotas_cache.json');
      final now = DateTime(2026, 5, 20, 11, 15);

      final backend1 = _SingleQuotaBackend(
        groupsPayload: [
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
      );
      final ctrl1 = _TestQuotaController(
        backend: backend1,
        quotaCacheFile: cacheFile,
        quotaNow: () => now,
      );
      await ctrl1.initialize();
      await tester.pump(const Duration(milliseconds: 450));

      final refresh = ctrl1.refreshQuota(forceRefresh: true);
      await tester.pump(const Duration(milliseconds: 450));
      await refresh;
      ctrl1.flushQuotaCache();
      expect(cacheFile.existsSync(), isTrue);
      // Cold-start transition recorded (1 - 0.72) * 100 = 28% burn.
      expect(ctrl1.quotaUsageHistory.samples, isNotEmpty);
      expect(
        ctrl1.quotaUsageHistory.samples.first.burnedPct,
        closeTo(28.0, 0.05),
      );
      ctrl1.dispose();

      final ctrl2 = _TestQuotaController(
        backend: _SingleQuotaBackend(groupsPayload: const []),
        quotaCacheFile: cacheFile,
        quotaNow: () => now,
      );
      addTearDown(ctrl2.dispose);
      await ctrl2.initialize();
      await tester.pump(const Duration(milliseconds: 450));
      expect(ctrl2.quotaUsageHistory.samples, isNotEmpty);
      expect(
        ctrl2.quotaUsageHistory.samples.first.burnedPct,
        closeTo(28.0, 0.05),
      );
    });

    testWidgets(
      'P2-7: relogin with a different email on the same profile ID isolates and clears old history',
      (tester) async {
        final tmp = Directory.systemTemp.createTempSync('agy_quota_relogin_');
        addTearDown(() => tmp.deleteSync(recursive: true));
        final cacheFile = File('${tmp.path}/account_quotas_cache.json');
        final now = DateTime(2026, 5, 20, 11, 15);

        final backendAlice = _SingleQuotaBackend(
          email: 'alice@example.com',
          groupsPayload: [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {
                  'bucketId': 'gemini_5h',
                  'window': '5h',
                  'displayName': '5-Hour Limit',
                  'remainingFraction': 0.65,
                  'resetTime': now
                      .add(const Duration(hours: 3))
                      .toUtc()
                      .toIso8601String(),
                },
              ],
            },
          ],
        );
        final ctrlAlice = _TestQuotaController(
          backend: backendAlice,
          quotaCacheFile: cacheFile,
          quotaNow: () => now,
        );
        await ctrlAlice.initialize();
        await tester.pump(const Duration(milliseconds: 450));
        final refresh = ctrlAlice.refreshQuota(forceRefresh: true);
        await tester.pump(const Duration(milliseconds: 450));
        await refresh;
        ctrlAlice.flushQuotaCache();
        expect(ctrlAlice.quotaUsageHistory.samples, hasLength(1));
        expect(
          ctrlAlice.quotaUsageHistory.samples.single.accountEmail,
          'alice@example.com',
        );
        ctrlAlice.dispose();

        // Restart / relogin on the exact same profile ID 'default' as bob@example.com.
        final ctrlBob = _TestQuotaController(
          backend: _SingleQuotaBackend(
            email: 'bob@example.com',
            groupsPayload: const [],
          ),
          quotaCacheFile: cacheFile,
          quotaNow: () => now,
        );
        addTearDown(ctrlBob.dispose);
        await ctrlBob.initialize();
        await tester.pump(const Duration(milliseconds: 450));

        expect(ctrlBob.quotaUsageHistory.samples, isEmpty);
        final chart = ctrlBob.quotaUsageHistory.buildChart(
          range: QuotaUsageRange.hours,
          now: now,
          window: '5h',
          accountId: 'default',
          accountEmail: 'bob@example.com',
          groupKey: 'gemini',
        );
        expect(chart.currentPct, 0.0);
      },
    );

    test(
      'sharedSubscription skips cold-start seeding and separates idle external burn from local burn',
      () {
        final history = QuotaUsageHistory();
        final t0 = DateTime(2026, 5, 10, 10, 0);
        final reset1 = DateTime(2026, 5, 10, 15, 0);

        // Cold start at 60% remaining on a family plan must NOT seed 40% local burn.
        final s0 = _snap(fetchedAt: t0, gemini5h: 0.60, gemini5hReset: reset1);
        expect(
          history.recordTransition(
            accountId: 'default',
            accountEmail: 'fam@example.com',
            previous: null,
            current: s0,
            sharedSubscription: true,
            hadLocalActivity: false,
          ),
          isFalse,
        );
        expect(history.samples, isEmpty);

        // Family member burns 20% (60% -> 40%) while this client is idle.
        final s1 = _snap(
          fetchedAt: DateTime(2026, 5, 10, 10, 20),
          gemini5h: 0.40,
          gemini5hReset: reset1,
        );
        expect(
          history.recordTransition(
            accountId: 'default',
            accountEmail: 'fam@example.com',
            previous: s0,
            current: s1,
            sharedSubscription: true,
            hadLocalActivity: false,
          ),
          isTrue,
        );

        // Local user sends a request and burns 12% (40% -> 28%).
        final s2 = _snap(
          fetchedAt: DateTime(2026, 5, 10, 10, 35),
          gemini5h: 0.28,
          gemini5hReset: reset1,
        );
        expect(
          history.recordTransition(
            accountId: 'default',
            accountEmail: 'fam@example.com',
            previous: s1,
            current: s2,
            sharedSubscription: true,
            hadLocalActivity: true,
          ),
          isTrue,
        );

        final sample = history.samples.singleWhere(
          (s) => s.groupKey == 'gemini' && s.window == '5h',
        );
        expect(sample.burnedPct, closeTo(12.0, 0.01));
        expect(sample.externalBurnedPct, closeTo(20.0, 0.01));

        // Chart shows only local 12% on bars and exposes 20% as currentExternalPct.
        final chart = history.buildChart(
          range: QuotaUsageRange.days,
          now: DateTime(2026, 5, 10, 10, 40),
          window: '5h',
          accountId: 'default',
          accountEmail: 'fam@example.com',
          groupKey: 'gemini',
        );
        expect(chart.currentPct, closeTo(12.0, 0.01));
        expect(chart.currentExternalPct, closeTo(20.0, 0.01));

        // JSON round-trip preserves both local and external burn.
        final reloaded = QuotaUsageHistory();
        reloaded.loadFromJsonList(
          history.toJsonList(),
          DateTime(2026, 5, 10, 10, 40),
        );
        final roundTripped = reloaded.samples.singleWhere(
          (s) => s.groupKey == 'gemini' && s.window == '5h',
        );
        expect(roundTripped.burnedPct, closeTo(12.0, 0.01));
        expect(roundTripped.externalBurnedPct, closeTo(20.0, 0.01));
      },
    );

    test(
      'harness.isProfileRunning excludes skipped accounts while active account runs',
      () async {
        final backend = FakeNativeBackend(
          serverState: 'running',
          nativeLoaded: false,
          supportsEventWakeup: false,
          initialSettings: const ClientSettings(
            autoStartServer: false,
            accounts: [
              AccountProfile(
                id: 'acc-a',
                appDataDir: 'antigravity-a',
                email: 'a@example.com',
                isolated: true,
              ),
              AccountProfile(
                id: 'acc-b',
                appDataDir: 'antigravity-b',
                email: 'b@example.com',
                isolated: true,
                sharedQuotaSubscription: true,
              ),
            ],
          ),
        );
        final ctrl = _TestQuotaController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        // Account A is actively running while selected Account B has no custom
        // task (status: skipped). Only Account A counts as a local run.
        ctrl.harness.debugSetActiveRunForTest(
          phase: HarnessPhase.running,
          slices: const [
            HarnessSlice(
              profileId: 'acc-a',
              accountLabel: 'a@example.com',
              title: 'Task A',
              prompt: 'Do A',
              status: HarnessNodeRunStatus.running,
            ),
            HarnessSlice(
              profileId: 'acc-b',
              accountLabel: 'b@example.com',
              title: 'No task assigned',
              prompt: '',
              status: HarnessNodeRunStatus.skipped,
            ),
          ],
        );
        expect(ctrl.harness.isProfileRunning('acc-a'), isTrue);
        expect(ctrl.harness.isProfileRunning('acc-b'), isFalse);

        // During synthesizing, the coordinator profile still counts as active
        // even after its worker slice completed, while skipped B stays false.
        ctrl.harness.debugSetActiveRunForTest(
          phase: HarnessPhase.synthesizing,
          slices: const [
            HarnessSlice(
              profileId: 'acc-a',
              accountLabel: 'a@example.com',
              title: 'Task A',
              prompt: 'Do A',
              status: HarnessNodeRunStatus.completed,
            ),
            HarnessSlice(
              profileId: 'acc-b',
              accountLabel: 'b@example.com',
              title: 'No task assigned',
              prompt: '',
              status: HarnessNodeRunStatus.skipped,
            ),
          ],
          coordinator: (profileId: 'acc-a', cascadeId: 'coord-1'),
        );
        expect(ctrl.harness.isProfileRunning('acc-a'), isTrue);
        expect(ctrl.harness.isProfileRunning('acc-b'), isFalse);

        // During failover (slice A taken over by executor B while B's own slice
        // already completed), only effective executor B counts as running.
        ctrl.harness.debugSetActiveRunForTest(
          phase: HarnessPhase.failover,
          slices: const [
            HarnessSlice(
              profileId: 'acc-a',
              executedByProfileId: 'acc-b',
              accountLabel: 'a@example.com',
              title: 'Task A',
              prompt: 'Do A',
              status: HarnessNodeRunStatus.running,
            ),
            HarnessSlice(
              profileId: 'acc-b',
              accountLabel: 'b@example.com',
              title: 'Task B',
              prompt: 'Do B',
              status: HarnessNodeRunStatus.completed,
            ),
          ],
        );
        expect(ctrl.harness.isProfileRunning('acc-a'), isFalse);
        expect(ctrl.harness.isProfileRunning('acc-b'), isTrue);
      },
    );
  });
}
