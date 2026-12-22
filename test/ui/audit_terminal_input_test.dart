import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../core/audit_terminal_order_test.dart'
    show TerminalInputBackend, TerminalInputController;

const _commandHint = 'Run command or click terminal above for direct TTY…';
const _paletteHint = 'Search chats, projects, files, or commands…';

Future<void> _chord(
  WidgetTester tester,
  LogicalKeyboardKey modifier,
  LogicalKeyboardKey key, {
  String? character,
}) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key, character: character);
  await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
}

Future<AgyController> _openTerminal(
  WidgetTester tester,
  TerminalInputBackend backend,
) async {
  final controller = TerminalInputController(backend);
  addTearDown(controller.dispose);
  await tester.runAsync(() async {
    await controller.initialize();
    await controller.refreshTerminals();
  });
  await tester.pumpWidget(
    MaterialApp(home: AgyAppShell(controller: controller)),
  );
  await tester.pumpAndSettle();
  await _chord(tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyJ);
  expect(find.byType(AnsiTerminalView), findsOneWidget);
  return controller;
}

void main() {
  test('terminalBytesForKey encodes terminal control and navigation keys', () {
    String? bytes(
      LogicalKeyboardKey key, {
      bool ctrl = false,
      bool shift = false,
      bool alt = false,
      String? character,
    }) => terminalBytesForKey(
      KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyA,
        logicalKey: key,
        timeStamp: Duration.zero,
        character: character,
      ),
      ctrl: ctrl,
      shift: shift,
      alt: alt,
    );

    for (final (key, sequence) in const [
      (LogicalKeyboardKey.keyA, '\x01'),
      (LogicalKeyboardKey.keyK, '\x0b'),
      (LogicalKeyboardKey.keyV, '\x16'),
      (LogicalKeyboardKey.keyZ, '\x1a'),
      (LogicalKeyboardKey.bracketLeft, '\x1b'),
      (LogicalKeyboardKey.space, '\x00'),
      (LogicalKeyboardKey.arrowUp, '\x1b[1;5A'),
      (LogicalKeyboardKey.arrowDown, '\x1b[1;5B'),
      (LogicalKeyboardKey.arrowRight, '\x1b[1;5C'),
      (LogicalKeyboardKey.arrowLeft, '\x1b[1;5D'),
    ]) {
      expect(bytes(key, ctrl: true), sequence, reason: key.keyLabel);
    }

    for (final (key, sequence) in const [
      (LogicalKeyboardKey.enter, '\r'),
      (LogicalKeyboardKey.numpadEnter, '\r'),
      (LogicalKeyboardKey.tab, '\t'),
      (LogicalKeyboardKey.pageUp, '\x1b[5~'),
      (LogicalKeyboardKey.pageDown, '\x1b[6~'),
      (LogicalKeyboardKey.insert, '\x1b[2~'),
      (LogicalKeyboardKey.f1, '\x1bOP'),
      (LogicalKeyboardKey.f2, '\x1bOQ'),
      (LogicalKeyboardKey.f3, '\x1bOR'),
      (LogicalKeyboardKey.f4, '\x1bOS'),
      (LogicalKeyboardKey.f5, '\x1b[15~'),
      (LogicalKeyboardKey.f6, '\x1b[17~'),
      (LogicalKeyboardKey.f7, '\x1b[18~'),
      (LogicalKeyboardKey.f8, '\x1b[19~'),
      (LogicalKeyboardKey.f9, '\x1b[20~'),
      (LogicalKeyboardKey.f10, '\x1b[21~'),
      (LogicalKeyboardKey.f11, '\x1b[23~'),
      (LogicalKeyboardKey.f12, '\x1b[24~'),
    ]) {
      expect(bytes(key), sequence, reason: key.keyLabel);
    }

    expect(bytes(LogicalKeyboardKey.tab, shift: true), '\x1b[Z');
    expect(bytes(LogicalKeyboardKey.tab, ctrl: true, shift: true), isNull);
    expect(bytes(LogicalKeyboardKey.keyB, alt: true), '\x1bb');
    expect(
      bytes(LogicalKeyboardKey.digit2, ctrl: true, alt: true, character: '@'),
      '@',
    );
  });

  testWidgets('command field sends only carriage return', (tester) async {
    final backend = TerminalInputBackend();
    await _openTerminal(tester, backend);
    await tester.enterText(find.widgetWithText(TextField, _commandHint), 'ls');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(backend.terminalInputs.single, 'ls\r');
  });

  testWidgets(
    'ctrl letters, shift-tab, paging and function keys map to terminal bytes',
    (tester) async {
      final sent = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AnsiTerminalView(output: '', onSendInput: sent.add),
          ),
        ),
      );
      await tester.tap(find.byType(AnsiTerminalView));
      await tester.pump();
      await _chord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyA,
      );
      await _chord(
        tester,
        LogicalKeyboardKey.shiftLeft,
        LogicalKeyboardKey.tab,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.f5);
      await _chord(
        tester,
        LogicalKeyboardKey.altLeft,
        LogicalKeyboardKey.keyB,
        character: 'b',
      );
      expect(sent, ['\x01', '\x1b[Z', '\x1b[5~', '\x1b[15~', '\x1bb']);
    },
  );

  testWidgets('ctrl+k in focused terminal does not open the command palette', (
    tester,
  ) async {
    final backend = TerminalInputBackend();
    await _openTerminal(tester, backend);
    await tester.tap(find.byType(AnsiTerminalView));
    await tester.pumpAndSettle();
    expect(find.textContaining('TTY ACTIVE'), findsOneWidget);
    await _chord(
      tester,
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.keyK,
    );
    expect(find.text(_paletteHint), findsNothing);
    expect(backend.terminalInputs, ['\x0b']);
  });

  testWidgets('ctrl+shift+v pastes into the focused terminal', (tester) async {
    final backend = TerminalInputBackend();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': 'one\r\ntwo\n'};
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await _openTerminal(tester, backend);
    await tester.tap(find.byType(AnsiTerminalView));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await _chord(tester, LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(backend.terminalInputs, ['one\rtwo\r']);
  });
}
