import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/cluster/run_worktrees.dart';
import 'package:agy_client/core/cluster/worktrees.dart';
import 'package:agy_client/core/controllers/workspace.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/plugins/marketplace.dart';
import 'package:agy_client/core/updates/transfer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _R32Controller extends HermeticTestController {
  _R32Controller({required super.backend});

  PluginMarketplace get testMarketplace => pluginController.marketplace;
  WorkspaceController get testWorkspace => workspaceController;
}

class _AllowRealHttpOverrides extends HttpOverrides {}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> values = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = [value.toString()];
  }

  @override
  String? value(String name) {
    final list = values[name.toLowerCase()];
    if (list == null || list.isEmpty) return null;
    if (list.length > 1) {
      throw HttpException('More than one value for header $name');
    }
    return list.first;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _FakeHttpResponse({
    required this.statusCode,
    Map<String, String> headers = const {},
    this._body = const [],
  }) : _headers = _FakeHttpHeaders() {
    for (final entry in headers.entries) {
      _headers.set(entry.key, entry.value);
    }
  }

  @override
  final int statusCode;
  final _FakeHttpHeaders _headers;
  final List<int> _body;

  @override
  HttpHeaders get headers => _headers;

  @override
  int get contentLength => _body.length;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.fromIterable([_body]).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpRequest implements HttpClientRequest {
  _FakeHttpRequest(this.uri, this._respond);

  @override
  final Uri uri;
  final _FakeHttpResponse Function(Uri uri, _FakeHttpRequest req) _respond;

  @override
  final _FakeHttpHeaders headers = _FakeHttpHeaders();

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async => _respond(uri, this);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordedRequest {
  _RecordedRequest(this.uri, this.followRedirects, this.headers);
  final Uri uri;
  final bool followRedirects;
  final Map<String, List<String>> headers;
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._responder, this.recorded);

  final _FakeHttpResponse Function(Uri uri, _FakeHttpRequest req) _responder;
  final List<_RecordedRequest> recorded;

  @override
  Duration? connectionTimeout;

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    return _FakeHttpRequest(url, (uri, req) {
      recorded.add(
        _RecordedRequest(
          uri,
          req.followRedirects,
          Map.of(req.headers.values),
        ),
      );
      return _responder(uri, req);
    });
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'R3-2-1: stale updateAllPlugins from old context does not reset new context lock',
    () async {
      final ctrl = _R32Controller(
        backend: FakeNativeBackend(serverState: 'running'),
      );
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      final oldContext = ctrl.serverContext;
      final oldGate = Completer<bool>();
      final newGate = Completer<bool>();
      final oldStarted = Completer<void>();
      final newStarted = Completer<void>();

      final oldFuture = ctrl.testMarketplace.updateAllPlugins(
        const [MarketplacePluginUpdateInfo(pluginId: 'plug-a')],
        serverRunning: true,
        installOne: (_) async {
          oldStarted.complete();
          return oldGate.future;
        },
      );
      await oldStarted.future;
      expect(ctrl.testMarketplace.isUpdatingAllPlugins, isTrue);

      // Simulate server restart / session switch while old batch update is in flight.
      ctrl.stopServer();
      expect(ctrl.serverContext, greaterThan(oldContext));

      final newFuture = ctrl.testMarketplace.updateAllPlugins(
        const [MarketplacePluginUpdateInfo(pluginId: 'plug-b')],
        serverRunning: true,
        installOne: (_) async {
          newStarted.complete();
          return newGate.future;
        },
      );
      await newStarted.future;
      expect(ctrl.testMarketplace.isUpdatingAllPlugins, isTrue);

      // Complete the stale context batch; new context lock must remain held.
      oldGate.complete(true);
      await oldFuture;
      expect(ctrl.testMarketplace.isUpdatingAllPlugins, isTrue);

      // Now finish new context; lock should release normally.
      newGate.complete(true);
      await newFuture;
      expect(ctrl.testMarketplace.isUpdatingAllPlugins, isFalse);
    },
  );

  test(
    'R3-2-2: discardWorktree removes zombie entry when dir removed and branch missing',
    () async {
      final tmp = await Directory.systemTemp.createTemp('r3_2_wt_zombie_');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });
      final logFile = File(p.join(tmp.path, 'logs', 'app.log'));
      final registryFile = File(p.join(tmp.path, 'cluster_worktrees.json'));
      const branch = 'repultion/cluster-7-worker';
      await registryFile.writeAsString(
        jsonEncode([
          {
            'runId': 7,
            'profileId': 'worker-a',
            'repoRoot': '/fake/repo',
            'path': p.join(tmp.path, 'removed-wt'),
            'branch': branch,
            'baseCommit': 'abc123',
            'removed': true,
          },
        ]),
      );

      final calls = <List<String>>[];
      var revParseExit = 1;
      final mgr = RunWorktrees(
        (args) async {
          calls.add(List.of(args));
          if (args.contains('rev-parse') && args.contains('--verify')) {
            return (
              exitCode: revParseExit,
              stdout: '',
              stderr: revParseExit == 128 ? 'fatal: not a git repository' : '',
            );
          }
          if (args.contains('merge-base') || args.contains('branch')) {
            return (exitCode: 1, stdout: '', stderr: 'unexpected call');
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
        updateSlice: (_, _) {},
        isDisposed: () => false,
        notify: () {},
        refreshActiveDiffs: () async {},
        logFilePath: () => logFile.path,
      );
      mgr.loadRegistry();

      // Missing branch (exitCode == 1) should remove zombie entry cleanly.
      final res = await mgr.discardWorktree(7, 'worker-a', force: false);
      expect(res.removed, 1);
      expect(res.failed, isEmpty);
      expect(calls.any((c) => c.contains('rev-parse')), isTrue);
      expect(calls.any((c) => c.contains('merge-base')), isFalse);
      expect(calls.any((c) => c.contains('branch')), isFalse);
      final savedAfter = jsonDecode(await registryFile.readAsString()) as List;
      expect(savedAfter, isEmpty);

      // Repo error (exitCode == 128) must NOT be treated as missing branch.
      await registryFile.writeAsString(
        jsonEncode([
          {
            'runId': 8,
            'profileId': 'worker-b',
            'repoRoot': '/fake/repo',
            'path': p.join(tmp.path, 'removed-wt-2'),
            'branch': 'repultion/cluster-8-worker',
            'baseCommit': 'abc123',
            'removed': true,
          },
        ]),
      );
      revParseExit = 128;
      mgr.loadRegistry();
      final errRes = await mgr.discardWorktree(8, 'worker-b', force: false);
      expect(errRes.removed, 0);
      expect(errRes.kept, 1);
    },
  );

  group('R3-2-3: Windows verbatim prefix and temp symlink normalization', () {
    test('stripWindowsVerbatimPrefix handles drive and UNC paths', () {
      expect(
        stripWindowsVerbatimPrefix(r'\\?\C:\Users\Dev\Repo'),
        r'C:\Users\Dev\Repo',
      );
      expect(
        stripWindowsVerbatimPrefix(r'\\?\UNC\server\share\repo'),
        r'\\server\share\repo',
      );
      expect(
        stripWindowsVerbatimPrefix(r'\\?\unc\server\share\repo'),
        r'\\server\share\repo',
      );
      expect(
        stripWindowsVerbatimPrefix(r'\\?\Unc\Srv\Sh\Repo'),
        r'\\Srv\Sh\Repo',
      );
      expect(stripWindowsVerbatimPrefix('/home/dev/repo'), '/home/dev/repo');
    });

    test('isGitWorkingTreeBusyFor normalizes \\\\?\\ and \\\\?\\UNC\\ keys', () {
      final ctrl = _R32Controller(backend: FakeNativeBackend());
      addTearDown(ctrl.dispose);
      final ws = ctrl.testWorkspace;

      final driveLike = WorkspaceController.fileKey(r'C:\Repo');
      ws.activeWorkingTreeOps[1] = (
        workspaceKey: r'\\?\' + driveLike,
        repoKey: r'\\?\' + driveLike,
      );
      expect(ws.isGitWorkingTreeBusyFor(r'C:\Repo'), isTrue);

      ws.activeWorkingTreeOps
        ..clear()
        ..[2] = (
          workspaceKey: r'\\server\share\repo',
          repoKey: r'\\server\share\repo',
        );
      expect(ws.isGitWorkingTreeBusyFor(r'\\?\UNC\server\share\repo'), isTrue);

      ws.activeWorkingTreeOps
        ..clear()
        ..[3] = (workspaceKey: r'C:\Other', repoKey: null);
      ws.activeWorkingTreeAliases[3] = r'\\?\UNC\srv\sh\alias\';
      expect(ws.isGitWorkingTreeBusyFor(r'\\srv\sh\alias'), isTrue);
    });

    test('RunWorktrees._canonicalPath strips \\\\?\\ and \\\\?\\UNC\\', () {
      expect(
        RunWorktrees.canonicalizePathForTest(
          r'\\?\C:\Users\Dev\Repo\SubDir',
          simulateResolveFailure: true,
        ),
        r'c:\users\dev\repo\subdir',
      );
      expect(
        RunWorktrees.canonicalizePathForTest(
          r'\\?\UNC\Server\Share\Repo',
          simulateResolveFailure: true,
        ),
        r'\\Server\Share\Repo',
      );
    });

    test('removeEmptyTempRoot resolves symlinked systemTemp parent', () async {
      final holder = await Directory.systemTemp.createTemp('r3_2_sym_holder_');
      final wtRoot = await Directory.systemTemp.createTemp('repultion_wt_r32_');
      addTearDown(() async {
        if (wtRoot.existsSync()) await wtRoot.delete(recursive: true);
        if (holder.existsSync()) await holder.delete(recursive: true);
      });
      final symTemp = Link(p.join(holder.path, 'tmp_alias'));
      await symTemp.create(Directory.systemTemp.path);

      final wtPathViaLink = p.join(
        symTemp.path,
        p.basename(wtRoot.path),
        'worker',
      );
      final git = GitWorktrees((_) async => (exitCode: 0, stdout: '', stderr: ''));
      git.removeEmptyTempRoot(wtPathViaLink);
      expect(wtRoot.existsSync(), isFalse);
    });
  });

  group('R3-3-1: AppUpdateTransfer redirect handling', () {
    test('blocks https -> http downgrade redirect without retrying', () async {
      final recorded = <_RecordedRequest>[];
      final transfer = AppUpdateTransfer(
        httpClientFactory: () => _FakeHttpClient(
          (uri, _) => _FakeHttpResponse(
            statusCode: HttpStatus.found,
            headers: const {'location': 'http://evil.example/payload.bin'},
          ),
          recorded,
        ),
        currentVersion: () => '0.2.9',
        isCancelled: (_) => false,
      );

      await expectLater(
        transfer.getBytes('https://api.github.com/repos/x/y/releases'),
        throwsA(isA<HttpException>()),
      );
      expect(recorded, hasLength(1));
      expect(recorded.single.followRedirects, isFalse);

      final tmp = await Directory.systemTemp.createTemp('r3_2_dl_');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });
      recorded.clear();
      await expectLater(
        transfer.download(
          'https://github.com/x/y/releases/download/v1/app.tar.gz',
          File(p.join(tmp.path, 'app.tar.gz')),
          expectedSize: 10,
          generation: 1,
          onProgress: (_, _) {},
        ),
        throwsA(isA<HttpException>()),
      );
      expect(recorded, hasLength(1));
      expect(recorded.single.followRedirects, isFalse);
    });

    test('follows valid https redirect and does not leak GitHub Accept header', () async {
      final recorded = <_RecordedRequest>[];
      final body = utf8.encode('{"ok":true}');
      final transfer = AppUpdateTransfer(
        httpClientFactory: () => _FakeHttpClient(
          (uri, _) {
            if (uri.host == 'api.github.com') {
              return _FakeHttpResponse(
                statusCode: HttpStatus.found,
                headers: const {'location': 'https://cdn.example.com/data.json'},
              );
            }
            return _FakeHttpResponse(statusCode: HttpStatus.ok, body: body);
          },
          recorded,
        ),
        currentVersion: () => '0.2.9',
        isCancelled: (_) => false,
      );

      final bytes = await transfer.getBytes('https://api.github.com/releases');
      expect(bytes, equals(Uint8List.fromList(body)));
      expect(recorded, hasLength(2));
      expect(recorded[0].followRedirects, isFalse);
      expect(
        recorded[0].headers[HttpHeaders.acceptHeader],
        equals(['application/vnd.github+json']),
      );
      expect(recorded[1].uri.toString(), 'https://cdn.example.com/data.json');
      expect(recorded[1].headers.containsKey(HttpHeaders.acceptHeader), isFalse);
    });

    test('rejects more than 5 redirects without retrying', () async {
      final recorded = <_RecordedRequest>[];
      var hop = 0;
      final transfer = AppUpdateTransfer(
        httpClientFactory: () => _FakeHttpClient(
          (uri, _) => _FakeHttpResponse(
            statusCode: HttpStatus.found,
            headers: {'location': 'https://example.com/hop/${++hop}'},
          ),
          recorded,
        ),
        currentVersion: () => '0.2.9',
        isCancelled: (_) => false,
      );

      await expectLater(
        transfer.getBytes('https://example.com/start'),
        throwsA(isA<HttpException>()),
      );
      expect(recorded, hasLength(6));
    });

    test('rejects unsafe initial https URL without calling it a redirect', () async {
      final recorded = <_RecordedRequest>[];
      final transfer = AppUpdateTransfer(
        httpClientFactory: () => _FakeHttpClient(
          (uri, _) => _FakeHttpResponse(statusCode: HttpStatus.ok),
          recorded,
        ),
        currentVersion: () => '0.2.9',
        isCancelled: (_) => false,
      );

      await expectLater(
        transfer.getBytes('https://example.com/bad|url'),
        throwsA(
          isA<HttpException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('Blocked unsafe HTTPS update URL'),
              isNot(contains('redirect')),
            ),
          ),
        ),
      );
      expect(recorded, isEmpty);
    });

    test('rejects duplicate Location header without retrying', () async {
      final recorded = <_RecordedRequest>[];
      final transfer = AppUpdateTransfer(
        httpClientFactory: () => _FakeHttpClient(
          (uri, _) {
            final res = _FakeHttpResponse(statusCode: HttpStatus.found);
            (res.headers as _FakeHttpHeaders).values['location'] = [
              'https://cdn1.example.com/a',
              'https://cdn2.example.com/b',
            ];
            return res;
          },
          recorded,
        ),
        currentVersion: () => '0.2.9',
        isCancelled: (_) => false,
      );

      await expectLater(
        transfer.getBytes('https://api.github.com/releases'),
        throwsA(
          isA<HttpException>().having(
            (e) => e.message.toLowerCase(),
            'message',
            contains('redirect'),
          ),
        ),
      );
      expect(recorded, hasLength(1));
    });
  });

  test('R3-3-6: isInternalAntigravityPath ignores antigravity-plugins- in file:// host', () {
    expect(
      isInternalAntigravityPath('file://antigravity-plugins-mirror/home/user/proj'),
      isFalse,
    );
    expect(
      isInternalAntigravityPath('file://host/antigravity-plugins-foo/bar'),
      isTrue,
    );
    expect(
      isInternalAntigravityPath('file:///antigravity-plugins-foo/bar'),
      isTrue,
    );
    expect(isInternalAntigravityPath('file://swarm/swarm_board'), isTrue);
  });

  test('R3-3-8: skipVersion does not mark empty latestVersion as skipped', () async {
    final tmp = await Directory.systemTemp.createTemp('r3_2_skip_');
    addTearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.statusCode = HttpStatus.ok;
      req.response.write('[]');
      await req.response.close();
    });

    final ctrl = AppUpdateController(
      currentVersion: '0.2.9',
      operatingSystem: 'linux',
      installKindDetector: () async => AppInstallKind.linuxPortable,
      dataDirResolver: () async => tmp,
      httpClientFactory: createUpdateHttpClient,
      releasesApiUrl: 'http://127.0.0.1:${server.port}/releases',
    );
    addTearDown(ctrl.dispose);

    await HttpOverrides.runWithHttpOverrides(() async {
      await ctrl.checkForUpdates(force: true);
      expect(ctrl.state.result, isNotNull);
      expect(ctrl.state.result!.latestVersion, isEmpty);
      await ctrl.skipVersion('0.0.0');
      expect(ctrl.state.result!.isSkipped, isFalse);
    }, _AllowRealHttpOverrides());
  });

  test('R3-3-9: isPosixFileUri checks parsed.authority instead of host', () {
    expect(isPosixFileUri('file://localhost:8080/foo'), isFalse);
    expect(isPosixFileUri('file://localhost/foo'), isTrue);
    expect(isPosixFileUri('file:///foo'), isTrue);
    expect(isPosixFileUri('file://remote-host/foo'), isFalse);
  });
}
