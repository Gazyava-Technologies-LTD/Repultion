import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

List<TextSpan> _spans(String raw) => parseAnsiToTextSpans(
  raw,
  baseStyle: const TextStyle(color: Colors.white),
  isDark: true,
);

TextStyle _style(String raw) => _spans(raw).single.style!;
String _visibleText(String raw) => _spans(raw).map((span) => span.text).join();

void main() {
  test('private CSI with final m is ignored', () {
    for (final prefix in '<=>?'.split('')) {
      expect(_style('\x1b[${prefix}4;2mtext').color?.a, 1.0, reason: prefix);
    }
    expect(_visibleText('abc\x1b[?2Jtext'), 'abctext');
  });

  test('colon truecolor keeps bold', () {
    final style = _style('\x1b[1m\x1b[38:2::255:0:0mred');
    expect(style.color, const Color(0xFFFF0000));
    expect(style.fontWeight, FontWeight.w700);
  });

  test('numeric SGR color modes accept leading zeroes', () {
    for (final ansi in [
      '\x1b[38;02;255;0;0m',
      '\x1b[38;05;196m',
      '\x1b[38:02::255:0:0m',
      '\x1b[38:05:196m',
    ]) {
      expect(
        _style('${ansi}text').color,
        const Color(0xFFFF0000),
        reason: ansi,
      );
    }
  });

  test('colon colors work with other SGR parameters and underline styles', () {
    final style = _style('\x1b[48:2:0:2:3:4;4:3;58:5:196;3mtext');
    expect(
      style.backgroundColor,
      const Color(0xFF020304).withValues(alpha: 0.35),
    );
    expect(style.decoration, TextDecoration.underline);
    expect(style.decorationStyle, TextDecorationStyle.wavy);
    expect(style.decorationColor, const Color(0xFFFF0000));
    expect(style.fontStyle, FontStyle.italic);
    final reset = _style('\x1b[4:3;58:2::1:2:3;4:0;59mtext');
    expect(reset.decoration, TextDecoration.none);
    expect(reset.decorationColor, isNull);
  });

  test('malformed colon parameters do not erase existing styles', () {
    final style = _style('\x1b[1m\x1b[38:2::255;4:8;58:5mtext');
    expect(style.fontWeight, FontWeight.w700);
    expect(style.decoration, TextDecoration.none);
    expect(style.color, Colors.white);
  });

  test('unterminated OSC stops at next ESC and output stays visible', () {
    const raw = 'a\x1b]0;title\r\n\x1b[32mvisible line';
    expect(_visibleText(raw), 'avisible line');
    expect(_spans(raw).last.style!.color, const Color(0xFF4ADE80));
  });

  test('OSC terminates on BEL, ST, CAN or SUB', () {
    for (final end in ['\x07', '\x1b\\', '\x18', '\x1a']) {
      expect(_visibleText('a\x1b]0;title${end}visible'), 'avisible');
    }
  });

  test('OSC releases output after the 8 KiB limit', () {
    expect(_visibleText('a\x1b]${'я' * 4096}visible'), 'avisible');
  });

  testWidgets('ANSI controls survive when split across widget updates', (
    tester,
  ) async {
    Future<void> update(String output) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AnsiTerminalView(output: output)),
      ),
    );
    TextSpan rendered() =>
        tester.widget<SelectableText>(find.byType(SelectableText)).textSpan!;
    await update('a\x1b');
    expect(rendered().toPlainText(), 'a');
    await update('a\x1b]0;title\x1b');
    expect(rendered().toPlainText(), 'a');
    await update('a\x1b]0;title\x1b\\\x1b[3');
    expect(rendered().toPlainText(), 'a');
    await update('a\x1b]0;title\x1b\\\x1b[32mgreen');
    expect(rendered().toPlainText(), 'agreen');
    expect(
      rendered().children!.last.style!.color,
      isNot(rendered().children!.first.style!.color),
    );
  });

  testWidgets('an ESC at the end of one OSC chunk can start CSI in the next', (
    tester,
  ) async {
    Future<void> update(String output) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AnsiTerminalView(output: output)),
      ),
    );
    await update('a\x1b]title\x1b');
    await update('a\x1b]title\x1b[32mvisible');
    final text = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(text.textSpan!.toPlainText(), 'avisible');
  });

  testWidgets('the OSC limit applies across widget updates', (tester) async {
    Future<void> update(String output) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AnsiTerminalView(output: output)),
      ),
    );
    String rendered() => tester
        .widget<SelectableText>(find.byType(SelectableText))
        .textSpan!
        .toPlainText();
    final prefix = 'a\x1b]${'я' * 2048}';
    await update(prefix);
    expect(rendered(), 'a');
    await update('$prefix${'я' * 2048}visible');
    expect(rendered(), 'avisible');
  });

  test('ConPTY startup padding and resize repaint do not add blank lines or duplicates', () {
    final conptyStartup =
        '\x1b[?25l\x1b[2J\x1b[m\x1b[H${'\r\n' * 23}\x1b[H'
        'PowerShell 7.7.1\r\nPS D:\\Repo> \x1b[?25h';
    expect(_visibleText(conptyStartup), 'PowerShell 7.7.1\nPS D:\\Repo> ');

    final withRepaint =
        '$conptyStartup\x1b[?25l\x1b[1;1HPowerShell 7.7.1\x1b[K'
        '\x1b[2;1HPS D:\\Repo> echo hi\x1b[K\x1b[?25h';
    expect(
      _visibleText(withRepaint),
      'PowerShell 7.7.1\nPS D:\\Repo> echo hi',
    );
  });

  test('main-screen vertical cursor movement and erase below cursor work', () {
    const raw = 'line1\nline2\nline3\x1b[1A\rUPDATED\x1b[K\x1b[0J';
    expect(_visibleText(raw), 'line1\nUPDATED');
  });
}
