import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../../l10n/strings.dart';
import '../code/metrics.dart';
import '../code/highlighting.dart';
import 'computation.dart';

const _diffTokenColorCacheMax = 256;
final _diffTokenColors = <(Color, Color), Color>{};

const _diffHighlightCacheMax = 2048;
final _diffHighlightCache = <Object, TextSpan>{};

void clearDiffHighlightCache() {
  _diffHighlightCache.clear();
}

Color _contrastingDiffToken(Color foreground, Color background) {
  final key = (foreground, background);
  final cached = _diffTokenColors[key];
  if (cached != null) return cached;
  if (_diffTokenColors.length >= _diffTokenColorCacheMax) {
    _diffTokenColors.remove(_diffTokenColors.keys.first);
  }
  return _diffTokenColors[key] = _adjustDiffTokenContrast(foreground, background);
}

Color _adjustDiffTokenContrast(Color foreground, Color background) {
  final luminance = background.computeLuminance();
  final withOffset = luminance + 0.05;
  bool passes(Color color, double contrast) {
    final foregroundLuminance = color.computeLuminance() + 0.05;
    return foregroundLuminance <= withOffset / contrast ||
        foregroundLuminance >= withOffset * contrast;
  }

  if (passes(foreground, 4.5)) return foreground;
  // Keep a small margin for rounding the adjusted color to display channels.
  const adjustedContrast = 4.55;
  final target = luminance > 0.18 ? Colors.black : Colors.white;
  var low = 0.0;
  var high = 1.0;
  for (var i = 0; i < 10; i++) {
    final factor = (low + high) / 2;
    if (passes(Color.lerp(foreground, target, factor)!, adjustedContrast)) {
      high = factor;
    } else {
      low = factor;
    }
  }
  return Color.lerp(foreground, target, high)!;
}

/// Keeps syntax colors readable against the actual row and intraline colors.
List<TextSpan> _applyDiffHighlight(
  List<TextSpan> spans,
  int? start,
  int? end,
  Color rowBackground,
  Color? highlightBg,
) {
  final wordBackground = highlightBg == null
      ? null
      : Color.alphaBlend(highlightBg, rowBackground);
  final out = <TextSpan>[];
  var offset = 0;
  for (final sp in spans) {
    final t = sp.text ?? '';
    final spStart = offset;
    final spEnd = offset + t.length;
    offset = spEnd;
    final color = sp.style?.color;
    if (t.isEmpty || color == null) {
      out.add(sp);
      continue;
    }
    final rowColor = _contrastingDiffToken(color, rowBackground);
    final style = sp.style!;
    final rowStyle = rowColor == color ? style : style.copyWith(color: rowColor);
    if (start == null ||
        end == null ||
        start >= end ||
        wordBackground == null ||
        spEnd <= start ||
        spStart >= end) {
      out.add(rowColor == color ? sp : TextSpan(text: t, style: rowStyle));
      continue;
    }
    final hiStart = math.max(spStart, start) - spStart;
    final hiEnd = math.min(spEnd, end) - spStart;
    if (hiStart > 0) {
      out.add(TextSpan(text: t.substring(0, hiStart), style: rowStyle));
    }
    final wordColor = _contrastingDiffToken(color, wordBackground);
    out.add(TextSpan(
      text: t.substring(hiStart, hiEnd),
      style: style.copyWith(color: wordColor, backgroundColor: highlightBg),
    ));
    if (hiEnd < t.length) {
      out.add(TextSpan(text: t.substring(hiEnd), style: rowStyle));
    }
  }
  return out;
}

TextSpan _cachedDiffCodeSpan({
  required DiffRow row,
  required Brightness brightness,
  required TextStyle codeStyle,
  required String lang,
  required Color? rowBg,
  required Color? wordHighlightBg,
}) {
  final baseSpans = highlightCodeLineCached(
    row.text,
    brightness: brightness,
    baseStyle: codeStyle,
    language: lang,
  );
  if (row.kind != DiffRowKind.added && row.kind != DiffRowKind.removed) {
    return TextSpan(children: baseSpans);
  }
  if (row.text.length <= 512) {
    final key = (
      row.kind,
      row.text,
      row.changedStart,
      row.changedEnd,
      brightness,
      codeStyle.fontSize,
      lang,
      rowBg,
      wordHighlightBg,
    );
    final cached = _diffHighlightCache.remove(key);
    if (cached != null) {
      _diffHighlightCache[key] = cached;
      return cached;
    }
    final highlighted = TextSpan(
      children: _applyDiffHighlight(
        baseSpans,
        row.changedStart,
        row.changedEnd,
        rowBg!,
        wordHighlightBg,
      ),
    );
    if (_diffHighlightCache.length >= _diffHighlightCacheMax) {
      _diffHighlightCache.remove(_diffHighlightCache.keys.first);
    }
    _diffHighlightCache[key] = highlighted;
    return highlighted;
  }
  return TextSpan(
    children: _applyDiffHighlight(
      baseSpans,
      row.changedStart,
      row.changedEnd,
      rowBg!,
      wordHighlightBg,
    ),
  );
}

/// Single diff code row with isolated hover state and zero nested Scrollables.
/// Hovering a row only updates the tiny gutter sign cell — never rebuilding the
/// code `Text.rich` or re-registering spans in `SelectionArea` during wheel scroll.
class DiffLineRow extends StatefulWidget {
  const DiffLineRow({
    super.key,
    required this.row,
    required this.bg,
    required this.sign,
    required this.signColor,
    this.signStyle,
    required this.lineNo,
    required this.canComment,
    required this.isCommenting,
    required this.brightness,
    required this.lang,
    required this.gutterWidth,
    required this.gutterStyle,
    required this.codeStyle,
    this.signWidth,
    this.primaryColor,
    this.onPrimaryColor,
    this.wordHighlightBg,
    this.hScrollOffset,
    this.height,
    this.wrapLines = false,
    this.onToggleComment,
  });

  final DiffRow row;
  final Color? bg;
  final String sign;
  final Color signColor;
  final TextStyle? signStyle;
  final int? lineNo;
  final bool canComment;
  final bool isCommenting;
  final Brightness brightness;
  final String lang;
  final double gutterWidth;
  final TextStyle gutterStyle;
  final TextStyle codeStyle;
  final double? signWidth;
  final Color? primaryColor;
  final Color? onPrimaryColor;
  final Color? wordHighlightBg;
  final ValueNotifier<double>? hScrollOffset;
  final double? height;
  final bool wrapLines;
  final VoidCallback? onToggleComment;

  @override
  State<DiffLineRow> createState() => _DiffLineRowState();
}

class _DiffLineRowState extends State<DiffLineRow> {
  final ValueNotifier<bool> _hovered = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _hovered.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final primaryColor =
        widget.primaryColor ?? Theme.of(context).colorScheme.primary;
    final onPrimaryColor =
        widget.onPrimaryColor ?? Theme.of(context).colorScheme.onPrimary;
    final signWidth =
        widget.signWidth ?? diffSignWidth(context, widget.codeStyle.fontSize!);

    final codeSpan = _cachedDiffCodeSpan(
      row: widget.row,
      brightness: widget.brightness,
      codeStyle: widget.codeStyle,
      lang: widget.lang,
      rowBg: widget.bg,
      wordHighlightBg: widget.wordHighlightBg,
    );

    final codeWidget = Text.rich(
      codeSpan,
      maxLines: widget.wrapLines ? null : 1,
      softWrap: widget.wrapLines,
      overflow: widget.wrapLines ? TextOverflow.visible : TextOverflow.clip,
    );

    final signText = Text(
      widget.sign,
      textAlign: TextAlign.center,
      style:
          widget.signStyle ??
          widget.gutterStyle.copyWith(
            color: widget.signColor,
            fontWeight: FontWeight.w700,
          ),
    );

    final rowContent = Container(
      height: widget.wrapLines ? null : widget.height,
      constraints: widget.wrapLines && widget.height != null
          ? BoxConstraints(minHeight: widget.height!)
          : null,
      color: widget.bg,
      padding: EdgeInsets.symmetric(
        horizontal: 6,
        vertical: widget.wrapLines ? 1.5 : 0,
      ),
      alignment: Alignment.centerLeft,
      child: Row(
        crossAxisAlignment: widget.wrapLines
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: [
          SelectionContainer.disabled(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: widget.gutterWidth,
                  child: Text(
                    widget.lineNo?.toString() ?? '',
                    maxLines: 1,
                    textAlign: TextAlign.right,
                    style: widget.gutterStyle,
                  ),
                ),
                SizedBox(
                  width: signWidth,
                  child: widget.canComment
                      ? ValueListenableBuilder<bool>(
                          valueListenable: _hovered,
                          child: signText,
                          builder: (_, hovered, fallback) {
                            if (!hovered && !widget.isCommenting) {
                              return fallback!;
                            }
                            return Tooltip(
                              message: widget.row.kind == DiffRowKind.removed
                                  ? context.tr('Comment on original line {0}', [widget.lineNo])
                                  : context.tr('Comment on line {0}', [widget.lineNo]),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(4),
                                onTap: widget.onToggleComment,
                                child: Center(
                                  child: Container(
                                    width: 15,
                                    height: 15,
                                    decoration: BoxDecoration(
                                      color: primaryColor,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Icon(
                                      Symbols.add_rounded,
                                      size: 12,
                                      color: onPrimaryColor,
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        )
                      : signText,
                ),
              ],
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: widget.wrapLines
                ? codeWidget
                : ClipRect(
                    child: UnconstrainedBox(
                      alignment: Alignment.centerLeft,
                      constrainedAxis: Axis.vertical,
                      clipBehavior: Clip.hardEdge,
                      child: widget.hScrollOffset == null
                          ? codeWidget
                          : ValueListenableBuilder<double>(
                              valueListenable: widget.hScrollOffset!,
                              child: codeWidget,
                              builder: (_, dx, child) => dx == 0.0
                                  ? child!
                                  : Transform.translate(
                                      offset: Offset(-dx, 0),
                                      child: child,
                                    ),
                            ),
                    ),
                  ),
          ),
        ],
      ),
    );

    if (!widget.canComment) return rowContent;
    return MouseRegion(
      onEnter: (_) => _hovered.value = true,
      onExit: (_) => _hovered.value = false,
      child: rowContent,
    );
  }
}

class DiffLineComment extends StatelessWidget {
  const DiffLineComment({
    super.key,
    required this.lineNo,
    required this.controller,
    required this.onSubmit,
    required this.onCancel,
    this.isOriginalLine = false,
  });

  final int lineNo;
  final TextEditingController controller;
  final VoidCallback onSubmit;
  final VoidCallback onCancel;
  final bool isOriginalLine;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(44, 4, 12, 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: controller,
              autofocus: true,
              onSubmitted: (_) => onSubmit(),
              style: Theme.of(context).textTheme.bodySmall,
              decoration: InputDecoration(
                hintText: isOriginalLine
                    ? context.tr('Comment on original line {0} for agent…', [lineNo])
                    : context.tr('Comment on line {0} for agent…', [lineNo]),
                border: InputBorder.none,
                isDense: true,
              ),
            ),
          ),
          const SizedBox(width: 6),
          FilledButton.tonal(
            onPressed: onSubmit,
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            ),
            child: Text(context.tr('Add')),
          ),
          const SizedBox(width: 2),
          IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 15,
            onPressed: onCancel,
            icon: const Icon(Symbols.close_rounded),
          ),
        ],
      ),
    );
  }
}
