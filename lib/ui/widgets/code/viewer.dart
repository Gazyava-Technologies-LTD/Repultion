import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../l10n/strings.dart';
import '../../design/smooth_scroll.dart';
import '../../theme.dart' show kCodeFontFamily;

import 'metrics.dart';
import '../diff/colors.dart';
import 'highlighting.dart';
import '../diff/line.dart';

/// Read-only syntax-highlighted code viewer with line numbers and inline
/// line comments (click a line number to attach a comment for the agent).
class HighlightedCodeViewer extends StatefulWidget {
  const HighlightedCodeViewer({
    super.key,
    required this.content,
    required this.filePath,
    required this.fontSize,
    this.highlightStartLine,
    this.highlightEndLine,
    this.addedLineNumbers = const {},
    this.searchPattern,
    this.onStartLineComment,
    this.onAddLineComment,
  });

  final String content;
  final String filePath;
  final double fontSize;
  final int? highlightStartLine;
  final int? highlightEndLine;
  final Set<int> addedLineNumbers;
  final Pattern? searchPattern;
  final VoidCallback? onStartLineComment;
  final void Function(int lineNumber, String comment)? onAddLineComment;

  @override
  State<HighlightedCodeViewer> createState() => _HighlightedCodeViewerState();
}

class _HighlightedCodeViewerState extends State<HighlightedCodeViewer> {
  int? _commentingLine;
  final TextEditingController commentCtrl = TextEditingController();
  final ScrollController scrollCtrl = SmoothScrollController();
  final ScrollController hScrollCtrl = ScrollController();
  late List<String> _lines;
  (List<String>, double, TextScaler, TextDirection)? _widthCacheKey;
  double _cachedMaxLineWidth = 0;

  double get _lineHeight => codeLineHeight(context, widget.fontSize);

  @override
  void initState() {
    super.initState();
    _lines = widget.content.split('\n');
    _scheduleScrollToHighlight();
  }

  @override
  void didUpdateWidget(covariant HighlightedCodeViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.content != widget.content) {
      _lines = widget.content.split('\n');
      _widthCacheKey = null;
    }
    if (oldWidget.fontSize != widget.fontSize) {
      _widthCacheKey = null;
    }
    if (oldWidget.filePath != widget.filePath && hScrollCtrl.hasClients) {
      hScrollCtrl.jumpTo(0);
    }
    if (oldWidget.filePath != widget.filePath ||
        oldWidget.highlightStartLine != widget.highlightStartLine) {
      _scheduleScrollToHighlight();
    }
  }

  static bool _isWideRune(int rune) =>
      (rune >= 0x1100 && rune <= 0x115F) ||
      (rune >= 0x2E80 && rune <= 0xA4CF) ||
      (rune >= 0xAC00 && rune <= 0xD7A3) ||
      (rune >= 0xF900 && rune <= 0xFAFF) ||
      (rune >= 0xFE10 && rune <= 0xFE6F) ||
      (rune >= 0xFF00 && rune <= 0xFF60) ||
      (rune >= 0xFFE0 && rune <= 0xFFE6) ||
      rune >= 0x1F000;

  double _maxCodeLineWidth(
    BuildContext context,
    TextStyle codeStyle,
  ) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final key = (_lines, widget.fontSize, scaler, direction);
    if (_widthCacheKey == key) return _cachedMaxLineWidth;
    var widest = '';
    var bestScore = -1;
    for (final line in _lines) {
      final len = line.length;
      if (len * 4 <= bestScore) continue;
      var hasSpecial = false;
      for (var i = 0; i < len; i++) {
        final cu = line.codeUnitAt(i);
        if (cu == 0x09 || cu >= 0x1100) {
          hasSpecial = true;
          break;
        }
      }
      if (!hasSpecial) {
        if (len > bestScore) {
          bestScore = len;
          widest = line;
        }
        continue;
      }
      var score = 0;
      for (final rune in line.runes) {
        if (rune == 0x09) {
          score += 4 - (score % 4);
        } else if (_isWideRune(rune)) {
          score += 2;
        } else {
          score += 1;
        }
      }
      if (score > bestScore) {
        bestScore = score;
        widest = line;
      }
    }
    final measurable = widest.contains('\t')
        ? widest.replaceAll('\t', '    ')
        : widest;
    final width = measurable.isEmpty
        ? 0.0
        : TextPainter.computeWidth(
            text: TextSpan(text: measurable, style: codeStyle),
            textDirection: direction,
            textScaler: scaler,
          );
    _widthCacheKey = key;
    _cachedMaxLineWidth = width + 32;
    return _cachedMaxLineWidth;
  }

  List<TextSpan> _highlightLineMatches(
    String line,
    List<TextSpan> spans,
    Pattern? pattern,
    Color matchBg,
  ) {
    if (pattern == null || line.isEmpty) return spans;
    final matches = pattern.allMatches(line).toList();
    if (matches.isEmpty) return spans;
    final out = <TextSpan>[];
    var cursor = 0;
    var matchIdx = 0;
    for (final sp in spans) {
      final t = sp.text ?? '';
      final spStart = cursor;
      final spEnd = cursor + t.length;
      cursor = spEnd;
      if (t.isEmpty) {
        out.add(sp);
        continue;
      }
      var localPos = 0;
      while (matchIdx < matches.length && matches[matchIdx].end <= spStart) {
        matchIdx++;
      }
      for (var i = matchIdx; i < matches.length; i++) {
        final m = matches[i];
        if (m.start >= spEnd) break;
        final hiStart = math.max(m.start, spStart) - spStart;
        final hiEnd = math.min(m.end, spEnd) - spStart;
        if (hiStart > localPos) {
          out.add(TextSpan(text: t.substring(localPos, hiStart), style: sp.style));
        }
        out.add(
          TextSpan(
            text: t.substring(hiStart, hiEnd),
            style: (sp.style ?? const TextStyle()).copyWith(
              backgroundColor: matchBg,
            ),
          ),
        );
        localPos = hiEnd;
      }
      if (localPos < t.length) {
        out.add(TextSpan(text: t.substring(localPos), style: sp.style));
      }
    }
    return out;
  }

  void _scheduleScrollToHighlight() {
    final targetLine = widget.highlightStartLine;
    if (targetLine == null || targetLine <= 1) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scrollCtrl.hasClients) return;
      final desired = ((targetLine - 4).clamp(0, 1000000) * _lineHeight);
      final clamped = desired.clamp(0.0, scrollCtrl.position.maxScrollExtent);
      if (MediaQuery.disableAnimationsOf(context)) {
        scrollCtrl.jumpTo(clamped);
        return;
      }
      scrollCtrl.animateTo(
        clamped,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  void dispose() {
    commentCtrl.dispose();
    scrollCtrl.dispose();
    hScrollCtrl.dispose();
    super.dispose();
  }

  void submitComment() {
    final line = _commentingLine;
    final text = commentCtrl.text.trim();
    if (line != null && text.isNotEmpty) {
      widget.onAddLineComment?.call(line, text);
    }
    setState(() {
      _commentingLine = null;
      commentCtrl.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final lang = languageFromPath(widget.filePath);
    final lines = _lines;
    final lineHeight = _lineHeight;
    final gutterWidth = lineNumberWidth(context, lines.length, widget.fontSize - 1);
    final hiStart = widget.highlightStartLine;
    final hiEnd = widget.highlightEndLine ?? hiStart;
    final matchBg = scheme.primary.withValues(alpha: 0.32);

    final gutterStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize - 1,
      height: codeHeight,
      color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final codeStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: codeHeight,
    );

    final contentWidth =
        gutterWidth + 36 + _maxCodeLineWidth(context, codeStyle);

    return SelectionArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final viewportWidth = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : contentWidth;
          final totalWidth = math.max(viewportWidth, contentWidth);
          return SingleChildScrollView(
            controller: hScrollCtrl,
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: totalWidth,
              child: ListView.builder(
                controller: scrollCtrl,
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: lines.length,
                itemExtent: _commentingLine == null ? lineHeight : null,
                itemBuilder: (context, i) {
                  final lineNo = i + 1;
                  final isCommenting = _commentingLine == lineNo;
                  final isHighlighted =
                      hiStart != null &&
                      hiEnd != null &&
                      lineNo >= hiStart &&
                      lineNo <= hiEnd;
                  final isAdded = widget.addedLineNumbers.contains(lineNo);
                  final highlightedSpans = highlightCodeLineCached(
                    lines[i],
                    brightness: brightness,
                    baseStyle: codeStyle,
                    language: lang,
                  );
                  final row = Container(
                    height: lineHeight,
                    color: isHighlighted
                        ? scheme.primary.withValues(alpha: 0.16)
                        : null,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectionContainer.disabled(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 3,
                                height: lineHeight,
                                margin: const EdgeInsets.only(right: 4),
                                decoration: BoxDecoration(
                                  color: isAdded
                                      ? diffAddedForeground(scheme.brightness)
                                      : (isHighlighted
                                          ? scheme.primary
                                          : Colors.transparent),
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                              Tooltip(
                                message: widget.onAddLineComment != null
                                    ? context.tr('Comment on line {0}', [lineNo])
                                    : '',
                                waitDuration: const Duration(milliseconds: 500),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(4),
                                  onTap: widget.onAddLineComment == null
                                      ? null
                                      : () => setState(() {
                                            if (_commentingLine == lineNo) {
                                              _commentingLine = null;
                                            } else {
                                              _commentingLine = lineNo;
                                              commentCtrl.clear();
                                              widget.onStartLineComment?.call();
                                            }
                                          }),
                                  child: SizedBox(
                                    width: gutterWidth,
                                    child: Text(
                                      '$lineNo',
                                      textAlign: TextAlign.right,
                                      style: isCommenting || isHighlighted
                                          ? gutterStyle.copyWith(
                                              color: scheme.primary,
                                              fontWeight: FontWeight.w700,
                                            )
                                          : gutterStyle,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text.rich(
                            TextSpan(
                              children: _highlightLineMatches(
                                lines[i],
                                highlightedSpans,
                                widget.searchPattern,
                                matchBg,
                              ),
                            ),
                            softWrap: false,
                            overflow: TextOverflow.visible,
                          ),
                        ),
                      ],
                    ),
                  );
                  if (!isCommenting) return row;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      row,
                      DiffLineComment(
                        lineNo: lineNo,
                        controller: commentCtrl,
                        onSubmit: submitComment,
                        onCancel: () => setState(() => _commentingLine = null),
                      ),
                    ],
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }
}
