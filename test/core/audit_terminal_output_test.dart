import 'dart:convert';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _TerminalBackend extends FakeNativeBackend {
  _TerminalBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
      );

  final terminalIds = ['one', 'two'];
  final subscriptions = <String>[];
  final diagnostics = <(String, String, String)>[];

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'CloseTerminal') terminalIds.remove(body['terminalId']);
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': <String, dynamic>{
            if (method == 'ListTerminals')
              'terminals': [
                for (final id in terminalIds) {'terminalId': id},
              ],
          },
        },
      ),
    );
  }

  @override
  void logDiag(String level, String tag, String message) {
    diagnostics.add((level, tag, message));
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'StreamTerminalOutput') subscriptions.add(streamId);
  }

  void closeStream(String id) {
    enqueueEvent(
      CoreEvent(type: 'streamClosed', raw: {'streamId': 'term_$id'}),
    );
  }

  void emit(String base64Chunk, {String id = 'one'}) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'term_$id',
          'payload': {'output': base64Chunk},
        },
      ),
    );
  }

  void emitBytes(List<int> bytes, {String id = 'one'}) {
    emit(base64Encode(bytes), id: id);
  }

  void emitText(String text, {String id = 'one'}) {
    emitBytes(utf8.encode(text), id: id);
  }
}

class _TerminalController extends HermeticTestController {
  _TerminalController(_TerminalBackend backend) : super(backend: backend);

  @override
  Future<void> refreshRemotes() async {}

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
}

Future<AgyController> _controller(_TerminalBackend backend) async {
  final controller = _TerminalController(backend);
  addTearDown(controller.dispose);
  await controller.initialize();
  await controller.refreshTerminals();
  return controller;
}

// RPC results follow earlier stream events in the same fake backend queue.
Future<void> _drain(AgyController controller) async {
  await controller.rpc('TestDrainEvents');
}

String _output(AgyController controller, [String id = 'one']) => controller
    .terminals
    .singleWhere((session) => session.terminalId == id)
    .output;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('split cyrillic across chunks decodes intact', () async {
    final backend = _TerminalBackend();
    final controller = await _controller(backend);
    final bytes = utf8.encode('Привет');
    backend.emitBytes(bytes.sublist(0, 3));
    backend.emitText('independent', id: 'two');
    backend.emitBytes(bytes.sublist(3));
    await _drain(controller);
    expect(_output(controller), 'Привет');
    expect(_output(controller, 'two'), 'independent');
  });

  test(
    'invalid base64 is logged and malformed UTF-8 does not block output',
    () async {
      final backend = _TerminalBackend();
      final controller = await _controller(backend);
      backend.emitBytes([0xf0, 0x9f]);
      backend.emit('!bad-base64!');
      backend.emitBytes([0x99, 0x82, 0xff, 0x21]);
      await _drain(controller);
      expect(_output(controller), '🙂�!');
      final diagnostics = backend.diagnostics.where(
        (log) => log.$3.contains('base64'),
      );
      expect(diagnostics, hasLength(1));
      expect(diagnostics.single.$3, isNot(contains('!bad-base64!')));
    },
  );

  test('buffer trim never cuts an escape sequence or surrogate', () async {
    final backend = _TerminalBackend();
    final controller = await _controller(backend);
    final tail = 'X' * 79999;
    backend.emitText('${'x' * 21000}🙂$tail');
    backend.emitText('${'x' * 21000}\x1b[38;2;1;2;3m$tail', id: 'two');
    await _drain(controller);
    for (final id in ['one', 'two']) {
      final output = _output(controller, id);
      expect(output.substring(0, 16), tail.substring(0, 16), reason: id);
      expect(output.length, tail.length, reason: id);
      expect(output == tail, isTrue, reason: id);
    }
  });

  test('buffer trim starts after the next line break outside OSC', () async {
    final backend = _TerminalBackend();
    final controller = await _controller(backend);
    final tail = 'x' * 79985;
    backend.emitText('${'x' * 21000}\x1b]title\nmore title\x07old\n$tail');
    await _drain(controller);
    final output = _output(controller);
    expect(output.substring(0, 16), tail.substring(0, 16));
    expect(output.length, tail.length);
    expect(output == tail, isTrue);
  });

  test('resubscribing deduplicates replay split across chunks', () async {
    final backend = _TerminalBackend();
    final controller = await _controller(backend);
    backend.emitText('first line\nПривет\n');
    await _drain(controller);
    backend.closeStream('one');
    await _drain(controller);
    controller.selectTerminal('one');
    expect(backend.subscriptions.where((id) => id == 'term_one'), hasLength(2));
    backend.emitText('first');
    await _drain(controller);
    expect(_output(controller), 'first line\nПривет\nfirst');
    final bytes = utf8.encode(' line\nПривет\nnew line');
    backend.emitBytes(bytes.sublist(0, 7));
    backend.emitBytes(bytes.sublist(7));
    await _drain(controller);
    expect(_output(controller), 'first line\nПривет\nnew line');
  });

  test('a continuation prompt appears while the stream stays open', () async {
    final backend = _TerminalBackend();
    final controller = await _controller(backend);
    backend.emitText('prompt old\n');
    await _drain(controller);
    backend.closeStream('one');
    await _drain(controller);
    controller.selectTerminal('one');
    backend.emitText('prompt ');
    backend.emitText('other terminal is live', id: 'two');
    await _drain(controller);
    expect(_output(controller, 'two'), 'other terminal is live');
    expect(_output(controller), 'prompt old\nprompt ');
  });

  for (final (label, bytes, decoded) in [
    ('malformed UTF-8', [...utf8.encode('old '), 0xff, 0x0a], 'old �\n'),
    ('a UTF-8 BOM', [0xef, 0xbb, 0xbf, ...utf8.encode('old\n')], 'old\n'),
  ]) {
    test('an exact byte replay with $label is deduplicated', () async {
      final backend = _TerminalBackend();
      final controller = await _controller(backend);
      backend.emitBytes(bytes);
      await _drain(controller);
      expect(_output(controller), decoded);
      backend.closeStream('one');
      await _drain(controller);
      controller.selectTerminal('one');
      backend.emitBytes(bytes.sublist(0, 2));
      await _drain(controller);
      backend.emitBytes([...bytes.sublist(2), ...utf8.encode('new')]);
      await _drain(controller);
      expect(_output(controller), '${decoded}new');
    });
  }

  test('a replay restores the UTF-8 tail from before the disconnect', () async {
    final backend = _TerminalBackend();
    final controller = await _controller(backend);
    final bytes = [0xef, 0xbb, 0xbf, ...utf8.encode('old\n'), 0xf0, 0x9f];
    backend.emitBytes(bytes);
    await _drain(controller);
    backend.closeStream('one');
    await _drain(controller);
    controller.selectTerminal('one');
    backend.emitBytes(bytes);
    backend.emitBytes([0x99, 0x82]);
    await _drain(controller);
    expect(_output(controller), 'old\n🙂');
  });

  test(
    'resubscribing retains history when new output shares a short prefix',
    () async {
      final backend = _TerminalBackend();
      final controller = await _controller(backend);
      backend.emitText('prompt old\n');
      await _drain(controller);
      backend.closeStream('one');
      await _drain(controller);
      await controller.refreshTerminals();
      backend.emit('!invalid!');
      backend.emitText('prompt ');
      backend.emitText('new\nprompt old\n');
      await _drain(controller);
      expect(_output(controller), 'prompt old\nprompt new\nprompt old\n');
    },
  );

  test(
    'resubscribing preserves a split rune when the stream continues',
    () async {
      final backend = _TerminalBackend();
      final controller = await _controller(backend);
      backend.emitBytes([...utf8.encode('before '), 0xf0, 0x9f]);
      await _drain(controller);
      backend.closeStream('one');
      await _drain(controller);
      controller.selectTerminal('one');
      backend.emitBytes([0x99, 0x82]);
      await _drain(controller);
      expect(_output(controller), 'before 🙂');
    },
  );

  test(
    'a second stream closure publishes an unconfirmed replay prefix',
    () async {
      final backend = _TerminalBackend();
      final controller = await _controller(backend);
      backend.emitText('original output\n');
      await _drain(controller);
      backend.closeStream('one');
      await _drain(controller);
      controller.selectTerminal('one');
      backend.emitText('original');
      backend.closeStream('one');
      await _drain(controller);
      expect(_output(controller), 'original output\noriginal');
    },
  );

  for (final replace in ['close and reuse', 'switch context']) {
    test('pending output is discarded on $replace with the same ID', () async {
      final backend = _TerminalBackend();
      final controller = await _controller(backend);
      backend.emitBytes([...utf8.encode('old '), 0xf0, 0x9f]);
      await _drain(controller);
      if (replace == 'close and reuse') {
        await controller.closeTerminal('one');
        backend.terminalIds.add('one');
        await controller.refreshTerminals();
      } else {
        await controller.selectRemoteHost('replacement');
      }
      backend.emitText('new');
      await _drain(controller);
      expect(_output(controller), 'new');
    });
  }

  test('a completed retry recovers an interrupted replay', () async {
    final backend = _TerminalBackend();
    final controller = await _controller(backend);
    backend.emitText('first line\n');
    await _drain(controller);

    backend.closeStream('one');
    await _drain(controller);
    controller.selectTerminal('one');
    backend.emitText('first');
    await _drain(controller);
    expect(_output(controller), 'first line\nfirst');

    backend.closeStream('one');
    await _drain(controller);
    controller.selectTerminal('one');
    backend.emitText('first line\nnew');
    await _drain(controller);
    expect(_output(controller), 'first line\nnew');
    expect(backend.subscriptions.where((id) => id == 'term_one'), hasLength(3));
  });

  test('a mismatch keeps output from all interrupted subscriptions', () async {
    final backend = _TerminalBackend();
    final controller = await _controller(backend);
    const history = 'first line\n';
    backend.emitText(history);
    await _drain(controller);

    var provisional = history;
    for (final prefix in ['first', 'fi']) {
      backend.closeStream('one');
      await _drain(controller);
      controller.selectTerminal('one');
      backend.emitText(prefix);
      await _drain(controller);
      provisional += prefix;
      expect(_output(controller), provisional);
    }

    backend.closeStream('one');
    await _drain(controller);
    controller.selectTerminal('one');
    backend.emitText('fir');
    backend.emitText('e\n');
    await _drain(controller);
    final continued = '${provisional}fire\n';
    expect(_output(controller), continued);

    backend.closeStream('one');
    await _drain(controller);
    controller.selectTerminal('one');
    backend.emitText('${continued}done');
    await _drain(controller);
    expect(_output(controller), '${continued}done');
  });

  test('interrupted replays keep the byte limit and the UTF-8 tail', () async {
    final backend = _TerminalBackend();
    final controller = await _controller(backend);
    final history = '€' * 100000;
    final bytes = [0xef, 0xbb, 0xbf, ...utf8.encode(history), 0xf0, 0x9f, 0x99];
    backend.emitBytes(bytes);
    await _drain(controller);
    expect(_output(controller) == history, isTrue);

    for (var attempt = 0; attempt < 2; attempt++) {
      backend.closeStream('one');
      await _drain(controller);
      controller.selectTerminal('one');
      backend.emitBytes(bytes.sublist(0, 6));
      await _drain(controller);
      expect(_output(controller).length, lessThanOrEqualTo(100000));
      expect(_output(controller).endsWith('€'), isTrue);
    }

    backend.closeStream('one');
    await _drain(controller);
    controller.selectTerminal('one');
    backend.emitBytes(bytes.sublist(0, 6));
    backend.emitBytes(bytes.sublist(6));
    await _drain(controller);
    expect(_output(controller).length, 100000);
    expect(_output(controller) == history, isTrue);

    backend.emitBytes([0x82]);
    await _drain(controller);
    expect(_output(controller) == '${'€' * 79998}🙂', isTrue);
  });
}
