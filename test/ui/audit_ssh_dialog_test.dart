import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/settings/ssh.dart';
import 'package:agy_client/ui/widgets/ssh_host_dialog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

void main() {
  testWidgets('escape while connecting cancels the remote connect', (
    tester,
  ) async {
    final (ctrl, backend) = await _startConnection(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(find.text('Connect to SSH Host'), findsNothing);
    expect(backend.cancelConnectCalls, 1);
    expect(ctrl.isConnectingRemote, isFalse);
  });

  testWidgets('barrier dismissal cancels the remote connect', (tester) async {
    final (ctrl, backend) = await _startConnection(tester);

    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    expect(find.text('Connect to SSH Host'), findsNothing);
    expect(backend.cancelConnectCalls, 1);
    expect(ctrl.isConnectingRemote, isFalse);
  });

  testWidgets('editing the host hides an earlier connection error', (
    tester,
  ) async {
    final (ctrl, backend) = await _startConnection(tester);

    backend.failConnection();
    await tester.pumpAndSettle();
    expect(ctrl.remoteConnectError, 'Host not found');
    expect(find.text('Host not found'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'another-host');
    await tester.pumpAndSettle();
    expect(find.text('Host not found'), findsNothing);
  });

  testWidgets(
    'picking an SSH key file attaches identityFile to ConnectRemote and SaveRemote',
    (tester) async {
      final backend = _DialogBackend();
      final ctrl = _DialogController(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      const keyPath = r'C:\Users\dev\.ssh\prod_ed25519';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => unawaited(
                  showSshHostConnectDialog(
                    context,
                    ctrl,
                    initialHost: 'ubuntu@10.0.0.5:2222',
                    onPickKeyFile: () async => keyPath,
                  ),
                ),
                child: const Text('Open SSH dialog'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open SSH dialog'));
      await tester.pumpAndSettle();

      // Pick key via file picker callback.
      await tester.tap(find.byKey(const ValueKey('ssh_pick_key_button')));
      await tester.pumpAndSettle();
      expect(find.text('prod_ed25519'), findsOneWidget);

      // Save host with identityFile before connecting.
      await tester.tap(find.byKey(const ValueKey('ssh_save_host_button')));
      await tester.pumpAndSettle();
      expect(backend.savedDescriptors, hasLength(1));
      expect(
        backend.savedDescriptors.single['remoteMultiHop'],
        'ssh://ubuntu@10.0.0.5:2222',
      );
      expect(backend.savedDescriptors.single['identityFile'], keyPath);
      expect(find.textContaining('Key: prod_ed25519'), findsOneWidget);

      // Connect passes identityFile in ConnectRemote payload.
      await tester.tap(find.text('Connect'));
      await tester.pump();
      expect(backend.lastConnectBody?['remoteMultiHop'], 'ssh://ubuntu@10.0.0.5:2222');
      expect(backend.lastConnectBody?['identityFile'], keyPath);

      // Cancel, clear key, and verify subsequent Connect omits identityFile.
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ssh_clear_key_button')));
      await tester.pumpAndSettle();
      expect(find.text('SSH key (optional)'), findsOneWidget);

      await tester.tap(find.text('Connect'));
      await tester.pump();
      expect(backend.lastConnectBody?.containsKey('identityFile'), isFalse);
      expect(backend.lastConnectBody?['clearIdentityFile'], isTrue);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'reconnecting to a saved SSH host without picking a key preserves its saved identityFile',
    (tester) async {
      const keyPath = r'C:\Users\dev\.ssh\saved_ed25519';
      final backend = _DialogBackend();
      final ctrl = _DialogController(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      // Save host with key first.
      expect(
        await ctrl.saveRemoteHost(
          'ubuntu@10.0.0.9:2222',
          identityFile: keyPath,
        ),
        isTrue,
      );

      // Reconnect by typing host without specifying identityFile (not cleared).
      unawaited(
        ctrl.connectRemote('ubuntu@10.0.0.9:2222', save: true),
      );
      await tester.pump();
      expect(backend.lastConnectBody?['identityFile'], keyPath);

      ctrl.cancelRemoteConnect();
    },
  );

  test('buildSshLaunchCommand passes -i and IdentitiesOnly=yes and blocks unsafe key paths', () {
    final winCmd = buildSshLaunchCommand(
      'ubuntu@10.0.0.5:2222',
      identityFile: r'C:\Users\dev\.ssh\id_ed25519',
      isWindows: true,
      isMacOS: false,
    );
    expect(winCmd, isNotNull);
    expect(
      winCmd!.arguments,
      containsAllInOrder([
        'ssh',
        '-i',
        r'C:\Users\dev\.ssh\id_ed25519',
        '-o',
        'IdentitiesOnly=yes',
        '-p',
        '2222',
        '--',
        'ubuntu@10.0.0.5',
      ]),
    );

    final macCmd = buildSshLaunchCommand(
      'ubuntu@10.0.0.5',
      identityFile: '/Users/my user/.ssh/id_ed25519',
      isWindows: false,
      isMacOS: true,
    );
    expect(macCmd, isNotNull);
    expect(
      macCmd!.arguments.last,
      contains("'/Users/my user/.ssh/id_ed25519'"),
    );

    for (final badKey in [
      '-oProxyCommand=calc',
      'key&calc',
      'key;rm -rf /',
      'key\nwhoami',
    ]) {
      expect(
        buildSshLaunchCommand(
          'ubuntu@10.0.0.5',
          identityFile: badKey,
          isWindows: true,
          isMacOS: false,
        ),
        isNull,
        reason: 'must reject unsafe key path $badKey',
      );
    }
  });
}

Future<(_DialogController, _DialogBackend)> _startConnection(
  WidgetTester tester,
) async {
  final backend = _DialogBackend();
  final ctrl = _DialogController(backend);
  addTearDown(ctrl.dispose);
  await ctrl.initialize();

  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => unawaited(
              showSshHostConnectDialog(context, ctrl, initialHost: 'devbox'),
            ),
            child: const Text('Open SSH dialog'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open SSH dialog'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Connect'));
  await tester.pump();
  expect(ctrl.isConnectingRemote, isTrue);
  expect(backend.connectStreamId, isNotNull);
  return (ctrl, backend);
}

class _DialogController extends HermeticTestController {
  _DialogController(_DialogBackend backend) : super(backend: backend);

  @override
  Future<void> refreshRemotes() async {}

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
}

class _DialogBackend extends FakeNativeBackend {
  _DialogBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
      );

  String? connectStreamId;
  int cancelConnectCalls = 0;
  Map<String, dynamic>? lastConnectBody;
  final List<Map<String, dynamic>> savedDescriptors = [];

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'SaveRemote' && body['descriptor'] is Map) {
      savedDescriptors.add(
        Map<String, dynamic>.from(body['descriptor'] as Map),
      );
    }
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': <String, dynamic>{},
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
    if (method == 'ConnectRemote') {
      connectStreamId = streamId;
      lastConnectBody = Map<String, dynamic>.from(body);
    }
  }

  @override
  void stopStream(String streamId) {
    if (streamId == connectStreamId) cancelConnectCalls++;
  }

  void failConnection() {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': connectStreamId,
          'payload': {
            'status': {'code': 1, 'message': 'Host not found'},
          },
        },
      ),
    );
  }
}
