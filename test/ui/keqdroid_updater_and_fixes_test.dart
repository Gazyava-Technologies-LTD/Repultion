import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/pages/chat_page.dart'
    show buildAmbientDitherPixels;
import 'package:agy_client/ui/pages/extensions/automations.dart';
import 'package:agy_client/ui/pages/settings/general.dart';
import 'package:agy_client/ui/pages/settings/memrova.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/app_update_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _FakeHeaders implements HttpHeaders {
  final Map<String, String> values = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = value.toString();
  }

  @override
  String? value(String name) => values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeResponse(this.statusCode, this._bytes);

  @override
  final int statusCode;

  final List<int> _bytes;

  @override
  int get contentLength => _bytes.length;

  @override
  final HttpHeaders headers = _FakeHeaders();

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(_bytes).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this._response);

  final HttpClientResponse _response;

  @override
  final HttpHeaders headers = _FakeHeaders();

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async => _response;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._body);

  final String _body;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest(_FakeResponse(HttpStatus.ok, utf8.encode(_body)));

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SidecarTestController extends HermeticTestController {
  _SidecarTestController(this.sidecarItems) : super(backend: FakeNativeBackend());

  @override
  final List<SidecarStatusItem> sidecarItems;
}

Widget _wrap(Widget child, {Locale locale = const Locale('en')}) => MaterialApp(
  locale: locale,
  supportedLocales: supportedUiLocales,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

void main() {
  testWidgets(
    'GeneralSettings removes Interface Layout / Knowledge Work and isKnowledgeLayout stays false',
    (tester) async {
      final ctrl = createHermeticController(backend: FakeNativeBackend());
      addTearDown(ctrl.dispose);

      // Even if legacy settings had 'knowledge', software engineering mode is forced.
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(interfaceLayout: 'knowledge'),
      );
      expect(ctrl.isKnowledgeLayout, isFalse);

      await tester.pumpWidget(_wrap(GeneralSettings(ctrl)));
      await tester.pumpAndSettle();

      expect(find.text('Interface Layout'), findsNothing);
      expect(find.text('Knowledge Work'), findsNothing);
      expect(find.text('Software Engineering'), findsNothing);
      expect(find.text('Permissions'), findsOneWidget);
    },
  );

  testWidgets(
    'Automations sidecar cards stretch to uniform full width without jagged centering',
    (tester) async {
      final ctrl = _SidecarTestController(const [
        SidecarStatusItem(
          sidecarId: 'android_compose_preview',
          displayName: 'Android Compose Preview',
          description: 'Short description.',
          status: 'SIDECAR_STATUS_RUNNING',
          baseUrl: 'http://127.0.0.1:4101',
          hasWebUi: true,
          views: [
            SidecarUiViewInfo(
              entrypoint: 'SIDECAR_UI_ENTRYPOINT_AUX_PANE',
              path: '/',
            ),
          ],
        ),
        SidecarStatusItem(
          sidecarId: 'android_device_hub',
          displayName: 'Android Device Hub',
          description:
              'A significantly longer description for managing Android Virtual Devices and emulators across the host.',
          status: 'SIDECAR_STATUS_RUNNING',
          baseUrl: 'http://127.0.0.1:4102',
          hasWebUi: true,
          views: [
            SidecarUiViewInfo(
              entrypoint: 'SIDECAR_UI_ENTRYPOINT_AUX_PANE',
              path: '/',
            ),
          ],
        ),
        SidecarStatusItem(
          sidecarId: 'swarm',
          displayName: 'Swarm',
          description: 'Live view of the native swarm board.',
          status: 'SIDECAR_STATUS_RUNNING',
          baseUrl: 'http://127.0.0.1:4103',
          hasWebUi: true,
          views: [
            SidecarUiViewInfo(
              entrypoint: 'SIDECAR_UI_ENTRYPOINT_AUX_PANE',
              path: '/',
            ),
          ],
        ),
      ]);
      addTearDown(ctrl.dispose);

      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => buildAutomationList(
              context,
              ctrl,
              onBackToChat: () {},
              onOpenSidecar: (_, _) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final r1 = tester.getRect(
        find.byKey(const ValueKey('sidecar_card_android_compose_preview')),
      );
      final r2 = tester.getRect(
        find.byKey(const ValueKey('sidecar_card_android_device_hub')),
      );
      final r3 = tester.getRect(
        find.byKey(const ValueKey('sidecar_card_swarm')),
      );

      expect(r1.width, closeTo(868.0, 2.0));
      expect(r2.width, closeTo(r1.width, 0.5));
      expect(r3.width, closeTo(r1.width, 0.5));
      expect(r1.left, closeTo(r2.left, 0.5));
      expect(r2.left, closeTo(r3.left, 0.5));
    },
  );

  testWidgets(
    'MemrovaSettings renders visible M3 outlined borders on all text fields',
    (tester) async {
      final ctrl = createHermeticController(backend: FakeNativeBackend());
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(_wrap(MemrovaSettings(ctrl)));
      await tester.pumpAndSettle();

      for (final keyName in [
        'memrova_url_field',
        'memrova_pairing_code_field',
        'memrova_device_name_field',
        'memrova_project_id_field',
        'memrova_cli_path_field',
        'memrova_home_path_field',
      ]) {
        final field = tester.widget<TextField>(find.byKey(ValueKey(keyName)));
        expect(
          field.decoration?.border,
          isA<OutlineInputBorder>(),
          reason: '$keyName must use agyFieldDecoration with OutlineInputBorder',
        );
        expect(field.decoration?.filled, isTrue);
      }
    },
  );

  testWidgets(
    'AppVersionUpdateCard shows KeqDroid-style status and opens AppUpdateDialog on available release',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync(
        'repultion_about_upd_test_',
      );
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final releasesJson = jsonEncode([
        {
          'tag_name': 'v0.9.0',
          'name': 'v0.9.0',
          'body': 'KeqDroid style release notes',
          'html_url':
              'https://github.com/Gazyava-Technologies-LTD/Repultion/releases/tag/v0.9.0',
          'published_at': '2026-06-01T10:00:00Z',
          'assets': [
            {
              'name': 'Repultion-windows-x64.zip',
              'browser_download_url':
                  'https://github.com/Gazyava-Technologies-LTD/Repultion/releases/download/v0.9.0/Repultion-windows-x64.zip',
              'size': 10 * 1024 * 1024,
            },
            {
              'name': 'SHA256SUMS',
              'browser_download_url':
                  'https://github.com/Gazyava-Technologies-LTD/Repultion/releases/download/v0.9.0/SHA256SUMS',
              'size': 128,
            },
          ],
        },
      ]);

      final updater = AppUpdateController(
        currentVersion: '0.3.0',
        operatingSystem: 'windows',
        httpClientFactory: () => _FakeHttpClient(releasesJson),
        installKindDetector: () async => AppInstallKind.windowsPortable,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
      );
      addTearDown(updater.dispose);

      await tester.pumpWidget(_wrap(AppVersionUpdateCard(updater)));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('about_app_version_card')),
        findsOneWidget,
      );
      expect(find.text('App version'), findsOneWidget);
      expect(find.text('v0.3.0'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('about_check_updates_button')),
      );
      for (var i = 0; i < 10 && !updater.state.hasUpdate; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(
        updater.state.phase,
        AppUpdatePhase.available,
        reason: 'error=${updater.state.errorMessage}',
      );
      await tester.pump(const Duration(milliseconds: 300));

      // Dialog opened automatically after finding v0.9.0.
      expect(find.byType(AppUpdateDialog), findsOneWidget);
      expect(find.text('v0.3.0 → v0.9.0'), findsOneWidget);

      // Dismiss dialog and verify inline update callout stays visible in card.
      await tester.tap(find.text('Later'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const ValueKey('about_update_available_callout')),
        findsOneWidget,
      );
      expect(find.text('New version available'), findsOneWidget);
    },
  );

  test('buildAmbientDitherPixels produces valid premultiplied RGBA8888 bounded to 1/255', () {
    for (final isDark in [true, false]) {
      final px = buildAmbientDitherPixels(isDark: isDark, dim: 32);
      expect(px.length, 32 * 32 * 4);
      var nonZero = 0;
      for (var i = 0; i < px.length; i += 4) {
        final r = px[i];
        final g = px[i + 1];
        final b = px[i + 2];
        final a = px[i + 3];
        expect(a, lessThanOrEqualTo(1));
        expect(r, lessThanOrEqualTo(a));
        expect(g, lessThanOrEqualTo(a));
        expect(b, lessThanOrEqualTo(a));
        if (a > 0) nonZero++;
      }
      expect(nonZero, greaterThan(0));
      expect(nonZero, lessThan(32 * 32));
    }
  });
}
