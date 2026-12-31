import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector/memrova.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _MemrovaFakeHeaders implements HttpHeaders {
  @override
  ContentType? contentType;
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MemrovaFakeRequest implements HttpClientRequest {
  _MemrovaFakeRequest(this.uri);
  @override
  final Uri uri;
  @override
  final HttpHeaders headers = _MemrovaFakeHeaders();
  @override
  bool followRedirects = true;
  @override
  void add(List<int> data) {}

  @override
  Future<HttpClientResponse> close() async {
    final Object payload = switch (uri.path) {
      '/v1/context' => {
        'context_id': '22222222-3333-4444-5555-666666666666',
        'prepared_at': '2026-12-30T16:00:00Z',
        'policy': 1,
        'budget': 4000,
        'counter': 'utf8-byte-upper-bound',
        'estimated_tokens': 88,
        'state': 'resume',
        'warnings': ['Uncommitted file missing'],
        'mode': 'hybrid',
        'included': const [],
        'skipped': const [],
        'text': 'Continue exporting JSONL tasks.',
        'delivery': 'prepared',
      },
      '/v1/handoffs' => [
        {
          'entity_id': 'handoff_1',
          'revision': 1,
          'payload': {
            'task_id': 't1',
            'branch': 'main',
            'goal': 'Build Memrova panel',
            'done': ['HTTP client'],
            'checks': const [],
            'pending': ['Run CI'],
            'failed_attempts': const [],
            'dirty_paths': ['lib/ui/pages/inspector/memrova.dart'],
            'next': 'Verify inspector tabs',
            'sources': ['a' * 64],
            'lifecycle': 'in_progress',
          },
        },
      ],
      '/v1/search' => {
        'messages': const [],
        'memories': {
          'mode': 'hybrid',
          'hits': [
            {
              'entity_id': 'm1',
              'revision': 2,
              'payload': {
                'kind': 'decision',
                'body': 'Keep Memrova optional in inspector.',
                'status': 'user_stated',
                'evidence': [
                  {'message_id': 'a' * 64},
                ],
              },
              'score': 0.95,
              'reasons': ['title match'],
            },
          ],
        },
      },
      _ => const <String, dynamic>{},
    };
    return _MemrovaFakeResponse(utf8.encode(jsonEncode(payload)));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MemrovaFakeResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _MemrovaFakeResponse(this._bytes);
  final List<int> _bytes;
  @override
  int get statusCode => HttpStatus.ok;
  @override
  int get contentLength => _bytes.length;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream.value(_bytes).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MemrovaFakeClient implements HttpClient {
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _MemrovaFakeRequest(url);
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MemrovaHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _MemrovaFakeClient();
}

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

void main() {
  testWidgets(
    'SettingsPage exposes Memrova category, validates URL, and toggles integration',
    (tester) async {
      final ctrl = createHermeticController(
        backend: FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        _wrap(SettingsPage(controller: ctrl, onBackToChat: () {})),
      );
      await tester.pumpAndSettle();

      expect(find.text('Memrova'), findsOneWidget);
      await tester.tap(find.text('Memrova'));
      await tester.pumpAndSettle();

      expect(find.text('Enable Memrova integration'), findsOneWidget);
      expect(find.byKey(const ValueKey('memrova_url_field')), findsOneWidget);

      // Non-loopback plain HTTP URL is rejected inline.
      await tester.enterText(
        find.byKey(const ValueKey('memrova_url_field')),
        'http://remote.example.com',
      );
      await tester.tap(find.byKey(const ValueKey('memrova_test_btn')));
      await tester.pump();
      expect(
        find.textContaining('Use HTTPS or a loopback HTTP address'),
        findsOneWidget,
      );

      // Toggle integration switch updates ClientSettings.
      expect(ctrl.settings.memrovaEnabled, isFalse);
      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();
      expect(ctrl.settings.memrovaEnabled, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'InspectorMemrovaTab shows unconfigured guidance and renders context, handoffs, and search when paired',
    (tester) async {
      final ctrlUnpaired = createHermeticController(
        backend: FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          initialSettings: const ClientSettings(
            autoStartServer: false,
            memrovaEnabled: true,
          ),
        ),
      );
      addTearDown(ctrlUnpaired.dispose);
      await ctrlUnpaired.initialize();

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 440,
            height: 800,
            child: InspectorMemrovaTab(controller: ctrlUnpaired),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Memrova is not paired yet'), findsOneWidget);

      final ctrlPaired = createHermeticController(
        backend: FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          initialSettings: const ClientSettings(
            autoStartServer: false,
            memrovaEnabled: true,
            memrovaUrl: 'http://127.0.0.1:4190',
            memrovaToken: 'abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG',
            memrovaProjectId: 'repultion',
          ),
        ),
      );
      addTearDown(ctrlPaired.dispose);

      await HttpOverrides.runWithHttpOverrides(() async {
        await ctrlPaired.initialize();
        await ctrlPaired.memrova.refreshInspector();

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 440,
              height: 800,
              child: InspectorMemrovaTab(controller: ctrlPaired),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Context section
        expect(
          find.textContaining('Continue exporting JSONL tasks.'),
          findsOneWidget,
        );
        expect(find.text('Uncommitted file missing'), findsOneWidget);

        // Handoffs section
        await tester.tap(find.text('Handoffs'));
        await tester.pumpAndSettle();
        expect(find.text('Build Memrova panel'), findsOneWidget);
        expect(find.textContaining('Verify inspector tabs'), findsOneWidget);

        // Search section
        await tester.tap(find.text('Search'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('memrova_search_field')),
          'optional',
        );
        await ctrlPaired.memrova.searchMemory('optional');
        await tester.pumpAndSettle();
        expect(
          find.text('Keep Memrova optional in inspector.'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }, _MemrovaHttpOverrides());
    },
  );
}
