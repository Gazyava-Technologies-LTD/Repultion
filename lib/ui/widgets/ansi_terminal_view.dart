import 'dart:math' as math;

import 'package:flutter/rendering.dart' show ScrollDirection, SelectedContent;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/strings.dart';
import '../../core/models/terminal_output.dart';
import '../theme.dart' show kCodeFontFamily;

bool isCodeInputFocusExit(KeyEvent event) {
  final keyboard = HardwareKeyboard.instance;
  return event.logicalKey == LogicalKeyboardKey.tab &&
      keyboard.isControlPressed &&
      keyboard.isShiftPressed &&
      !keyboard.isAltPressed &&
      !keyboard.isMetaPressed;
}

/// Encodes one key press for the PTY. Clipboard and focus stay in the widget.
String? terminalBytesForKey(
  KeyEvent event, {
  required bool ctrl,
  required bool alt,
  required bool shift,
}) {
  if (event is! KeyDownEvent && event is! KeyRepeatEvent) return null;
  final key = event.logicalKey;
  final character = event.character;
  final printable =
      character != null &&
          character.isNotEmpty &&
          character.codeUnitAt(0) >= 0x20
      ? character
      : null;

  // AltGr can appear as Control + Alt. Keep the composed character intact.
  if (ctrl && alt) return printable;

  if (ctrl) {
    if (shift) return null;
    final code = key.keyId;
    if (code >= LogicalKeyboardKey.keyA.keyId &&
        code <= LogicalKeyboardKey.keyZ.keyId) {
      return String.fromCharCode(code & 0x1f);
    }
    return switch (key) {
      LogicalKeyboardKey.bracketLeft => '\x1b',
      LogicalKeyboardKey.space => '\x00',
      LogicalKeyboardKey.arrowUp => '\x1b[1;5A',
      LogicalKeyboardKey.arrowDown => '\x1b[1;5B',
      LogicalKeyboardKey.arrowRight => '\x1b[1;5C',
      LogicalKeyboardKey.arrowLeft => '\x1b[1;5D',
      _ => null,
    };
  }

  final code = key.keyId;
  final altCharacter = alt && code >= 0x20 && code <= 0x10ffff
      ? String.fromCharCode(code)
      : null;
  final bytes = switch (key) {
    LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter => '\r',
    LogicalKeyboardKey.backspace => '\x7f',
    LogicalKeyboardKey.tab => shift ? '\x1b[Z' : '\t',
    LogicalKeyboardKey.escape => '\x1b',
    LogicalKeyboardKey.arrowUp => '\x1b[A',
    LogicalKeyboardKey.arrowDown => '\x1b[B',
    LogicalKeyboardKey.arrowRight => '\x1b[C',
    LogicalKeyboardKey.arrowLeft => '\x1b[D',
    LogicalKeyboardKey.home => '\x1b[H',
    LogicalKeyboardKey.end => '\x1b[F',
    LogicalKeyboardKey.insert => '\x1b[2~',
    LogicalKeyboardKey.delete => '\x1b[3~',
    LogicalKeyboardKey.pageUp => '\x1b[5~',
    LogicalKeyboardKey.pageDown => '\x1b[6~',
    LogicalKeyboardKey.f1 => '\x1bOP',
    LogicalKeyboardKey.f2 => '\x1bOQ',
    LogicalKeyboardKey.f3 => '\x1bOR',
    LogicalKeyboardKey.f4 => '\x1bOS',
    LogicalKeyboardKey.f5 => '\x1b[15~',
    LogicalKeyboardKey.f6 => '\x1b[17~',
    LogicalKeyboardKey.f7 => '\x1b[18~',
    LogicalKeyboardKey.f8 => '\x1b[19~',
    LogicalKeyboardKey.f9 => '\x1b[20~',
    LogicalKeyboardKey.f10 => '\x1b[21~',
    LogicalKeyboardKey.f11 => '\x1b[23~',
    LogicalKeyboardKey.f12 => '\x1b[24~',
    _ => printable ?? (shift ? altCharacter?.toUpperCase() : altCharacter),
  };
  return alt && bytes != null ? '\x1b$bytes' : bytes;
}

/// Interactive ANSI PTY surface with 16-color, 256-color and truecolor SGR,
/// VT100 carriage-return overwrite, clear-screen handling and keyboard input.
class AnsiTerminalView extends StatefulWidget {
  const AnsiTerminalView({
    super.key,
    required this.output,
    this.onSendInput,
    this.fontSize = 12.0,
    this.scrollController,
  });

  final String output;
  final ValueChanged<String>? onSendInput;
  final double fontSize;
  final ScrollController? scrollController;

  @override
  State<AnsiTerminalView> createState() => _AnsiTerminalViewState();

  @visibleForTesting
  static int debugParsedCodeUnits(State<AnsiTerminalView> state) =>
      (state as _AnsiTerminalViewState)._parsedCodeUnits;
}

class _AnsiTerminalViewState extends State<AnsiTerminalView> {
  final FocusNode _focusNode = FocusNode();
  final _ownedScrollController = ScrollController();
  ScrollController get _scrollCtrl =>
      widget.scrollController ?? _ownedScrollController;
  (TextStyle, bool, Color)? _parserStyle;
  (TextStyle, TextScaler, TextDirection)? _metricsKey;
  double _lineHeight = 0;
  double _charWidth = 0;
  _AnsiLineBuffer? _buffer;
  String _parsedOutput = '';
  int _parsedCodeUnits = 0;
  bool _scrollScheduled = false;
  int _scrollRevision = 0;
  bool _focused = false;
  int _focusRevision = 0;
  String? _selectedText;

  void _ensureLineMetrics(
    TextStyle baseStyle,
    TextScaler scaler,
    TextDirection direction,
  ) {
    final key = (baseStyle, scaler, direction);
    if (_metricsKey == key) return;
    const sample = 'MMMMMMMMMM';
    final painter = TextPainter(
      text: TextSpan(text: sample, style: baseStyle),
      textDirection: direction,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    _lineHeight = painter.height;
    _charWidth = painter.width / sample.length;
    painter.dispose();
    _metricsKey = key;
  }

  @override
  void initState() {
    super.initState();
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
      if (!_scrollCtrl.hasClients ||
          !_scrollCtrl.position.hasContentDimensions ||
          _scrollCtrl.position.extentAfter <= widget.fontSize * 2) {
        _scrollToEnd();
      }
    }
  }

  void _scrollToEnd() {
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    final revision = _scrollRevision;
    final controller = _scrollCtrl;
    void jump(int remaining) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            revision != _scrollRevision ||
            !identical(controller, _scrollCtrl) ||
            !controller.hasClients) {
          _scrollScheduled = false;
          return;
        }
        final position = controller.position;
        // A variable-height list can refine its estimated extent after a jump.
        if (remaining > 0 && position.extentAfter > 0.5) {
          controller.jumpTo(position.maxScrollExtent);
          jump(remaining - 1);
          WidgetsBinding.instance.ensureVisualUpdate();
        } else {
          _scrollScheduled = false;
        }
      });
    }

    jump(4);
  }

  @override
  void deactivate() {
    _focusRevision++;
    super.deactivate();
  }

  @override
  void dispose() {
    _focusNode.dispose();
    _ownedScrollController.dispose();
    super.dispose();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final sendInput = widget.onSendInput;
    if (sendInput == null ||
        (event is! KeyDownEvent && event is! KeyRepeatEvent)) {
      return KeyEventResult.ignored;
    }
    if (isCodeInputFocusExit(event)) {
      if (event is KeyDownEvent) {
        final scope = _focusNode.enclosingScope;
        if (scope != null) {
          for (var i = 0; i < 32; i++) {
            final before = FocusManager.instance.primaryFocus;
            if (!scope.nextFocus()) break;
            final primary = FocusManager.instance.primaryFocus;
            if (primary == null ||
                primary == before ||
                (primary != _focusNode &&
                    !primary.ancestors.contains(_focusNode))) {
              break;
            }
          }
        }
      }
      return KeyEventResult.handled;
    }
    final keyboard = HardwareKeyboard.instance;
    final ctrl = keyboard.isControlPressed;
    final alt = keyboard.isAltPressed;
    final altGraph = keyboard.isLogicalKeyPressed(LogicalKeyboardKey.altGraph);
    final shift = keyboard.isShiftPressed;
    final key = event.logicalKey;

    if (ctrl && !alt && !altGraph && !keyboard.isMetaPressed) {
      if (key == LogicalKeyboardKey.keyV) {
        _paste();
        return KeyEventResult.handled;
      }
      if (shift &&
          key == LogicalKeyboardKey.keyC &&
          (_selectedText?.isNotEmpty ?? false)) {
        if (event is KeyDownEvent) _copySelection();
        return KeyEventResult.handled;
      }
    }

    final bytes = terminalBytesForKey(
      event,
      ctrl: ctrl || altGraph,
      alt: alt || altGraph,
      shift: shift,
    );
    if (bytes == null) return KeyEventResult.ignored;
    sendInput(bytes);
    return KeyEventResult.handled;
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
    sendInput?.call(text.replaceAll('\r\n', '\r').replaceAll('\n', '\r'));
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

    final parserStyle = (baseStyle, isDark, background);
    final existing = _buffer;
    if (existing == null || _parserStyle != parserStyle) {
      _parserStyle = parserStyle;
      _buffer = _AnsiLineBuffer(baseStyle, isDark, background);
      _parsedOutput = '';
    } else if (widget.output != _parsedOutput &&
        !widget.output.startsWith(_parsedOutput)) {
      final overlap = _findTrimmedSuffixOverlap(_parsedOutput, widget.output);
      if (overlap != null) {
        final appended = widget.output.substring(overlap);
        if (appended.isNotEmpty) {
          existing.append(appended);
          _parsedCodeUnits += appended.length;
        }
        _parsedOutput = widget.output;
      } else {
        _buffer = _AnsiLineBuffer(baseStyle, isDark, background);
        _parsedOutput = '';
      }
    }
    final buffer = _buffer!;
    if (widget.output != _parsedOutput) {
      final appended = widget.output.substring(_parsedOutput.length);
      buffer.append(appended);
      _parsedCodeUnits += appended.length;
      _parsedOutput = widget.output;
    }
    final tail = buffer.tail;
    final lineCount = buffer.lines.length + 1;
    final interactive = widget.onSendInput != null;
    final pad = interactive ? 12.0 : 8.0;
    final hintStyle = baseStyle.copyWith(
      color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
    );
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    _ensureLineMetrics(baseStyle, scaler, direction);
    final output = NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification is UserScrollNotification &&
            notification.direction != ScrollDirection.idle) {
          _scrollRevision++;
        }
        return false;
      },
      child: SelectionArea(
        onSelectionChanged: (content) => _selectedText = content?.plainText,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final maxWidth = constraints.maxWidth - pad * 2;
            final showingEmptyHint =
                buffer.lines.isEmpty && tail.isEmpty && interactive;
            final canUseFixedExtent =
                !showingEmptyHint &&
                !buffer.hasNonAscii &&
                _lineHeight > 0 &&
                _charWidth > 0 &&
                maxWidth.isFinite &&
                maxWidth > 0 &&
                buffer.maxVisibleCells * _charWidth * 1.15 <= maxWidth;
            return ListView.builder(
              controller: _scrollCtrl,
              padding: EdgeInsets.all(pad),
              itemCount: lineCount,
              itemExtent: canUseFixedExtent ? _lineHeight : null,
              itemBuilder: (context, index) {
                final spans = index < buffer.lines.length
                    ? buffer.lines[index].spans
                    : tail;
                if (buffer.lines.isEmpty && spans.isEmpty && interactive) {
                  return Text(
                    context.tr('Type directly. Ctrl+Shift+Tab moves focus out.'),
                    style: hintStyle,
                  );
                }
                if (!interactive && lineCount == 1) {
                  return SelectableText.rich(
                    TextSpan(children: spans),
                    style: baseStyle,
                  );
                }
                final row = Text.rich(
                  TextSpan(children: spans, text: spans.isEmpty ? '\u200b' : null),
                  style: baseStyle,
                );
                return index < buffer.lines.length
                    ? _TerminalSelectableLine(empty: spans.isEmpty, child: row)
                    : row;
              },
            );
          },
        ),
      ),
    );
    if (!interactive) return ColoredBox(color: background, child: output);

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
              Positioned.fill(child: output),
              if (_focused)
                Positioned(
                  right: 8,
                  top: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      context.tr('TTY ACTIVE · Ctrl+Shift+Tab to leave'),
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

class _TerminalSelectableLine extends StatefulWidget {
  const _TerminalSelectableLine({required this.empty, required this.child});

  final bool empty;
  final Widget child;

  @override
  State<_TerminalSelectableLine> createState() =>
      _TerminalSelectableLineState();
}

class _TerminalSelectableLineState extends State<_TerminalSelectableLine> {
  final _delegate = _TerminalLineSelectionDelegate();

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _delegate.empty = widget.empty;
    return SelectionContainer(delegate: _delegate, child: widget.child);
  }
}

class _TerminalLineSelectionDelegate extends StaticSelectionContainerDelegate {
  bool empty = false;

  @override
  SelectedContent? getSelectedContent() {
    final content = super.getSelectedContent();
    if (content == null) return null;
    final text = empty ? '' : content.plainText;
    // Scrollable concatenates selections from separate paragraphs verbatim.
    return SelectedContent(
      plainText: getSelection()?.endOffset == contentLength ? '$text\n' : text,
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

/// Parses ANSI text for callers that need a single sequence of styled spans.
/// Pass [maxColumn] as `null` when displaying static tool output that must not
/// silently truncate lines wider than the default live-terminal limit (4096).
class _IndexedLineBuffer<T> {
  final _items = <T>[];
  int _head = 0;

  int get length => _items.length - _head;
  bool get isEmpty => _head >= _items.length;
  bool get isNotEmpty => _head < _items.length;

  T operator [](int index) {
    final i = _head + index;
    if (index < 0 || i >= _items.length) {
      throw RangeError.index(index, this, 'index', null, length);
    }
    return _items[i];
  }

  void addLast(T value) => _items.add(value);

  T removeFirst() {
    if (isEmpty) throw StateError('No element');
    final value = _items[_head++];
    if (_head >= _items.length) {
      _items.clear();
      _head = 0;
    } else if (_head >= 1024 && _head * 2 >= _items.length) {
      _items.removeRange(0, _head);
      _head = 0;
    }
    return value;
  }

  void clear() {
    _items.clear();
    _head = 0;
  }
}

bool _regionsEqual(String a, int aStart, String b, int bStart, int length) {
  for (var i = length - 1; i >= 0; i--) {
    if (a.codeUnitAt(aStart + i) != b.codeUnitAt(bStart + i)) return false;
  }
  return true;
}

int? _findTrimmedSuffixOverlap(String previous, String next) {
  const minOverlap = 256;
  const anchorLen = 128;
  final prevLen = previous.length;
  final nextLen = next.length;
  if (prevLen < minOverlap || nextLen < minOverlap) return null;
  final anchor = next.substring(0, anchorLen);
  var searchFrom = math.max(1, prevLen - nextLen);
  for (var attempts = 0; attempts < 16; attempts++) {
    final drop = previous.indexOf(anchor, searchFrom);
    if (drop < 0) return null;
    final overlap = prevLen - drop;
    if (overlap < minOverlap) return null;
    if (overlap <= nextLen && _regionsEqual(previous, drop, next, 0, overlap)) {
      return overlap;
    }
    searchFrom = drop + 1;
  }
  return null;
}

List<TextSpan> parseAnsiToTextSpans(
  String raw, {
  bool liveTerminal = false,
  required TextStyle baseStyle,
  required bool isDark,
  Color? terminalBackground,
  int? maxColumn = _AnsiLineBuffer._maxColumn,
}) {
  final background =
      terminalBackground ?? (isDark ? const Color(0xFF0E1116) : Colors.white);
  final buffer = _AnsiLineBuffer(
    baseStyle,
    isDark,
    background,
    maxColumn: maxColumn,
  )..append(raw);
  if (!liveTerminal && buffer.progressUpdate && buffer.column > 0) {
    buffer.eraseLine(0);
  }
  return [
    for (var i = 0; i < buffer.lines.length; i++) ...[
      ...buffer.lines[i].spans,
      TextSpan(text: '\n', style: buffer.lines[i].breakStyle),
    ],
    ...buffer.tail,
  ];
}

class _AnsiLineBuffer {
  _AnsiLineBuffer(
    this.baseStyle,
    bool isDark,
    this.background, {
    this.maxColumn = _maxColumn,
  }) : standard = isDark ? _kAnsiStandardDark : _kAnsiStandardLight,
       bright = isDark ? _kAnsiBrightDark : _kAnsiBrightLight;

  static const _maxColumn = 4096;
  static const _maxPaddingCells = 256;
  static const _maxLinePaddingCells = 4096;
  static const _maxHistoryLines = 16384;
  // Reserve space for the active line so writes need no history bookkeeping.
  static const _maxHistoryCells = 256 * 1024 - _maxColumn;

  final TextStyle baseStyle;
  final Color background;
  final int? maxColumn;
  final List<Color> standard;
  final List<Color> bright;
  final lines =
      _IndexedLineBuffer<({List<TextSpan> spans, TextStyle breakStyle, int cells})>();
  final _line = <({int rune, TextStyle style})>[];
  int _historyCells = 0;
  int _maxHistoryLineCells = 0;
  bool hasNonAscii = false;
  int get maxVisibleCells => math.max(_maxHistoryLineCells, _line.length);
  int _linePaddingCells = 0;
  List<TextSpan>? _tail;
  TextStyle? _style;
  String _pendingEscape = '';
  int? _pendingOscBytes;
  int column = 0;
  bool progressUpdate = false;
  Color? fg;
  Color? bg;
  bool bold = false;
  bool dim = false;
  bool italic = false;
  TextDecorationStyle? underline;
  Color? underlineColor;
  bool inverse = false;

  TextStyle get _currentStyle => _style ??= currentStyle();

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
      decoration: underline == null
          ? TextDecoration.none
          : TextDecoration.underline,
      decorationStyle: underline,
      decorationColor: underlineColor,
    );
  }

  List<TextSpan> get tail => _tail ??= _buildLine();

  List<TextSpan> _buildLine() {
    final spans = <TextSpan>[];
    TextStyle? style;
    final chunk = StringBuffer();
    for (final cell in _line) {
      if (cell.style != style) {
        if (chunk.isNotEmpty) {
          spans.add(TextSpan(text: chunk.toString(), style: style));
          chunk.clear();
        }
        style = cell.style;
      }
      chunk.writeCharCode(cell.rune);
    }
    if (chunk.isNotEmpty) {
      spans.add(TextSpan(text: chunk.toString(), style: style));
    }
    return spans;
  }

  void _writeText(String text) {
    final style = _currentStyle;
    final blank = (rune: 0x20, style: style);
    final colLimit = maxColumn;
    for (final rune in text.runes) {
      switch (rune) {
        case 0x0d: // Carriage return
          progressUpdate = _line.isNotEmpty;
          column = 0;
        case 0x0a: // Line feed
          final cells = _line.length + 1; // Include the line break.
          while (lines.isNotEmpty &&
              (lines.length >= _maxHistoryLines ||
                  _historyCells + cells > _maxHistoryCells)) {
            _historyCells -= lines.removeFirst().cells;
          }
          if (_historyCells < 0) _historyCells = 0;
          if (_line.length > _maxHistoryLineCells) {
            _maxHistoryLineCells = _line.length;
          }
          lines.addLast((spans: tail, breakStyle: style, cells: cells));
          _historyCells += cells;
          _line.clear();
          _linePaddingCells = 0;
          _tail = null;
          progressUpdate = false;
          column = 0;
        case 0x08: // Backspace
          if (column > 0) column--;
        default:
          if ((rune < 0x20 && rune != 0x09) ||
              (colLimit != null && column >= colLimit)) {
            continue;
          }
          if (rune == 0x09 || rune >= 0x80) hasNonAscii = true;
          // Limit the work that one cursor jump (or repeated jumps when
          // maxColumn is null) can cause on the active line.
          final maxPad = colLimit == null
              ? math.min(
                  _maxPaddingCells,
                  math.max(0, _maxLinePaddingCells - _linePaddingCells),
                )
              : _maxPaddingCells;
          column = math.min(column, _line.length + maxPad);
          while (_line.length < column) {
            _line.add(blank);
            _linePaddingCells++;
          }
          final cell = (rune: rune, style: style);
          if (column == _line.length) {
            _line.add(cell);
          } else {
            _line[column] = cell;
          }
          _tail = null;
          column++;
      }
    }
  }

  void eraseLine(int mode) {
    switch (mode) {
      case 0:
        if (column < _line.length) _line.length = column;
      case 1:
        _eraseCells(0, column + 1);
      case 2:
        _line.clear();
    }
    _tail = null;
  }

  void _eraseCells(int start, int end) {
    final blank = (rune: 0x20, style: _currentStyle);
    for (var i = start; i < end && i < _line.length; i++) {
      _line[i] = blank;
    }
    _tail = null;
  }

  void _clearHistory() {
    lines.clear();
    _historyCells = 0;
    _maxHistoryLineCells = 0;
    hasNonAscii = false;
  }

  void append(String appended) {
    final raw = _pendingEscape + appended;
    _pendingEscape = '';
    var offset = 0;
    while (offset < raw.length) {
      final escape = _pendingOscBytes == null
          ? raw.indexOf('\x1b', offset)
          : offset;
      if (escape < 0) {
        _writeText(raw.substring(offset));
        return;
      }
      if (escape > offset) _writeText(raw.substring(offset, escape));
      final sequence = scanTerminalEscape(
        raw,
        escape,
        oscBytes: _pendingOscBytes,
      );
      _pendingOscBytes = sequence.oscBytes;
      if (sequence.incomplete) {
        _pendingEscape = raw.substring(
          _pendingOscBytes == null ? escape : sequence.end,
        );
        return;
      }
      if (sequence.command case final String command) {
        _control(command, sequence.params);
      }
      offset = sequence.end;
    }
  }

  void _control(String command, String paramsRaw) {
    if (paramsRaw.isNotEmpty && '<=>?'.contains(paramsRaw[0])) return;
    final param = int.tryParse(paramsRaw) ?? 0;
    final distance = math.max(1, param);
    final colLimit = maxColumn;
    switch (command) {
      case 'C':
      case 'a':
        if (colLimit == null) {
          final maxJump = math.min(
            _maxPaddingCells,
            math.max(0, _maxLinePaddingCells - _linePaddingCells),
          );
          final maxColumnPos = _line.length + maxJump;
          if (column < maxColumnPos) {
            column += math.min(distance, maxColumnPos - column);
          }
        } else if (column < colLimit) {
          column = math.min(
            colLimit - 1,
            column + math.min(distance, colLimit),
          );
        }
      case 'D':
        column = math.max(0, column - distance);
      case 'G':
      case '`':
        if (colLimit == null) {
          final maxJump = math.min(
            _maxPaddingCells,
            math.max(0, _maxLinePaddingCells - _linePaddingCells),
          );
          column = math.min(distance - 1, _line.length + maxJump);
        } else {
          column = math.min(colLimit - 1, distance - 1);
        }
      case 'K':
        eraseLine(param);
      case 'X':
        _eraseCells(column, column + math.min(distance, _line.length));
      case 'J':
        switch (param) {
          case 0:
            eraseLine(0);
          case 1:
            _clearHistory();
            eraseLine(1);
          case 2:
            _clearHistory();
            _line.clear();
            _linePaddingCells = 0;
            _tail = null;
            progressUpdate = false;
            column = 0;
          case 3:
            _clearHistory();
        }
      case 'm':
        _applySgr(paramsRaw);
    }
  }

  void _applySgr(String paramsRaw) {
    _style = null;
    final params = paramsRaw.split(';');
    for (var i = 0; i < params.length; i++) {
      final param = params[i];
      if (param.contains(':')) {
        _applySgrSubparams(param.split(':'));
        continue;
      }
      final c = param.isEmpty ? 0 : int.tryParse(param);
      if (c == null) continue;
      if (c == 0) {
        fg = null;
        bg = null;
        bold = false;
        dim = false;
        italic = false;
        underline = null;
        underlineColor = null;
        inverse = false;
      } else if (c == 1) {
        bold = true;
      } else if (c == 2) {
        dim = true;
      } else if (c == 3) {
        italic = true;
      } else if (c == 4) {
        underline = TextDecorationStyle.solid;
      } else if (c == 7) {
        inverse = true;
      } else if (c == 22) {
        bold = false;
        dim = false;
      } else if (c == 23) {
        italic = false;
      } else if (c == 24) {
        underline = null;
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
      } else if (c == 59) {
        underlineColor = null;
      } else if (c >= 90 && c <= 97) {
        fg = bright[c - 90];
      } else if (c >= 100 && c <= 107) {
        bg = bright[c - 100].withValues(alpha: 0.35);
      } else if ((c == 38 || c == 48 || c == 58) && i + 1 < params.length) {
        final count = switch (int.tryParse(params[i + 1])) {
          2 => 4,
          5 => 2,
          _ => 0,
        };
        if (count > 0 && i + count < params.length) {
          _applySgrColor(c, params.sublist(i + 1, i + count + 1));
          i += count;
        }
      }
    }
  }

  void _applySgrSubparams(List<String> params) {
    switch (params.first) {
      case '4':
        if (params.length != 2) return;
        underline = switch (params[1]) {
          '0' => null,
          '1' => TextDecorationStyle.solid,
          '2' => TextDecorationStyle.double,
          '3' => TextDecorationStyle.wavy,
          '4' => TextDecorationStyle.dotted,
          '5' => TextDecorationStyle.dashed,
          _ => underline,
        };
      case '38':
      case '48':
      case '58':
        // The colon form can include an empty or default RGB color space.
        if (params.length == 6 &&
            int.tryParse(params[1]) == 2 &&
            (params[2].isEmpty || int.tryParse(params[2]) == 0)) {
          params.removeAt(2);
        }
        _applySgrColor(int.parse(params.first), params.sublist(1));
    }
  }

  void _applySgrColor(int code, List<String> params) {
    final mode = int.tryParse(params.first);
    Color color;
    if (params.length == 2 && mode == 5) {
      final index = _colorComponent(params[1]);
      if (index == null) return;
      color = _ansi256Color(index, standard, bright);
    } else if (params.length == 4 && mode == 2) {
      final r = _colorComponent(params[1]);
      final g = _colorComponent(params[2]);
      final b = _colorComponent(params[3]);
      if (r == null || g == null || b == null) return;
      color = Color.fromARGB(255, r, g, b);
    } else {
      return;
    }
    switch (code) {
      case 38:
        fg = color;
      case 48:
        bg = color.withValues(alpha: 0.35);
      case 58:
        underlineColor = color;
    }
  }

  int? _colorComponent(String value) =>
      value.isEmpty ? 0 : int.tryParse(value)?.clamp(0, 255);
}
