import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _BootstrapController extends HermeticTestController {
  _BootstrapController({
    required super.backend,
    this.onRefreshRemotes,
    this.activeBinaryOverride,
  });

  final Future<void> Function()? onRefreshRemotes;
  final String? activeBinaryOverride;
  final caughtErrors = <({String scope, Object error})>[];

  @override
  String? get activeBackendBinaryPath =>
      activeBinaryOverride ?? super.activeBackendBinaryPath;

  void setActiveCascadeId(String? id) {
    conversationState.activeCascadeId = id;
  }

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> loadGeminiUserSettings() async {}

  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<void> refreshRemotes() async {
    final override = onRefreshRemotes;
    if (override != null) {
      await override();
      return;
    }
    await super.refreshRemotes();
  }

  @override
  void logDiag(String level, String tag, String message) {
    if (level == 'WARN' || level == 'ERROR') {
      caughtErrors.add((scope: tag, error: message));
    }
    super.logDiag(level, tag, message);
  }
}

class _BootstrapBackend extends FakeNativeBackend {
  _BootstrapBackend({
    super.nativeLoaded = false,
    super.serverState = 'stopped',
    super.supportsEventWakeup = true,
    super.initialSettings = const ClientSettings(autoStartServer: false),
    this.initError,
    this.discoveredBinary,
    this.setWakeupError,
    this.holdMethods = const {},
    this.replyWithWakeup = true,
  });

  Object? initError;
  String? discoveredBinary;
  Object? setWakeupError;
  Set<String> holdMethods;
  bool replyWithWakeup;
  int _pid = 4242;
  int _port = 7671;

  final rpcCalls = <({String requestId, String method, Map<String, dynamic> body})>[];
  final heldRpcs = <String, ({String requestId, String method, Map<String, dynamic> body})>{};
  final startedStreams =
      <({String streamId, String service, String method, Map<String, dynamic> body})>[];
  final stoppedStreams = <String>[];

  void emitServerStatus({required String state, int? pid, int? port}) {
    serverState = state;
    if (pid != null) _pid = pid;
    if (port != null) _port = port;
    enqueueEvent(
      CoreEvent(
        type: 'serverStatus',
        raw: {
          'type': 'serverStatus',
          'status': {
            'state': state,
            'port': state == 'running' ? _port : 0,
            if (state == 'running') 'pid': _pid,
          },
        },
      ),
    );
  }

  void releaseHeld(
    String method, {
    bool ok = true,
    Map<String, dynamic> data = const {},
    String error = 'failed',
  }) {
    final held = heldRpcs.remove(method);
    if (held == null) return;
    enqueueEvents([
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': held.requestId,
          'ok': ok,
          if (ok) 'data': data else 'error': error,
        },
      ),
    ], wakeup: replyWithWakeup);
  }

  @override
  ClientSettings init({String? dataDir}) {
    final error = initError;
    if (error != null) throw error;
    return super.init(dataDir: dataDir);
  }

  @override
  String? discoverBinary() => discoveredBinary;

  @override
  void setEventWakeup(void Function()? onWakeup) {
    final error = setWakeupError;
    if (onWakeup != null && error != null) throw error;
    super.setEventWakeup(onWakeup);
  }

  @override
  ServerStatus getServerStatus() => ServerStatus(
    state: serverState,
    port: serverState == 'running' ? _port : 0,
    pid: serverState == 'running' ? _pid : null,
  );

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((requestId: requestId, method: method, body: body));
    if (holdMethods.contains(method)) {
      heldRpcs[method] = (requestId: requestId, method: method, body: body);
      return;
    }
    final data = switch (method) {
      'GetAuthStatus' => {
        'authResult': {'hasValidAuth': true},
      },
      'GetUserStatus' => {
        'userStatus': {'email': 'bootstrap@example.com'},
      },
      'GetAllCascadeTrajectories' => {'trajectorySummaries': {}},
      'GetWorkspaceInfos' => {'workspaceInfos': []},
      'ReadDir' => {'entries': []},
      'ListRemotes' => {'remotes': []},
      'ListConnectedRemotes' => {'remotes': {}},
      _ => const <String, dynamic>{},
    };
    enqueueEvents([
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': data,
        },
      ),
    ], wakeup: replyWithWakeup);
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    startedStreams.add((
      streamId: streamId,
      service: service,
      method: method,
      body: body,
    ));
  }

  @override
  void stopStream(String streamId) {
    stoppedStreams.add(streamId);
  }
}

void main() {
  test('subscriptions restore before slow refreshes finish', () async {
    final backend = _BootstrapBackend(
      serverState: 'running',
      holdMethods: {'GetAllCascadeTrajectories'},
    );
    final ctrl = _BootstrapController(backend: backend);
    addTearDown(ctrl.dispose);

    ctrl.setActiveCascadeId('cascade-1');
    await ctrl.initialize();
    await pumpUntil(
      () => backend.heldRpcs.containsKey('GetAllCascadeTrajectories'),
    );

    final agentSub = backend.startedStreams.where(
      (s) =>
          s.streamId == 'agent_state' &&
          s.method == 'StreamAgentStateUpdates' &&
          s.body['conversationId'] == 'cascade-1',
    );
    expect(agentSub, hasLength(1));
    expect(backend.heldRpcs.containsKey('GetAllCascadeTrajectories'), isTrue);

    backend.releaseHeld(
      'GetAllCascadeTrajectories',
      data: {'trajectorySummaries': {}},
    );
    await pumpUntil(() => !ctrl.busy);
  });

  test('slow refreshRemotes does not block bootstrap completion', () async {
    final backend = _BootstrapBackend(
      serverState: 'running',
      holdMethods: {'ListRemotes'},
    );
    final ctrl = _BootstrapController(backend: backend);
    addTearDown(ctrl.dispose);

    ctrl.setActiveCascadeId('cascade-2');
    await ctrl.initialize();
    await pumpUntil(() => backend.heldRpcs.containsKey('ListRemotes'));
    await pumpUntil(() => !ctrl.busy);

    expect(backend.heldRpcs.containsKey('ListRemotes'), isTrue);
    expect(
      backend.startedStreams.any((s) => s.streamId == 'agent_state'),
      isTrue,
    );

    backend.releaseHeld('ListRemotes', ok: false, error: 'ssh timeout');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });

  test('refreshRemotes rejection is caught when unawaited', () async {
    final caughtByZone = <Object>[];
    await runZonedGuarded(
      () async {
        final backend = _BootstrapBackend(serverState: 'running');
        final ctrl = _BootstrapController(
          backend: backend,
          onRefreshRemotes: () => Future.error(StateError('remote boom')),
        );
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await pumpUntil(() => !ctrl.busy);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      },
      (error, _) => caughtByZone.add(error),
    );
    expect(caughtByZone, isEmpty);
  });

  test('server restart restores vcs watch and tracked workspace', () async {
    final tempDir = Directory.systemTemp.createTempSync('agy-bootstrap-ws-');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final expectedUri = pathToFileUri(tempDir.path);

    final backend = _BootstrapBackend(serverState: 'running');
    final ctrl = _BootstrapController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await pumpUntil(() => !ctrl.busy);

    await ctrl.openWorkspace(tempDir.path);
    await pumpUntil(
      () =>
          backend.rpcCalls.any((c) => c.method == 'AddTrackedWorkspace') &&
          backend.startedStreams.any(
            (s) => s.method == 'WatchVersionControlState',
          ),
    );

    final firstWatch = backend.startedStreams.lastWhere(
      (s) => s.method == 'WatchVersionControlState',
    );
    expect(firstWatch.body['workspaceUri'], expectedUri);
    final trackedBefore = backend.rpcCalls
        .where((c) => c.method == 'AddTrackedWorkspace')
        .length;
    final watchesBefore = backend.startedStreams
        .where((s) => s.method == 'WatchVersionControlState')
        .length;

    backend.emitServerStatus(state: 'running', pid: 5000, port: 7672);

    await pumpUntil(
      () =>
          backend.rpcCalls
                  .where((c) => c.method == 'AddTrackedWorkspace')
                  .length >
              trackedBefore &&
          backend.startedStreams
                  .where((s) => s.method == 'WatchVersionControlState')
                  .length >
              watchesBefore,
    );

    final restoredWatch = backend.startedStreams.lastWhere(
      (s) => s.method == 'WatchVersionControlState',
    );
    expect(restoredWatch.streamId, isNot(firstWatch.streamId));
    expect(restoredWatch.body['workspaceUri'], expectedUri);
    expect(
      backend.rpcCalls
          .where((c) => c.method == 'AddTrackedWorkspace')
          .last
          .body['workspace'],
      expectedUri,
    );

    backend.enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': restoredWatch.streamId,
          'payload': {'vcsType': 'git', 'currentRef': 'main'},
        },
      ),
    );
    await pumpUntil(() => ctrl.vcsState.currentRef == 'main');
  });

  test(
    'server restart does not restore stale currentDirUri after activeWorkspaceUri changes',
    () async {
      final wsA = Directory.systemTemp.createTempSync('agy-bootstrap-a-');
      final wsB = Directory.systemTemp.createTempSync('agy-bootstrap-b-');
      addTearDown(() {
        wsA.deleteSync(recursive: true);
        wsB.deleteSync(recursive: true);
      });
      final uriA = pathToFileUri(wsA.path);
      final uriB = pathToFileUri(wsB.path);

      final backend = _BootstrapBackend(serverState: 'running');
      final ctrl = _BootstrapController(backend: backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await pumpUntil(() => !ctrl.busy);

      await ctrl.openWorkspace(wsA.path);
      await pumpUntil(
        () => backend.startedStreams.any(
          (s) => s.method == 'WatchVersionControlState',
        ),
      );
      expect(ctrl.currentDirUri, uriA);

      // Simulate active workspace switching in settings without resetting currentDirUri.
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(activeWorkspaceUri: uriB),
      );
      backend.rpcCalls.clear();
      backend.startedStreams.clear();

      backend.emitServerStatus(state: 'running', pid: 6000, port: 7673);
      await pumpUntil(
        () => backend.startedStreams.any(
          (s) => s.method == 'WatchVersionControlState',
        ),
      );

      final watch = backend.startedStreams.lastWhere(
        (s) => s.method == 'WatchVersionControlState',
      );
      expect(watch.body['workspaceUri'], uriB);
      expect(
        backend.rpcCalls
            .where((c) => c.method == 'AddTrackedWorkspace')
            .map((c) => c.body['workspace']),
        isNot(contains(uriA)),
      );
    },
  );

  test(
    'bootstrap restores watch when server starts after workspace opened stopped',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('agy-bootstrap-stop-');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final expectedUri = pathToFileUri(tempDir.path);

      final backend = _BootstrapBackend(serverState: 'stopped');
      final ctrl = _BootstrapController(backend: backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await ctrl.openWorkspace(tempDir.path);
      expect(
        backend.startedStreams.where(
          (s) => s.method == 'WatchVersionControlState',
        ),
        isEmpty,
      );

      backend.emitServerStatus(state: 'running', pid: 7000, port: 7674);
      await pumpUntil(
        () =>
            backend.rpcCalls.any((c) => c.method == 'AddTrackedWorkspace') &&
            backend.startedStreams.any(
              (s) => s.method == 'WatchVersionControlState',
            ),
      );

      final watch = backend.startedStreams.lastWhere(
        (s) => s.method == 'WatchVersionControlState',
      );
      expect(watch.body['workspaceUri'], expectedUri);
    },
  );

  test('init failure still registers wakeup and skips autostart', () async {
    final binDir = Directory.systemTemp.createTempSync('agy-bootstrap-bin-');
    addTearDown(() => binDir.deleteSync(recursive: true));
    final fakeBinary = File(p.join(binDir.path, 'language_server'))
      ..writeAsStringSync('');

    final backend = _BootstrapBackend(
      nativeLoaded: true,
      serverState: 'stopped',
      supportsEventWakeup: true,
      initialSettings: const ClientSettings(autoStartServer: true),
      initError: StateError('corrupt settings'),
      discoveredBinary: fakeBinary.path,
    );
    final ctrl = _BootstrapController(
      backend: backend,
      activeBinaryOverride: fakeBinary.path,
    );
    addTearDown(ctrl.dispose);

    await ctrl.initialize();

    expect(ctrl.wakeupRegistered, isTrue);
    expect(backend.eventWakeup, isNotNull);
    expect(backend.startServerCalls, 0);
    expect(ctrl.lastError, contains('corrupt settings'));

    final sw = Stopwatch()..start();
    await ctrl.rpc('Ping');
    sw.stop();
    expect(sw.elapsedMilliseconds, lessThan(500));
  });

  test(
    'wakeup registration failure keeps wakeupRegistered false and polls fast',
    () async {
      final backend = _BootstrapBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        setWakeupError: StateError('wakeup unavailable'),
        replyWithWakeup: false,
      );
      final ctrl = _BootstrapController(backend: backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      expect(ctrl.wakeupRegistered, isFalse);

      final sw = Stopwatch()..start();
      await ctrl.rpc('Ping');
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(500));
    },
  );
}
