import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../theme.dart' show kCodeFontFamily;

bool isCodeInputFocusExit(KeyEvent event) {
  final keyboard = HardwareKeyboard.instance;
  return event.logicalKey == LogicalKeyboardKey.tab &&
      keyboard.isControlPressed &&
      keyboard.isShiftPressed &&
      !keyboard.isAltPressed &&
      !keyboard.isMetaPressed;
}

/// Native interactive ANSI PTY terminal surface (zero WebView):
/// - Full SGR ANSI color & style parser (16-color, bright, 256-color, 24-bit RGB,
///   bold, dim, italic, underline, inverse, reset).
/// - VT100 carriage-return (`\r`) line overwrite & clear-screen (`\x1b[2J`) handling.
/// - Direct keyboard forwarding: printable text, Enter, Backspace, Tab completion,
///   Arrow keys (`\x1b[A/B/C/D`), Home/End/Esc, `Ctrl+C` (`\x03`), `Ctrl+D` (`\x04`),
///   `Ctrl+L` (`\x0c`), `Ctrl+Z` (`\x1a`), and `Ctrl+V` clipboard paste.
class AnsiTerminalView extends StatefulWidget {
  const AnsiTerminalView({
    super.key,
    required this.output,
    required this.onSendInput,
    this.fontSize = 12.0,
    this.scrollController,
  });

  final String output;
  final ValueChanged<String> onSendInput;
  final double fontSize;
  final ScrollController? scrollController;

  @override
  State<AnsiTerminalView> createState() => _AnsiTerminalViewState();
}

class _AnsiTerminalViewState extends State<AnsiTerminalView> {
  final FocusNode _focusNode = FocusNode();
  late final ScrollController _scrollCtrl;
  bool _ownsScrollCtrl = false;
  bool _focused = false;
  int _focusRevision = 0;
  String? _selectedText;

  @override
  void initState() {
    super.initState();
    if (widget.scrollController != null) {
      _scrollCtrl = widget.scrollController!;
    } else {
      _scrollCtrl = ScrollController();
      _ownsScrollCtrl = true;
    }
    _focusNode.addListener(() {
      if (mounted && _focused != _focusNode.hasFocus) {
        _focusRevision++;
        setState(() => _focused = _focusNode.hasFocus);
      }
    });
    if (widget.output.isNotEmpty) _scrollToEnd();
  }

  @override
  void didUpdateWidget(covariant AnsiTerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.output != oldWidget.output) {
      _selectedText = null;
      _scrollToEnd();
    }
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollCtrl.hasClients) {
        _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
      }
    });
  }

  @override
  void deactivate() {
    _focusRevision++;
    super.deactivate();
  }

  @override
  void dispose() {
    _focusNode.dispose();
    if (_ownsScrollCtrl) {
      _scrollCtrl.dispose();
    }
    super.dispose();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (isCodeInputFocusExit(event)) {
      if (event is KeyDownEvent) {
        final scope = _focusNode.enclosingScope;
        if (scope != null) {
          final currentDescendants = _focusNode.descendants.toSet();
          for (var i = 0; i < 8; i++) {
            if (!scope.nextFocus()) break;
            final primary = FocusManager.instance.primaryFocus;
            if (primary == null ||
                (primary != _focusNode &&
                    !currentDescendants.contains(primary))) {
              break;
            }
          }
        }
      }
      return KeyEventResult.handled;
    }
    final keyboard = HardwareKeyboard.instance;
    final ctrl = keyboard.isControlPressed;
    final alt =
        keyboard.isAltPressed ||
        keyboard.isLogicalKeyPressed(LogicalKeyboardKey.altGraph);
    final shift = keyboard.isShiftPressed;
    final key = event.logicalKey;

    // Windows AltGr reports Control + Alt simultaneously; bypass the Ctrl
    // control-byte branch so AltGr characters (@, {, [, }, etc.) fall through.
    if (ctrl && !alt) {
      if (shift) {
        if (key == LogicalKeyboardKey.keyC &&
            (_selectedText?.isNotEmpty ?? false)) {
          if (event is KeyDownEvent) _copySelection();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      if (key == LogicalKeyboardKey.keyC) {
        widget.onSendInput('\x03');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyD) {
        widget.onSendInput('\x04');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyL) {
        widget.onSendInput('\x0c');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyZ) {
        widget.onSendInput('\x1a');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyV) {
        _paste();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (!ctrl) {
      if (key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.numpadEnter) {
        widget.onSendInput('\r');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.backspace) {
        widget.onSendInput('\x7f');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.tab) {
        widget.onSendInput('\t');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.escape) {
        widget.onSendInput('\x1b');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp) {
        widget.onSendInput('\x1b[A');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowDown) {
        widget.onSendInput('\x1b[B');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowRight) {
        widget.onSendInput('\x1b[C');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowLeft) {
        widget.onSendInput('\x1b[D');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.home) {
        widget.onSendInput('\x1b[H');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.end) {
        widget.onSendInput('\x1b[F');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.delete) {
        widget.onSendInput('\x1b[3~');
        return KeyEventResult.handled;
      }
    }

    final ch = event.character;
    if (ch != null && ch.isNotEmpty && ch.codeUnitAt(0) >= 0x20) {
      widget.onSendInput(ch);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _copySelection() async {
    final text = _selectedText;
    if (text == null || text.isEmpty) return;
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }

  Future<void> _paste() async {
    final revision = _focusRevision;
    final sendInput = widget.onSendInput;
    String? text;
    try {
      text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
    if (!mounted || !_focusNode.hasFocus || revision != _focusRevision) return;
    if (text == null || text.isEmpty) return;
    sendInput(text.replaceAll('\r\n', '\r').replaceAll('\n', '\r'));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final background = isDark
        ? const Color(0xFF0E1116)
        : scheme.surfaceContainerLowest;
    final defaultFg = isDark ? const Color(0xFFE2E8F0) : scheme.onSurface;
    final baseStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: 1.4,
      color: defaultFg,
    );

    final spans = parseAnsiToTextSpans(
      widget.output,
      liveTerminal: true,
      baseStyle: baseStyle,
      isDark: isDark,
      terminalBackground: background,
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _focusNode.requestFocus(),
      child: Focus(
        focusNode: _focusNode,
        onKeyEvent: _handleKeyEvent,
        child: Container(
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: _focused
                  ? scheme.primary.withValues(alpha: 0.65)
                  : scheme.outlineVariant.withValues(alpha: 0.25),
            ),
          ),
          child: Stack(
            children: [
              Positioned.fill(
                child: SingleChildScrollView(
                  controller: _scrollCtrl,
                  padding: const EdgeInsets.all(12),
                  child: SelectionArea(
                    onSelectionChanged: (content) =>
                        _selectedText = content?.plainText,
                    child: Text.rich(
                      TextSpan(
                        style: baseStyle,
                        children: spans.isEmpty
                            ? [
                                TextSpan(
                                  text: 'Type directly. Ctrl+Shift+Tab moves focus out.',
                                  style: baseStyle.copyWith(
                                    color: scheme.onSurfaceVariant.withValues(
                                      alpha: 0.6,
                                    ),
                                  ),
                                ),
                              ]
                            : spans,
                      ),
                    ),
                  ),
                ),
              ),
              if (_focused)
                Positioned(
                  right: 8,
                  top: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      'TTY ACTIVE · Ctrl+Shift+Tab to leave',
                      style: TextStyle(
                        fontFamily: kCodeFontFamily,
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

const List<Color> _kAnsiStandardDark = [
  Color(0xFF7C8CA3), // 0 black
  Color(0xFFF87171), // 1 red
  Color(0xFF4ADE80), // 2 green
  Color(0xFFFACC15), // 3 yellow
  Color(0xFF60A5FA), // 4 blue
  Color(0xFFC084FC), // 5 magenta
  Color(0xFF22D3EE), // 6 cyan
  Color(0xFFE2E8F0), // 7 white
];

const List<Color> _kAnsiBrightDark = [
  Color(0xFFA0AEC0), // 8 bright black
  Color(0xFFFCA5A5), // 9 bright red
  Color(0xFF86EFAC), // 10 bright green
  Color(0xFFFDE047), // 11 bright yellow
  Color(0xFF93C5FD), // 12 bright blue
  Color(0xFFD8B4FE), // 13 bright magenta
  Color(0xFF67E8F9), // 14 bright cyan
  Color(0xFFFFFFFF), // 15 bright white
];

const List<Color> _kAnsiStandardLight = [
  Color(0xFF1E293B),
  Color(0xFF9C1C1C),
  Color(0xFF176437),
  Color(0xFF765600),
  Color(0xFF164D9B),
  Color(0xFF68258A),
  Color(0xFF006272),
  Color(0xFF485466),
];

const List<Color> _kAnsiBrightLight = [
  Color(0xFF4B5563),
  Color(0xFFBA332B),
  Color(0xFF237442),
  Color(0xFF866100),
  Color(0xFF215EB3),
  Color(0xFF8138A4),
  Color(0xFF007284),
  Color(0xFF596579),
];

Color _ansi256Color(int n, List<Color> standard, List<Color> bright) {
  if (n < 8) return standard[n];
  if (n < 16) return bright[n - 8];
  if (n < 232) {
    final idx = n - 16;
    final r = (idx ~/ 36) * 51;
    final g = ((idx % 36) ~/ 6) * 51;
    final b = (idx % 6) * 51;
    return Color.fromARGB(255, r, g, b);
  }
  final gray = 8 + (n - 232) * 10;
  return Color.fromARGB(255, gray, gray, gray);
}

Color _readableAnsiForeground(Color foreground, Color background) {
  final backdrop = background.computeLuminance() + 0.05;
  bool readable(Color color) {
    final light = Color.alphaBlend(color, background).computeLuminance() + 0.05;
    return light >= backdrop * 4.5 || backdrop >= light * 4.5;
  }

  if (readable(foreground)) return foreground;
  final endpoint = backdrop >= 0.225 ? Colors.black : Colors.white;
  var low = 0.0;
  var high = 1.0;
  for (var i = 0; i < 6; i++) {
    final mix = (low + high) / 2;
    if (readable(Color.lerp(foreground, endpoint, mix)!)) {
      high = mix;
    } else {
      low = mix;
    }
  }
  return Color.lerp(foreground, endpoint, high)!;
}

final RegExp _kAnsiSeqRe = RegExp(
  r'\x1B\[([0-?]*[ -/]*)([@-~])|\x1B\][^\x07]*(?:\x07|\x1B\\)',
);

/// Parses ANSI SGR escape sequences and basic VT100 control sequences into
/// styled Flutter [TextSpan]s.
///
/// Live terminals retain cells to the right of the cursor until erased.
/// For a standalone progress log, the last unterminated update replaces
/// the previous status instead of exposing leftover text.
List<TextSpan> parseAnsiToTextSpans(
  String raw, {
  bool liveTerminal = false,
  required TextStyle baseStyle,
  required bool isDark,
  Color? terminalBackground,
}) {
  if (raw.isEmpty) return const [];

  final standard = isDark ? _kAnsiStandardDark : _kAnsiStandardLight;
  final bright = isDark ? _kAnsiBrightDark : _kAnsiBrightLight;
  final background =
      terminalBackground ?? (isDark ? const Color(0xFF0E1116) : Colors.white);
  Color? fg;
  Color? bg;
  var bold = false;
  var dim = false;
  var italic = false;
  var underline = false;
  var inverse = false;

  TextStyle currentStyle() {
    var effFg = fg ?? baseStyle.color;
    var effBg = bg;
    if (inverse) {
      final tmp = effFg;
      effFg = effBg ?? background;
      effBg = tmp;
    }
    if (dim && effFg != null) {
      effFg = effFg.withValues(alpha: 0.6);
    }
    if (effFg != null && (fg != null || bg != null || dim || inverse)) {
      final backdrop = effBg == null
          ? background
          : Color.alphaBlend(effBg, background);
      effFg = _readableAnsiForeground(effFg, backdrop);
    }
    return baseStyle.copyWith(
      color: effFg,
      backgroundColor: effBg,
      fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
      fontStyle: italic ? FontStyle.italic : FontStyle.normal,
      decoration: underline ? TextDecoration.underline : TextDecoration.none,
    );
  }

  final spans = <TextSpan>[];
  final line = <({int rune, TextStyle style})>[];
  var column = 0;
  var progressUpdate = false;

  void flushLine() {
    TextStyle? style;
    final chunk = StringBuffer();
    for (final cell in line) {
      if (cell.style != style) {
        if (chunk.isNotEmpty) {
          spans.add(TextSpan(text: chunk.toString(), style: style));
          chunk.clear();
        }
        style = cell.style;
      }
      chunk.writeCharCode(cell.rune);
    }
    if (chunk.isNotEmpty) spans.add(TextSpan(text: chunk.toString(), style: style));
    line.clear();
    progressUpdate = false;
    column = 0;
  }

  void writeText(String text) {
    final style = currentStyle();
    for (final rune in text.runes) {
      switch (rune) {
        case 0x0d: // Carriage return
          progressUpdate = line.isNotEmpty;
          column = 0;
        case 0x0a: // Line feed
          line.add((rune: rune, style: style));
          flushLine();
        case 0x08: // Backspace
          if (column > 0) column--;
        default:
          if (rune < 0x20 && rune != 0x09) continue;
          while (line.length < column) {
            line.add((rune: 0x20, style: style));
          }
          final cell = (rune: rune, style: style);
          if (column == line.length) {
            line.add(cell);
          } else {
            line[column] = cell;
          }
          column++;
      }
    }
  }

  void eraseLine(int mode) {
    if (mode == 0 && column < line.length) {
      line.length = column;
    } else if (mode == 1) {
      final style = currentStyle();
      for (var i = 0; i <= column && i < line.length; i++) {
        line[i] = (rune: 0x20, style: style);
      }
    } else if (mode == 2) {
      line.clear();
    }
  }

  var cursor = 0;
  for (final m in _kAnsiSeqRe.allMatches(raw)) {
    if (m.start > cursor) writeText(raw.substring(cursor, m.start));
    cursor = m.end;
    final cmd = m.group(2);
    final paramsRaw = m.group(1) ?? '';
    if (cmd == 'K') {
      eraseLine(int.tryParse(paramsRaw) ?? 0);
    } else if (cmd == 'J') {
      switch (int.tryParse(paramsRaw) ?? 0) {
        case 0:
          eraseLine(0);
        case 1:
          spans.clear();
          eraseLine(1);
        case 2:
          spans.clear();
          line.clear();
          progressUpdate = false;
          column = 0;
        case 3:
          spans.clear();
      }
    }
    if (cmd != 'm') continue;
    final codes = paramsRaw.isEmpty
        ? const [0]
        : paramsRaw.split(';').map((s) => int.tryParse(s) ?? 0).toList();
    for (var i = 0; i < codes.length; i++) {
      final c = codes[i];
      if (c == 0) {
        fg = null;
        bg = null;
        bold = false;
        dim = false;
        italic = false;
        underline = false;
        inverse = false;
      } else if (c == 1) {
        bold = true;
      } else if (c == 2) {
        dim = true;
      } else if (c == 3) {
        italic = true;
      } else if (c == 4) {
        underline = true;
      } else if (c == 7) {
        inverse = true;
      } else if (c == 22) {
        bold = false;
        dim = false;
      } else if (c == 23) {
        italic = false;
      } else if (c == 24) {
        underline = false;
      } else if (c == 27) {
        inverse = false;
      } else if (c >= 30 && c <= 37) {
        fg = standard[c - 30];
      } else if (c == 39) {
        fg = null;
      } else if (c >= 40 && c <= 47) {
        bg = standard[c - 40].withValues(alpha: 0.35);
      } else if (c == 49) {
        bg = null;
      } else if (c >= 90 && c <= 97) {
        fg = bright[c - 90];
      } else if (c >= 100 && c <= 107) {
        bg = bright[c - 100].withValues(alpha: 0.35);
      } else if (c == 38 || c == 48) {
        final isFg = c == 38;
        if (i + 2 < codes.length && codes[i + 1] == 5) {
          final col = _ansi256Color(
            codes[i + 2].clamp(0, 255),
            standard,
            bright,
          );
          if (isFg) {
            fg = col;
          } else {
            bg = col.withValues(alpha: 0.35);
          }
          i += 2;
        } else if (i + 4 < codes.length && codes[i + 1] == 2) {
          final col = Color.fromARGB(
            255,
            codes[i + 2].clamp(0, 255),
            codes[i + 3].clamp(0, 255),
            codes[i + 4].clamp(0, 255),
          );
          if (isFg) {
            fg = col;
          } else {
            bg = col.withValues(alpha: 0.35);
          }
          i += 4;
        }
      }
    }
  }
  if (cursor < raw.length) writeText(raw.substring(cursor));
  if (!liveTerminal && progressUpdate && column > 0) eraseLine(0);
  flushLine();
  return spans;
}
