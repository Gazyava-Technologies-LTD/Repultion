import 'package:agy_client/core/models.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/account_quota_rings.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  // Build deterministic local DateTimes and convert to UTC so assertions hold
  // regardless of the test runner's system timezone.
  DateTime utcFromLocal(int y, int m, int d, int h, int min, [int sec = 0]) =>
      DateTime(y, m, d, h, min, sec).toUtc();

  QuotaBucketInfo bucketFor(DateTime? resetTime) => QuotaBucketInfo(
    bucketId: 'b1',
    window: '5h',
    displayName: '5h',
    remainingFraction: 0.4,
    resetTime: resetTime,
  );

  group('Quota reset time formatting (en, lv, ru)', () {
    final baseLocal = DateTime(2026, 12, 27, 11, 15, 0);
    final fixedClock = Clock.fixed(baseLocal.toUtc());

    test('same day shows local time only (12h en, 24h lv/ru)', () {
      withClock(fixedClock, () {
        final resetUtc = utcFromLocal(2026, 12, 27, 14, 30);
        final bucket = bucketFor(resetUtc);

        expect(bucket.resetAbsoluteLabel('en'), 'Resets at 2:30 PM');
        expect(bucket.resetAbsoluteLabel('lv'), 'Atjaunosies plkst. 14:30');
        expect(bucket.resetAbsoluteLabel('ru'), 'Сброс в 14:30');

        expect(
          bucket.resetCombinedLabel('en'),
          'Resets at 2:30 PM (Resets in 3h 15m)',
        );
        expect(
          bucket.resetCombinedLabel('lv'),
          'Atjaunosies plkst. 14:30 (Atjaunosies pēc 3 st. un 15 min.)',
        );
        expect(
          bucket.resetCombinedLabel('ru'),
          'Сброс в 14:30 (Сброс через 3 часа 15 минут)',
        );
      });
    });

    test('tomorrow shows tomorrow + local time including local midnight rollover', () {
      // 23:30 local -> 00:15 next local day is only 45 minutes away, yet tomorrow locally.
      final lateLocal = DateTime(2026, 12, 27, 23, 30);
      withClock(Clock.fixed(lateLocal.toUtc()), () {
        final resetUtc = utcFromLocal(2026, 12, 28, 0, 15);
        final bucket = bucketFor(resetUtc);

        expect(bucket.resetAbsoluteLabel('en'), 'Resets tomorrow, 12:15 AM');
        expect(
          bucket.resetAbsoluteLabel('lv'),
          'Atjaunosies rīt plkst. 00:15',
        );
        expect(bucket.resetAbsoluteLabel('ru'), 'Сброс завтра в 00:15');
      });

      withClock(fixedClock, () {
        final resetUtc = utcFromLocal(2026, 12, 28, 9, 5);
        final bucket = bucketFor(resetUtc);

        expect(bucket.resetAbsoluteLabel('en'), 'Resets tomorrow, 9:05 AM');
        expect(
          bucket.resetAbsoluteLabel('lv'),
          'Atjaunosies rīt plkst. 09:05',
        );
        expect(bucket.resetAbsoluteLabel('ru'), 'Сброс завтра в 09:05');
      });
    });

    test('several days later shows localized day and time', () {
      withClock(fixedClock, () {
        final resetUtc = utcFromLocal(2026, 12, 31, 0, 15);
        final bucket = bucketFor(resetUtc);

        expect(bucket.resetAbsoluteLabel('en'), 'Resets Dec 31, 12:15 AM');
        expect(
          bucket.resetAbsoluteLabel('lv'),
          'Atjaunosies 31. dec. plkst. 00:15',
        );
        expect(bucket.resetAbsoluteLabel('ru'), 'Сброс 31 дек в 00:15');
      });
    });

    test('boundary: past (-1s), exact equality (== now), and future (+1s)', () {
      withClock(fixedClock, () {
        final minus1s = bucketFor(utcFromLocal(2026, 12, 27, 11, 14, 59));
        final equalNow = bucketFor(utcFromLocal(2026, 12, 27, 11, 15, 0));
        final plus1s = bucketFor(utcFromLocal(2026, 12, 27, 11, 15, 1));

        for (final bucket in [minus1s, equalNow]) {
          expect(bucket.resetAbsoluteLabel('en'), 'Resets soon');
          expect(bucket.resetLabel('en'), 'Resets soon');
          expect(bucket.resetCombinedLabel('en'), 'Resets soon');

          expect(bucket.resetAbsoluteLabel('lv'), 'Drīz atjaunosies');
          expect(bucket.resetLabel('lv'), 'Drīz atjaunosies');
          expect(bucket.resetCombinedLabel('lv'), 'Drīz atjaunosies');

          expect(bucket.resetAbsoluteLabel('ru'), 'Скоро сбросится');
          expect(bucket.resetLabel('ru'), 'Скоро сбросится');
          expect(bucket.resetCombinedLabel('ru'), 'Скоро сбросится');
        }

        expect(
          plus1s.resetCombinedLabel('en'),
          'Resets at 11:15 AM (Resets in <1m)',
        );
        expect(
          plus1s.resetCombinedLabel('ru'),
          'Сброс в 11:15 (Сброс менее чем через минуту)',
        );
      });
    });

    test('null resetTime returns empty string', () {
      withClock(fixedClock, () {
        final bucket = bucketFor(null);

        expect(bucket.resetAbsoluteLabel('en'), '');
        expect(bucket.resetAbsoluteLabel('lv'), '');
        expect(bucket.resetAbsoluteLabel('ru'), '');
        expect(bucket.resetLabel('ru'), '');
        expect(bucket.resetCombinedLabel('ru'), '');
      });
    });

    test('ModelFamilyGroup selects quota fraction and resetTime from the same variant', () {
      final groups = ModelFamilyGroup.fromModels(const [
        ModelOption(
          id: 'low',
          label: 'Gemini 3.1 Pro (Low)',
          modelEnum: 'M_LOW',
          quotaRemainingFraction: 0.5,
          quotaResetTime: null,
        ),
        ModelOption(
          id: 'high',
          label: 'Gemini 3.1 Pro (High)',
          modelEnum: 'M_HIGH',
          quotaRemainingFraction: 0.1,
          quotaResetTime: '2026-12-27T17:00:00Z',
        ),
      ]);
      expect(groups, hasLength(1));
      final g = groups.single;
      // Must NOT mix Low's 50% with High's 17:00 reset time.
      expect(g.quotaRemainingFraction, 0.1);
      expect(g.quotaResetTime, '2026-12-27T17:00:00Z');
    });

    testWidgets(
      'AccountQuotaRings and ModelPickerButton render localized reset labels for en, lv, ru',
      (tester) async {
        final resetUtc = utcFromLocal(2026, 12, 27, 14, 30);
        for (final (lang, expectedAbs) in [
          ('en', 'Resets at 2:30 PM'),
          ('lv', 'Atjaunosies plkst. 14:30'),
          ('ru', 'Сброс в 14:30'),
        ]) {
          await withClock(fixedClock, () async {
            final groups = [
              QuotaSummaryGroup(
                displayName: 'Gemini',
                buckets: [
                  QuotaBucketInfo(
                    bucketId: 'b1',
                    window: '5h',
                    displayName: '5h',
                    remainingFraction: 0.65,
                    resetTime: resetUtc,
                  ),
                ],
              ),
            ];
            final snapshot = AccountQuotaSnapshot(
              groups: groups,
              fetchedAt: baseLocal.toUtc(),
            );
            const model = ModelOption(
              id: 'm1',
              label: 'Gemini 3.1 Pro (High)',
              modelEnum: 'M_HIGH',
              quotaRemainingFraction: 0.65,
            );

            await tester.pumpWidget(
              MaterialApp(
                locale: Locale(lang),
                supportedLocales: supportedUiLocales,
                localizationsDelegates: GlobalMaterialLocalizations.delegates,
                theme: buildAgyTheme(
                  brightness: Brightness.dark,
                  seedColor: const Color(kAgyDefaultSeedArgb),
                ),
                home: Scaffold(
                  body: Column(
                    children: [
                      AccountQuotaRings(
                        snapshot: snapshot,
                        selected: true,
                      ),
                      ModelPickerButton(
                        models: const [model],
                        selected: model,
                        quotaGroups: groups,
                        onSelected: (_) {},
                      ),
                    ],
                  ),
                ),
              ),
            );
            await tester.pump();
            final tooltip = tester.widget<Tooltip>(find.byType(Tooltip).first);
            expect(tooltip.message, contains(expectedAbs));

            // Open the ModelPickerButton popover and hover/tap Quota usage flyout.
            await tester.tap(find.byType(ModelPickerButton));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
            final usageTrigger = find.text(translate(lang, 'Quota usage'));
            if (usageTrigger.evaluate().isNotEmpty) {
              await tester.tap(usageTrigger.first);
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 250));
              expect(find.text(expectedAbs), findsWidgets);
            }
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          });
        }
      },
    );
  });
}
