import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ProjectsController extends HermeticTestController {
  _ProjectsController(this._visible) : super(backend: FakeNativeBackend());

  final List<ProjectItem> _visible;

  @override
  List<ProjectItem> get visibleProjects => _visible;
}

class _MarketplaceClient implements HttpClient {
  _MarketplaceClient(this.payload, {required this.onRequest});

  final List<int> payload;
  final void Function(Uri url) onRequest;
  final HttpHeaders _headers = _MarketplaceHeaders();

  @override
  set connectionTimeout(Duration? value) {}

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    onRequest(url);
    return _MarketplaceRequest(payload, _headers);
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MarketplaceRequest implements HttpClientRequest {
  _MarketplaceRequest(this.payload, this.headers);

  final List<int> payload;

  @override
  final HttpHeaders headers;

  @override
  Future<HttpClientResponse> close() async => _MarketplaceResponse(payload);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MarketplaceResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _MarketplaceResponse(this.payload);

  final List<int> payload;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => payload.length;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream.value(payload).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MarketplaceHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('settings search matches multiword controls and hides unrelated sections', (
    tester,
  ) async {
    final ctrl = createHermeticController(backend: FakeNativeBackend());
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsPage(
            controller: ctrl,
            onBackToChat: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final search = find.widgetWithText(TextField, 'Search settings');
    for (final (query, target) in [
      ('auto-execution', 'General'),
      ('terminal allowlist', 'General'),
      ('theme dark', 'Appearance'),
      ('language_server path', 'Application'),
    ]) {
      await tester.enterText(search, query);
      await tester.pumpAndSettle();
      expect(find.text(target).hitTestable(), findsWidgets);
      expect(find.text('Conversations'), findsNothing);
      expect(find.text('Browser'), findsNothing);
    }
    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    expect(find.text('Conversations'), findsOneWidget);
  });

  testWidgets(
    'settings search matches multiword Projects, hides empty section headers, and lists Ctrl + \\ shortcut',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final ctrl = _ProjectsController(const [
        ProjectItem(id: 'p1', name: 'alpha_beta_service'),
        ProjectItem(id: 'p2', name: 'gamma_worker'),
      ]);
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsPage(
              controller: ctrl,
              onBackToChat: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Projects'), findsOneWidget);
      expect(find.text('Not in Project'), findsOneWidget);

      final search = find.widgetWithText(TextField, 'Search settings');
      await tester.enterText(search, 'alpha service');
      await tester.pumpAndSettle();
      expect(find.text('alpha_beta_service').hitTestable(), findsOneWidget);
      expect(find.text('gamma_worker'), findsNothing);
      expect(find.text('Projects'), findsOneWidget);
      expect(find.text('Settings'), findsNothing);
      expect(find.text('Not in Project'), findsNothing);

      await tester.enterText(search, 'unmatched_query_xyz');
      await tester.pumpAndSettle();
      expect(find.text('Settings'), findsNothing);
      expect(find.text('Projects'), findsNothing);
      expect(find.text('Not in Project'), findsNothing);
      expect(find.text('alpha_beta_service'), findsNothing);

      await tester.enterText(search, r'ctrl + \');
      await tester.pumpAndSettle();
      expect(find.text('Shortcuts').hitTestable(), findsOneWidget);
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Projects'), findsNothing);
      expect(find.text('Not in Project'), findsNothing);

      await tester.enterText(search, '');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Shortcuts'));
      await tester.pumpAndSettle();
      expect(find.text('Toggle inspector'), findsOneWidget);
      expect(find.text(r'Ctrl + \'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets('ExtensionsPage(initialTab: 4) automatically loads Marketplace', (
    tester,
  ) async {
    final ctrl = createHermeticController(backend: FakeNativeBackend());
    addTearDown(ctrl.dispose);

    var marketplaceRequests = 0;
    Uri? requestedUri;
    final payload = utf8.encode(
      jsonEncode({
        'plugins': [
          {
            'name': 'Cloud Assist',
            'author': 'Google',
            'description': 'Cloud helper plugin',
            'shelf': 'featured',
          },
        ],
      }),
    );

    await HttpOverrides.runZoned(
      () async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ExtensionsPage(
                controller: ctrl,
                initialTab: 4,
                sidebarCollapsed: false,
                onToggleSidebar: () {},
                onBackToChat: () {},
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pumpAndSettle();
      },
      createHttpClient: (_) => _MarketplaceClient(
        payload,
        onRequest: (uri) {
          marketplaceRequests++;
          requestedUri = uri;
        },
      ),
    );

    expect(marketplaceRequests, 1);
    expect(requestedUri?.toString(), 'https://antigravity.google/api/marketplace');
    expect(find.text('Marketplace (1)'), findsOneWidget);
    expect(find.text('Cloud Assist'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
