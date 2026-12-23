import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/updates/version.dart';
import 'package:agy_client/ui/widgets/app_update_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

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
  _FakeRequest(this._closeHandler);

  @override
  final _FakeHeaders headers = _FakeHeaders();

  final Future<HttpClientResponse> Function(_FakeHeaders headers) _closeHandler;

  @override
  Future<HttpClientResponse> close() => _closeHandler(headers);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler, {this.onClose});

  final Future<HttpClientResponse> Function(Uri uri, _FakeHeaders headers)
  _handler;
  final void Function(bool force)? onClose;
  bool closed = false;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest((headers) => _handler(url, headers));

  @override
  void close({bool force = false}) {
    closed = true;
    onClose?.call(force);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeProcess implements Process {
  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  @override
  int get pid => 99999;

  @override
  Future<int> get exitCode async => 0;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _releaseJson({
  String tag = 'v0.2.2',
  bool draft = false,
  bool prerelease = false,
  String body = '## Changes\n- Fixed a bug',
  String? createdAt,
  String publishedAt = '2026-12-20T12:00:00Z',
  String? targetCommitish,
  List<Map<String, dynamic>>? assets,
}) => {
  'tag_name': tag,
  'name': 'Repultion $tag',
  'draft': draft,
  'prerelease': prerelease,
  'body': body,
  'html_url': 'https://github.com/$kRepultionReleasesRepo/releases/tag/$tag',
  'created_at': ?createdAt,
  'published_at': publishedAt,
  'target_commitish': ?targetCommitish,
  'assets':
      assets ??
      [
        {
          'name': 'Repultion-windows-x64-setup.exe',
          'browser_download_url':
              'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/Repultion-windows-x64-setup.exe',
          'size': 2048,
        },
        {
          'name': 'Repultion-windows-x64.zip',
          'browser_download_url':
              'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/Repultion-windows-x64.zip',
          'size': 1024,
        },
        {
          'name': 'Repultion-linux-x64.tar.gz',
          'browser_download_url':
              'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/Repultion-linux-x64.tar.gz',
          'size': 1024,
        },
        {
          'name': 'SHA256SUMS',
          'browser_download_url':
              'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/SHA256SUMS',
          'size': 256,
        },
      ],
};

void main() {
  group('Pure-Dart FIPS 180-4 SHA-256', () {
    test('matches standard NIST FIPS 180-4 test vectors', () {
      expect(
        sha256Bytes(const []),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        sha256Bytes(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        sha256Bytes(
          utf8.encode(
            'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq',
          ),
        ),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
      expect(
        sha256Bytes(
          utf8.encode(
            'abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmno'
            'ijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu',
          ),
        ),
        'cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1',
      );
    });

    test('chunked streaming matches single-shot across block boundaries', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_sha_test_');
      addTearDown(() => tmp.delete(recursive: true));

      for (final len in [0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 128, 300]) {
        final data = List<int>.generate(len, (i) => (i * 31 + 17) & 0xff);
        final expected = sha256Bytes(data);

        final sink = Sha256Sink();
        for (var i = 0; i < data.length; i += 7) {
          final end = i + 7 > data.length ? data.length : i + 7;
          sink.add(data.sublist(i, end));
        }
        expect(sink.close(), expected, reason: 'chunked mismatch at len=$len');

        final file = File(p.join(tmp.path, 'sample_$len.bin'));
        await file.writeAsBytes(data, flush: true);
        expect(await sha256File(file), expected);
      }
    });
  });

  group('Release parsing, install detection, asset matching, and SHA256SUMS', () {
    test('parseGitHubReleases filters draft/prerelease/invalid tags and sorts semver', () {
      final releases = parseGitHubReleases([
        _releaseJson(tag: 'v0.2.9', publishedAt: '2026-12-10T00:00:00Z'),
        _releaseJson(tag: 'v0.2.10', publishedAt: '2026-12-09T00:00:00Z'),
        _releaseJson(tag: 'v0.3.0', draft: true),
        _releaseJson(tag: 'v0.3.0', prerelease: true),
        _releaseJson(tag: 'v0.3.0-rc.1'),
        _releaseJson(tag: 'nightly'),
        _releaseJson(tag: 'v0.2'),
      ]);

      expect(releases.map((r) => r.version).toList(), ['0.2.10', '0.2.9', '0.2']);
      expect(releases.first.sumsAsset?.name, 'SHA256SUMS');
    });

    test('detectWindowsInstallKind checks unins000.exe and registry InstallLocation', () async {
      final viaUninstaller = await detectWindowsInstallKind(
        executablePath: r'C:\Users\Dev\AppData\Local\Programs\Repultion\repultion.exe',
        fileExists: (path) async => path.toLowerCase().endsWith('unins000.exe'),
        lookupRegisteredLocations: () async => const [],
      );
      expect(viaUninstaller, AppInstallKind.windowsInstaller);

      final viaRegistry = await detectWindowsInstallKind(
        executablePath: r'C:\Program Files\Repultion\repultion.exe',
        fileExists: (_) async => false,
        lookupRegisteredLocations: () async => [r'c:\program files\repultion\'],
      );
      expect(viaRegistry, AppInstallKind.windowsInstaller);

      final portable = await detectWindowsInstallKind(
        executablePath: r'D:\Portable\Repultion\repultion.exe',
        fileExists: (_) async => false,
        lookupRegisteredLocations: () async => [r'C:\Program Files\Repultion\'],
      );
      expect(portable, AppInstallKind.windowsPortable);
    });

    test('detectLinuxInstallKind classifies AppImage, deb, rpm, pacman, portable, read-only', () async {
      expect(
        await detectLinuxInstallKind(
          appImageEnv: '/home/u/Repultion.AppImage',
          appDirEnv: '/tmp/.mount',
          executablePath: '/tmp/.mount/repultion',
          fileExists: (path) async => path == '/home/u/Repultion.AppImage',
          ownsPackage: (_, _) async => false,
          isWritableDir: (_) async => false,
        ),
        AppInstallKind.linuxAppImage,
      );
      expect(
        await detectLinuxInstallKind(
          appImageEnv: '',
          executablePath: '/opt/repultion/repultion',
          ownsPackage: (tool, _) async => tool == 'dpkg-query',
          isWritableDir: (_) async => false,
        ),
        AppInstallKind.linuxDeb,
      );
      expect(
        await detectLinuxInstallKind(
          appImageEnv: '',
          executablePath: '/opt/repultion/repultion',
          ownsPackage: (tool, _) async => tool == 'rpm',
          isWritableDir: (_) async => false,
        ),
        AppInstallKind.linuxRpm,
      );
      expect(
        await detectLinuxInstallKind(
          appImageEnv: '',
          executablePath: '/opt/repultion/repultion',
          ownsPackage: (tool, _) async => tool == 'pacman',
          isWritableDir: (_) async => false,
        ),
        AppInstallKind.linuxPacman,
      );
      expect(
        await detectLinuxInstallKind(
          appImageEnv: '',
          executablePath: '/nix/store/abc123-repultion/bin/repultion',
          ownsPackage: (_, _) async => false,
          isWritableDir: (_) async => true,
        ),
        AppInstallKind.linuxReadOnly,
      );
      expect(
        await detectLinuxInstallKind(
          appImageEnv: '',
          executablePath: '/home/u/apps/repultion/repultion',
          ownsPackage: (_, _) async => false,
          isWritableDir: (_) async => true,
        ),
        AppInstallKind.linuxPortable,
      );
    });

    test('selectReleaseAsset picks setup vs zip vs linux formats correctly', () {
      final assets = [
        const AppUpdateAsset(
          name: 'Repultion-windows-x64-0.2.2-setup.exe',
          downloadUrl: 'https://example.com/setup.exe',
          size: 100,
        ),
        const AppUpdateAsset(
          name: 'Repultion-windows-x64.zip',
          downloadUrl: 'https://example.com/win.zip',
          size: 200,
        ),
        const AppUpdateAsset(
          name: 'Repultion-linux-x64.tar.gz',
          downloadUrl: 'https://example.com/linux.tar.gz',
          size: 300,
        ),
      ];

      expect(
        selectReleaseAsset(assets, AppInstallKind.windowsInstaller)?.name,
        'Repultion-windows-x64-0.2.2-setup.exe',
      );
      expect(
        selectReleaseAsset(assets, AppInstallKind.windowsPortable)?.name,
        'Repultion-windows-x64.zip',
      );
      expect(
        selectReleaseAsset(assets, AppInstallKind.linuxPortable)?.name,
        'Repultion-linux-x64.tar.gz',
      );

      // Fallback from installer to zip when release has no setup.exe.
      final zipOnly = [assets[1]];
      expect(
        selectReleaseAsset(zipOnly, AppInstallKind.windowsInstaller)?.name,
        'Repultion-windows-x64.zip',
      );
      // Portable must NOT pick setup.exe if no zip exists.
      expect(
        selectReleaseAsset([assets[0]], AppInstallKind.windowsPortable),
        isNull,
      );
    });

    test('parseSha256SumsLine requires exact filename match and never matches substrings', () {
      const h1 = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      const h2 = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      const h3 = 'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
      final manifest = [
        '$h1  Repultion-windows-x64-setup.exe',
        '$h2  *./Repultion-windows-x64.zip',
        'SHA256 (Repultion-linux-x64.tar.gz) = $h3',
      ].join('\n');

      expect(parseSha256SumsLine(manifest, 'Repultion-windows-x64-setup.exe'), h1);
      expect(parseSha256SumsLine(manifest, 'Repultion-windows-x64.zip'), h2);
      expect(parseSha256SumsLine(manifest, 'Repultion-linux-x64.tar.gz'), h3);
      expect(parseSha256SumsLine(manifest, 'setup.exe'), isNull);
      expect(parseSha256SumsLine(manifest, 'Repultion-windows-x64'), isNull);
    });
  });

  group('AppUpdateController checking, throttling, retries, and persistence', () {
    test('checks GitHub releases, sends required headers, throttles auto checks, and forces on manual', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_ctrl_');
      addTearDown(() => tmp.delete(recursive: true));

      var requests = 0;
      _FakeHeaders? capturedHeaders;
      var clock = DateTime.utc(2026, 12, 20, 12, 0);

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        now: () => clock,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          requests++;
          capturedHeaders = headers;
          final body = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.2')]));
          return _FakeResponse(
            statusCode: 200,
            contentLength: body.length,
            stream: Stream.value(body),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      final first = await ctrl.checkForUpdates(force: false);
      expect(requests, 1);
      expect(capturedHeaders?.values['user-agent'], 'Repultion/0.2.0');
      expect(
        capturedHeaders?.values['accept'],
        'application/vnd.github+json',
      );
      expect(first?.updateAvailable, isTrue);
      expect(first?.latestVersion, '0.2.2');
      expect(first?.asset?.name, 'Repultion-windows-x64-setup.exe');
      expect(ctrl.state.phase, AppUpdatePhase.available);

      // Within 30-min throttle window, non-forced check reuses cached result.
      clock = clock.add(const Duration(minutes: 10));
      await ctrl.checkForUpdates(force: false);
      expect(requests, 1);

      // Forced manual check bypasses throttle.
      await ctrl.checkForUpdates(force: true);
      expect(requests, 2);
    });

    test('retries once on SocketException and reports rate limits cleanly', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_retry_');
      addTearDown(() => tmp.delete(recursive: true));

      var attempts = 0;
      final ctrl = AppUpdateController(
        currentVersion: '0.2.1',
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => tmp,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          attempts++;
          if (attempts == 1) {
            throw const SocketException('Connection reset by peer');
          }
          if (attempts == 2) {
            final body = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.1')]));
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          return _FakeResponse(
            statusCode: 403,
            responseHeaders: const {'x-ratelimit-remaining': '0'},
            stream: const Stream<List<int>>.empty(),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      final res = await ctrl.checkForUpdates(force: true);
      expect(attempts, 2);
      expect(res?.updateAvailable, isFalse);
      expect(ctrl.state.phase, AppUpdatePhase.upToDate);

      await ctrl.checkForUpdates(force: true);
      expect(ctrl.state.phase, AppUpdatePhase.error);
      expect(ctrl.state.errorMessage, contains('rate limit'));
    });

    test('persists skippedVersion and lastAutoPromptAt across controller instances', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_persist_');
      addTearDown(() => tmp.delete(recursive: true));
      var clock = DateTime.utc(2026, 12, 20, 12, 0);

      AppUpdateController makeCtrl() => AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => tmp,
        now: () => clock,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          final body = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.3')]));
          return _FakeResponse(
            statusCode: 200,
            contentLength: body.length,
            stream: Stream.value(body),
          );
        }),
      );

      final c1 = makeCtrl();
      await c1.checkForUpdates(force: true);
      expect(c1.shouldAutoPrompt(), isTrue);
      await c1.markAutoPrompted();
      expect(c1.shouldAutoPrompt(), isFalse);
      clock = clock.add(const Duration(days: 3));
      expect(c1.shouldAutoPrompt(), isTrue);

      await c1.skipCurrentVersion();
      expect(c1.state.isSkipped, isTrue);
      expect(c1.shouldAutoPrompt(), isFalse);
      c1.dispose();

      final c2 = makeCtrl();
      addTearDown(c2.dispose);
      await c2.checkForUpdates(force: true);
      expect(c2.state.skippedVersion, '0.2.3');
      expect(c2.state.isSkipped, isTrue);
      expect(c2.state.showBanner, isFalse);
    });
  });

  group('Download verification, cancellation, and handoff', () {
    test('fails closed on SHA-256 mismatch and deletes downloaded file', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_badsha_');
      addTearDown(() => tmp.delete(recursive: true));

      final payloadBytes = utf8.encode('fake-installer-binary');
      final wrongSha = '0' * 64;
      final sumsBytes = utf8.encode(
        '$wrongSha  Repultion-windows-x64-setup.exe\n',
      );

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.2')]));
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: payloadBytes.length,
            stream: Stream.value(payloadBytes),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      final restarted = await ctrl.downloadAndInstall();
      expect(restarted, isFalse);
      expect(ctrl.state.phase, AppUpdatePhase.error);
      expect(ctrl.state.errorMessage, contains('Checksum mismatch'));

      final leftovers = tmp
          .listSync()
          .where((e) => p.basename(e.path).startsWith(kRepultionOtaTempPrefix))
          .toList();
      expect(leftovers, isEmpty);
    });

    test('fails closed when SHA256SUMS asset is missing from release', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_nosums_');
      addTearDown(() => tmp.delete(recursive: true));

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          final body = utf8.encode(
            jsonEncode([
              _releaseJson(
                tag: 'v0.2.2',
                assets: [
                  {
                    'name': 'Repultion-windows-x64-setup.exe',
                    'browser_download_url':
                        'https://github.com/$kRepultionReleasesRepo/releases/download/v0.2.2/Repultion-windows-x64-setup.exe',
                    'size': 2048,
                  },
                ],
              ),
            ]),
          );
          return _FakeResponse(
            statusCode: 200,
            contentLength: body.length,
            stream: Stream.value(body),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isFalse);
      expect(ctrl.state.phase, AppUpdatePhase.error);
      expect(ctrl.state.errorMessage, contains('SHA256SUMS'));
    });

    test('cancelDownload aborts active stream, cleans partial file, and restores available phase', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_cancel_');
      addTearDown(() => tmp.delete(recursive: true));

      final streamController = StreamController<List<int>>();
      final started = Completer<void>();
      var downloadActive = false;

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        httpClientFactory: () {
          var isDownloadClient = false;
          return _FakeHttpClient(
            (uri, headers) async {
              if (uri.host == 'api.github.com') {
                final body = utf8.encode(
                  jsonEncode([_releaseJson(tag: 'v0.2.2')]),
                );
                return _FakeResponse(
                  statusCode: 200,
                  contentLength: body.length,
                  stream: Stream.value(body),
                );
              }
              isDownloadClient = true;
              downloadActive = true;
              streamController.add(List<int>.filled(64, 42));
              if (!started.isCompleted) started.complete();
              return _FakeResponse(
                statusCode: 200,
                contentLength: 1024,
                stream: streamController.stream,
              );
            },
            onClose: (_) {
              if (isDownloadClient &&
                  downloadActive &&
                  !streamController.isClosed) {
                streamController.addError(
                  const SocketException('Client force-closed'),
                );
                unawaited(streamController.close());
              }
            },
          );
        },
      );
      addTearDown(() async {
        if (!streamController.isClosed) await streamController.close();
        ctrl.dispose();
      });

      await ctrl.checkForUpdates(force: true);
      final future = ctrl.downloadAndInstall();
      await started.future;
      await Future<void>.delayed(const Duration(milliseconds: 10));

      ctrl.cancelDownload();
      expect(await future, isFalse);
      expect(ctrl.state.phase, AppUpdatePhase.available);

      final leftovers = tmp
          .listSync()
          .where((e) => p.basename(e.path).startsWith(kRepultionOtaTempPrefix))
          .toList();
      expect(leftovers, isEmpty);
    });

    test('Windows installer handoff verifies SHA-256, writes BOM script, invokes PowerShell normal, and exits', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_winsetup_');
      addTearDown(() => tmp.delete(recursive: true));

      final payloadBytes = utf8.encode('MZ-valid-setup-installer-bytes');
      final validSha = sha256Bytes(payloadBytes);
      final sumsBytes = utf8.encode(
        '$validSha  Repultion-windows-x64-setup.exe\n',
      );

      var beforeRestartCalled = false;
      var exited = false;
      String? launchedExe;
      List<String>? launchedArgs;
      ProcessStartMode? launchedMode;

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        executablePath: r'C:\Users\Dev\AppData\Local\Programs\Repultion\repultion.exe',
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        beforeRestart: () async => beforeRestartCalled = true,
        exitProcess: () async => exited = true,
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          launchedExe = exe;
          launchedArgs = args;
          launchedMode = mode;
          final scriptPath = args[args.indexOf('-File') + 1];
          await File(p.join(p.dirname(scriptPath), 'started')).writeAsString('');
          return _FakeProcess();
        },
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.2')]));
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: payloadBytes.length,
            stream: Stream.value(payloadBytes),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isTrue);
      expect(beforeRestartCalled, isTrue);
      expect(exited, isTrue);
      final rawSystemRoot = Platform.environment['SystemRoot']?.trim();
      final expectedPowerShell = p.windows.join(
        (rawSystemRoot == null || rawSystemRoot.isEmpty)
            ? r'C:\Windows'
            : rawSystemRoot,
        r'System32\WindowsPowerShell\v1.0\powershell.exe',
      );
      expect(launchedExe, expectedPowerShell);
      expect(launchedMode, ProcessStartMode.normal);
      expect(launchedArgs, contains('-WindowStyle'));
      expect(launchedArgs, contains('Hidden'));

      final fileFlagIdx = launchedArgs!.indexOf('-File');
      final scriptPath = launchedArgs![fileFlagIdx + 1];
      final rawScriptBytes = await File(scriptPath).readAsBytes();
      // UTF-8 BOM: EF BB BF
      expect(rawScriptBytes.sublist(0, 3), [0xef, 0xbb, 0xbf]);
      final scriptText = utf8.decode(rawScriptBytes.sublist(3));
      expect(scriptText, contains('/VERYSILENT'));
      expect(scriptText, contains('/SUPPRESSMSGBOXES'));
      expect(scriptText, contains('/NORESTART'));
    });

    test('Linux portable handoff extracts flat tarball and launches setsid sh detached', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_linux_');
      addTearDown(() => tmp.delete(recursive: true));

      // Build a real flat .tar.gz containing a dummy `repultion` binary.
      final srcBundle = await Directory(p.join(tmp.path, 'src_bundle')).create();
      await File(p.join(srcBundle.path, 'repultion')).writeAsString('#!/bin/sh\n');
      final archiveFile = File(p.join(tmp.path, 'fixture.tar.gz'));
      final tarResult = await Process.run('tar', [
        '-czf',
        archiveFile.path,
        '-C',
        srcBundle.path,
        '.',
      ]);
      expect(tarResult.exitCode, 0);
      final archiveBytes = await archiveFile.readAsBytes();
      final archiveSha = sha256Bytes(archiveBytes);
      final sumsBytes = utf8.encode('$archiveSha  Repultion-linux-x64.tar.gz\n');

      String? startedExe;
      List<String>? startedArgs;
      ProcessStartMode? startedMode;
      var beforeRestartCalled = false;
      var exited = false;

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        executablePath: p.join(tmp.path, 'installed', 'repultion'),
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        beforeRestart: () async => beforeRestartCalled = true,
        exitProcess: () async => exited = true,
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          startedExe = exe;
          startedArgs = args;
          startedMode = mode;
          final scriptPath = args[1];
          await File(p.join(p.dirname(scriptPath), 'started')).writeAsString('');
          return _FakeProcess();
        },
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.2')]));
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: archiveBytes.length,
            stream: Stream.value(archiveBytes),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isTrue);
      expect(beforeRestartCalled, isTrue);
      expect(exited, isTrue);
      expect(startedExe, 'setsid');
      expect(startedMode, ProcessStartMode.detached);
      expect(startedArgs!.first, 'sh');
      final scriptBody = await File(startedArgs![1]).readAsString();
      expect(scriptBody, contains('cp -a --remove-destination'));
    });

    test('read-only Linux (Nix) opens release page in browser instead of downloading', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_nix_');
      addTearDown(() => tmp.delete(recursive: true));

      Uri? openedUri;
      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        executablePath: '/nix/store/xyz-repultion/bin/repultion',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmp,
        openUrl: (uri) async {
          openedUri = uri;
          return true;
        },
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          final body = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.2')]));
          return _FakeResponse(
            statusCode: 200,
            contentLength: body.length,
            stream: Stream.value(body),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      final res = await ctrl.checkForUpdates(force: true);
      expect(res?.openInBrowser, isTrue);
      expect(await ctrl.downloadAndInstall(), isFalse);
      expect(
        openedUri?.toString(),
        'https://github.com/$kRepultionReleasesRepo/releases/tag/v0.2.2',
      );
    });

    test('sweepLeftovers removes old temp artifacts and preserves recent/unrelated files', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_sweep_');
      addTearDown(() => tmp.delete(recursive: true));

      final oldFile = File(p.join(tmp.path, '${kRepultionOtaTempPrefix}old.exe'));
      final freshFile = File(p.join(tmp.path, '${kRepultionOtaTempPrefix}new.exe'));
      final unrelated = File(p.join(tmp.path, 'other.txt'));
      await oldFile.writeAsString('old');
      await freshFile.writeAsString('new');
      await unrelated.writeAsString('keep');

      final now = DateTime.now();
      await oldFile.setLastModified(now.subtract(const Duration(minutes: 20)));
      await freshFile.setLastModified(now.subtract(const Duration(minutes: 2)));

      final ctrl = AppUpdateController(tempDirResolver: () async => tmp);
      addTearDown(ctrl.dispose);

      await ctrl.sweepLeftovers(directory: tmp, now: now);
      expect(await oldFile.exists(), isFalse);
      expect(await freshFile.exists(), isTrue);
      expect(await unrelated.exists(), isTrue);
    });
  });

  group('Helper scripts and release note sanitization', () {
    test('Windows portable script verifies key binaries and supports UAC elevation fallback', () {
      final script = buildWindowsPortableUpdaterScript();
      expect(script, contains('robocopy'));
      expect(script, contains('repultion.exe'));
      expect(script, contains('agy_core.dll'));
      expect(script, contains(r'data\app.so'));
      expect(script, contains('-Verb RunAs'));
    });

    test('findExtractedPayloadRoot finds binary in both flat and nested directories', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_root_');
      addTearDown(() => tmp.delete(recursive: true));

      final flat = await Directory(p.join(tmp.path, 'flat')).create();
      await File(p.join(flat.path, 'repultion.exe')).writeAsString('bin');
      expect(findExtractedPayloadRoot(flat, 'repultion.exe'), flat.path);

      final nestedParent = await Directory(p.join(tmp.path, 'nested')).create();
      final nestedChild = await Directory(
        p.join(nestedParent.path, 'Repultion'),
      ).create();
      await File(p.join(nestedChild.path, 'repultion.exe')).writeAsString('bin');
      expect(
        findExtractedPayloadRoot(nestedParent, 'repultion.exe'),
        nestedChild.path,
      );
    });

    test('sanitizeAppReleaseNotes strips HTML badges while keeping code spans and markdown', () {
      const raw = '''
<!-- comment -->
<div align="center"><a href="https://x"><img src="badge.svg"></a></div>
## Highlights
- Added `repultion-setup.exe` installer
- Fixed `<tag>` handling in ```dart\nfinal a = 1;\n```
''';
      final cleaned = sanitizeAppReleaseNotes(raw);
      expect(cleaned, isNot(contains('comment')));
      expect(cleaned, isNot(contains('<img')));
      expect(cleaned, contains('## Highlights'));
      expect(cleaned, contains('`repultion-setup.exe`'));
      expect(cleaned, contains('`<tag>`'));
    });
  });

  group('Security and concurrency regressions', () {
    test('late checkForUpdates cannot clobber active download state or a newer forced check', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_race_');
      addTearDown(() => tmp.delete(recursive: true));

      final slowSilentGate = Completer<void>();
      final downloadStream = StreamController<List<int>>();
      final downloadStarted = Completer<void>();
      var apiCalls = 0;

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        httpClientFactory: () {
          var isAssetClient = false;
          return _FakeHttpClient(
            (uri, headers) async {
              if (uri.host == 'api.github.com') {
                final call = ++apiCalls;
                if (call == 1) {
                  // Slow silent check returns older v0.2.1 later.
                  await slowSilentGate.future;
                  final body = utf8.encode(
                    jsonEncode([_releaseJson(tag: 'v0.2.1')]),
                  );
                  return _FakeResponse(
                    statusCode: 200,
                    contentLength: body.length,
                    stream: Stream.value(body),
                  );
                }
                // Faster forced check returns newer v0.2.5 immediately.
                final body = utf8.encode(
                  jsonEncode([_releaseJson(tag: 'v0.2.5')]),
                );
                return _FakeResponse(
                  statusCode: 200,
                  contentLength: body.length,
                  stream: Stream.value(body),
                );
              }
              isAssetClient = true;
              downloadStream.add(List<int>.filled(128, 7));
              if (!downloadStarted.isCompleted) downloadStarted.complete();
              return _FakeResponse(
                statusCode: 200,
                contentLength: 2048,
                stream: downloadStream.stream,
              );
            },
            onClose: (_) {
              if (isAssetClient && !downloadStream.isClosed) {
                downloadStream.addError(const SocketException('Cancelled'));
                unawaited(downloadStream.close());
              }
            },
          );
        },
      );
      addTearDown(() async {
        if (!downloadStream.isClosed) await downloadStream.close();
        ctrl.dispose();
      });

      // Start slow silent check, then overtake with forced check.
      final slowCheck = ctrl.checkForUpdates(force: false);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final forced = await ctrl.checkForUpdates(force: true);
      expect(forced?.latestVersion, '0.2.5');
      expect(ctrl.state.phase, AppUpdatePhase.available);

      // Start downloading v0.2.5 while slowCheck is STILL in flight.
      final downloadFuture = ctrl.downloadAndInstall();
      await downloadStarted.future;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(ctrl.state.phase, AppUpdatePhase.downloading);

      // Now let the slow silent check complete -> must NOT clobber downloading or v0.2.5!
      slowSilentGate.complete();
      await slowCheck;
      expect(ctrl.state.phase, AppUpdatePhase.downloading);
      expect(ctrl.state.result?.latestVersion, '0.2.5');

      ctrl.cancelDownload();
      await downloadFuture;
      expect(ctrl.state.phase, AppUpdatePhase.available);
      expect(ctrl.state.result?.latestVersion, '0.2.5');
    });

    test('sanitizeUpdateFilename blocks path traversal and _saveToLinuxDownloads confines output to Downloads', () async {
      expect(
        AppUpdateController.sanitizeUpdateFilename('../../../etc/passwd'),
        'passwd',
      );
      expect(
        AppUpdateController.sanitizeUpdateFilename(r'..\..\evil.exe'),
        'evil.exe',
      );
      expect(
        AppUpdateController.sanitizeUpdateFilename('/abs/path/Repultion.AppImage'),
        'Repultion.AppImage',
      );
      expect(AppUpdateController.sanitizeUpdateFilename('..'), 'repultion-update');
      expect(AppUpdateController.sanitizeUpdateFilename(''), 'repultion-update');

      final tmp = await Directory.systemTemp.createTemp('repultion_ota_trav_');
      addTearDown(() => tmp.delete(recursive: true));
      final downloadsDir = await Directory(p.join(tmp.path, 'Downloads')).create();

      const maliciousName = '../../escaped.AppImage';
      final payloadBytes = utf8.encode('fake-appimage-bytes');
      final payloadSha = sha256Bytes(payloadBytes);
      final sumsBytes = utf8.encode('$payloadSha  $maliciousName\n');

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        environment: {'HOME': tmp.path, 'APPIMAGE': ''},
        installKindDetector: () async => AppInstallKind.linuxAppImage,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        processRunner: (exe, args, {stdoutEncoding}) async {
          if (exe == 'xdg-user-dir') {
            return ProcessResult(0, 0, '${downloadsDir.path}\n', '');
          }
          return ProcessResult(0, 0, '', '');
        },
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(
              jsonEncode([
                _releaseJson(
                  tag: 'v0.2.2',
                  assets: [
                    {
                      'name': maliciousName,
                      'browser_download_url':
                          'https://github.com/$kRepultionReleasesRepo/releases/download/v0.2.2/app.AppImage',
                      'size': payloadBytes.length,
                    },
                    {
                      'name': 'SHA256SUMS',
                      'browser_download_url':
                          'https://github.com/$kRepultionReleasesRepo/releases/download/v0.2.2/SHA256SUMS',
                      'size': sumsBytes.length,
                    },
                  ],
                ),
              ]),
            );
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: payloadBytes.length,
            stream: Stream.value(payloadBytes),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isFalse);
      expect(
        await File(p.join(downloadsDir.path, 'escaped.AppImage')).exists(),
        isTrue,
      );
      expect(await File(p.join(tmp.path, 'escaped.AppImage')).exists(), isFalse);
    });

    test('Windows portable ZIP extraction uses BOM -File script (no -Command) inside private createTemp dir', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_ota_zip_');
      addTearDown(() => tmp.delete(recursive: true));
      // Include a Unicode smart quote in the temp root to verify zero command-string injection.
      final quotedTemp = await Directory(
        p.join(tmp.path, 'user\u2019s_temp'),
      ).create();

      final zipBytes = utf8.encode('PK-fake-zip-bytes');
      final zipSha = sha256Bytes(zipBytes);
      final sumsBytes = utf8.encode('$zipSha  Repultion-windows-x64.zip\n');

      List<String>? extractArgs;
      List<String>? applyArgs;

      final rawSystemRoot = Platform.environment['SystemRoot']?.trim();
      final expectedPowerShell = p.windows.join(
        (rawSystemRoot == null || rawSystemRoot.isEmpty)
            ? r'C:\Windows'
            : rawSystemRoot,
        r'System32\WindowsPowerShell\v1.0\powershell.exe',
      );

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        executablePath: r'C:\Apps\Repultion\repultion.exe',
        installKindDetector: () async => AppInstallKind.windowsPortable,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => quotedTemp,
        beforeRestart: () async {},
        exitProcess: () async {},
        processRunner: (exe, args, {stdoutEncoding}) async {
          if (p.windows.basename(exe).toLowerCase() == 'powershell.exe') {
            expect(exe, expectedPowerShell);
            extractArgs = args;
            final destIdx = args.indexOf('-DestinationPath');
            final dest = args[destIdx + 1];
            await File(p.join(dest, 'repultion.exe')).writeAsString('exe');
          }
          return ProcessResult(0, 0, '', '');
        },
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          expect(exe, expectedPowerShell);
          applyArgs = args;
          final scriptPath = args[args.indexOf('-File') + 1];
          await File(p.join(p.dirname(scriptPath), 'started')).writeAsString('');
          return _FakeProcess();
        },
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.2')]));
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: zipBytes.length,
            stream: Stream.value(zipBytes),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isTrue);

      // Extraction must use -File (with UTF-8 BOM), never -Command string interpolation.
      expect(extractArgs, isNotNull);
      expect(extractArgs, contains('-File'));
      expect(extractArgs, isNot(contains('-Command')));
      final extractScriptPath = extractArgs![extractArgs!.indexOf('-File') + 1];
      final extractScriptBytes = await File(extractScriptPath).readAsBytes();
      expect(extractScriptBytes.sublist(0, 3), [0xef, 0xbb, 0xbf]);

      // Downloaded ZIP lives inside a private createTemp subdirectory under quotedTemp.
      final zipPath = extractArgs![extractArgs!.indexOf('-ZipPath') + 1];
      expect(p.dirname(zipPath), isNot(quotedTemp.path));
      expect(
        p.basename(p.dirname(zipPath)),
        startsWith(kRepultionOtaTempPrefix),
      );
      expect(applyArgs, isNotNull);
    });

    test('Windows scripts guard process-kill with trailing slash, trim robocopy args, and skip copy on cancelled elevation', () {
      final setupScript = buildWindowsSetupUpdaterScript();
      expect(setupScript, contains(r"$installPrefix = $InstallDir.TrimEnd('\', '/') + '\'"));
      expect(setupScript, contains(r'StartsWith($installPrefix'));

      final portableScript = buildWindowsPortableUpdaterScript();
      expect(portableScript, contains(r"$installPrefix = $InstallDir.TrimEnd('\', '/') + '\'"));
      expect(portableScript, contains(r'StartsWith($installPrefix'));
      expect(portableScript, contains('function Trim-TrailingSep'));
      expect(portableScript, contains(r'& robocopy $roboSrc $roboDst'));
      expect(portableScript, contains(r'$skipCopy = $true'));
      expect(portableScript, contains(r'if (-not $skipCopy)'));
    });

    test('Linux handoff writes apply.sh BEFORE calling beforeRestart and POSIX scripts support setsid/nohup fallback', () async {
      for (final script in [
        buildLinuxPortableUpdaterScript(),
        buildLinuxAppImageUpdaterScript(),
        buildLinuxRelaunchScript(),
      ]) {
        expect(script, contains('command -v setsid'));
        expect(script, contains('nohup'));
      }

      final tmp = await Directory.systemTemp.createTemp('repultion_ota_order_');
      addTearDown(() => tmp.delete(recursive: true));

      final srcBundle = await Directory(p.join(tmp.path, 'bundle')).create();
      await File(p.join(srcBundle.path, 'repultion')).writeAsString('#!/bin/sh\n');
      final tarFile = File(p.join(tmp.path, 'pkg.tar.gz'));
      final tarRes = await Process.run('tar', [
        '-czf',
        tarFile.path,
        '-C',
        srcBundle.path,
        '.',
      ]);
      expect(tarRes.exitCode, 0);
      final tarBytes = await tarFile.readAsBytes();
      final tarSha = sha256Bytes(tarBytes);
      final sumsBytes = utf8.encode('$tarSha  Repultion-linux-x64.tar.gz\n');

      var scriptExistedDuringBeforeRestart = false;
      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        executablePath: p.join(tmp.path, 'install', 'repultion'),
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        beforeRestart: () async {
          final scripts = tmp
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => p.basename(f.path) == 'apply.sh')
              .toList();
          scriptExistedDuringBeforeRestart = scripts.isNotEmpty;
        },
        exitProcess: () async {},
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          final scriptPath = args[1];
          await File(p.join(p.dirname(scriptPath), 'started')).writeAsString('');
          return _FakeProcess();
        },
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(jsonEncode([_releaseJson(tag: 'v0.2.2')]));
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: tarBytes.length,
            stream: Stream.value(tarBytes),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isTrue);
      expect(scriptExistedDuringBeforeRestart, isTrue);
    });

    test('sanitizeAppReleaseNotes safely handles crafted NUL code token injection', () {
      const crafted =
          'Hello \u0000CODE_TOKEN_999\u0000 and `real_code` \u0000CODE_TOKEN_0\u0000';
      final cleaned = sanitizeAppReleaseNotes(crafted);
      expect(cleaned, contains('`real_code`'));
      expect(cleaned, isNot(contains('\u0000')));
    });
  });

  group('Nix / Git commit build version resolution', () {
    const revV024 = 'd7a559e578132425729dadc14bd72e17c48e3028';
    const revV022 = '672ad626abe0b25318f82b31fcdfdac257f9449e';
    const revMain = 'a90c6e5c6dea42d71d692b4f624cfaaba71493ae';
    const revBetween = 'd3dfd4e7ad83e8f345d6395d85ba4a5e9b343060';

    test('normalizes Git revs, matches short/full SHAs, parses timestamps, and compares major.minor', () {
      expect(normalizeGitRev('  D7A559E  '), 'd7a559e');
      expect(normalizeGitRev(revV024), revV024);
      expect(normalizeGitRev('main'), '');
      expect(normalizeGitRev('a90c6e5-dirty'), '');
      expect(normalizeGitRev('abc123'), '');

      expect(matchesGitCommit(revV024, revV024), isTrue);
      expect(matchesGitCommit('d7a559e', revV024), isTrue);
      expect(matchesGitCommit(revV024, 'D7A559E'), isTrue);
      expect(matchesGitCommit('d7a559e', 'd7a559ea'), isFalse);
      expect(matchesGitCommit('main', 'main'), isFalse);
      expect(matchesGitCommit('a90c6e5-dirty', revMain), isFalse);

      expect(
        parseBuildCommitTimestamp('1797933015'),
        DateTime.fromMillisecondsSinceEpoch(1797933015 * 1000, isUtc: true),
      );
      expect(
        parseBuildCommitTimestamp('2026-12-22T09:50:15Z'),
        DateTime.utc(2026, 12, 22, 9, 50, 15),
      );
      expect(parseBuildCommitTimestamp('0'), isNull);
      expect(parseBuildCommitTimestamp('-100'), isNull);
      expect(parseBuildCommitTimestamp('99999999999999999'), isNull);
      expect(parseBuildCommitTimestamp('not-a-time'), isNull);

      expect(isSameMajorMinorVersion('0.2.0+abc1234', '0.2.4'), isTrue);
      expect(isSameMajorMinorVersion('v0.2', '0.2.10'), isTrue);
      expect(isSameMajorMinorVersion('0.1.0+abc1234', '0.2.4'), isFalse);
      expect(isSameMajorMinorVersion('0.3.0+abc1234', '0.2.4'), isFalse);
      expect(isSameMajorMinorVersion('2', '2.0'), isFalse);
    });

    test('AppUpdateRelease.fromJson parses created_at and target_commitish', () {
      final parsed = parseGitHubReleases([
        _releaseJson(
          tag: 'v0.2.4',
          createdAt: '2026-12-21T19:35:12Z',
          publishedAt: '2026-12-21T19:58:37Z',
          targetCommitish: revV024,
        ),
      ]);
      expect(parsed, hasLength(1));
      expect(parsed.first.createdAt, DateTime.utc(2026, 12, 21, 19, 35, 12));
      expect(parsed.first.targetCommitish, revV024);
    });

    test('resolves exact latest release SHA to upToDate and caches it', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_nix_latest_');
      addTearDown(() => tmp.delete(recursive: true));

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0+d7a559e',
        currentGitRev: revV024,
        currentCommitTimestamp: DateTime.utc(2026, 12, 21, 19, 35, 12),
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmp,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          final body = utf8.encode(
            jsonEncode([
              _releaseJson(
                tag: 'v0.2.4',
                createdAt: '2026-12-21T19:35:12Z',
                targetCommitish: revV024,
              ),
              _releaseJson(
                tag: 'v0.2.2',
                createdAt: '2026-12-20T17:55:11Z',
                targetCommitish: revV022,
              ),
            ]),
          );
          return _FakeResponse(
            statusCode: 200,
            contentLength: body.length,
            stream: Stream.value(body),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      final result = await ctrl.checkForUpdates(force: true);
      expect(result?.currentVersion, '0.2.4');
      expect(result?.updateAvailable, isFalse);
      expect(ctrl.state.currentVersion, '0.2.4');
      expect(ctrl.state.phase, AppUpdatePhase.upToDate);

      final stateJson = jsonDecode(
        await File(p.join(tmp.path, 'app_update_state.json')).readAsString(),
      ) as Map<String, dynamic>;
      expect(stateJson['resolvedGitRev'], revV024);
      expect(stateJson['resolvedVersion'], '0.2.4');
    });

    test('resolves older release SHA to available with openInBrowser on Nix', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_nix_old_');
      addTearDown(() => tmp.delete(recursive: true));

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0+672ad62',
        currentGitRev: revV022,
        currentCommitTimestamp: DateTime.utc(2026, 12, 20, 17, 55, 11),
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmp,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          final body = utf8.encode(
            jsonEncode([
              _releaseJson(
                tag: 'v0.2.4',
                createdAt: '2026-12-21T19:35:12Z',
                targetCommitish: revV024,
              ),
              _releaseJson(
                tag: 'v0.2.2',
                createdAt: '2026-12-20T17:55:11Z',
                targetCommitish: revV022,
              ),
            ]),
          );
          return _FakeResponse(
            statusCode: 200,
            contentLength: body.length,
            stream: Stream.value(body),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      final result = await ctrl.checkForUpdates(force: true);
      expect(result?.currentVersion, '0.2.2');
      expect(result?.latestVersion, '0.2.4');
      expect(result?.updateAvailable, isTrue);
      expect(result?.openInBrowser, isTrue);
      expect(ctrl.state.currentVersion, '0.2.2');
      expect(ctrl.state.phase, AppUpdatePhase.available);
    });

    test('handles unreleased main commit, subsequent tag publication, and newer release', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_nix_main_');
      addTearDown(() => tmp.delete(recursive: true));

      var stage = 'unreleased';
      final ctrl = AppUpdateController(
        currentVersion: '0.2.0+a90c6e5',
        currentGitRev: revMain,
        currentCommitTimestamp: DateTime.utc(2026, 12, 22, 9, 50, 15),
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmp,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          final list = <Map<String, dynamic>>[
            if (stage == 'v0.2.6')
              _releaseJson(
                tag: 'v0.2.6',
                createdAt: '2026-12-23T10:00:00Z',
                targetCommitish: '1111111111111111111111111111111111111111',
              ),
            if (stage == 'v0.2.5' || stage == 'v0.2.6')
              _releaseJson(
                tag: 'v0.2.5',
                createdAt: '2026-12-22T09:50:15Z',
                targetCommitish: revMain,
              ),
            _releaseJson(
              tag: 'v0.2.4',
              createdAt: '2026-12-21T19:35:12Z',
              targetCommitish: revV024,
            ),
          ];
          final body = utf8.encode(jsonEncode(list));
          return _FakeResponse(
            statusCode: 200,
            contentLength: body.length,
            stream: Stream.value(body),
          );
        }),
      );
      addTearDown(ctrl.dispose);

      // Before v0.2.5 is published for revMain.
      final first = await ctrl.checkForUpdates(force: true);
      expect(first?.currentVersion, '0.2.4+a90c6e5');
      expect(first?.updateAvailable, isFalse);
      expect(ctrl.state.phase, AppUpdatePhase.upToDate);

      // Once v0.2.5 is published pointing to revMain.
      stage = 'v0.2.5';
      final second = await ctrl.checkForUpdates(force: true);
      expect(second?.currentVersion, '0.2.5');
      expect(second?.updateAvailable, isFalse);
      expect(ctrl.state.currentVersion, '0.2.5');

      // Once v0.2.6 lands afterwards.
      stage = 'v0.2.6';
      final third = await ctrl.checkForUpdates(force: true);
      expect(third?.currentVersion, '0.2.5');
      expect(third?.latestVersion, '0.2.6');
      expect(third?.updateAvailable, isTrue);
      expect(ctrl.state.phase, AppUpdatePhase.available);
    });

    test('resolves skipped commit between releases, dirty builds, and cross-series safely', () {
      final releases = parseGitHubReleases([
        _releaseJson(
          tag: 'v0.2.4',
          createdAt: '2026-12-21T19:35:12Z',
          targetCommitish: revV024,
        ),
        _releaseJson(
          tag: 'v0.2.2',
          createdAt: '2026-12-20T17:55:11Z',
          targetCommitish: revV022,
        ),
      ]);

      // Skipped commit between v0.2.2 and v0.2.4.
      final between = resolveInstalledBuild(
        baseVersion: '0.2.0+d3dfd4e',
        releases: releases,
        gitRev: revBetween,
        commitTimestamp: DateTime.utc(2026, 12, 21, 19, 34, 56),
      );
      expect(between.version, '0.2.2+d3dfd4e');
      expect(between.updateAvailable, isTrue);
      expect(between.matchedRelease, isNull);

      // Dirty local checkout without clean rev or timestamp.
      final dirty = resolveInstalledBuild(
        baseVersion: '0.2.0+a90c6e5-dirty',
        releases: releases,
        gitRev: '',
        commitTimestamp: null,
      );
      expect(dirty.version, '0.2.0+a90c6e5-dirty');
      expect(dirty.updateAvailable, isTrue);

      // Timestamp without a commit SHA must not claim to be ahead of releases.
      final timestampOnly = resolveInstalledBuild(
        baseVersion: '0.2.0',
        releases: releases,
        gitRev: '',
        commitTimestamp: DateTime.utc(2026, 12, 25, 0, 0, 0),
        cachedExactVersion: '0.2.2',
      );
      expect(timestampOnly.version, '0.2.2');
      expect(timestampOnly.updateAvailable, isTrue);

      // Older major.minor series must not adopt 0.2.4 label or suppress update.
      final olderSeries = resolveInstalledBuild(
        baseVersion: '0.1.0+deadbee',
        releases: releases,
        gitRev: 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef',
        commitTimestamp: DateTime.utc(2026, 12, 25, 0, 0, 0),
      );
      expect(olderSeries.version, '0.1.0+deadbee');
      expect(olderSeries.updateAvailable, isTrue);

      // Newer major.minor series stays ahead of 0.2.4.
      final newerSeries = resolveInstalledBuild(
        baseVersion: '0.3.0+fedcba9',
        releases: releases,
        gitRev: 'fedcba9876543210fedcba9876543210fedcba98',
        commitTimestamp: DateTime.utc(2026, 12, 25, 0, 0, 0),
      );
      expect(newerSeries.version, '0.3.0+fedcba9');
      expect(newerSeries.updateAvailable, isFalse);
    });

    test('restores cached version offline for matching SHA and ignores stale cache on upgrade', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion_nix_cache_');
      addTearDown(() => tmp.delete(recursive: true));

      // First run resolves and caches revV024 -> 0.2.4.
      final writer = AppUpdateController(
        currentVersion: '0.2.0+d7a559e',
        currentGitRev: revV024,
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmp,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          final body = utf8.encode(
            jsonEncode([
              _releaseJson(
                tag: 'v0.2.4',
                createdAt: '2026-12-21T19:35:12Z',
                targetCommitish: revV024,
              ),
            ]),
          );
          return _FakeResponse(
            statusCode: 200,
            contentLength: body.length,
            stream: Stream.value(body),
          );
        }),
      );
      addTearDown(writer.dispose);
      await writer.checkForUpdates(force: true);
      expect(writer.state.currentVersion, '0.2.4');

      // Second controller on same SHA restores 0.2.4 even when GitHub returns HTTP 500.
      _FakeHeaders? offlineHeaders;
      final sameSha = AppUpdateController(
        currentVersion: '0.2.0+d7a559e',
        currentGitRev: revV024,
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmp,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          offlineHeaders = headers;
          return _FakeResponse(
            statusCode: 500,
            stream: const Stream<List<int>>.empty(),
          );
        }),
      );
      addTearDown(sameSha.dispose);
      await sameSha.checkForUpdates(force: true);
      expect(sameSha.state.currentVersion, '0.2.4');
      expect(offlineHeaders?.values['user-agent'], 'Repultion/0.2.4');
      expect(sameSha.state.phase, AppUpdatePhase.error);

      // Third controller on a new SHA must ignore the cached 0.2.4 from revV024.
      _FakeHeaders? upgradedHeaders;
      final newSha = AppUpdateController(
        currentVersion: '0.2.0+a90c6e5',
        currentGitRev: revMain,
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxReadOnly,
        dataDirResolver: () async => tmp,
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          upgradedHeaders = headers;
          return _FakeResponse(
            statusCode: 500,
            stream: const Stream<List<int>>.empty(),
          );
        }),
      );
      addTearDown(newSha.dispose);
      await newSha.checkForUpdates(force: true);
      expect(newSha.state.currentVersion, '0.2.0+a90c6e5');
      expect(upgradedHeaders?.values['user-agent'], 'Repultion/0.2.0+a90c6e5');
    });
  });
}
