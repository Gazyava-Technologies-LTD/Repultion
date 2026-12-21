import 'package:material_ui/material_ui.dart';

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
    this.onStartLineComment,
    this.onAddLineComment,
  });

  final String content;
  final String filePath;
  final double fontSize;
  final int? highlightStartLine;
  final int? highlightEndLine;
  final Set<int> addedLineNumbers;
  final VoidCallback? onStartLineComment;
  final void Function(int lineNumber, String comment)? onAddLineComment;

  @override
  State<HighlightedCodeViewer> createState() => _HighlightedCodeViewerState();
}

class _HighlightedCodeViewerState extends State<HighlightedCodeViewer> {
  int? _commentingLine;
  final TextEditingController commentCtrl = TextEditingController();
  final ScrollController scrollCtrl = ScrollController();
  late List<String> _lines;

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
    }
    if (oldWidget.filePath != widget.filePath ||
        oldWidget.highlightStartLine != widget.highlightStartLine) {
      _scheduleScrollToHighlight();
    }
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

    return SelectionArea(
      child: ListView.builder(
        controller: scrollCtrl,
        padding: const EdgeInsets.symmetric(vertical: 8),
        itemCount: lines.length,
        itemExtent: _commentingLine == null ? lineHeight : null,
        itemBuilder: (context, i) {
          final lineNo = i + 1;
          final isCommenting = _commentingLine == lineNo;
          final isHighlighted =
              hiStart != null && hiEnd != null && lineNo >= hiStart && lineNo <= hiEnd;
          final isAdded = widget.addedLineNumbers.contains(lineNo);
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
                            ? 'Comment on line $lineNo'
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
                      children: highlightCodeLineCached(
                        lines[i],
                        brightness: brightness,
                        baseStyle: codeStyle,
                        language: lang,
                      ),
                    ),
                    softWrap: false,
                    overflow: TextOverflow.clip,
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
    );
  }
}
