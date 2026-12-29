import 'dart:math' as math;

import 'package:flutter/gestures.dart'
    show GestureBinding, PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/rendering.dart' show ScrollDirection, SelectedContent;
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/strings.dart';
import '../../core/models/terminal.dart';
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
/// VT100 cursor positioning, alternate screen buffer, carriage-return
/// overwrite, clear-screen handling, PTY resize, and keyboard input.
class AnsiTerminalView extends StatefulWidget {
  const AnsiTerminalView({
    super.key,
    required this.output,
    this.initialModes,
    this.onSendInput,
    this.onResize,
    this.fontSize = 12.0,
    this.scrollController,
    this.searchRequests,
  });

  final String output;
  final TerminalPtyModes? initialModes;
  final ValueChanged<String>? onSendInput;
  final void Function(int cols, int rows)? onResize;
  final double fontSize;
  final ScrollController? scrollController;

  /// Each notification opens the in-terminal find bar.
  final Listenable? searchRequests;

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
  (int, int)? _lastReportedSize;
  _AnsiLineBuffer? _buffer;
  String _parsedOutput = '';
  int _parsedCodeUnits = 0;
  bool _scrollScheduled = false;
  int _scrollRevision = 0;
  bool _focused = false;
  int _focusRevision = 0;
  String? _selectedText;
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  bool _searchOpen = false;
  List<int> _matches = const [];
  int _matchCursor = 0;
  bool _pendingSearchScroll = false;
  (int, int) _barState = (0, 0);

  void _openSearch() {
    if (!mounted) return;
    setState(() {
      _searchOpen = true;
      _pendingSearchScroll = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_searchOpen) return;
      _searchFocus.requestFocus();
      _searchCtrl.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _searchCtrl.text.length,
      );
    });
  }

  void _closeSearch() {
    setState(() {
      _searchOpen = false;
      _matches = const [];
      _matchCursor = 0;
      _barState = (0, 0);
    });
    if (widget.onSendInput != null) _focusNode.requestFocus();
  }

  void _stepMatch(int delta) {
    if (_matches.isEmpty) return;
    setState(() {
      _matchCursor = (_matchCursor + delta) % _matches.length;
      _pendingSearchScroll = true;
    });
  }

  void _scrollToLine(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients || _lineHeight <= 0) return;
      final position = _scrollCtrl.position;
      _scrollRevision++;
      final target = index * _lineHeight - position.viewportDimension / 2;
      _scrollCtrl.jumpTo(
        target.clamp(position.minScrollExtent, position.maxScrollExtent),
      );
    });
  }

  List<int> _findMatches(_AnsiLineBuffer buffer, int lineCount) {
    final query = _searchCtrl.text.toLowerCase();
    if (query.isEmpty) return const [];
    return [
      for (var i = 0; i < lineCount; i++)
        if (buffer.plainLineText(i).toLowerCase().contains(query)) i,
    ];
  }

  /// Wraps a pasted block in bracketed-paste markers when the PTY app asked
  /// for them (`CSI ? 2004 h`) so editors and shells do not run each line.
  String _encodePaste(String text) {
    final normalized = text.replaceAll('\r\n', '\r').replaceAll('\n', '\r');
    if (_buffer?.bracketedPaste != true) return normalized;
    final safe = normalized.replaceAll('\x1b[201~', '');
    return '\x1b[200~$safe\x1b[201~';
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    final sendInput = widget.onSendInput;
    final buffer = _buffer;
    if (event is! PointerScrollEvent ||
        sendInput == null ||
        buffer == null ||
        !buffer.altScreenActive) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(event, (resolved) {
      final scroll = resolved as PointerScrollEvent;
      final dy = scroll.scrollDelta.dy;
      if (dy == 0) return;
      final up = dy < 0;
      if (buffer.mouseReporting) {
        final pad = 12.0;
        final col = _charWidth > 0
            ? ((scroll.localPosition.dx - pad) / _charWidth).floor() + 1
            : 1;
        final row = _lineHeight > 0
            ? ((scroll.localPosition.dy - pad) / _lineHeight).floor() + 1
            : 1;
        final c = col.clamp(1, 223);
        final r = row.clamp(1, 223);
        final button = up ? 64 : 65;
        sendInput(
          buffer.sgrMouse
              ? '\x1b[<$button;$c;${r}M'
              : '\x1b[M${String.fromCharCodes([32 + button, 32 + c, 32 + r])}',
        );
      } else {
        // Alternate-scroll: map the wheel to cursor keys like xterm does.
        final key = buffer.applicationCursorKeys
            ? (up ? '\x1bOA' : '\x1bOB')
            : (up ? '\x1b[A' : '\x1b[B');
        sendInput(key * 3);
      }
    });
  }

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
    widget.searchRequests?.addListener(_openSearch);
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
    if (!identical(widget.searchRequests, oldWidget.searchRequests)) {
      oldWidget.searchRequests?.removeListener(_openSearch);
      widget.searchRequests?.addListener(_openSearch);
    }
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
    widget.searchRequests?.removeListener(_openSearch);
    _searchCtrl.dispose();
    _searchFocus.dispose();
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
      if (shift && key == LogicalKeyboardKey.keyF) {
        if (event is KeyDownEvent) _openSearch();
        return KeyEventResult.handled;
      }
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

    final rawBytes = terminalBytesForKey(
      event,
      ctrl: ctrl || altGraph,
      alt: alt || altGraph,
      shift: shift,
    );
    if (rawBytes == null) return KeyEventResult.ignored;
    final bytes = _buffer?.applicationCursorKeys == true
        ? switch (rawBytes) {
            '\x1b[A' => '\x1bOA',
            '\x1b[B' => '\x1bOB',
            '\x1b[C' => '\x1bOC',
            '\x1b[D' => '\x1bOD',
            '\x1b[H' => '\x1bOH',
            '\x1b[F' => '\x1bOF',
            _ => rawBytes,
          }
        : rawBytes;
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
    sendInput?.call(_encodePaste(text));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final background = scheme.surfaceContainerLowest;
    final defaultFg = scheme.onSurface;
    final baseStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: 1.4,
      color: defaultFg,
    );

    final parserStyle = (baseStyle, isDark, background);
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
            final maxHeight = constraints.maxHeight - pad * 2;
            int? measuredCols;
            int? measuredRows;
            if (_charWidth > 0 &&
                _lineHeight > 0 &&
                maxWidth.isFinite &&
                maxWidth > 0 &&
                maxHeight.isFinite &&
                maxHeight > 0) {
              measuredCols = (maxWidth / _charWidth).floor().clamp(20, 500);
              measuredRows = (maxHeight / _lineHeight).floor().clamp(5, 200);
              final nextSize = (measuredCols, measuredRows);
              if (widget.onResize != null && _lastReportedSize != nextSize) {
                _lastReportedSize = nextSize;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted || _lastReportedSize != nextSize) return;
                  widget.onResize?.call(nextSize.$1, nextSize.$2);
                });
              }
            }
            final existing = _buffer;
            if (existing == null || _parserStyle != parserStyle) {
              _parserStyle = parserStyle;
              _buffer = _AnsiLineBuffer(
                baseStyle,
                isDark,
                background,
                screenRows: measuredRows ?? 24,
                initialModes: widget.initialModes,
              );
              _parsedOutput = '';
            } else {
              if (measuredRows != null) {
                existing.setScreenRows(measuredRows);
              }
              if (widget.output != _parsedOutput &&
                  !widget.output.startsWith(_parsedOutput)) {
                final overlap = _findTrimmedSuffixOverlap(
                  _parsedOutput,
                  widget.output,
                );
                if (overlap != null) {
                  final appended = widget.output.substring(overlap);
                  if (appended.isNotEmpty) {
                    existing.append(appended);
                    _parsedCodeUnits += appended.length;
                  }
                  _parsedOutput = widget.output;
                } else if (widget.output.isEmpty) {
                  existing.clearDisplayPreservingModes(
                    fallbackModes: widget.initialModes,
                  );
                  _parsedOutput = '';
                } else {
                  final preservedModes =
                      widget.initialModes ?? existing.snapshotModes();
                  _buffer = _AnsiLineBuffer(
                    baseStyle,
                    isDark,
                    background,
                    screenRows: measuredRows ?? existing.screenRows,
                    initialModes: preservedModes,
                  );
                  _parsedOutput = '';
                }
              }
            }
            final buffer = _buffer!;
            if (measuredRows != null) {
              buffer.setScreenRows(measuredRows);
            }
            if (widget.output != _parsedOutput) {
              final appended = widget.output.substring(_parsedOutput.length);
              buffer.append(appended);
              _parsedCodeUnits += appended.length;
              _parsedOutput = widget.output;
            }
            final useAltScreen = buffer.altScreenActive;
            final lineCount = useAltScreen
                ? buffer.altScreenLineCount
                : buffer.mainLineCount;
            final showCursor = interactive && _focused && buffer.cursorVisible;
            final showingEmptyHint =
                !useAltScreen && buffer.isMainEmpty && interactive;
            final canUseFixedExtent =
                !showingEmptyHint &&
                !useAltScreen &&
                !buffer.hasNonAscii &&
                _lineHeight > 0 &&
                _charWidth > 0 &&
                maxWidth.isFinite &&
                maxWidth > 0 &&
                buffer.maxVisibleCells * _charWidth * 1.15 <= maxWidth;
            final matches = _searchOpen
                ? _findMatches(buffer, lineCount)
                : const <int>[];
            _matches = matches;
            if (_matchCursor >= matches.length) _matchCursor = 0;
            final shown = (
              matches.length,
              matches.isEmpty ? 0 : _matchCursor + 1,
            );
            if (_searchOpen && shown != _barState) {
              // The bar is built before layout parses new output; refresh it
              // once the counts for this frame are known.
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && _barState != shown) {
                  setState(() => _barState = shown);
                }
              });
            }
            final matchSet = matches.toSet();
            final currentMatch =
                matches.isEmpty ? null : matches[_matchCursor];
            if (_pendingSearchScroll && currentMatch != null) {
              _pendingSearchScroll = false;
              _scrollToLine(currentMatch);
            }
            Widget itemContent(BuildContext context, int index) {
                Widget buildLine(
                  List<TextSpan> spans, {
                  required bool trailingCursor,
                  required bool selectableBreak,
                }) {
                  final textWidget = Text.rich(
                    TextSpan(
                      children: spans,
                      text: spans.isEmpty ? '\u200b' : null,
                    ),
                    style: baseStyle,
                  );
                  final Widget row = trailingCursor
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Flexible(child: textWidget),
                            SelectionContainer.disabled(
                              child: Container(
                                width: 7.5,
                                height: (baseStyle.fontSize ?? 12.0) * 1.15,
                                color: scheme.primary.withValues(alpha: 0.78),
                              ),
                            ),
                          ],
                        )
                      : textWidget;
                  return selectableBreak
                      ? _TerminalSelectableLine(
                          empty: spans.isEmpty,
                          child: row,
                        )
                      : row;
                }

                if (useAltScreen) {
                  final result = buffer.altLineSpans(
                    index,
                    cursorBg: showCursor ? scheme.primary : null,
                    cursorFg: showCursor ? scheme.onPrimary : null,
                  );
                  return buildLine(
                    result.spans,
                    trailingCursor: result.trailingCursor,
                    selectableBreak: index < lineCount - 1,
                  );
                }
                if (buffer.isMainEmpty && !showCursor && interactive) {
                  return Text(
                    context.tr('Type directly. Ctrl+Shift+Tab moves focus out.'),
                    style: hintStyle,
                  );
                }
                final isHistory = index < buffer.lines.length;
                final screenIndex = index - buffer.lines.length;
                final ({List<TextSpan> spans, bool trailingCursor}) result =
                    isHistory
                    ? (spans: buffer.lines[index].spans, trailingCursor: false)
                    : (showCursor && screenIndex == buffer.cursorRow
                          ? buffer.mainLineSpansWithCursor(
                              screenIndex,
                              cursorBg: scheme.primary,
                              cursorFg: scheme.onPrimary,
                            )
                          : (
                              spans: buffer.mainLineSpans(screenIndex),
                              trailingCursor: false,
                            ));
                if (!interactive && lineCount == 1) {
                  return SelectableText.rich(
                    TextSpan(children: result.spans),
                    style: baseStyle,
                  );
                }
                return buildLine(
                  result.spans,
                  trailingCursor: result.trailingCursor,
                  selectableBreak: index < lineCount - 1,
                );
            }

            return ListView.builder(
              controller: _scrollCtrl,
              padding: EdgeInsets.all(pad),
              itemCount: lineCount,
              itemExtent: canUseFixedExtent ? _lineHeight : null,
              itemBuilder: (context, index) {
                final child = itemContent(context, index);
                if (!matchSet.contains(index)) return child;
                return ColoredBox(
                  color: index == currentMatch
                      ? scheme.tertiaryContainer
                      : scheme.tertiaryContainer.withValues(alpha: 0.4),
                  child: child,
                );
              },
            );
          },
        ),
      ),
    );
    final searchBar = _searchOpen
        ? Positioned(
            right: 8,
            top: 6,
            child: _TerminalSearchBar(
              controller: _searchCtrl,
              focusNode: _searchFocus,
              matchCount: _barState.$1,
              matchIndex: _barState.$2,
              onChanged: (_) => setState(() {
                _matchCursor = 0;
                _pendingSearchScroll = true;
              }),
              onNext: () => _stepMatch(1),
              onPrevious: () => _stepMatch(-1),
              onClose: _closeSearch,
            ),
          )
        : null;
    if (!interactive) {
      return ColoredBox(
        color: background,
        child: searchBar == null
            ? output
            : Stack(children: [Positioned.fill(child: output), searchBar]),
      );
    }

    return Listener(
      onPointerSignal: _handlePointerSignal,
      child: GestureDetector(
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
              if (searchBar != null)
                searchBar
              else if (_focused)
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
      ),
    );
  }
}

class _TerminalSearchBar extends StatelessWidget {
  const _TerminalSearchBar({
    required this.controller,
    required this.focusNode,
    required this.matchCount,
    required this.matchIndex,
    required this.onChanged,
    required this.onNext,
    required this.onPrevious,
    required this.onClose,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final int matchCount;
  final int matchIndex;
  final ValueChanged<String> onChanged;
  final VoidCallback onNext;
  final VoidCallback onPrevious;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasQuery = controller.text.isNotEmpty;
    return Material(
      color: scheme.surfaceContainerHigh,
      elevation: 2,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 2, 2, 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 180,
              child: CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.escape): onClose,
                  const SingleActivator(LogicalKeyboardKey.enter): onNext,
                  const SingleActivator(
                    LogicalKeyboardKey.enter,
                    shift: true,
                  ): onPrevious,
                },
                child: TextField(
                  key: const ValueKey('terminal_search_field'),
                  controller: controller,
                  focusNode: focusNode,
                  onChanged: onChanged,
                  style: theme.textTheme.bodySmall,
                  decoration: InputDecoration(
                    hintText: context.tr('Find in terminal'),
                    border: InputBorder.none,
                    isDense: true,
                  ),
                ),
              ),
            ),
            if (hasQuery)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  matchCount == 0
                      ? context.tr('No results')
                      : '$matchIndex/$matchCount',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: matchCount == 0
                        ? scheme.error
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            IconButton(
              tooltip: context.tr('Previous match'),
              visualDensity: VisualDensity.compact,
              onPressed: matchCount == 0 ? null : onPrevious,
              icon: const Icon(Symbols.keyboard_arrow_up_rounded, size: 18),
            ),
            IconButton(
              tooltip: context.tr('Next match'),
              visualDensity: VisualDensity.compact,
              onPressed: matchCount == 0 ? null : onNext,
              icon: const Icon(Symbols.keyboard_arrow_down_rounded, size: 18),
            ),
            IconButton(
              tooltip: context.tr('Close'),
              visualDensity: VisualDensity.compact,
              onPressed: onClose,
              icon: const Icon(Symbols.close_rounded, size: 16),
            ),
          ],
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
  return buffer.toAllTextSpans();
}

class _ScreenRow {
  final cells = <({int rune, TextStyle style})>[];
  TextStyle? breakStyle;
  int paddingCells = 0;
  List<TextSpan>? cachedSpans;

  void invalidate() => cachedSpans = null;
}

class _AnsiLineBuffer {
  _AnsiLineBuffer(
    this.baseStyle,
    bool isDark,
    this.background, {
    this.maxColumn = _maxColumn,
    int screenRows = 24,
    TerminalPtyModes? initialModes,
  }) : standard = isDark ? _kAnsiStandardDark : _kAnsiStandardLight,
       bright = isDark ? _kAnsiBrightDark : _kAnsiBrightLight,
       _screenRows = screenRows.clamp(1, 200) {
    if (initialModes != null) {
      _applyModes(initialModes);
    }
  }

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
  final List<_ScreenRow> _screen = [_ScreenRow()];
  int _row = 0;
  int _screenRows;
  int _historyCells = 0;
  int _maxHistoryLineCells = 0;
  bool hasNonAscii = false;
  int get screenRows => _screenRows;
  int get cursorRow => _row;
  _ScreenRow get _activeRow => _screen[_row];
  List<({int rune, TextStyle style})> get _activeCells => _activeRow.cells;

  int get maxVisibleCells {
    var maxCells = _maxHistoryLineCells;
    for (final row in _screen) {
      if (row.cells.length > maxCells) maxCells = row.cells.length;
    }
    return maxCells;
  }

  TextStyle? _style;
  String _pendingEscape = '';
  int? _pendingOscBytes;
  int column = 0;
  int _savedRow = 0;
  int _savedColumn = 0;
  bool cursorVisible = true;
  bool altScreenActive = false;
  bool bracketedPaste = false;
  bool applicationCursorKeys = false;
  bool mouseReporting = false;
  bool sgrMouse = false;
  int _scrollTop = 0;
  int? _scrollBottom;

  TerminalPtyModes snapshotModes() => TerminalPtyModes(
    applicationCursorKeys: applicationCursorKeys,
    bracketedPaste: bracketedPaste,
    cursorVisible: cursorVisible,
    mouseReporting: mouseReporting,
    sgrMouse: sgrMouse,
    altScreenActive: altScreenActive,
  );

  void _applyModes(TerminalPtyModes modes) {
    applicationCursorKeys = modes.applicationCursorKeys;
    bracketedPaste = modes.bracketedPaste;
    cursorVisible = modes.cursorVisible;
    mouseReporting = modes.mouseReporting;
    sgrMouse = modes.sgrMouse;
    altScreenActive = modes.altScreenActive;
    if (altScreenActive && _altRows.isEmpty) {
      _altRows.add(<({int rune, TextStyle style})>[]);
    }
  }

  /// Clears visible display & scrollback without discarding active PTY modes
  /// (e.g. `?1h` application cursor keys or `?2004h` bracketed paste).
  void clearDisplayPreservingModes({TerminalPtyModes? fallbackModes}) {
    final savedModes = fallbackModes ?? snapshotModes();
    _pendingEscape = '';
    _pendingOscBytes = null;
    _clearHistory();
    _clearMainScreen();
    _altRows.clear();
    _altRow = 0;
    _altCol = 0;
    _applyModes(savedModes);
  }

  int get _regionTop => _scrollTop.clamp(0, screenRows - 1);
  int get _regionBottom =>
      (_scrollBottom ?? screenRows - 1).clamp(_regionTop, screenRows - 1);

  void _mainScrollUp(int count, {bool allowHistory = true}) {
    final top = _regionTop;
    final bottom = _regionBottom;
    if (top == 0 && bottom == _screenRows - 1 && allowHistory) {
      for (var i = 0; i < math.min(count, _screenRows); i++) {
        _scrollTopToHistory();
        _screen.add(_ScreenRow());
      }
      return;
    }
    _ensureScreenRow(bottom);
    for (var i = 0; i < math.min(count, bottom - top + 1); i++) {
      _screen
        ..removeAt(top)
        ..insert(bottom, _ScreenRow());
    }
  }

  void _mainScrollDown(int count) {
    final top = _regionTop;
    final bottom = _regionBottom;
    _ensureScreenRow(bottom);
    for (var i = 0; i < math.min(count, bottom - top + 1); i++) {
      _screen
        ..removeAt(bottom)
        ..insert(top, _ScreenRow());
    }
  }

  void _mainLineFeed({required bool resetColumn}) {
    _activeRow.breakStyle = _currentStyle;
    final top = _regionTop;
    final bottom = _regionBottom;
    final fullScreenRegion = top == 0 && bottom == _screenRows - 1;
    if (fullScreenRegion && (_row > 0 || lines.isNotEmpty)) {
      final newCells = _activeRow.cells.length + 1;
      var prevScreenCells = 0;
      for (var i = 0; i < _row; i++) {
        prevScreenCells += _screen[i].cells.length + 1;
      }
      while (lines.isNotEmpty &&
          _historyCells + prevScreenCells + newCells > _maxHistoryCells) {
        _historyCells -= lines.removeFirst().cells;
      }
      if (_historyCells < 0) _historyCells = 0;
      while (_row > 0 &&
          _historyCells + prevScreenCells + newCells > _maxHistoryCells) {
        final dropped = _screen.removeAt(0);
        prevScreenCells -= dropped.cells.length + 1;
        _row--;
      }
    }
    if (_row == bottom) {
      if (fullScreenRegion) {
        _scrollTopToHistory();
        _screen.add(_ScreenRow());
        _row = _screen.length - 1;
      } else {
        _mainScrollUp(1, allowHistory: false);
      }
    } else if (_row + 1 < _screenRows) {
      _row++;
      _ensureScreenRow(_row);
    }
    progressUpdate = false;
    if (resetColumn) column = 0;
  }

  void _mainReverseIndex() {
    if (_row == _regionTop) {
      _mainScrollDown(1);
    } else if (_row > 0) {
      _row--;
    }
  }

  /// Moves rows inside the alt-screen scroll region up by [count]
  /// (content scrolls up, blank rows appear at the region bottom).
  void _altScrollUp(int count) {
    final top = _regionTop;
    final bottom = _regionBottom;
    _ensureAltRow(bottom);
    for (var i = 0; i < math.min(count, bottom - top + 1); i++) {
      _altRows
        ..removeAt(top)
        ..insert(bottom, <({int rune, TextStyle style})>[]);
    }
  }

  /// Moves rows inside the alt-screen scroll region down by [count].
  void _altScrollDown(int count) {
    final top = _regionTop;
    final bottom = _regionBottom;
    _ensureAltRow(bottom);
    for (var i = 0; i < math.min(count, bottom - top + 1); i++) {
      _altRows
        ..removeAt(bottom)
        ..insert(top, <({int rune, TextStyle style})>[]);
    }
  }

  void _altLineFeed() {
    if (_altRow == _regionBottom) {
      _altScrollUp(1);
    } else if (_altRow < screenRows - 1) {
      _altRow++;
    }
    _ensureAltRow(_altRow);
  }

  void _altReverseIndex() {
    if (_altRow == _regionTop) {
      _altScrollDown(1);
    } else if (_altRow > 0) {
      _altRow--;
    }
  }

  void _escControl(String command) {
    switch (command) {
      case '7':
        if (altScreenActive) {
          _savedAltRow = _altRow;
          _savedAltCol = _altCol;
        } else {
          _savedRow = _row;
          _savedColumn = column;
        }
      case '8':
        if (altScreenActive) {
          _altRow = _savedAltRow.clamp(0, screenRows - 1);
          _altCol = _savedAltCol;
          _ensureAltRow(_altRow);
        } else {
          _row = _savedRow.clamp(0, _screenRows - 1);
          _ensureScreenRow(_row);
          column = _savedColumn;
        }
      case 'D':
        if (altScreenActive) {
          _altLineFeed();
        } else {
          _mainLineFeed(resetColumn: false);
        }
      case 'E':
        if (altScreenActive) {
          _altLineFeed();
          _altCol = 0;
        } else {
          _mainLineFeed(resetColumn: true);
        }
      case 'M':
        if (altScreenActive) {
          _altReverseIndex();
        } else {
          _mainReverseIndex();
        }
      case 'c':
        _scrollTop = 0;
        _scrollBottom = null;
        if (altScreenActive) {
          _altRows
            ..clear()
            ..add(<({int rune, TextStyle style})>[]);
          _altRow = 0;
          _altCol = 0;
        } else {
          _clearHistory();
          _clearMainScreen();
        }
    }
  }
  final List<List<({int rune, TextStyle style})>> _altRows = [];
  int _altRow = 0;
  int _altCol = 0;
  int _savedAltRow = 0;
  int _savedAltCol = 0;
  bool progressUpdate = false;
  Color? fg;
  Color? bg;
  bool bold = false;
  bool dim = false;
  bool italic = false;
  TextDecorationStyle? underline;
  Color? underlineColor;
  bool inverse = false;

  void setScreenRows(int nextRows) {
    final clamped = nextRows.clamp(1, 200);
    if (clamped == _screenRows) return;
    _screenRows = clamped;
    while (_screen.length > _screenRows) {
      if (_screen.length - 1 > _row && _screen.last.cells.isEmpty) {
        _screen.removeLast();
      } else {
        _scrollTopToHistory();
        if (_row > 0) _row--;
      }
    }
    if (_row >= _screen.length) _row = _screen.length - 1;
  }

  int get _visibleScreenEnd {
    var last = _row;
    for (var i = _screen.length - 1; i > last; i--) {
      if (_screen[i].cells.isNotEmpty) {
        last = i;
        break;
      }
    }
    return last;
  }

  int get mainLineCount => lines.length + _visibleScreenEnd + 1;

  bool get isMainEmpty =>
      lines.isEmpty && _visibleScreenEnd == 0 && _screen[0].cells.isEmpty;

  List<TextSpan> _rowSpans(_ScreenRow row) =>
      row.cachedSpans ??= _buildCellsToSpans(row.cells).spans;

  List<TextSpan> mainLineSpans(int screenIndex) =>
      screenIndex < _screen.length ? _rowSpans(_screen[screenIndex]) : const [];

  ({List<TextSpan> spans, bool trailingCursor}) mainLineSpansWithCursor(
    int screenIndex, {
    required Color cursorBg,
    required Color cursorFg,
  }) => _buildCellsToSpans(
    screenIndex < _screen.length ? _screen[screenIndex].cells : const [],
    cursorCol: column,
    cursorBg: cursorBg,
    cursorFg: cursorFg,
  );

  List<TextSpan> toAllTextSpans() {
    final end = _visibleScreenEnd;
    return [
      for (var i = 0; i < lines.length; i++) ...[
        ...lines[i].spans,
        TextSpan(text: '\n', style: lines[i].breakStyle),
      ],
      for (var i = 0; i < end; i++) ...[
        ..._rowSpans(_screen[i]),
        TextSpan(text: '\n', style: _screen[i].breakStyle ?? baseStyle),
      ],
      ..._rowSpans(_screen[end]),
    ];
  }

  void _ensureScreenRow(int targetRow) {
    final clamped = targetRow.clamp(0, _screenRows - 1);
    while (_screen.length <= clamped) {
      _screen.add(_ScreenRow());
    }
  }

  void _scrollTopToHistory() {
    if (_screen.isEmpty) return;
    final top = _screen.removeAt(0);
    final spans = _rowSpans(top);
    final cells = top.cells.length + 1; // Include the line break.
    var screenHistoryCells = 0;
    for (final row in _screen) {
      screenHistoryCells += row.cells.length + 1;
    }
    final remainingScreenNewlines = _screen.length;
    while (lines.isNotEmpty &&
        (lines.length + remainingScreenNewlines >= _maxHistoryLines ||
            _historyCells + screenHistoryCells + cells > _maxHistoryCells)) {
      _historyCells -= lines.removeFirst().cells;
    }
    if (_historyCells < 0) _historyCells = 0;
    if (top.cells.length > _maxHistoryLineCells) {
      _maxHistoryLineCells = top.cells.length;
    }
    lines.addLast((
      spans: spans,
      breakStyle: top.breakStyle ?? baseStyle,
      cells: cells,
    ));
    _historyCells += cells;
  }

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

  int get altScreenLineCount => math.max(1, _altRows.length);

  /// Plain text of one visible line (alt screen when active, otherwise
  /// history + screen) used by the find bar.
  String plainLineText(int index) {
    final List<TextSpan> spans;
    if (altScreenActive) {
      spans = altLineSpans(index).spans;
    } else if (index < lines.length) {
      spans = lines[index].spans;
    } else {
      spans = mainLineSpans(index - lines.length);
    }
    if (spans.length == 1) return spans.first.text ?? '';
    final buf = StringBuffer();
    for (final span in spans) {
      buf.write(span.text ?? '');
    }
    return buf.toString();
  }

  ({List<TextSpan> spans, bool trailingCursor}) altLineSpans(
    int rowIndex, {
    Color? cursorBg,
    Color? cursorFg,
  }) {
    final cells = rowIndex < _altRows.length ? _altRows[rowIndex] : const <({int rune, TextStyle style})>[];
    final showHere = cursorBg != null && cursorFg != null && rowIndex == _altRow;
    return _buildCellsToSpans(
      cells,
      cursorCol: showHere ? _altCol : null,
      cursorBg: cursorBg,
      cursorFg: cursorFg,
    );
  }

  ({List<TextSpan> spans, bool trailingCursor}) _buildCellsToSpans(
    List<({int rune, TextStyle style})> cells, {
    int? cursorCol,
    Color? cursorBg,
    Color? cursorFg,
  }) {
    final spans = <TextSpan>[];
    TextStyle? style;
    final chunk = StringBuffer();
    void flush() {
      if (chunk.isNotEmpty) {
        spans.add(TextSpan(text: chunk.toString(), style: style));
        chunk.clear();
      }
    }

    for (var i = 0; i < cells.length; i++) {
      final cell = cells[i];
      final cellStyle = (cursorCol == i && cursorBg != null && cursorFg != null)
          ? cell.style.copyWith(color: cursorFg, backgroundColor: cursorBg)
          : cell.style;
      if (cellStyle != style) {
        flush();
        style = cellStyle;
      }
      chunk.writeCharCode(cell.rune);
    }
    flush();

    var trailingCursor = false;
    if (cursorCol != null &&
        cursorBg != null &&
        cursorFg != null &&
        cursorCol >= cells.length) {
      final padSpaces = (cursorCol - cells.length).clamp(0, _maxPaddingCells);
      if (padSpaces > 0) {
        spans.add(TextSpan(text: ' ' * padSpaces, style: baseStyle));
      }
      trailingCursor = true;
    }
    return (spans: spans, trailingCursor: trailingCursor);
  }

  void _ensureAltRow(int row) {
    final target = row.clamp(0, math.max(screenRows - 1, 199));
    while (_altRows.length <= target) {
      _altRows.add(<({int rune, TextStyle style})>[]);
    }
  }

  void _writeTextAlt(String text) {
    final style = _currentStyle;
    final blank = (rune: 0x20, style: style);
    final colLimit = maxColumn;
    for (final rune in text.runes) {
      switch (rune) {
        case 0x0d:
          _altCol = 0;
        case 0x0a:
          _altLineFeed();
          _altCol = 0;
        case 0x08:
          if (_altCol > 0) _altCol--;
        default:
          if ((rune < 0x20 && rune != 0x09) ||
              (colLimit != null && _altCol >= colLimit)) {
            continue;
          }
          _ensureAltRow(_altRow);
          final row = _altRows[_altRow];
          _altCol = math.min(_altCol, row.length + _maxPaddingCells);
          while (row.length < _altCol) {
            row.add(blank);
          }
          final cell = (rune: rune, style: style);
          if (_altCol == row.length) {
            row.add(cell);
          } else {
            row[_altCol] = cell;
          }
          _altCol++;
      }
    }
  }

  void _writeText(String text) {
    if (altScreenActive) {
      _writeTextAlt(text);
      return;
    }
    final style = _currentStyle;
    final blank = (rune: 0x20, style: style);
    final colLimit = maxColumn;
    for (final rune in text.runes) {
      switch (rune) {
        case 0x0d: // Carriage return
          progressUpdate = _activeCells.isNotEmpty;
          column = 0;
        case 0x0a: // Line feed
          _mainLineFeed(resetColumn: true);
        case 0x08: // Backspace
          if (column > 0) column--;
        default:
          if ((rune < 0x20 && rune != 0x09) ||
              (colLimit != null && column >= colLimit)) {
            continue;
          }
          if (rune == 0x09 || rune >= 0x80) hasNonAscii = true;
          final row = _activeRow;
          final line = row.cells;
          // Limit the work that one cursor jump (or repeated jumps when
          // maxColumn is null) can cause on the active line.
          final maxPad = colLimit == null
              ? math.min(
                  _maxPaddingCells,
                  math.max(0, _maxLinePaddingCells - row.paddingCells),
                )
              : _maxPaddingCells;
          column = math.min(column, line.length + maxPad);
          while (line.length < column) {
            line.add(blank);
            row.paddingCells++;
          }
          final cell = (rune: rune, style: style);
          if (column == line.length) {
            line.add(cell);
          } else {
            line[column] = cell;
          }
          row.invalidate();
          column++;
      }
    }
  }

  void eraseLine(int mode) {
    final row = _activeRow;
    switch (mode) {
      case 0:
        if (column < row.cells.length) row.cells.length = column;
      case 1:
        _eraseCells(0, column + 1);
      case 2:
        row.cells.clear();
        row.paddingCells = 0;
    }
    row.invalidate();
  }

  void _eraseCells(int start, int end) {
    final row = _activeRow;
    final line = row.cells;
    final blank = (rune: 0x20, style: _currentStyle);
    for (var i = start; i < end && i < line.length; i++) {
      line[i] = blank;
    }
    row.invalidate();
  }

  void _clearHistory() {
    lines.clear();
    _historyCells = 0;
    _maxHistoryLineCells = 0;
    hasNonAscii = false;
  }

  void _clearMainScreen() {
    _screen
      ..clear()
      ..add(_ScreenRow());
    _row = 0;
    column = 0;
    progressUpdate = false;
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
    if (command.length == 2 && command.codeUnitAt(0) == 0x1b) {
      _escControl(command.substring(1));
      return;
    }
    if (paramsRaw.isNotEmpty && paramsRaw[0] == '?') {
      final modes = paramsRaw.substring(1).split(';');
      for (final rawMode in modes) {
        final mode = int.tryParse(rawMode);
        if (mode == null) continue;
        if (command != 'h' && command != 'l') continue;
        final enable = command == 'h';
        if (mode == 25) {
          cursorVisible = enable;
        } else if (mode == 1) {
          applicationCursorKeys = enable;
        } else if (mode == 2004) {
          bracketedPaste = enable;
        } else if (mode == 1000 || mode == 1002 || mode == 1003) {
          mouseReporting = enable;
        } else if (mode == 1006) {
          sgrMouse = enable;
        } else if (mode == 1049 || mode == 47 || mode == 1047) {
          if (command == 'h' && !altScreenActive) {
            altScreenActive = true;
            _scrollTop = 0;
            _scrollBottom = null;
            _altRows
              ..clear()
              ..add(<({int rune, TextStyle style})>[]);
            _altRow = 0;
            _altCol = 0;
          } else if (command == 'l' && altScreenActive) {
            altScreenActive = false;
            _scrollTop = 0;
            _scrollBottom = null;
            _altRows.clear();
            _altRow = 0;
            _altCol = 0;
          }
        }
      }
      return;
    }
    if (paramsRaw.isNotEmpty && '<=>'.contains(paramsRaw[0])) return;
    if (command == 'm') {
      _applySgr(paramsRaw);
      return;
    }
    if (command == 'r') {
      final parts = paramsRaw.split(';');
      final top = int.tryParse(parts.first) ?? 1;
      final bottom = parts.length > 1 ? int.tryParse(parts[1]) : null;
      _scrollTop = math.max(0, top - 1);
      _scrollBottom = bottom == null || bottom <= 0 ? null : bottom - 1;
      final effectiveBottom = (_scrollBottom ?? (_screenRows - 1))
          .clamp(0, _screenRows - 1);
      if (_scrollTop >= _screenRows - 1 || effectiveBottom <= _scrollTop) {
        _scrollTop = 0;
        _scrollBottom = null;
      }
      if (altScreenActive) {
        _altRow = 0;
        _altCol = 0;
      } else {
        _row = 0;
        column = 0;
      }
      return;
    }
    if (altScreenActive) {
      _controlAlt(command, paramsRaw);
      return;
    }
    final parts = paramsRaw.split(';');
    final param = int.tryParse(parts.first) ?? 0;
    final distance = math.max(1, param);
    final colLimit = maxColumn;
    switch (command) {
      case 'A':
        _row = math.max(0, _row - distance);
      case 'B':
        _row = math.min(_screenRows - 1, _row + distance);
        _ensureScreenRow(_row);
      case 'C':
      case 'a':
        final row = _activeRow;
        if (colLimit == null) {
          final maxJump = math.min(
            _maxPaddingCells,
            math.max(0, _maxLinePaddingCells - row.paddingCells),
          );
          final maxColumnPos = row.cells.length + maxJump;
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
      case 'E':
        _row = math.min(_screenRows - 1, _row + distance);
        _ensureScreenRow(_row);
        column = 0;
      case 'F':
        _row = math.max(0, _row - distance);
        column = 0;
      case 'G':
      case '`':
        final row = _activeRow;
        if (colLimit == null) {
          final maxJump = math.min(
            _maxPaddingCells,
            math.max(0, _maxLinePaddingCells - row.paddingCells),
          );
          column = math.min(distance - 1, row.cells.length + maxJump);
        } else {
          column = math.min(colLimit - 1, distance - 1);
        }
      case 'd':
        _row = math.min(_screenRows - 1, math.max(0, distance - 1));
        _ensureScreenRow(_row);
      case 'H':
      case 'f':
        final rowParam = parts.isNotEmpty ? (int.tryParse(parts[0]) ?? 1) : 1;
        final colParam = parts.length > 1 ? (int.tryParse(parts[1]) ?? 1) : 1;
        _row = math.min(_screenRows - 1, math.max(0, rowParam - 1));
        _ensureScreenRow(_row);
        final targetCol = math.max(0, colParam - 1);
        column = colLimit == null
            ? math.min(targetCol, _activeCells.length + _maxPaddingCells)
            : math.min(colLimit - 1, targetCol);
      case 's':
        _savedRow = _row;
        _savedColumn = column;
      case 'u':
        _row = _savedRow.clamp(0, _screenRows - 1);
        _ensureScreenRow(_row);
        column = _savedColumn;
      case 'P':
        final row = _activeRow;
        if (column < row.cells.length) {
          final end = math.min(row.cells.length, column + distance);
          row.cells.removeRange(column, end);
          row.invalidate();
        }
      case '@':
        final row = _activeRow;
        if (column <= row.cells.length) {
          final insertCount = math.min(distance, _maxPaddingCells);
          final blank = (rune: 0x20, style: _currentStyle);
          row.cells.insertAll(column, List.filled(insertCount, blank));
          if (colLimit != null && row.cells.length > colLimit) {
            row.cells.length = colLimit;
          }
          row.invalidate();
        }
      case 'L':
        _ensureScreenRow(_row);
        final insertCount = math.min(distance, _screenRows);
        for (var i = 0; i < insertCount; i++) {
          _screen.insert(_row, _ScreenRow());
          if (_screen.length > _screenRows) _screen.removeLast();
        }
      case 'M':
        if (_row < _screen.length) {
          final end = math.min(_screen.length, _row + distance);
          _screen.removeRange(_row, end);
          if (_screen.isEmpty) _screen.add(_ScreenRow());
          if (_row >= _screen.length) _row = _screen.length - 1;
        }
      case 'S':
        _mainScrollUp(distance);
        _ensureScreenRow(_row);
      case 'T':
        _mainScrollDown(distance);
      case 'K':
        eraseLine(param);
      case 'X':
        _eraseCells(column, column + math.min(distance, _activeCells.length));
      case 'J':
        switch (param) {
          case 0:
            eraseLine(0);
            for (var r = _row + 1; r < _screen.length; r++) {
              _screen[r]
                ..cells.clear()
                ..paddingCells = 0
                ..invalidate();
            }
          case 1:
            _clearHistory();
            for (var r = 0; r < _row && r < _screen.length; r++) {
              _screen[r]
                ..cells.clear()
                ..paddingCells = 0
                ..invalidate();
            }
            eraseLine(1);
          case 2:
            _clearHistory();
            _clearMainScreen();
          case 3:
            _clearHistory();
        }
    }
  }

  void _controlAlt(String command, String paramsRaw) {
    final parts = paramsRaw.split(';');
    final p1 = int.tryParse(parts.first) ?? 0;
    final p2 = parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0;
    final dist = math.max(1, p1);
    final colLimit = maxColumn ?? _maxColumn;
    switch (command) {
      case 'A':
        _altRow = math.max(0, _altRow - dist);
      case 'B':
        _altRow = math.min(screenRows - 1, _altRow + dist);
        _ensureAltRow(_altRow);
      case 'C':
      case 'a':
        _altCol = math.min(colLimit - 1, _altCol + dist);
      case 'D':
        _altCol = math.max(0, _altCol - dist);
      case 'E':
        _altRow = math.min(screenRows - 1, _altRow + dist);
        _altCol = 0;
        _ensureAltRow(_altRow);
      case 'F':
        _altRow = math.max(0, _altRow - dist);
        _altCol = 0;
      case 'G':
      case '`':
        _altCol = math.min(colLimit - 1, math.max(0, dist - 1));
      case 'd':
        _altRow = math.min(screenRows - 1, math.max(0, dist - 1));
        _ensureAltRow(_altRow);
      case 'H':
      case 'f':
        _altRow = math.min(screenRows - 1, math.max(0, math.max(1, p1) - 1));
        _altCol = math.min(colLimit - 1, math.max(0, math.max(1, p2) - 1));
        _ensureAltRow(_altRow);
      case 's':
        _savedAltRow = _altRow;
        _savedAltCol = _altCol;
      case 'u':
        _altRow = _savedAltRow.clamp(0, screenRows - 1);
        _altCol = _savedAltCol.clamp(0, colLimit - 1);
      case 'K':
        _ensureAltRow(_altRow);
        final row = _altRows[_altRow];
        switch (p1) {
          case 0:
            if (_altCol < row.length) row.length = _altCol;
          case 1:
            final blank = (rune: 0x20, style: _currentStyle);
            for (var i = 0; i <= _altCol && i < row.length; i++) {
              row[i] = blank;
            }
          case 2:
            row.clear();
        }
      case 'J':
        switch (p1) {
          case 0:
            if (_altRow < _altRows.length) {
              final row = _altRows[_altRow];
              if (_altCol < row.length) row.length = _altCol;
              for (var r = _altRow + 1; r < _altRows.length; r++) {
                _altRows[r].clear();
              }
            }
          case 1:
            for (var r = 0; r < _altRow && r < _altRows.length; r++) {
              _altRows[r].clear();
            }
            if (_altRow < _altRows.length) {
              final row = _altRows[_altRow];
              final blank = (rune: 0x20, style: _currentStyle);
              for (var i = 0; i <= _altCol && i < row.length; i++) {
                row[i] = blank;
              }
            }
          case 2:
          case 3:
            _altRows
              ..clear()
              ..add(<({int rune, TextStyle style})>[]);
            _altRow = 0;
            _altCol = 0;
        }
      case 'P':
        if (_altRow < _altRows.length) {
          final row = _altRows[_altRow];
          if (_altCol < row.length) {
            row.removeRange(_altCol, math.min(row.length, _altCol + dist));
          }
        }
      case '@':
        _ensureAltRow(_altRow);
        final row = _altRows[_altRow];
        if (_altCol <= row.length) {
          final blank = (rune: 0x20, style: _currentStyle);
          row.insertAll(_altCol, List.filled(math.min(dist, _maxPaddingCells), blank));
          if (row.length > colLimit) row.length = colLimit;
        }
      case 'L':
        if (_altRow < _regionTop || _altRow > _regionBottom) break;
        _ensureAltRow(_regionBottom);
        for (var i = 0; i < math.min(dist, _regionBottom - _altRow + 1); i++) {
          _altRows
            ..removeAt(_regionBottom)
            ..insert(_altRow, <({int rune, TextStyle style})>[]);
        }
      case 'M':
        if (_altRow < _regionTop || _altRow > _regionBottom) break;
        _ensureAltRow(_regionBottom);
        for (var i = 0; i < math.min(dist, _regionBottom - _altRow + 1); i++) {
          _altRows
            ..removeAt(_altRow)
            ..insert(_regionBottom, <({int rune, TextStyle style})>[]);
        }
      case 'S':
        _altScrollUp(dist);
      case 'T':
        _altScrollDown(dist);
      case 'X':
        _ensureAltRow(_altRow);
        final row = _altRows[_altRow];
        final blank = (rune: 0x20, style: _currentStyle);
        for (var i = _altCol; i < math.min(row.length, _altCol + dist); i++) {
          row[i] = blank;
        }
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
