import 'dart:async';

import 'package:agy_client/core/models.dart';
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

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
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
    if (method == 'ConnectRemote') connectStreamId = streamId;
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
