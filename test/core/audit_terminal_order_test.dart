import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class TerminalInputBackend extends FakeNativeBackend {
  TerminalInputBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
      );

  final terminalIds = ['one', 'two'];
  final terminalInputs = <String>[];
  final terminalServices = <String>[];
  final pendingInputs = <String, String>{};
  final pendingCloses = <String, String>{};
  bool holdInputs = false;
  bool holdCloses = false;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    switch (method) {
      case 'ListTerminals':
        _reply(
          requestId,
          data: {
            'terminals': [
              for (final id in terminalIds) {'terminalId': id},
            ],
          },
        );
      case 'CloseTerminal':
        final terminalId = body['terminalId'] as String;
        if (holdCloses) {
          pendingCloses[terminalId] = requestId;
        } else {
          terminalIds.remove(terminalId);
          _reply(requestId);
        }
      case 'SendTerminalInput':
        final input = body['input'] as String;
        terminalInputs.add(input);
        terminalServices.add(service);
        if (holdInputs) {
          pendingInputs[input] = requestId;
        } else {
          _reply(requestId);
        }
      default:
        _reply(requestId);
    }
  }

  void finishInput(String input, {String? error}) {
    _reply(pendingInputs.remove(input)!, error: error);
  }

  void finishClose(String terminalId, {String? error}) {
    if (error == null) terminalIds.remove(terminalId);
    _reply(pendingCloses.remove(terminalId)!, error: error);
  }

  void _reply(
    String requestId, {
    Map<String, dynamic> data = const {},
    String? error,
  }) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': error == null,
          if (error == null) 'data': data else 'error': error,
        },
      ),
    );
  }
}

class TerminalInputController extends HermeticTestController {
  TerminalInputController(TerminalInputBackend backend)
    : super(backend: backend);

  @override
  Future<void> refreshRemotes() async {}
}

Future<AgyController> _controller(TerminalInputBackend backend) async {
  final controller = TerminalInputController(backend);
  addTearDown(controller.dispose);
  await controller.initialize();
  await controller.refreshTerminals();
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('keystrokes reach the backend in order', () async {
    final backend = TerminalInputBackend()..holdInputs = true;
    final controller = await _controller(backend);
    final first = controller.sendTerminalInput('one', 'l');
    final second = controller.sendTerminalInput('one', 's');
    await Future<void>.value();
    final beforeFirstReply = backend.terminalInputs.join();
    // Model a backend that completes the second write first if it gets both.
    if (backend.pendingInputs.containsKey('s')) backend.finishInput('s');
    backend.holdInputs = false;
    backend.finishInput('l');
    await Future.wait([first, second]);

    expect(beforeFirstReply, 'l');
    expect(backend.terminalInputs.join(), 'ls');
  });

  test('another terminal can send while a failed input settles', () async {
    final backend = TerminalInputBackend()..holdInputs = true;
    final controller = await _controller(backend);
    final first = controller.sendTerminalInput('one', 'l');
    final second = controller.sendTerminalInput('one', 's');
    final other = controller.sendTerminalInput('two', '!');
    await Future<void>.value();
    final beforeFirstReply = List.of(backend.terminalInputs);
    backend.finishInput('!');
    await other;
    if (backend.pendingInputs.containsKey('s')) backend.finishInput('s');
    backend.holdInputs = false;
    backend.finishInput('l', error: 'Input rejected');
    await Future.wait([first, second]);

    expect(beforeFirstReply, ['l', '!']);
    expect(backend.terminalInputs, ['l', '!', 's']);
    expect(controller.lastError, contains('Input rejected'));
  });

  test('a rejected close preserves accepted input and its order', () async {
    final backend = TerminalInputBackend()
      ..holdInputs = true
      ..holdCloses = true;
    final controller = await _controller(backend);
    final first = controller.sendTerminalInput('one', 'l');
    final queued = controller.sendTerminalInput('one', 's');
    await Future<void>.value();
    final close = controller.closeTerminal('one');
    expect(backend.pendingCloses, contains('one'));
    expect(controller.canSendTerminalInput('one'), isFalse);

    backend.finishInput('l');
    await first;
    backend.holdInputs = false;
    await controller.sendTerminalInput('two', '!');
    await controller.sendTerminalInput('one', 'discarded');
    expect(backend.terminalInputs, ['l', '!']);

    backend.holdInputs = true;
    backend.finishClose('one', error: 'Close rejected');
    await close;
    expect(controller.canSendTerminalInput('one'), isTrue);
    expect(controller.lastError, contains('Close rejected'));
    final latest = controller.sendTerminalInput('one', 'x');
    await Future<void>.value();
    final beforeQueuedReply = List.of(backend.terminalInputs);
    backend.holdInputs = false;
    if (backend.pendingInputs.containsKey('s')) backend.finishInput('s');
    if (backend.pendingInputs.containsKey('x')) backend.finishInput('x');
    await Future.wait([queued, latest]);

    expect(backend.terminalInputs, ['l', '!', 's', 'x']);
    expect(beforeQueuedReply, ['l', '!', 's']);
  });

  for (final change in [
    'successful close',
    'server restart',
    'host switch',
    'session removal',
    'controller disposal',
  ]) {
    test('input waiting on a close is discarded after $change', () async {
      final backend = TerminalInputBackend()
        ..holdInputs = true
        ..holdCloses = true;
      final controller = await _controller(backend);
      final first = controller.sendTerminalInput('one', 'old');
      final queued = controller.sendTerminalInput('one', 'queued');
      await Future<void>.value();
      final close = controller.closeTerminal('one');
      expect(backend.pendingCloses, contains('one'));

      backend.finishInput('old');
      await first;
      await Future<void>.value();
      switch (change) {
        case 'successful close':
          backend.finishClose('one');
          await close;
          backend.terminalIds.add('one');
          await controller.refreshTerminals();
        case 'server restart':
          controller.startServer();
          await pumpUntil(() => controller.serverStatus.isRunning);
          await controller.refreshTerminals();
        case 'host switch':
          await controller.selectRemoteHost('replacement');
        case 'session removal':
          backend.terminalIds.remove('one');
          await controller.refreshTerminals();
          backend.terminalIds.add('one');
          await controller.refreshTerminals();
        case 'controller disposal':
          controller.dispose();
      }

      // Retirement releases the queue even if the old close has no reply.
      await queued;
      if (change != 'controller disposal') {
        backend.holdInputs = false;
        await controller.sendTerminalInput('one', 'fresh');
        expect(backend.terminalInputs, ['old', 'fresh']);
      } else {
        expect(backend.terminalInputs, ['old']);
      }
      if (change == 'session removal') {
        // The delayed success belongs to the removed session, not its replacement.
        backend.finishClose('one');
        backend.terminalIds.add('one');
      } else if (backend.pendingCloses.containsKey('one')) {
        backend.finishClose('one', error: 'Stale close');
      }
      await close;
      if (change != 'controller disposal') {
        expect(controller.canSendTerminalInput('one'), isTrue);
      }
      expect(controller.lastError, isNull);
    });
  }

  test(
    'closing discards queued input when the terminal ID is reused',
    () async {
      final backend = TerminalInputBackend()..holdInputs = true;
      final controller = await _controller(backend);
      final old = controller.sendTerminalInput('one', 'old');
      final queued = controller.sendTerminalInput('one', 'queued');
      await Future<void>.value();
      await controller.closeTerminal('one');
      backend.terminalIds.add('one');
      await controller.refreshTerminals();

      backend.holdInputs = false;
      await controller.sendTerminalInput('one', 'fresh');
      if (backend.pendingInputs.containsKey('queued')) {
        backend.finishInput('queued');
      }
      backend.finishInput('old', error: 'Closed terminal');
      await Future.wait([old, queued]);

      expect(backend.terminalInputs, ['old', 'fresh']);
      expect(controller.lastError, isNull);
    },
  );

  test('server restart drops old input for a reused terminal ID', () async {
    final backend = TerminalInputBackend()..holdInputs = true;
    final controller = await _controller(backend);
    final oldGeneration = controller.terminalGeneration;
    final old = controller.sendTerminalInput('one', 'old');
    final queued = controller.sendTerminalInput('one', 'queued');
    await Future<void>.value();

    backend.holdInputs = false;
    controller.startServer();
    await pumpUntil(() => controller.serverStatus.isRunning);
    await controller.refreshTerminals();
    expect(controller.terminalGeneration, greaterThan(oldGeneration));
    await controller.sendTerminalInput('one', 'fresh');
    backend.finishInput('old', error: 'Old server');
    await Future.wait([old, queued]);

    expect(backend.terminalInputs, ['old', 'fresh']);
    expect(controller.lastError, isNull);
  });

  test('switching remote hosts drops queued input for the old host', () async {
    final backend = TerminalInputBackend()..holdInputs = true;
    final controller = await _controller(backend);
    await controller.selectRemoteHost('first');
    final old = controller.sendTerminalInput('one', 'old');
    final queued = controller.sendTerminalInput('one', 'queued');
    await Future<void>.value();

    await controller.selectRemoteHost('second');
    backend.holdInputs = false;
    await controller.sendTerminalInput('one', 'fresh');
    if (backend.pendingInputs.containsKey('queued')) {
      backend.finishInput('queued');
    }
    backend.finishInput('old', error: 'Old remote');
    await Future.wait([old, queued]);

    expect(backend.terminalInputs, ['old', 'fresh']);
    expect(backend.terminalServices, [
      'remote/first/$kLanguageServerService',
      'remote/second/$kLanguageServerService',
    ]);
    expect(controller.lastError, isNull);
  });
}
