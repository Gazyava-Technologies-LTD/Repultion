import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector/previews.dart';
import 'package:agy_client/ui/pages/plugin_detail_view.dart';
import 'package:agy_client/ui/pages/settings/controls.dart' show SettingsTile;
import 'package:agy_client/ui/pages/settings/general.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/remote_image_gate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_controller.dart';

Widget _wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

class _Headers implements HttpHeaders {
  final values = <String, String>{};

  @override
  String? value(String name) => values[name];

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name] = value as String;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response({
    this.statusCode = HttpStatus.ok,
    this.contentLength = -1,
    this.body = const Stream.empty(),
    String? location,
    String? contentEncoding,
  }) {
    if (location != null) headers.set(HttpHeaders.locationHeader, location);
    if (contentEncoding != null) {
      headers.set(HttpHeaders.contentEncodingHeader, contentEncoding);
    }
  }

  @override
  final int statusCode;

  @override
  final int contentLength;

  @override
  final HttpHeaders headers = _Headers();

  final Stream<List<int>> body;
  int reads = 0;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    reads++;
    return body.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request implements HttpClientRequest {
  _Request(this.reply);

  final FutureOr<_Response> Function() reply;

  @override
  final HttpHeaders headers = _Headers();
  @override
  bool followRedirects = true;
  @override
  bool persistentConnection = true;

  @override
  Future<HttpClientResponse> close() async {
    expectSync(followRedirects, isFalse);
    expectSync(persistentConnection, isFalse);
    expectSync(headers.value(HttpHeaders.acceptEncodingHeader), 'identity');
    return await reply();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HttpHarness {
  _HttpHarness({this.reply, this.checkConnection = false});

  final FutureOr<_Response> Function(Uri)? reply;
  final bool checkConnection;
  final requests = <Uri>[];
  final forcedCloses = <bool>[];

  Future<T> run<T>(Future<T> Function() body) => HttpOverrides.runZoned(
    body,
    createHttpClient: (_) => _RecordingClient(this),
  );
}

typedef _ConnectionFactory = Future<ConnectionTask<Socket>> Function(
  Uri,
  String?,
  int?,
);

class _RecordingClient implements HttpClient {
  _RecordingClient(this.harness);

  final _HttpHarness harness;
  _ConnectionFactory? _connectionFactory;
  String Function(Uri)? _findProxy;

  @override
  bool autoUncompress = true;

  @override
  set connectionFactory(_ConnectionFactory? factory) {
    _connectionFactory = factory;
  }

  @override
  set findProxy(String Function(Uri)? findProxy) => _findProxy = findProxy;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    harness.requests.add(url);
    expectSync(autoUncompress, isFalse);
    expectSync(_findProxy!(url), 'DIRECT');
    if (harness.checkConnection) {
      final task = await _connectionFactory!(url, null, null);
      await task.socket;
    }
    return _Request(
      () =>
          harness.reply?.call(url) ??
          _Response(statusCode: HttpStatus.notFound),
    );
  }

  @override
  void close({bool force = false}) => harness.forcedCloses.add(force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Socket implements Socket {
  bool destroyed = false;

  @override
  void destroy() => destroyed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ReadmeController extends HermeticTestController {
  @override
  PluginItem? findPluginByKey(String key) => key == 'preview-plugin'
      ? const PluginItem(
          id: 'preview-plugin',
          name: 'Preview Plugin',
          dirName: 'preview-plugin',
          readme: '![README image](https://readme.example/logo.png)',
        )
      : null;
}

const _imageSource = 'https://tracker.example/p.png?d=secret';
const _markdown = AgyMarkdownView(data: '![x]($_imageSource)');
const _loadImage = 'Load image from tracker.example';

void main() {
  testWidgets('remote image is not fetched until the user clicks', (t) async {
    final http = _HttpHarness();
    await http.run(() async {
      await t.pumpWidget(_wrap(_markdown));

      expect(http.requests, isEmpty);
      expect(
        find.byWidgetPredicate((w) => w is Image && w.image is NetworkImage),
        findsNothing,
      );
      expect(find.textContaining('tracker.example'), findsOneWidget);
      expect(find.text('x'), findsOneWidget);
      expect(find.byType(ChatImagePreview), findsNothing);

      await t.tap(find.text(_loadImage));
      await t.pumpAndSettle();
      expect(http.requests, [Uri.parse(_imageSource)]);
      expect(find.text(_loadImage), findsNothing);
      final thumbnail = t.widget<Image>(find.byType(Image));
      expect(
        (thumbnail.image as ResizeImage).imageProvider,
        isA<CappedNetworkImage>(),
      );

      await t.tap(find.byType(ChatImagePreview));
      await t.pumpAndSettle();
      final zoom = find.byType(InteractiveViewer);
      expect(zoom, findsOneWidget);
      final zoomed = t.widget<Image>(
        find.descendant(of: zoom, matching: find.byType(Image)),
      );
      expect(
        (zoomed.image as ResizeImage).imageProvider,
        isA<CappedNetworkImage>(),
      );
      expect(http.requests, [Uri.parse(_imageSource), Uri.parse(_imageSource)]);
      expect(http.forcedCloses, [true, true]);
    });
  });

  test('loopback, link-local and private hosts are refused', () async {
    final http = _HttpHarness();
    for (final host in [
      '127.0.0.1',
      'localhost',
      'localhost.',
      'host.localhost',
      '169.254.169.254',
      '10.0.0.5',
      '172.16.0.1',
      '192.168.10.1',
      '0.0.0.0',
      '100.64.0.1',
      '224.0.0.1',
      '2130706433',
      '127.1',
      '0x7f.0x0.0x0.0x1',
      '[::1]',
      '[::ffff:127.0.0.1]',
      '[fe80::1]',
      '[fd00::1]',
    ]) {
      final uri = Uri.parse('http://$host/a.png');
      expect(isFetchableRemoteImageHost(uri), isFalse, reason: host);
      await http.run(
        () => expectLater(
          CappedNetworkImage(uri).fetchBytes(),
          throwsA(isA<HttpException>()),
        ),
      );
    }
    expect(http.requests, isEmpty);
    expect(isFetchableRemoteImageHost(Uri.parse(_imageSource)), isTrue);
    expect(isFetchableRemoteImageHost(Uri.parse('https://8.8.8.8/x')), isTrue);
    expect(
      isFetchableRemoteImageHost(Uri.parse('http://account@tracker.example/x')),
      isFalse,
    );
    expect(
      isFetchableRemoteImageHost(Uri.parse('ftp://tracker.example/x')),
      isFalse,
    );
  });

  testWidgets('URI replacement requires a new click even on the same host', (
    t,
  ) async {
    final http = _HttpHarness();
    await http.run(() async {
      await t.pumpWidget(_wrap(_markdown));
      await t.tap(find.text(_loadImage));
      await t.pumpAndSettle();
      await t.pumpWidget(
        _wrap(
          const AgyMarkdownView(
            data: '![x](https://tracker.example/p.png?d=changed)',
          ),
        ),
      );
      expect(http.requests, [Uri.parse(_imageSource)]);
      expect(find.text(_loadImage), findsOneWidget);
      expect(find.byType(ChatImagePreview), findsNothing);
    });
  });

  testWidgets('README, Markdown, and notebook previews wait for consent', (
    t,
  ) async {
    final controller = _ReadmeController();
    addTearDown(controller.dispose);
    final previews = FilePreviews(() => controller);
    final http = _HttpHarness();
    await http.run(() async {
      final entries = [
        PluginDetailView(
          controller: controller,
          pluginKey: 'preview-plugin',
          onBack: () {},
        ),
        Builder(
          builder: (context) => previews.buildRichFilePreview(
            context,
            'file:///README.md',
            '![preview](https://markdown.example/a.png)',
            14,
          ),
        ),
        Builder(
          builder: (context) => previews.buildRichFilePreview(
            context,
            'file:///preview.ipynb',
            jsonEncode({
              'cells': [
                {
                  'cell_type': 'markdown',
                  'source': '![preview](https://notebook.example/a.png)',
                },
              ],
            }),
            14,
          ),
        ),
      ];
      final hosts = ['readme.example', 'markdown.example', 'notebook.example'];
      for (var index = 0; index < entries.length; index++) {
        await t.pumpWidget(_wrap(entries[index]));
        await t.pumpAndSettle();
        expect(find.text('Load image from ${hosts[index]}'), findsOneWidget);
        expect(http.requests, isEmpty);
      }
    });
  });

  testWidgets('global opt-in updates Markdown without a controller', (t) async {
    final controller = createHermeticController();
    addTearDown(controller.dispose);
    final http = _HttpHarness();

    await http.run(() async {
      var independentBuilds = 0;
      await t.pumpWidget(
        RemoteImageSettings(
          controller: controller,
          child: _wrap(
            Column(
              children: [
                Builder(
                  builder: (_) {
                    independentBuilds++;
                    return const SizedBox.shrink();
                  },
                ),
                _markdown,
                const AgyMarkdownView(
                  data: '![blocked](http://127.0.0.1/icon.png)',
                ),
              ],
            ),
          ),
        ),
      );
      expect(http.requests, isEmpty);
      expect(find.text(_loadImage), findsOneWidget);
      expect(independentBuilds, 1);

      controller.updateClientSettings(
        controller.settings.copyWith(loadRemoteImages: true),
      );
      await t.pumpAndSettle();
      expect(http.requests, [Uri.parse(_imageSource)]);
      expect(find.text(_loadImage), findsNothing);
      expect(find.text('Remote image address blocked'), findsOneWidget);
      expect(independentBuilds, 1);

      controller.updateClientSettings(
        controller.settings.copyWith(loadRemoteImages: false),
      );
      await t.pumpAndSettle();
      expect(find.text(_loadImage), findsOneWidget);
      expect(http.requests, [Uri.parse(_imageSource)]);
      expect(independentBuilds, 1);
    });
  });

  testWidgets('General settings can enable and disable automatic images', (
    t,
  ) async {
    final controller = createHermeticController();
    addTearDown(controller.dispose);
    await t.pumpWidget(_wrap(GeneralSettings(controller)));

    final switchFinder = find.descendant(
      of: find.widgetWithText(
        SettingsTile,
        'Automatically load remote Markdown images',
      ),
      matching: find.byType(Switch),
    );
    await t.ensureVisible(switchFinder);
    await t.pumpAndSettle();
    expect(t.widget<Switch>(switchFinder).value, isFalse);
    await t.tap(switchFinder);
    await t.pumpAndSettle();
    expect(controller.settings.loadRemoteImages, isTrue);
    expect(t.widget<Switch>(switchFinder).value, isTrue);

    await t.tap(switchFinder);
    await t.pumpAndSettle();
    expect(controller.settings.loadRemoteImages, isFalse);
    expect(t.widget<Switch>(switchFinder).value, isFalse);
  });

  test('loadRemoteImages defaults to false and survives JSON and copyWith', () {
    expect(const ClientSettings().loadRemoteImages, isFalse);
    expect(ClientSettings.fromJson({}).loadRemoteImages, isFalse);
    final enabled = const ClientSettings().copyWith(loadRemoteImages: true);
    expect(enabled.toJson()['loadRemoteImages'], isTrue);
    expect(ClientSettings.fromJson(enabled.toJson()).loadRemoteImages, isTrue);
    expect(enabled.copyWith(themeMode: 'dark').loadRemoteImages, isTrue);
    expect(enabled.copyWith(loadRemoteImages: false).loadRemoteImages, isFalse);
  });

  test(
    'connection pins a public DNS result and rejects private answers',
    () async {
      final uri = Uri.parse('https://pin.example/image.png');
      final public = InternetAddress('8.8.8.8');
      final lookupHosts = <String>[];
      final connections = <InternetAddress>[];
      final http = _HttpHarness(
        checkConnection: true,
        reply: (_) => _Response(body: Stream.value([1])),
      );
      final answers = [public];
      Future<List<InternetAddress>> lookup(String host) async {
        lookupHosts.add(host);
        return answers;
      }

      Future<ConnectionTask<Socket>> connect(
        Uri target,
        InternetAddress address,
      ) async {
        expect(target, uri);
        connections.add(address);
        return ConnectionTask.fromSocket(Future.value(_Socket()), () {});
      }

      await http.run(() async {
        final image = CappedNetworkImage(uri);
        expect(await image.fetchBytes(lookup: lookup, connect: connect), [1]);
        expect(connections.single, same(public));

        answers.add(InternetAddress('192.168.0.1'));
        await expectLater(
          image.fetchBytes(lookup: lookup, connect: connect),
          throwsA(isA<HttpException>()),
        );
        expect(connections, [public]);
        expect(lookupHosts, [uri.host, uri.host]);
        expect(http.forcedCloses, [true, true]);
      });
    },
  );

  test(
    'redirects need the same origin and a fresh public DNS result',
    () async {
      final uri = Uri.parse('https://redirect.example/start.png');
      const end = '/end.png';
      for (final location in [
        'http://127.0.0.1/a.png',
        'https://other.example/a.png',
        'http://redirect.example/a.png',
        'https://redirect.example:8443/a.png',
        'https://user@redirect.example/a.png',
      ]) {
        final redirect = _Response(
          statusCode: HttpStatus.found,
          location: location,
        );
        final blocked = _HttpHarness(reply: (_) => redirect);
        await blocked.run(
          () => expectLater(
            CappedNetworkImage(uri).fetchBytes(),
            throwsA(isA<HttpException>()),
          ),
        );
        expect(blocked.requests, [uri], reason: location);
        expect(redirect.reads, 0);
        expect(blocked.forcedCloses, [true]);
      }

      final redirectBody = StreamController<List<int>>();
      addTearDown(redirectBody.close);
      var cancelled = false;
      redirectBody.onCancel = () => cancelled = true;
      final public = InternetAddress('8.8.8.8');
      var lookups = 0;
      var connections = 0;
      final rebinding = _HttpHarness(
        checkConnection: true,
        reply: (_) => _Response(
          statusCode: HttpStatus.found,
          location: end,
          body: redirectBody.stream,
        ),
      );
      await rebinding.run(() async {
        await expectLater(
          CappedNetworkImage(uri).fetchBytes(
            lookup: (_) async => [
              lookups++ == 0 ? public : InternetAddress('10.0.0.1'),
            ],
            connect: (_, address) async {
              expect(address, same(public));
              connections++;
              return ConnectionTask.fromSocket(Future.value(_Socket()), () {});
            },
          ),
          throwsA(isA<HttpException>()),
        );
        expect(rebinding.requests, [uri, uri.resolve(end)]);
        expect(lookups, 2);
        expect(connections, 1);
        expect(cancelled, isTrue);
        expect(rebinding.forcedCloses, [true]);
      });
    },
  );

  test(
    'same-origin redirect preserves streamed size cap and redirect count',
    () async {
      final uri = Uri.parse('https://cap.example/start.png');
      final destination = uri.resolve('/end.png');
      final http = _HttpHarness(
        reply: (target) => target == uri
            ? _Response(
                statusCode: HttpStatus.found,
                location: destination.path,
              )
            : _Response(
                body: Stream.fromIterable([
                  [1, 2],
                  [3, 4],
                ]),
              ),
      );
      await http.run(() async {
        expect(await CappedNetworkImage(uri, maxBytes: 4).fetchBytes(), [
          1,
          2,
          3,
          4,
        ]);
        await expectLater(
          CappedNetworkImage(uri, maxBytes: 3).fetchBytes(),
          throwsA(isA<HttpException>()),
        );
        expect(http.requests, [uri, destination, uri, destination]);
        expect(http.forcedCloses, [true, true]);
      });
      final loop = _HttpHarness(
        reply: (target) => _Response(
          statusCode: HttpStatus.found,
          location: target == uri ? destination.path : uri.path,
        ),
      );
      await loop.run(
        () => expectLater(
          CappedNetworkImage(uri).fetchBytes(),
          throwsA(isA<HttpException>()),
        ),
      );
      expect(loop.requests, hasLength(6));
      expect(loop.forcedCloses, [true]);
    },
  );

  test(
    'size cap rejects declared length and cancels an oversized stream',
    () async {
      final uri = Uri.parse('https://cap.example/image.png');
      final declared = _Response(contentLength: 5);
      final compressed = _Response(contentEncoding: 'gzip');
      for (final response in [declared, compressed]) {
        final headers = _HttpHarness(reply: (_) => response);
        await headers.run(
          () => expectLater(
            CappedNetworkImage(uri, maxBytes: 4).fetchBytes(),
            throwsA(isA<HttpException>()),
          ),
        );
        expect(response.reads, 0);
        expect(headers.forcedCloses, [true]);
      }

      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      addTearDown(body.close);
      body.add([1, 2, 3]);
      body.add([4, 5]);
      final chunked = _HttpHarness(reply: (_) => _Response(body: body.stream));
      await chunked.run(
        () => expectLater(
          CappedNetworkImage(uri, maxBytes: 4).fetchBytes(),
          throwsA(isA<HttpException>()),
        ),
      );
      expect(cancelled, isTrue);
      expect(chunked.forcedCloses, [true]);
    },
  );

  testWidgets('deadline cancels a stalled image body after a redirect', (
    t,
  ) async {
    final uri = Uri.parse('https://timeout.example/start.png');
    final target = uri.resolve('/end.png');
    final listening = Completer<void>();
    var cancelled = false;
    final body = StreamController<List<int>>(
      onListen: listening.complete,
      onCancel: () async {
        cancelled = true;
      },
    );
    addTearDown(() => unawaited(body.close()));
    var redirectCancelled = false;
    final redirectBody = StreamController<List<int>>(
      onCancel: () async {
        redirectCancelled = true;
      },
    );
    addTearDown(() => unawaited(redirectBody.close()));
    final head = Completer<_Response>();
    final http = _HttpHarness(
      reply: (url) => url == uri ? head.future : _Response(body: body.stream),
    );
    final completion = expectLater(
      http.run(() => CappedNetworkImage(uri).fetchBytes()),
      throwsA(isA<TimeoutException>()),
    );
    await t.pump();
    expect(http.requests, [uri]);
    await t.pump(const Duration(seconds: 10));
    head.complete(
      _Response(
        statusCode: HttpStatus.found,
        location: target.path,
        body: redirectBody.stream,
      ),
    );
    await t.pump();
    expect(redirectCancelled, isTrue);
    expect(http.requests, [uri, target]);
    expect(listening.isCompleted, isTrue);
    await t.pump(const Duration(seconds: 10));
    await completion;
    expect(cancelled, isTrue);
    expect(http.forcedCloses, [true]);
  });

  testWidgets('deadline destroys a late connection task', (t) async {
    final uri = Uri.parse('https://8.8.8.8/image.png');
    final task = Completer<ConnectionTask<Socket>>();
    final socket = _Socket();
    var requestedConnect = false;
    var cancelled = false;
    final http = _HttpHarness(checkConnection: true);
    final completion = expectLater(
      http.run(
        () => CappedNetworkImage(uri).fetchBytes(
          lookup: (_) => fail('An IP literal needs no DNS'),
          connect: (_, _) {
            requestedConnect = true;
            return task.future;
          },
        ),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await t.pump();
    expect(requestedConnect, isTrue);
    await t.pump(const Duration(seconds: 20));
    await completion;
    task.complete(
      ConnectionTask.fromSocket(Future.value(socket), () {
        cancelled = true;
      }),
    );
    await t.pump();
    expect(cancelled, isTrue);
    expect(socket.destroyed, isTrue);
    expect(http.forcedCloses, [true]);
  });

  testWidgets('deadline stops a late DNS answer before connecting', (t) async {
    final uri = Uri.parse('https://dns-timeout.example/image.png');
    final lookup = Completer<List<InternetAddress>>();
    var requestedLookup = false;
    final http = _HttpHarness(checkConnection: true);
    final completion = expectLater(
      http.run(
        () => CappedNetworkImage(uri).fetchBytes(
          lookup: (_) {
            requestedLookup = true;
            return lookup.future;
          },
          connect: (_, _) =>
              fail('A DNS result after the deadline must not connect'),
        ),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await t.pump();
    expect(requestedLookup, isTrue);
    await t.pump(const Duration(seconds: 20));
    await completion;
    lookup.complete([InternetAddress('8.8.8.8')]);
    await t.pump();
    expect(http.forcedCloses, [true]);
  });
}
