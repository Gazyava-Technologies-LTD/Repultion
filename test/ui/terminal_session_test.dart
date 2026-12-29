import 'dart:async';
import 'dart:convert';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _TerminalBackend extends FakeNativeBackend {
  _TerminalBackend() : super(nativeLoaded: false);

  final starts = <String>[];
  final stops = <String>[];
  final events = <CoreEvent>[];

  void emit(String type, Map<String, dynamic> body) {
    events.add(CoreEvent(type: type, raw: body));
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'StreamTerminalOutput') starts.add(streamId);
  }

  @override
  void stopStream(String streamId) => stops.add(streamId);

  @override
  List<CoreEvent> pollEvents() {
    final pending = <CoreEvent>[...super.pollEvents(), ...events];
    events.clear();
    return pending;
  }
}

class _TerminalController extends HermeticTestController {
  _TerminalController(this.terminalBackend) : super(backend: terminalBackend);

  final _TerminalBackend terminalBackend;
  final inputs = <(String, String)>[];
  List<Map<String, dynamic>> remote = [
    {'terminalId': 'one', 'title': 'First'},
    {'terminalId': 'two', 'title': 'Second'},
    {'terminalId': 'three', 'title': 'Third'},
  ];
  Completer<Map<String, dynamic>>? nextList;
  bool rejectClose = false;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    switch (method) {
      case 'ListTerminals':
        final pending = nextList;
        nextList = null;
        return pending == null ? {'terminals': remote} : await pending.future;
      case 'SendTerminalInput':
        if (body['input'] is String) {
          inputs.add((
            body['terminalId'] as String,
            utf8.decode(base64Decode(body['input'] as String)),
          ));
        }
      case 'CloseTerminal':
        if (rejectClose) throw StateError('Close rejected');
        remote.removeWhere((item) => item['terminalId'] == body['terminalId']);
    }
    return {};
  }
}

Future<void> _pumpTerminal(
  WidgetTester tester,
  AgyController controller,
) async {
  var open = true;
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => open
              ? ListenableBuilder(
                  listenable: controller,
                  builder: (context, child) => InspectorPanel(
                    controller: controller,
                    activeTab: InspectorTab.terminal,
                    onTabChanged: (_) {},
                    onClose: () => setState(() => open = false),
                  ),
                )
              : TextButton(
                  onPressed: () => setState(() => open = true),
                  child: const Text('Reopen terminal'),
                ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

final _terminal = find.byType(AnsiTerminalView);
final _command = find.byType(TextField);

void main() {
  testWidgets('terminal list preserves output and reconciles closed sessions', (
    tester,
  ) async {
    final backend = _TerminalBackend();
    final controller = _TerminalController(backend);
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.startServer();
    await pumpUntilRunning(tester, controller);
    await controller.refreshTerminals();
    controller.selectTerminal('two');
    controller.selectTerminal('unknown');
    expect(controller.activeTerminalId, 'two');
    expect(backend.starts, ['term_one', 'term_two', 'term_three']);

    backend.emit('streamMessage', {
      'streamId': 'term_two',
      'payload': {
        'output': base64Encode(utf8.encode('output')),
        'title': 'Shell',
      },
    });
    await tester.pump(const Duration(seconds: 1));
    controller.remote = [
      {'terminalId': 'two', 'title': 'Updated', 'cwd': '/tmp'},
      {'terminalId': 'three'},
    ];
    await controller.refreshTerminals();
    expect(controller.activeTerminalId, 'two');
    expect(controller.activeTerminal?.title, 'Updated');
    expect(controller.activeTerminal?.cwd, '/tmp');
    expect(controller.activeTerminal?.output, 'output');
    expect(backend.starts, ['term_one', 'term_two', 'term_three']);
    expect(backend.stops, ['term_one']);

    controller.remote.removeAt(0);
    backend.emit('streamClosed', {'streamId': 'term_two'});
    await tester.pump(const Duration(seconds: 1));
    expect(controller.activeTerminalId, 'three');
    expect(controller.terminals.map((terminal) => terminal.terminalId), [
      'three',
    ]);
    await controller.sendTerminalInput('two', 'stale');
    expect(controller.inputs, isEmpty);
    controller.dispose();
  });

  test('stop, restart, and stale terminal list responses', () async {
    final backend = _TerminalBackend();
    final controller = _TerminalController(backend)..startServer();
    addTearDown(controller.dispose);
    await pumpUntil(() => controller.serverStatus.isRunning);
    await controller.refreshTerminals();
    controller.setTerminalDraft('one', 'old server draft');
    final oldList = Completer<Map<String, dynamic>>();
    controller.nextList = oldList;
    final pending = controller.refreshTerminals();
    controller.stopServer();
    expect(controller.terminals, isEmpty);
    expect(controller.activeTerminalId, isNull);
    expect(backend.stops, ['term_one', 'term_two', 'term_three']);
    controller.startServer();
    await pumpUntil(() => controller.serverStatus.isRunning);
    controller.remote = [];
    await controller.refreshTerminals();
    oldList.complete({
      'terminals': [
        {'terminalId': 'one'},
      ],
    });
    await pending;
    expect(controller.terminals, isEmpty);
    expect(controller.terminalDraft('one'), isEmpty);
  });

  test(
    'a rejected close preserves the terminal and its output subscription',
    () async {
      final backend = _TerminalBackend();
      final controller = _TerminalController(backend)..startServer();
      addTearDown(controller.dispose);
      await pumpUntil(() => controller.serverStatus.isRunning);
      await controller.refreshTerminals();
      controller.rejectClose = true;
      await controller.closeTerminal('one');
      expect(controller.activeTerminalId, 'one');
      expect(backend.stops, isEmpty);
      controller.rejectClose = false;
      await controller.closeTerminal('one');
      expect(controller.activeTerminalId, 'two');
      expect(backend.stops, ['term_one']);
    },
  );

  testWidgets(
    'split terminal selection, direct input, and Ctrl+C target distinct sessions',
    (tester) async {
      final controller = _TerminalController(_TerminalBackend())..startServer();
      addTearDown(controller.dispose);
      await pumpUntilRunning(tester, controller);
      await _pumpTerminal(tester, controller);
      await _tap(tester, find.byTooltip('Split terminals'));
      await _tap(tester, find.text('Second'));
      await _tap(tester, _terminal.first);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _tap(tester, _terminal.last);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _tap(tester, find.text('Third'));
      await _tap(tester, find.byTooltip('Send Ctrl+C'));
      await _tap(tester, _terminal.last);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      expect(controller.inputs, [
        ('two', '\x1b[A'),
        ('one', '\x1b[A'),
        ('three', '\x03'),
        ('one', '\x1b[A'),
      ]);
    },
  );

  testWidgets(
    'terminal draft follows its session across selection and panel close',
    (tester) async {
      final controller = _TerminalController(_TerminalBackend())..startServer();
      addTearDown(controller.dispose);
      await pumpUntilRunning(tester, controller);
      await _pumpTerminal(tester, controller);
      await tester.enterText(_command, 'first command');
      await _tap(tester, find.text('Second'));
      expect(tester.widget<TextField>(_command).controller!.text, isEmpty);
      await tester.enterText(_command, 'second command');
      await _tap(tester, find.byTooltip('Run command'));
      expect(controller.inputs, [('two', 'second command\r')]);
      await _tap(tester, find.text('First'));
      await _tap(tester, find.byTooltip('Close panel'));
      await _tap(tester, find.text('Reopen terminal'));
      expect(
        tester.widget<TextField>(_command).controller!.text,
        'first command',
      );
      await _tap(tester, find.byTooltip('Run command'));
      final sent = [('two', 'second command\r'), ('one', 'first command\r')];
      expect(controller.inputs, sent);
      expect(
        controller.inputs.map((entry) => entry.$2),
        everyElement(isNot(contains('\n'))),
      );
      await _tap(tester, find.byTooltip('Run command'));
      expect(controller.inputs, sent);
    },
  );

  for (final change in [
    'same session',
    'different session',
    'closed pane',
    'focus loss',
  ]) {
    testWidgets('clipboard response after $change', (tester) async {
      final controller = _TerminalController(_TerminalBackend())..startServer();
      addTearDown(controller.dispose);
      await pumpUntilRunning(tester, controller);
      await _pumpTerminal(tester, controller);
      final clipboard = Completer<Object?>();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        return call.method == 'Clipboard.getData'
            ? await clipboard.future
            : null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await _tap(tester, _terminal);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      switch (change) {
        case 'different session':
          await _tap(tester, find.text('Second'));
        case 'closed pane':
          await _tap(tester, find.byTooltip('Close panel'));
        case 'focus loss':
          await _tap(tester, _command);
          await _tap(tester, _terminal);
      }
      clipboard.complete({'text': 'first\r\nsecond\nthird\r'});
      await tester.pumpAndSettle();
      expect(
        controller.inputs,
        change == 'same session'
            ? [('one', 'first\rsecond\rthird\r')]
            : isEmpty,
      );
    });
  }

  test(
    'ANSI carriage return, line erase, and display erase preserve styles',
    () {
      List<TextSpan> parse(String text) => parseAnsiToTextSpans(
        text,
        baseStyle: const TextStyle(),
        isDark: true,
      );
      String rendered(String text) =>
          parse(text).map((span) => span.text).join();

      final live = parseAnsiToTextSpans(
        'abc\rXY',
        liveTerminal: true,
        baseStyle: const TextStyle(),
        isDark: true,
      );
      expect(live.map((span) => span.text).join(), 'XYc');
      expect(rendered('abcdef\rXY'), 'XY');
      final overwritten = parse('\x1b[31mabc\r\x1b[32mXY\n');
      expect(overwritten.map((span) => span.text).join(), 'XYc\n');
      expect(overwritten[0].style!.color, const Color(0xFF4ADE80));
      expect(overwritten[1].style!.color, const Color(0xFFF87171));
      expect(rendered('abcdef\rXY\x1b[K\r\n'), 'XY\n');
      expect(rendered('abcdef\r\x1b[2KXY'), 'XY');
      expect(rendered('old\r\nold\x1b[2Jnew'), 'new');
      expect(
        parse('\x1b[31mold\x1b[2Jnew').single.style!.color,
        const Color(0xFFF87171),
      );
    },
  );

  testWidgets(
    'AltGr (ControlLeft + AltRight) types characters without sending Ctrl bytes',
    (tester) async {
      final controller = _TerminalController(_TerminalBackend())..startServer();
      addTearDown(controller.dispose);
      await pumpUntilRunning(tester, controller);
      await _pumpTerminal(tester, controller);
      await _tap(tester, _terminal);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altRight);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2, character: '@');
      await tester.sendKeyEvent(LogicalKeyboardKey.digit7, character: '{');
      await tester.sendKeyEvent(LogicalKeyboardKey.digit8, character: '[');
      await tester.sendKeyEvent(LogicalKeyboardKey.digit0, character: '}');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC, character: 'ć');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC, character: '');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD, character: '');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyL, character: '');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ, character: '');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      expect(controller.inputs, [
        ('one', '@'),
        ('one', '{'),
        ('one', '['),
        ('one', '}'),
        ('one', 'ć'),
      ]);
      expect(
        controller.inputs.any((entry) => entry.$2 == '\x03'),
        isFalse,
      );
    },
  );

  testWidgets(
    'Ctrl+Shift+C copies selection without sending SIGINT while bare Ctrl+C sends SIGINT',
    (tester) async {
      final backend = _TerminalBackend();
      final controller = _TerminalController(backend);
      addTearDown(controller.dispose);
      final copied = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          final args = call.arguments as Map<Object?, Object?>?;
          final text = args?['text'] as String?;
          if (text != null) copied.add(text);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      await controller.initialize();
      controller.startServer();
      await pumpUntilRunning(tester, controller);
      await controller.refreshTerminals();
      await _pumpTerminal(tester, controller);
      backend.emit('streamMessage', {
        'streamId': 'term_one',
        'payload': {'output': base64Encode(utf8.encode('hello world'))},
      });
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('hello world'), findsOneWidget);

      await _tap(tester, _terminal);

      // Without selection, Ctrl+Shift+C and other shifted Ctrl chords emit nothing.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(controller.inputs, isEmpty);
      expect(copied, isEmpty);

      // With selection, Ctrl+Shift+C copies the selected text without SIGINT.
      final terminalText = find.descendant(
        of: find.descendant(of: _terminal, matching: find.byType(SelectionArea)),
        matching: find.byType(Text),
      );
      expect(terminalText, findsOneWidget);
      Actions.invoke(
        tester.element(terminalText),
        const SelectAllTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(controller.inputs, isEmpty);
      expect(copied, ['hello world']);

      // Bare Ctrl+C still sends SIGINT (\x03).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(controller.inputs, [('one', '\x03')]);

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );
}
