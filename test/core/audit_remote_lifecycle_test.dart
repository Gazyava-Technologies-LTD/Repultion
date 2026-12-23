import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _remoteService = 'remote/rem-1/$kLanguageServerService';
const _firstHost = {'remoteMultiHop': 'ssh://host-one', 'name': 'Host One'};
const _secondHost = {'remoteMultiHop': 'ssh://host-two', 'name': 'Host Two'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('server restart clears the selected remote host', () async {
    final backend = _RemoteBackend();
    final ctrl = await _initialize(backend);
    await ctrl.selectRemoteHost('rem-1');
    expect(ctrl.activeRemote?.remoteMultiHop, 'ssh://host-one');
    final connecting = ctrl.connectRemote('new-host');
    final stream = backend.connectStreamId!;

    backend.rpcs.clear();
    backend.connected = {};
    final restored = backend.nextSubscription();
    backend.emitServerPid(ctrl.serverStatus.pid! + 1);
    await restored;

    expect(ctrl.activeRemoteId, isNull);
    expect(ctrl.activeRemote, isNull);
    expect(
      backend.rpcs.where((rpc) => rpc.service.startsWith('remote/')),
      isEmpty,
    );
    expect(ctrl.isConnectingRemote, isFalse);
    expect(backend.stoppedStreams, contains(stream));
    expect((await connecting).ok, isFalse);

    backend.emitRemotePayload(stream, {
      'remoteId': 'obsolete',
      'status': {'code': 0},
    });
    await ctrl.rpc('EventBarrier');
    expect(ctrl.activeRemoteId, isNull);
  });

  test('saving a connected host cannot reselect it after restart', () async {
    final backend = _RemoteBackend();
    final ctrl = await _initialize(backend);
    final saving = backend.holdRpc('SaveRemote', kRemotingService);
    final connecting = ctrl.connectRemote('new-host', save: true);
    backend.emitRemotePayload(backend.connectStreamId!, {
      'remoteId': 'rem-new',
      'status': {'code': 0},
    });
    final saveRpc = await saving;
    expect((await connecting).ok, isTrue);

    backend.rpcs.clear();
    backend.connected = {};
    final restored = backend.nextSubscription();
    backend.emitServerPid(ctrl.serverStatus.pid! + 1);
    await restored;
    backend.reply(saveRpc);
    await ctrl.rpc('EventBarrier');

    expect(ctrl.activeRemoteId, isNull);
    expect(
      backend.rpcs.where((rpc) => rpc.service.startsWith('remote/')),
      isEmpty,
    );
  });

  test('late reply from previous remote host is dropped', () async {
    final backend = _RemoteBackend();
    final ctrl = await _initialize(backend);
    await ctrl.selectRemoteHost('rem-1');

    final request = backend.holdRpc('GetWorkspaceInfos', _remoteService);
    final oldRefresh = ctrl.refreshWorkspaces();
    final rpc = await request;
    await ctrl.selectRemoteHost(null);
    backend.reply(rpc, data: _workspaces('file:///remote_A_ws'));
    await oldRefresh;
    await ctrl.rpc('EventBarrier');

    expect(ctrl.trackedWorkspaces, ['file:///local_ws']);
  });

  for (final (label, remaining) in [
    ('empty', <String, Map<String, String>>{}),
    ('nonempty', {'rem-2': _secondHost}),
  ]) {
    test('a successful $label remote list switches back to local', () async {
      final backend = _RemoteBackend();
      final ctrl = await _initialize(backend);
      await ctrl.selectRemoteHost('rem-1');

      final request = backend.holdRpc('GetWorkspaceInfos', _remoteService);
      final oldRefresh = ctrl.refreshWorkspaces();
      final rpc = await request;

      backend.connected = remaining;
      backend.rpcs.clear();
      backend.streams.clear();
      backend.stoppedStreams.clear();
      await ctrl.refreshRemotes();
      backend.reply(rpc, data: _workspaces('file:///remote_A_ws'));
      await oldRefresh;
      await ctrl.rpc('EventBarrier');

      expect(ctrl.activeRemoteId, isNull);
      expect(ctrl.activeRemote, isNull);
      expect(ctrl.connectedRemotes.keys, unorderedEquals(remaining.keys));
      expect(ctrl.trackedWorkspaces, ['file:///local_ws']);
      expect(
        backend.rpcs.map((rpc) => (rpc.method, rpc.service)),
        containsAll([
          ('GetWorkspaceInfos', kLanguageServerService),
          ('GetAllPlugins', kLanguageServerService),
          ('GetMcpServerStates', kLanguageServerService),
        ]),
      );
      expect(backend.stoppedStreams, contains('mcp_states'));
      expect(backend.streams, contains(('mcp_states', kLanguageServerService)));
    });
  }

  test(
    'an unimplemented connected remote list keeps the selected host',
    () async {
      final backend = _RemoteBackend();
      final ctrl = await _initialize(backend);
      await ctrl.selectRemoteHost('rem-1');

      final request = backend.holdRpc('ListConnectedRemotes', kRemotingService);
      final refresh = ctrl.refreshRemotes();
      backend.reply(await request, error: 'unimplemented: unknown method');
      await refresh;

      expect(ctrl.activeRemoteId, 'rem-1');
      expect(ctrl.activeRemote?.remoteMultiHop, 'ssh://host-one');
      expect(ctrl.connectedRemotes.keys, ['rem-1']);
    },
  );

  test('an older refresh cannot replace a newer remote list', () async {
    final backend = _RemoteBackend();
    final ctrl = await _initialize(backend);

    final olderRequest = backend.holdRpc(
      'ListConnectedRemotes',
      kRemotingService,
    );
    final olderRefresh = ctrl.refreshRemotes();
    final older = await olderRequest;
    final newerRequest = backend.holdRpc(
      'ListConnectedRemotes',
      kRemotingService,
    );
    final newerRefresh = ctrl.refreshRemotes();
    final newer = await newerRequest;

    backend.reply(
      older,
      data: {
        'remotes': {'rem-1': _firstHost},
      },
    );
    await olderRefresh;
    expect(ctrl.loadingRemotes, isTrue);

    backend.reply(
      newer,
      data: {
        'remotes': {'rem-2': _secondHost},
      },
    );
    await newerRefresh;
    expect(ctrl.connectedRemotes.keys, ['rem-2']);
    expect(ctrl.loadingRemotes, isFalse);

    final lateRequest = backend.holdRpc(
      'ListConnectedRemotes',
      kRemotingService,
    );
    final lateRefresh = ctrl.refreshRemotes();
    final late = await lateRequest;
    backend.connected = {'rem-2': _secondHost};
    await ctrl.refreshRemotes();

    backend.reply(
      late,
      data: {
        'remotes': {'rem-1': _firstHost},
      },
    );
    await lateRefresh;
    expect(ctrl.connectedRemotes.keys, ['rem-2']);
    expect(ctrl.loadingRemotes, isFalse);
  });

  test('a PID change stops a refresh from sending its next RPC', () async {
    final backend = _RemoteBackend();
    final ctrl = await _initialize(backend);

    final request = backend.holdRpc('ListRemotes', kRemotingService);
    final stale = ctrl.refreshRemotes();
    final oldRpc = await request;
    backend.rpcs.clear();
    backend.connected = {'rem-2': _secondHost};
    final restored = backend.nextSubscription();
    backend.emitServerPid(ctrl.serverStatus.pid! + 1);
    await restored;

    backend.reply(oldRpc);
    await stale;
    await ctrl.rpc('EventBarrier');
    await pumpUntil(() => ctrl.connectedRemotes.containsKey('rem-2'));
    expect(
      backend.rpcs.where((rpc) => rpc.method == 'ListConnectedRemotes'),
      hasLength(1),
    );
    expect(ctrl.connectedRemotes.keys, ['rem-2']);
    expect(ctrl.loadingRemotes, isFalse);
  });

  test('reply to first ssh prompt keeps the second prompt visible', () async {
    final backend = _RemoteBackend();
    final ctrl = await _initialize(backend);
    final connecting = ctrl.connectRemote('new-host');
    final stream = backend.connectStreamId!;

    backend.emitRemotePayload(stream, {
      'remoteId': 'rem-new',
      'prompt': {'message': 'Password:', 'isSecret': true},
    });
    await ctrl.rpc('EventBarrier');
    final request = backend.holdRpc('RespondToPrompt', kRemotingService);
    final response = ctrl.respondToRemotePrompt('example');
    final rpc = await request;

    backend.emitRemotePayload(stream, {
      'prompt': {'message': 'Verification code:', 'isSecret': true},
    });
    backend.reply(rpc);
    expect(await response, isTrue);

    expect(ctrl.pendingRemotePrompt?.message, 'Verification code:');
    expect(ctrl.isConnectingRemote, isTrue);

    ctrl.cancelRemoteConnect();
    expect((await connecting).ok, isFalse);
  });

  test('a prompt can be answered after its remote ID arrives', () async {
    final backend = _RemoteBackend();
    final ctrl = await _initialize(backend);
    final connecting = ctrl.connectRemote('new-host');
    final stream = backend.connectStreamId!;

    backend.emitRemotePayload(stream, {
      'prompt': {'message': 'Continue?'},
    });
    backend.emitRemotePayload(stream, {'remoteId': 'rem-new'});
    await ctrl.rpc('EventBarrier');

    expect(await ctrl.respondToRemotePrompt('yes'), isTrue);
    final rpc = backend.rpcs.singleWhere((r) => r.method == 'RespondToPrompt');
    expect(rpc.body['remoteId'], 'rem-new');

    ctrl.cancelRemoteConnect();
    expect((await connecting).ok, isFalse);
  });
}

Map<String, dynamic> _workspaces(String uri) => {
  'workspaceInfos': [
    {'workspaceUri': uri},
  ],
};

Future<_RemoteController> _initialize(_RemoteBackend backend) async {
  final ctrl = _RemoteController(backend);
  addTearDown(ctrl.dispose);
  final restored = backend.nextSubscription();
  await ctrl.initialize();
  await restored;
  await pumpUntil(() => ctrl.connectedRemotes.containsKey('rem-1'));
  return ctrl;
}

class _RemoteController extends HermeticTestController {
  _RemoteController(_RemoteBackend backend) : super(backend: backend);

  @override
  String? get sshConfigHome => null;

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> openWorkspace(String fsPathOrUri) async {}
}

typedef _Rpc = ({
  String id,
  String method,
  String service,
  Map<String, dynamic> body,
});

class _RemoteBackend extends FakeNativeBackend {
  _RemoteBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
      );

  final rpcs = <_Rpc>[];
  final streams = <(String id, String service)>[];
  final stoppedStreams = <String>[];
  final _held = <(String method, String service), Completer<_Rpc>>{};
  Completer<void>? _restored;
  Map<String, Map<String, String>> connected = {'rem-1': _firstHost};
  String? connectStreamId;

  Future<void> nextSubscription() => (_restored = Completer<void>()).future;

  Future<_Rpc> holdRpc(String method, String service) =>
      (_held[(method, service)] = Completer<_Rpc>()).future;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final rpc = (id: requestId, method: method, service: service, body: body);
    rpcs.add(rpc);
    final hold = _held.remove((method, service));
    if (hold != null) {
      hold.complete(rpc);
      return;
    }
    final data = switch (method) {
      'ListConnectedRemotes' => {'remotes': connected},
      'GetWorkspaceInfos' => _workspaces(
        service == _remoteService ? 'file:///remote_A_ws' : 'file:///local_ws',
      ),
      _ => <String, dynamic>{},
    };
    reply(rpc, data: data);
  }

  void reply(_Rpc rpc, {Map<String, dynamic> data = const {}, String? error}) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': rpc.id,
          'ok': error == null,
          'data': data,
          'error': ?error,
        },
      ),
    );
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    streams.add((streamId, service));
    if (method == 'ConnectRemote') connectStreamId = streamId;
    if (streamId == 'sidecars') {
      _restored?.complete();
      _restored = null;
    }
  }

  @override
  void stopStream(String streamId) => stoppedStreams.add(streamId);

  void emitServerPid(int pid) {
    enqueueEvent(
      CoreEvent(
        type: 'serverStatus',
        raw: {
          'status': {'state': 'running', 'port': 7671, 'pid': pid},
        },
      ),
    );
  }

  void emitRemotePayload(String streamId, Map<String, dynamic> payload) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {'streamId': streamId, 'payload': payload},
      ),
    );
  }
}
