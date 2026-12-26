import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/updates/transfer.dart';
import 'package:agy_client/core/updates/version.dart';
import 'package:agy_client/ui/widgets/app_update_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _AllowRealHttpOverrides extends HttpOverrides {}

class _ProxyCaptureClient implements HttpClient {
  @override
  set findProxy(String Function(Uri url)? f) {
    _ProxyCaptureOverrides.lastFindProxy = f;
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ProxyCaptureOverrides extends HttpOverrides {
  static String Function(Uri url)? lastFindProxy;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _ProxyCaptureClient();
}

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
  _FakeResponse({
    required this.statusCode,
    required this._stream,
    this.contentLength = -1,
    Map<String, String> responseHeaders = const {},
  }) : headers = _FakeHeaders()..values.addAll(responseHeaders);

  @override
  final int statusCode;

  @override
  final int contentLength;

  @override
  final _FakeHeaders headers;

  final Stream<List<int>> _stream;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this._onClose);

  @override
  final _FakeHeaders headers = _FakeHeaders();

  @override
  bool followRedirects = true;

  final Future<HttpClientResponse> Function() _onClose;

  @override
  Future<HttpClientResponse> close() => _onClose();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler);

  final Future<HttpClientResponse> Function(Uri uri) _handler;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest(() => _handler(url));

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _releaseJson({
  required String tag,
  String createdAt = '2026-12-20T12:00:00Z',
  String targetCommitish = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
}) => {
  'tag_name': tag,
  'name': 'Repultion $tag',
  'body': 'Notes for $tag',
  'html_url': 'https://github.com/$kRepultionReleasesRepo/releases/tag/$tag',
  'draft': false,
  'prerelease': false,
  'created_at': createdAt,
  'published_at': createdAt,
  'target_commitish': targetCommitish,
  'assets': [
    {
      'name': 'Repultion-linux-x64.tar.gz',
      'browser_download_url':
          'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/Repultion-linux-x64.tar.gz',
      'size': 1024,
    },
  ],
};

void main() {
  test(
    '403 and 429 are not retried and rate limit is named only when remaining is 0',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmp = await Directory.systemTemp.createTemp('repultion_up7_');
        addTearDown(() async {
          if (tmp.existsSync()) await tmp.delete(recursive: true);
        });

        var hits = 0;
        var status = 403;
        Map<String, String> responseHeaders = const {};

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          hits++;
          req.response.statusCode = status;
          for (final entry in responseHeaders.entries) {
            req.response.headers.set(entry.key, entry.value);
          }
          await req.response.close();
        });

        final url = 'http://127.0.0.1:${server.port}/releases';
        final ctrl = AppUpdateController(
          currentVersion: '0.2.9',
          operatingSystem: 'linux',
          installKindDetector: () async => AppInstallKind.linuxPortable,
          dataDirResolver: () async => tmp,
          httpClientFactory: createUpdateHttpClient,
          releasesApiUrl: url,
        );
        addTearDown(ctrl.dispose);

        // 1. 403 without X-RateLimit-Remaining: 0 must not retry or mention rate limit.
        hits = 0;
        status = 403;
        responseHeaders = const {};
        await ctrl.checkForUpdates(force: true);
        expect(hits, 1);
        expect(ctrl.state.phase, AppUpdatePhase.error);
        expect(ctrl.state.errorMessage, contains('HTTP 403'));
        expect(
          ctrl.state.errorMessage!.toLowerCase(),
          isNot(contains('rate limit')),
        );

        // 2. 403 with X-RateLimit-Remaining > 0 must not mention rate limit.
        hits = 0;
        status = 403;
        responseHeaders = const {'x-ratelimit-remaining': '5'};
        await ctrl.checkForUpdates(force: true);
        expect(hits, 1);
        expect(ctrl.state.errorMessage, contains('HTTP 403'));
        expect(
          ctrl.state.errorMessage!.toLowerCase(),
          isNot(contains('rate limit')),
        );

        // 3. 403 with X-RateLimit-Remaining: 0 and Retry-After seconds.
        hits = 0;
        status = 403;
        responseHeaders = const {
          'x-ratelimit-remaining': '0',
          'retry-after': '120',
        };
        await ctrl.checkForUpdates(force: true);
        expect(hits, 1);
        expect(ctrl.state.errorMessage!.toLowerCase(), contains('rate limit'));
        expect(ctrl.state.errorMessage, contains('120s'));
        expect(ctrl.state.errorMessage, contains('UTC'));

        // 4. 429 with Retry-After seconds must not retry and includes reset time.
        hits = 0;
        status = 429;
        responseHeaders = const {'retry-after': '45'};
        await ctrl.checkForUpdates(force: true);
        expect(hits, 1);
        expect(ctrl.state.errorMessage, contains('HTTP 429'));
        expect(ctrl.state.errorMessage!.toLowerCase(), contains('rate limit'));
        expect(ctrl.state.errorMessage, contains('45s'));
        expect(ctrl.state.errorMessage, contains('UTC'));

        // 5. 403 with X-RateLimit-Remaining: 0 and X-RateLimit-Reset epoch.
        hits = 0;
        status = 403;
        final resetAt = DateTime.utc(2027, 1, 15, 14, 30, 0);
        final resetEpoch = resetAt.millisecondsSinceEpoch ~/ 1000;
        responseHeaders = {
          'x-ratelimit-remaining': '0',
          'x-ratelimit-reset': '$resetEpoch',
        };
        await ctrl.checkForUpdates(force: true);
        expect(hits, 1);
        expect(ctrl.state.errorMessage!.toLowerCase(), contains('rate limit'));
        expect(ctrl.state.errorMessage, contains('2027-01-15 14:30:00 UTC'));

        // 6. 429 with HTTP-date Retry-After header.
        hits = 0;
        status = 429;
        final retryDate = DateTime.utc(2027, 2, 20, 8, 15, 0);
        responseHeaders = {'retry-after': HttpDate.format(retryDate)};
        await ctrl.checkForUpdates(force: true);
        expect(hits, 1);
        expect(ctrl.state.errorMessage!.toLowerCase(), contains('rate limit'));
        expect(ctrl.state.errorMessage, contains('2027-02-20 08:15:00 UTC'));
      }, _AllowRealHttpOverrides());
    },
  );

  test('update client honours HTTPS_PROXY', () {
    String Function(Uri)? proxyFindProxy;
    String Function(Uri)? defaultFindProxy;

    HttpOverrides.runWithHttpOverrides(
      () {
        final proxyClient = createUpdateHttpClient(
          environment: const {'HTTPS_PROXY': 'http://proxy.example:8080'},
        );
        addTearDown(proxyClient.close);
        proxyFindProxy = _ProxyCaptureOverrides.lastFindProxy;
        expect(
          proxyFindProxy?.call(Uri.parse('https://api.github.com')),
          'PROXY proxy.example:8080',
        );

        final defaultClient = createUpdateHttpClient();
        addTearDown(defaultClient.close);
        defaultFindProxy = _ProxyCaptureOverrides.lastFindProxy;
        expect(defaultFindProxy, same(HttpClient.findProxyFromEnvironment));
      },
      _ProxyCaptureOverrides(),
    );

    // Ensure no file in lib/core/updates/ other than transfer.dart constructs HttpClient directly.
    final directConstructions = <String>[];
    final pattern = RegExp(r'\bHttpClient(?:\s*\(|\.new\b)');
    for (final entity in Directory('lib/core/updates').listSync()) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('/transfer.dart') ||
          entity.path.endsWith(r'\transfer.dart')) {
        continue;
      }
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (pattern.hasMatch(lines[i])) {
          directConstructions.add('${entity.path}:${i + 1}: ${lines[i].trim()}');
        }
      }
    }
    expect(directConstructions, isEmpty);
  });

  test('compareSemver orders prerelease below release', () {
    expect(compareSemver('2.0.1-beta', '2.0.1'), lessThan(0));
    expect(compareSemver('2.0.1', '2.0.1-beta'), greaterThan(0));
    expect(compareSemver('v0.2', '0.2.0'), 0);
    expect(compareSemver('0.2.10+abc', '0.2.10'), 0);
    expect(compareSemver('0.2.0+abc-dirty', '0.2.0'), 0);
    expect(compareSemver('0.2.9+pr12.abcdef1', '0.2.9'), 0);
    expect(compareSemver('0.2.9+pr12.abcdef1', '0.2.10'), lessThan(0));
    expect(compareSemver('0.2.0-dev', '0.2.0'), lessThan(0));
    expect(compareSemver('0.2.0-dev+abc1234', '0.2.0'), lessThan(0));

    // SemVer 2.0 precedence chain matching rust/src/config.rs parse_semver_key.
    const ordered = [
      '1.0.0-alpha',
      '1.0.0-alpha.1',
      '1.0.0-alpha.beta',
      '1.0.0-beta',
      '1.0.0-beta.2',
      '1.0.0-beta.11',
      '1.0.0-rc.1',
      '1.0.0',
    ];
    for (var i = 0; i < ordered.length; i++) {
      expect(compareSemver(ordered[i], ordered[i]), 0);
      for (var j = i + 1; j < ordered.length; j++) {
        expect(
          compareSemver(ordered[i], ordered[j]),
          lessThan(0),
          reason: '${ordered[i]} must sort before ${ordered[j]}',
        );
        expect(
          compareSemver(ordered[j], ordered[i]),
          greaterThan(0),
          reason: '${ordered[j]} must sort after ${ordered[i]}',
        );
      }
    }

    // Numeric identifiers sort below alpha identifiers and compare numerically.
    expect(compareSemver('1.0.0-1', '1.0.0-alpha'), lessThan(0));
    expect(compareSemver('1.0.0-01', '1.0.0-1'), 0);
  });

  test('resolveInstalledBuild handles dirtyRev stripped of -dirty with lastModified', () {
    const revV029 = '92c6d0e111111111111111111111111111111111';
    const revDirty = 'a90c6e5c6dea42d71d692b4f624cfaaba71493ae';
    final releases = parseGitHubReleases([
      _releaseJson(
        tag: 'v0.2.9',
        createdAt: '2026-12-22T10:00:00Z',
        targetCommitish: revV029,
      ),
    ]);

    final resolved = resolveInstalledBuild(
      baseVersion: '0.2.0-dev+a90c6e5',
      releases: releases,
      gitRev: revDirty,
      commitTimestamp: DateTime.utc(2026, 12, 22, 12, 0, 0),
    );
    expect(resolved.version, '0.2.9+a90c6e5');
    expect(resolved.updateAvailable, isFalse);
  });

  testWidgets(
    'linuxReadOnly separates Nix and Read-Only labels and shows nix profile upgrade for Nix',
    (tester) async {
      expect(AppInstallKind.linuxReadOnly.displayLabel, 'Read-Only');

      final tmpNix = Directory.systemTemp.createTempSync('repultion_up17_nix_');
      final tmpOpt = Directory.systemTemp.createTempSync('repultion_up17_opt_');
      addTearDown(() {
        if (tmpNix.existsSync()) tmpNix.deleteSync(recursive: true);
        if (tmpOpt.existsSync()) tmpOpt.deleteSync(recursive: true);
      });

      HttpClient fakeClient() => _FakeHttpClient((uri) async {
        final bytes = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.10')]));
        return _FakeResponse(
          statusCode: 200,
          contentLength: bytes.length,
          stream: Stream.value(bytes),
        );
      });

      final nixUpdater = AppUpdateController(
        currentVersion: '0.2.9',
        operatingSystem: 'linux',
        executablePath: '/nix/store/abc-repultion/bin/repultion',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmpNix,
        httpClientFactory: fakeClient,
      );
      addTearDown(nixUpdater.dispose);

      final nixRes = await tester.runAsync(
        () => nixUpdater.checkForUpdates(force: true),
      );
      expect(nixRes?.isNixInstall, isTrue);
      expect(nixRes?.installKindLabel, 'Nix');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AppUpdateDialog(updater: nixUpdater)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Nix'), findsOneWidget);
      expect(find.text('Manual download'), findsNothing);
      expect(find.textContaining('nix profile upgrade'), findsOneWidget);

      final optUpdater = AppUpdateController(
        currentVersion: '0.2.9',
        operatingSystem: 'linux',
        executablePath: '/opt/repultion/repultion',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmpOpt,
        httpClientFactory: fakeClient,
      );
      addTearDown(optUpdater.dispose);

      final optRes = await tester.runAsync(
        () => optUpdater.checkForUpdates(force: true),
      );
      expect(optRes?.isNixInstall, isFalse);
      expect(optRes?.installKindLabel, 'Read-Only');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AppUpdateDialog(updater: optUpdater)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Manual download'), findsOneWidget);
      expect(find.text('Nix'), findsNothing);
      expect(find.textContaining('nix profile upgrade'), findsNothing);
    },
  );
}
