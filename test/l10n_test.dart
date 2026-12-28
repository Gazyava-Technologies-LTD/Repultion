import 'package:agy_client/core/models/settings.dart';
import 'package:agy_client/l10n/lv.dart';
import 'package:agy_client/l10n/ru.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/test_controller.dart';

void main() {
  group('l10n ru dictionary parity', () {
    test('russian and latvian have identical key sets', () {
      final lvKeys = latvian.keys.toSet();
      final ruKeys = russian.keys.toSet();
      final missingInRu = lvKeys.difference(ruKeys);
      final extraInRu = ruKeys.difference(lvKeys);

      expect(missingInRu, isEmpty, reason: 'Missing in ru.dart: $missingInRu');
      expect(extraInRu, isEmpty, reason: 'Extra in ru.dart: $extraInRu');
    });

    test('every russian translation is non-empty and preserves placeholders', () {
      final slotPattern = RegExp(r'\{(\d+)\}');
      for (final entry in russian.entries) {
        expect(
          entry.value.trim(),
          isNotEmpty,
          reason: 'Empty translation for "${entry.key}"',
        );
        final expectedSlots = slotPattern
            .allMatches(entry.key)
            .map((m) => m.group(0)!)
            .toSet();
        final actualSlots = slotPattern
            .allMatches(entry.value)
            .map((m) => m.group(0)!)
            .toSet();
        expect(
          actualSlots,
          expectedSlots,
          reason: 'Placeholder mismatch for "${entry.key}" -> "${entry.value}"',
        );
      }
    });

    test('supportedUiLocales includes en, lv, and ru', () {
      expect(
        supportedUiLocales,
        containsAll([const Locale('en'), const Locale('lv'), const Locale('ru')]),
      );
    });

    test('ClientSettings parses ru, lv, and falls back to en', () {
      expect(ClientSettings.fromJson({'uiLanguage': 'ru'}).uiLanguage, 'ru');
      expect(ClientSettings.fromJson({'uiLanguage': 'lv'}).uiLanguage, 'lv');
      expect(ClientSettings.fromJson({'uiLanguage': 'en'}).uiLanguage, 'en');
      expect(ClientSettings.fromJson({'uiLanguage': 'de'}).uiLanguage, 'en');
      expect(ClientSettings.fromJson({}).uiLanguage, 'en');
    });
  });

  group('Russian plural helper', () {
    test('russianPlural handles one/few/many edge cases', () {
      String fmt(int n) =>
          '$n ${russianPlural(n, one: 'шаг', few: 'шага', many: 'шагов')}';
      expect(fmt(0), '0 шагов');
      expect(fmt(1), '1 шаг');
      expect(fmt(2), '2 шага');
      expect(fmt(4), '4 шага');
      expect(fmt(5), '5 шагов');
      expect(fmt(11), '11 шагов');
      expect(fmt(12), '12 шагов');
      expect(fmt(14), '14 шагов');
      expect(fmt(21), '21 шаг');
      expect(fmt(22), '22 шага');
      expect(fmt(25), '25 шагов');
      expect(fmt(101), '101 шаг');
      expect(fmt(111), '111 шагов');
    });

    test('translate applies plural rules for ru and leaves en/lv unchanged', () {
      expect(translate('ru', '{0}m ago', [1]), '1 минуту назад');
      expect(translate('ru', '{0}m ago', [2]), '2 минуты назад');
      expect(translate('ru', '{0}m ago', [5]), '5 минут назад');
      expect(translate('ru', '{0}m ago', [11]), '11 минут назад');
      expect(translate('ru', '{0}m ago', [21]), '21 минуту назад');

      expect(translate('ru', '{0}h ago', [1]), '1 час назад');
      expect(translate('ru', '{0}h ago', [3]), '3 часа назад');
      expect(translate('ru', '{0}h ago', [5]), '5 часов назад');

      expect(translate('ru', '{0}d ago', [1]), '1 день назад');
      expect(translate('ru', '{0}d ago', [2]), '2 дня назад');
      expect(translate('ru', '{0}d ago', [5]), '5 дней назад');

      expect(translate('ru', ' · {0} steps', [1]), ' · 1 шаг');
      expect(translate('ru', ' · {0} steps', [3]), ' · 3 шага');
      expect(translate('ru', ' · {0} steps', [12]), ' · 12 шагов');

      expect(translate('ru', '{0} files changed', [1]), 'Изменён 1 файл');
      expect(translate('ru', '{0} files changed', [2]), 'Изменено 2 файла');
      expect(translate('ru', '{0} files changed', [5]), 'Изменено 5 файлов');

      expect(translate('en', '{0}m ago', [5]), '5m ago');
      expect(translate('lv', '{0}m ago', [5]), 'pirms 5 min');
    });
  });

  testWidgets('Russian UI renders shell and settings without layout overflow', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final controller = createTestController();
    await controller.initialize();
    controller.updateClientSettings(
      controller.settings.copyWith(uiLanguage: 'ru'),
    );

    await tester.pumpWidget(AgyClientApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('Новый разговор'), findsOneWidget);
    expect(find.text('Настройки'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Настройки'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('Язык интерфейса'), findsOneWidget);
    expect(find.text('Русский'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
