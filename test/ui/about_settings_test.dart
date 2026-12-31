import 'package:agy_client/core/services/desktop.dart';
import 'package:agy_client/core/services/github_contributors.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/pages/settings/about.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/app_update_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _StubContributorsService extends GitHubContributorsService {
  _StubContributorsService(this._list);

  final List<RepultionContributor> _list;

  @override
  List<RepultionContributor> get currentSnapshot => _list;

  @override
  RepultionContributor get currentOrganizationSnapshot =>
      kRepultionOrganization;

  @override
  List<RepultionContributor> get currentSpecialThanksSnapshot =>
      kRepultionSpecialThanks;

  @override
  Future<List<RepultionContributor>> fetchCoreContributors({
    bool forceRefresh = false,
  }) async => _list;

  @override
  Future<List<RepultionContributor>> fetchSpecialThanks({
    bool forceRefresh = false,
  }) async => kRepultionSpecialThanks;

  @override
  Future<RepultionContributor> fetchOrganization({
    bool forceRefresh = false,
  }) async => kRepultionOrganization;
}

void main() {
  testWidgets(
    'About appears directly under Usage in Settings and displays 3 contributors without license/Telegram links',
    (tester) async {
      final ctrl = createHermeticController(backend: FakeNativeBackend());
      addTearDown(ctrl.dispose);

      final opened = <Uri>[];
      debugExternalUriLauncher = (uri) async {
        opened.add(uri);
        return true;
      };
      addTearDown(() => debugExternalUriLauncher = null);

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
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

      // Verify About is directly below Usage in left nav.
      final usageTile = find.text('Использование').first;
      final aboutTile = find.text('О приложении').first;
      expect(aboutTile, findsOneWidget);
      expect(
        tester.getTopLeft(aboutTile).dy,
        greaterThan(tester.getTopLeft(usageTile).dy),
      );

      await tester.tap(aboutTile);
      await tester.pumpAndSettle();

      expect(find.byType(AboutSettings), findsOneWidget);
      expect(find.byType(AppVersionUpdateCard), findsOneWidget);
      expect(
        find.text('Этот проект не был бы возможен без этих людей'),
        findsOneWidget,
      );
      expect(find.text('@kuroleesov'), findsOneWidget);
      expect(find.text('@Cybertveu'), findsOneWidget);
      expect(find.text('@staaoposten'), findsOneWidget);

      // No license or Telegram chat clutter.
      expect(find.textContaining('AGPL'), findsNothing);
      expect(find.textContaining('Telegram'), findsNothing);
      expect(find.textContaining('t.me'), findsNothing);

      // Clicking a contributor opens their GitHub profile.
      await tester.tap(find.byKey(const ValueKey('about_contributor_168861277')));
      await tester.pump();
      expect(opened, contains(Uri.parse('https://github.com/Cybertveu')));

      // Special thanks card for Lemonochka opens her GitHub profile.
      final specialThanksTile = find.byKey(
        const ValueKey('about_special_thanks_219522771'),
      );
      expect(find.text('Особая благодарность'), findsOneWidget);
      expect(find.text('Alice'), findsOneWidget);
      expect(find.text('@Lemonochka'), findsOneWidget);
      await Scrollable.ensureVisible(
        tester.element(specialThanksTile),
        alignment: 0.5,
      );
      await tester.pumpAndSettle();
      await tester.tap(specialThanksTile);
      await tester.pump();
      expect(opened, contains(Uri.parse('https://github.com/Lemonochka')));

      // Organization card appears below special thanks and opens its GitHub page.
      final orgTile = find.byKey(const ValueKey('about_organization_369405578'));
      expect(find.text('Организация'), findsOneWidget);
      expect(find.text('Gazyava Technologies LTD.'), findsOneWidget);
      expect(find.text('@Gazyava-Technologies-LTD'), findsOneWidget);
      await Scrollable.ensureVisible(tester.element(orgTile), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(orgTile);
      await tester.pump();
      expect(
        opened,
        contains(Uri.parse('https://github.com/Gazyava-Technologies-LTD')),
      );
    },
  );

  testWidgets(
    'About renders cleanly at 920x620 with 2.0x textScale in en/ru/lv',
    (tester) async {
      tester.view.physicalSize = const Size(920, 620);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final service = _StubContributorsService(kRepultionCoreContributors);
      for (final lang in ['en', 'ru', 'lv']) {
        final ctrl = createHermeticController(backend: FakeNativeBackend());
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
                body: AboutSettings(ctrl, contributorsService: service),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        ctrl.dispose();
      }
    },
  );
}
