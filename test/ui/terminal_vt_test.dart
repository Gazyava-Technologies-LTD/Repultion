import 'package:agy_client/core/models/terminal_output.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

String _render(String raw) => parseAnsiToTextSpans(
  raw,
  liveTerminal: true,
  baseStyle: const TextStyle(),
  isDark: true,
).map((span) => span.text).join();

Future<void> _pumpTerminal(
  WidgetTester tester,
  String output,
  List<String> sent, {
  Listenable? searchRequests,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 600,
          height: 400,
          child: AnsiTerminalView(
            output: output,
            onSendInput: sent.add,
            searchRequests: searchRequests,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

List<String> _visibleLines(WidgetTester tester) => tester
    .widgetList<RichText>(
      find.descendant(
        of: find.byType(AnsiTerminalView),
        matching: find.byType(RichText),
      ),
    )
    .map((t) => t.text.toPlainText().replaceAll('\u200b', '').trimRight())
    .toList();

void main() {
  group('escape scanner', () {
    test('charset designation is consumed instead of printed', () {
      expect(_render('a\x1b(Bb\x1b)0c'), 'abc');
      final esc = scanTerminalEscape('\x1b(', 0);
      expect(esc.incomplete, isTrue);
    });

    test('two-byte escapes report a command', () {
      final esc = scanTerminalEscape('\x1bMrest', 0);
      expect(esc.command, '\x1bM');
      expect(esc.end, 2);
    });

    test('DCS strings are not printed', () {
      expect(_render('a\x1bPq#0;2;0;0;0\x1b\\b'), 'ab');
    });
  });

  group('main screen controls', () {
    test('save/restore cursor via ESC 7 / ESC 8', () {
      expect(_render('abc\x1b7XYZ\x1b8Q'), 'abcQYZ');
    });

    test('reverse index moves up a row', () {
      expect(_render('one\ntwo\x1bM\rX'), 'Xne\ntwo');
    });

    test('scroll up (CSI S) pushes rows into history', () {
      expect(_render('a\nb\x1b[1S'), 'a\nb\n');
    });
  });

  group('alt screen', () {
    testWidgets('scroll region keeps rows outside the region fixed', (
      tester,
    ) async {
      final sent = <String>[];
      // Enter alt screen, write a header, limit scrolling to rows 2..4 and
      // overflow the region with line feeds.
      const raw =
          '\x1b[?1049hHEAD\x1b[2;4r\x1b[2;1Hl1\nl2\nl3\nl4\x1b[10;1HFOOT';
      await _pumpTerminal(tester, raw, sent);
      final lines = _visibleLines(tester);
      expect(lines.first, 'HEAD');
      expect(lines.sublist(1, 4), ['l2', 'l3', 'l4']);
      expect(lines.contains('FOOT'), isTrue);
    });

    testWidgets('reverse index at region top scrolls region down', (
      tester,
    ) async {
      final sent = <String>[];
      const raw = '\x1b[?1049hA\r\nB\r\nC\x1b[1;3r\x1b[1;1H\x1bMtop';
      await _pumpTerminal(tester, raw, sent);
      final lines = _visibleLines(tester);
      expect(lines.sublist(0, 3), ['top', 'A', 'B']);
    });
  });

  testWidgets('application cursor keys switch arrows to SS3', (tester) async {
    final sent = <String>[];
    await _pumpTerminal(tester, '\x1b[?1h', sent);
    await tester.tap(find.byType(AnsiTerminalView));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    expect(sent, ['\x1bOA', '\x1bOD']);
  });

  testWidgets('bracketed paste wraps clipboard text', (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': 'a\nb'};
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final sent = <String>[];
    await _pumpTerminal(tester, '\x1b[?2004h', sent);
    await tester.tap(find.byType(AnsiTerminalView));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(sent, ['\x1b[200~a\rb\x1b[201~']);
  });

  testWidgets('find bar counts and steps through matches', (tester) async {
    final sent = <String>[];
    final requests = ValueNotifier(0);
    addTearDown(requests.dispose);
    await _pumpTerminal(
      tester,
      'alpha\nbeta\nalpha again\n',
      sent,
      searchRequests: requests,
    );
    requests.value++;
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('terminal_search_field'));
    expect(field, findsOneWidget);
    await tester.enterText(field, 'ALPHA');
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(find.byTooltip('Next match'));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    await tester.enterText(field, 'zzz');
    await tester.pumpAndSettle();
    expect(find.text('No results'), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(field, findsNothing);
    expect(sent, isEmpty);
  });
}
