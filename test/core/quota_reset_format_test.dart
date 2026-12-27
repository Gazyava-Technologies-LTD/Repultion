import 'package:agy_client/core/models.dart';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Build deterministic local DateTimes and convert to UTC so assertions hold
  // regardless of the test runner's system timezone.
  DateTime utcFromLocal(int y, int m, int d, int h, int min) =>
      DateTime(y, m, d, h, min).toUtc();

  QuotaBucketInfo bucketFor(DateTime? resetTime) => QuotaBucketInfo(
    bucketId: 'b1',
    window: '5h',
    displayName: '5h',
    remainingFraction: 0.4,
    resetTime: resetTime,
  );

  group('Quota reset time formatting (en, lv, ru)', () {
    final baseLocal = DateTime(2026, 12, 27, 11, 15);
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

    test('tomorrow shows tomorrow + local time', () {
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

    test('past or equal reset time returns Resets soon without duplication', () {
      withClock(fixedClock, () {
        final pastUtc = utcFromLocal(2026, 12, 27, 11, 0);
        final bucket = bucketFor(pastUtc);

        expect(bucket.resetAbsoluteLabel('en'), 'Resets soon');
        expect(bucket.resetAbsoluteLabel('lv'), 'Drīz atjaunosies');
        expect(bucket.resetAbsoluteLabel('ru'), 'Скоро сбросится');

        expect(bucket.resetCombinedLabel('en'), 'Resets soon');
        expect(bucket.resetCombinedLabel('lv'), 'Drīz atjaunosies');
        expect(bucket.resetCombinedLabel('ru'), 'Скоро сбросится');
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
  });
}
