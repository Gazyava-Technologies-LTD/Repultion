import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

String _render(String raw) => parseAnsiToTextSpans(
  raw,
  liveTerminal: true,
  baseStyle: const TextStyle(),
  isDark: true,
).map((span) => span.text).join();

void main() {
  test('large cursor jumps have bounded padding and scrollback', () {
    const jump = '\x1b[100000G';
    const row = '${jump}X\n';
    final padding = ' ' * 256;
    expect(_render('${jump}X'), '${padding}X');

    final raw = '${jump}A\n${row * 1200}\x1b[100000CZ';
    final rendered = _render(raw);
    final lines = rendered.split('\n');
    expect(lines.first, '${padding}X');
    expect(lines.last, '${padding}Z');
    expect(lines.every((line) => line.length == 257), isTrue);
    expect(rendered.length, lessThanOrEqualTo(256 * 1024));
    expect(_render('$raw\x1b[2J$raw'), rendered);
  });

  test('long printable lines and empty scrollback are capped', () {
    expect(_render('${'x' * 5000}\bY'), '${'x' * 4095}Y');
    expect(_render('old${'\n' * 18000}tail'), '${'\n' * 16384}tail');
  });

  test('normal scrollback survives with its line break styles', () {
    final raw = '${'x' * 79}\n' * 1200;
    expect(_render(raw), raw);

    final spans = parseAnsiToTextSpans(
      '${'\n' * 16384}\x1b[31mred\n\x1b[32mgreen\n',
      baseStyle: const TextStyle(),
      isDark: true,
    );
    expect(spans[spans.length - 3].style!.color, const Color(0xFFF87171));
    expect(spans.last.text, '\n');
    expect(spans.last.style!.color, const Color(0xFF4ADE80));
  });

  test('cursor moves, progress rewrites, and erases preserve columns', () {
    expect(_render('A\x1b[5CB\x1b[10GC\bD'), 'A     B  D');
    expect(_render('A\x1b[240GB'), 'A${' ' * 238}B');
    expect(_render('progress 100%\r50%\x1b[K'), '50%');
    expect(_render('abcde\x1b[2G\x1b[2X'), 'a  de');
    expect(_render('abcde\x1b[2G\x1b[1K'), '  cde');
    expect(_render('old\nprogress\x1b[2Jnew\b!'), 'ne!');
    expect(_render('\x1b[100000G\x1b[2KX\rY\x1b[K'), 'Y');
  });
}
