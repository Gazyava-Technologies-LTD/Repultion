import 'package:agy_client/core/models.dart';
import 'package:agy_client/l10n/lv.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/main.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

void main() {
  test('older settings and unsupported languages fall back to English', () {
    for (final json in <Map<String, dynamic>>[
      {},
      {'uiLanguage': 'xx'},
      {'uiLanguage': 1},
    ]) {
      expect(ClientSettings.fromJson(json).uiLanguage, 'en');
    }
    const settings = ClientSettings(voiceLanguage: 'ru');
    final saved = settings
        .copyWith(uiLanguage: 'lv')
        .copyWith(themeMode: 'dark');
    final loaded = ClientSettings.fromJson(saved.toJson());
    expect(loaded.uiLanguage, 'lv');
    expect(loaded.voiceLanguage, 'ru');
  });

  test('Latvian translations keep all interpolation slots', () {
    final slot = RegExp(r'\{\d+\}');
    List<String> slots(String text) =>
        slot.allMatches(text).map((m) => m[0]!).toList()..sort();
    for (final entry in latvian.entries) {
      expect(entry.value.trim(), isNotEmpty, reason: entry.key);
      expect(slots(entry.value), slots(entry.key), reason: entry.key);
    }
    expect(
      translate('lv', 'Close {0}', ['Settings{1}']),
      'Aizvērt Settings{1}',
    );
    expect(translate('lv', 'Missing {0}', ['a']), 'Missing a');
    expect(translate('en', 'Close {0}', ['a']), 'Close a');
  });

  testWidgets('switch language in place, search settings and restore English', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final backend = FakeNativeBackend(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        voiceLanguage: 'ru',
      ),
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    await tester.pumpWidget(AgyClientApp(controller: ctrl));
    Future<void> tap(String text) async {
      await tester.tap(find.text(text).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
    }

    await tester.pump(const Duration(milliseconds: 100));
    await tap('Settings');
    await tap('Latviešu');
    expect(backend.getClientSettings().uiLanguage, 'lv');
    expect(backend.getClientSettings().voiceLanguage, 'ru');
    expect(find.text('Saskarnes valoda'), findsOneWidget);
    expect(find.text('Lietotne'), findsOneWidget);
    expect(
      Localizations.localeOf(tester.element(find.byType(SettingsPage)))
          .languageCode,
      'lv',
    );
    final search = find
        .descendant(
          of: find.byType(SettingsPage),
          matching: find.byType(EditableText),
        )
        .first;
    await tester.enterText(search, 'izskats');
    await tester.pump();
    expect(find.text('Izskats'), findsOneWidget);
    expect(find.text('Lietotne'), findsNothing);
    await tester.enterText(search, '');
    await tester.pump();
    await tap('Lietotne');
    expect(find.text('Valodas serveris'), findsOneWidget);
    await tap('Vispārīgi');
    await tap('English');
    expect(backend.getClientSettings().uiLanguage, 'en');
    expect(find.text('Display language'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets(
    'switch en -> ru -> lv preserves voiceLanguage and Russian settings search matches all key queries',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final backend = FakeNativeBackend(
        initialSettings: const ClientSettings(
          autoStartServer: false,
          voiceLanguage: 'en',
        ),
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      await tester.pumpWidget(AgyClientApp(controller: ctrl));

      Future<void> tap(String text) async {
        await tester.tap(find.text(text).first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));
      }

      await tester.pump(const Duration(milliseconds: 100));
      await tap('Settings');
      await tap('Русский');
      expect(backend.getClientSettings().uiLanguage, 'ru');
      expect(backend.getClientSettings().voiceLanguage, 'en');
      expect(
        Localizations.localeOf(tester.element(find.byType(SettingsPage)))
            .languageCode,
        'ru',
      );

      final search = find
          .descendant(
            of: find.byType(SettingsPage),
            matching: find.byType(EditableText),
          )
          .first;

      Future<void> expectSearchMatches(String query, String expectedSection) async {
        await tester.enterText(search, query);
        await tester.pump();
        expect(find.text('Настройки не найдены'), findsNothing, reason: query);
        expect(find.text(expectedSection), findsWidgets, reason: query);
      }

      await expectSearchMatches('язык', 'Основные');
      await expectSearchMatches('тема', 'Внешний вид');
      await expectSearchMatches('аккаунт', 'Аккаунт');
      await expectSearchMatches('квота', 'Модели');
      await expectSearchMatches('папка серверов', 'Приложение');

      await tester.enterText(search, '');
      await tester.pump();

      // Switch ru -> lv and confirm voiceLanguage stays 'en'.
      await tap('Основные');
      await tap('Latviešu');
      expect(backend.getClientSettings().uiLanguage, 'lv');
      expect(backend.getClientSettings().voiceLanguage, 'en');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
