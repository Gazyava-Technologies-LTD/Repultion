import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/strings.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../file_icon.dart';

import '../code/metrics.dart';
import 'colors.dart';
import '../code/highlighting.dart';
import 'computation.dart';
import 'line.dart';

/// Immutable descriptor for one file inside [VirtualizedReviewDiffList].
class ReviewDiffFile {
  const ReviewDiffFile({
    required this.uri,
    required this.filePath,
    required this.fileName,
    required this.displayDir,
    required this.diff,
    required this.collapsed,
    this.accepted = false,
    this.loading = false,
    this.customCardBuilder,
  });

  final String uri;
  final String filePath;
  final String fileName;
  final String displayDir;
  final ComputedDiff diff;
  final bool collapsed;
  final bool accepted;
  final bool loading;
  final WidgetBuilder? customCardBuilder;
}

/// High-performance virtualized multi-file stacked diff viewer for Antigravity 2.0
/// Review mode. Uses a single [CustomScrollView] with one [SliverList.builder]
/// per file so Flutter only mounts the ~35-50 visible rows on screen regardless
/// of how many files or thousands of lines changed.
class VirtualizedReviewDiffList extends StatefulWidget {
  const VirtualizedReviewDiffList({
    super.key,
    required this.files,
    required this.fontSize,
    required this.expandAllHunks,
    required this.onToggleFileCollapse,
    required this.onOpenFile,
    required this.onCopyPath,
    required this.onAddLineComment,
    this.onAddRemovedLineComment,
    this.onStartLineComment,
    this.onAcceptFile,
    this.onRevertFile,
    this.onRevertHunk,
    this.scrollController,
    this.padding = EdgeInsets.zero,
    this.wrapLines = false,
  });

  final List<ReviewDiffFile> files;
  final double fontSize;
  final bool expandAllHunks;
  final ValueChanged<String> onToggleFileCollapse;
  final ValueChanged<String> onOpenFile;
  final ValueChanged<String> onCopyPath;
  final VoidCallback? onStartLineComment;
  final void Function(String uri, String filePath, int lineNumber, String comment)
      onAddLineComment;
  final void Function(String uri, String filePath, int lineNumber, String comment)?
      onAddRemovedLineComment;
  final ValueChanged<String>? onAcceptFile;
  final ValueChanged<String>? onRevertFile;
  final void Function(String uri, int hunkIndex)? onRevertHunk;
  final ScrollController? scrollController;
  final EdgeInsets padding;
  final bool wrapLines;

  @override
  State<VirtualizedReviewDiffList> createState() =>
      VirtualizedReviewDiffListState();
}

class VirtualizedReviewDiffListState extends State<VirtualizedReviewDiffList> {
  double get _headerHeight =>
      math.max(36, MediaQuery.textScalerOf(context).scale(16) + 8);
  double get _collapsedBarHeight =>
      math.max(28, MediaQuery.textScalerOf(context).scale(16) + 10);
  double get _hunkHeaderHeight =>
      math.max(24, MediaQuery.textScalerOf(context).scale(11) + 12);
  static const double _kFileGap = 10.0;

  late final ScrollController scrollCtrl;
  bool _ownsScrollCtrl = false;
  final Map<String, Set<int>> _expandedHunksByUri = {};
  final Map<String, Map<int, ({int top, int bottom})>> _partialHunksByUri = {};
  int _expansionRevision = 0;
  final Map<
    String,
    ({
      ComputedDiff diff,
      bool collapsed,
      bool expandAll,
      int rev,
      bool hasHunkRevert,
      String lang,
      List<DiffRow> visible,
      Map<int, int> hunkStarts,
    })
  >
  _fileLayoutCache = {};
  ({
    int filesCount,
    int totalRows,
    double fontSize,
    double textScale,
    double boxWidth,
    double maxScroll,
  })?
  _hScrollCache;
  final Map<String, ({ComputedDiff diff, Set<int> indices})>
      _acceptedHunksByUri = {};
  ({
    String uri,
    DiffRowKind kind,
    int? oldLine,
    int? newLine,
    int lineNo,
  })? commentTarget;
  final TextEditingController commentCtrl = TextEditingController();
  final ValueNotifier<double> _hScrollOffset = ValueNotifier<double>(0.0);

  double get _rowHeight => codeLineHeight(context, widget.fontSize) + 2;

  double get _gutterWidth {
    final longest = widget.files.fold<int>(
      0,
      (count, file) => math.max(count, file.diff.rawRows.length),
    );
    return lineNumberWidth(context, longest, widget.fontSize - 1);
  }

  @override
  void initState() {
    super.initState();
    if (widget.scrollController != null) {
      scrollCtrl = widget.scrollController!;
    } else {
      scrollCtrl = ScrollController();
      _ownsScrollCtrl = true;
    }
  }

  @override
  void didUpdateWidget(covariant VirtualizedReviewDiffList oldWidget) {
    super.didUpdateWidget(oldWidget);
    for (final file in widget.files) {
      final accepted = _acceptedHunksByUri[file.uri];
      if (accepted != null && !identical(accepted.diff, file.diff)) {
        _acceptedHunksByUri.remove(file.uri);
      }
    }
    if (oldWidget.expandAllHunks != widget.expandAllHunks &&
        !widget.expandAllHunks) {
      _expandedHunksByUri.clear();
      _partialHunksByUri.clear();
      _expansionRevision++;
    }
    _hScrollCache = null;
    if (_fileLayoutCache.length > widget.files.length + 16) {
      final activeUris = {for (final f in widget.files) f.uri};
      _fileLayoutCache.removeWhere((uri, _) => !activeUris.contains(uri));
    }
    if (commentTarget != null) {
      final target = commentTarget!;
      final stillValid = widget.files.any(
        (f) =>
            f.uri == target.uri &&
            !f.collapsed &&
            f.diff.rawRows.any(
              (r) =>
                  r.kind == target.kind &&
                  r.oldLine == target.oldLine &&
                  r.newLine == target.newLine,
            ),
      );
      if (!stillValid) {
        commentTarget = null;
      }
    }
  }

  @override
  void dispose() {
    commentCtrl.dispose();
    _hScrollOffset.dispose();
    if (_ownsScrollCtrl) {
      scrollCtrl.dispose();
    }
    super.dispose();
  }

  ({
    String lang,
    List<DiffRow> visible,
    Map<int, int> hunkStarts,
  })
  _fileLayoutFor(ReviewDiffFile f) {
    final hasHunkRevert = widget.onRevertHunk != null;
    final cached = _fileLayoutCache[f.uri];
    if (cached != null &&
        identical(cached.diff, f.diff) &&
        cached.collapsed == f.collapsed &&
        cached.expandAll == widget.expandAllHunks &&
        cached.rev == _expansionRevision &&
        cached.hasHunkRevert == hasHunkRevert) {
      return (
        lang: cached.lang,
        visible: cached.visible,
        hunkStarts: cached.hunkStarts,
      );
    }
    final lang = languageFromPath(f.filePath);
    final List<DiffRow> visible;
    if (f.collapsed) {
      visible = const [];
    } else if (widget.expandAllHunks) {
      visible = f.diff.rawRows;
    } else {
      visible = f.diff.buildVisibleRows(
        expandedHunks: _expandedHunksByUri[f.uri] ?? const {},
        partialHunkExpansions: _partialHunksByUri[f.uri] ?? const {},
      );
    }
    final hunkStarts = <int, int>{};
    if (hasHunkRevert && visible.isNotEmpty) {
      var hIdx = 0;
      var inChange = false;
      for (var vi = 0; vi < visible.length; vi++) {
        final k = visible[vi].kind;
        if (k == DiffRowKind.added || k == DiffRowKind.removed) {
          if (!inChange) {
            hunkStarts[vi] = hIdx++;
            inChange = true;
          }
        } else {
          inChange = false;
        }
      }
    }
    _fileLayoutCache[f.uri] = (
      diff: f.diff,
      collapsed: f.collapsed,
      expandAll: widget.expandAllHunks,
      rev: _expansionRevision,
      hasHunkRevert: hasHunkRevert,
      lang: lang,
      visible: visible,
      hunkStarts: hunkStarts,
    );
    return (lang: lang, visible: visible, hunkStarts: hunkStarts);
  }

  double _maxHorizontalScroll(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final boxWidth =
        (context.findRenderObject() as RenderBox?)?.size.width ?? -1.0;
    var totalRows = 0;
    for (final f in widget.files) {
      if (!f.collapsed) totalRows += f.diff.rawRows.length;
    }
    final hit = _hScrollCache;
    if (hit != null &&
        hit.filesCount == widget.files.length &&
        hit.totalRows == totalRows &&
        hit.fontSize == widget.fontSize &&
        hit.textScale == textScale &&
        hit.boxWidth == boxWidth) {
      return hit.maxScroll;
    }

    var longest = '';
    for (final f in widget.files) {
      if (f.collapsed) continue;
      for (final r in f.diff.rawRows) {
        if (r.text.length > longest.length) {
          longest = r.text;
        }
      }
    }
    double maxScroll;
    if (longest.isEmpty) {
      maxScroll = 0.0;
    } else {
      final baseStyle = DefaultTextStyle.of(context).style.merge(
        TextStyle(
          fontFamily: kCodeFontFamily,
          fontSize: widget.fontSize,
          height: codeHeight,
        ),
      );
      final painter = TextPainter(
        text: TextSpan(text: longest, style: baseStyle),
        maxLines: 1,
        textDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      final contentWidth = painter.width;
      painter.dispose();

      if (boxWidth <= 0 || !boxWidth.isFinite) {
        maxScroll = math.max(1600.0, contentWidth);
      } else {
        // Per row: horizontal padding (12), gutter, diff sign and code gap (4).
        final rowInsets =
            16 + _gutterWidth + diffSignWidth(context, widget.fontSize);
        final viewportCodeWidth = math.max(
          0.0,
          boxWidth - widget.padding.horizontal - rowInsets,
        );
        maxScroll = math.max(0.0, contentWidth - viewportCodeWidth + 24.0);
      }
    }
    _hScrollCache = (
      filesCount: widget.files.length,
      totalRows: totalRows,
      fontSize: widget.fontSize,
      textScale: textScale,
      boxWidth: boxWidth,
      maxScroll: maxScroll,
    );
    return maxScroll;
  }

  /// Smoothly scrolls to [uri] in O(N_files) using exact row/header heights
  /// even when the target file is offscreen and not yet mounted.
  void scrollToFile(String uri) {
    if (!scrollCtrl.hasClients) return;
    double offset = widget.padding.top;
    final rowH = _rowHeight;
    final hunkH = _hunkHeaderHeight;
    final collapsedH = _collapsedBarHeight;
    for (final f in widget.files) {
      if (f.uri == uri) break;
      offset += _headerHeight;
      if (!f.collapsed) {
        final (:visible, :hunkStarts, lang: _) = _fileLayoutFor(f);
        for (var i = 0; i < visible.length; i++) {
          final r = visible[i];
          if (r.kind == DiffRowKind.collapsed) {
            offset += collapsedH;
          } else {
            offset += rowH;
            if (hunkStarts.containsKey(i)) offset += hunkH;
          }
        }
        offset += 8.0; // bottom card padding
      }
      offset += _kFileGap;
    }
    final maxExtent = scrollCtrl.position.maxScrollExtent;
    final target = offset.clamp(0.0, maxExtent);
    if (MediaQuery.disableAnimationsOf(context)) {
      scrollCtrl.jumpTo(target);
      return;
    }
    scrollCtrl.animateTo(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void expandPartial(String uri, int hunkId, {bool fromTop = false, int step = 10}) {
    setState(() {
      final map = _partialHunksByUri.putIfAbsent(uri, () => {});
      final cur = map[hunkId] ?? (top: 0, bottom: 0);
      map[hunkId] = fromTop
          ? (top: cur.top + step, bottom: cur.bottom)
          : (top: cur.top, bottom: cur.bottom + step);
      _expansionRevision++;
    });
  }

  void submitComment(ReviewDiffFile file) {
    final target = commentTarget;
    final text = commentCtrl.text.trim();
    if (target != null && target.uri == file.uri && text.isNotEmpty) {
      if (target.kind == DiffRowKind.removed &&
          widget.onAddRemovedLineComment != null) {
        widget.onAddRemovedLineComment!(
          file.uri,
          file.filePath,
          target.lineNo,
          text,
        );
      } else {
        widget.onAddLineComment(file.uri, file.filePath, target.lineNo, text);
      }
    }
    setState(() {
      commentTarget = null;
      commentCtrl.clear();
    });
  }

  Widget _buildFileHeader(BuildContext context, ReviewDiffFile f) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final radius = f.collapsed
        ? BorderRadius.circular(12)
        : const BorderRadius.vertical(top: Radius.circular(12));

    return Material(
      color: scheme.surfaceContainer,
      borderRadius: radius,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => widget.onToggleFileCollapse(f.uri),
        child: SizedBox(
          height: _headerHeight,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                Icon(
                  f.collapsed
                      ? Icons.keyboard_arrow_right_rounded
                      : Icons.keyboard_arrow_down_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                AgyFileIcon(f.filePath, size: 15),
                const SizedBox(width: 7),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        flex: 2,
                        child: Text(
                          f.fileName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                      if (f.displayDir.isNotEmpty) ...[
                        const SizedBox(width: 7),
                        Flexible(
                          child: Text(
                            f.displayDir,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.labelSmall?.copyWith(
                              color:
                                  scheme.onSurfaceVariant.withValues(alpha: 0.72),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (f.diff.addedCount > 0)
                  Text(
                    '+${f.diff.addedCount}',
                    style: textTheme.labelSmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      fontWeight: FontWeight.w600,
                      color: diffAddedForeground(scheme.brightness),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                if (f.diff.removedCount > 0) ...[
                  const SizedBox(width: 6),
                  Text(
                    '-${f.diff.removedCount}',
                    style: textTheme.labelSmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      fontWeight: FontWeight.w600,
                      color: diffRemovedForeground(scheme.brightness),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                _ReviewFileActions(
                  f: f,
                  onAcceptFile: widget.onAcceptFile == null
                      ? null
                      : () => widget.onAcceptFile!(f.uri),
                  onRevertFile: widget.onRevertFile == null
                      ? null
                      : () => widget.onRevertFile!(f.uri),
                  onCopyPath: () => widget.onCopyPath(f.filePath),
                  onOpenFile: () => widget.onOpenFile(f.uri),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget buildCollapsedBar(BuildContext context, String uri, DiffRow row) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final showStepButtons = row.collapsedCount > 10;

    return Container(
      height: _collapsedBarHeight,
      color: scheme.surface,
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Container(
        color: scheme.surfaceContainerHigh.withValues(alpha: 0.55),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Flexible(
              child: InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () => setState(() {
                  _expandedHunksByUri.putIfAbsent(uri, () => {}).add(row.hunkId);
                  _expansionRevision++;
                }),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.unfold_more_rounded,
                        size: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          context.tr(row.collapsedCount == 1 ? '+{0} more line' : '+{0} more lines', [row.collapsedCount]),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (showStepButtons) ...[
              const SizedBox(width: 10),
              if (row.hasUpperContext)
                _stepPill(
                  context,
                  label: '+10',
                  tooltip: context.tr('Show 10 lines down'),
                  onTap: () => expandPartial(uri, row.hunkId, fromTop: true),
                ),
              if (row.hasUpperContext && row.hasLowerContext)
                const SizedBox(width: 4),
              if (row.hasLowerContext)
                _stepPill(
                  context,
                  label: '↑10',
                  tooltip: context.tr('Show 10 lines up'),
                  onTap: () => expandPartial(uri, row.hunkId, fromTop: false),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _stepPill(
    BuildContext context, {
    required String label,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontSize: 10,
                  fontFamily: kCodeFontFamily,
                  color: scheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
          ),
        ),
      ),
    );
  }

  void _appendReviewFile(
    BuildContext context,
    ReviewDiffFile f,
    List<Widget> slivers, {
    required EdgeInsets hPad,
    required ({
      ColorScheme scheme,
      Brightness brightness,
      Color added,
      Color removed,
      Color addedFg,
      Color removedFg,
      Color addedWordHi,
      Color removedWordHi,
    })
    colors,
    required double gutterWidth,
    required double signWidth,
    required TextStyle gutterStyle,
    required TextStyle codeStyle,
    required double rowH,
    required double collapsedBarH,
    required double hunkHeaderH,
  }) {
    final scheme = colors.scheme;
    if (f.customCardBuilder != null) {
      slivers.add(
        SliverPadding(
          padding: hPad,
          sliver: SliverToBoxAdapter(child: f.customCardBuilder!(context)),
        ),
      );
      slivers.add(const SliverToBoxAdapter(child: SizedBox(height: _kFileGap)));
      return;
    }
    final (:lang, :visible, hunkStarts: hunkStartRowToIdx) = _fileLayoutFor(f);
    final acceptedHunkIndices = _acceptedHunksByUri[f.uri]?.indices;
    final hasActiveCommentInFile = commentTarget?.uri == f.uri;
    slivers.add(
      SliverPadding(
        padding: hPad,
        sliver: SliverToBoxAdapter(child: _buildFileHeader(context, f)),
      ),
    );
    if (!f.collapsed && f.loading) {
      slivers.add(
        SliverPadding(
          padding: hPad,
          sliver: SliverToBoxAdapter(
            child: Container(
              height: 44,
              decoration: BoxDecoration(
                color: scheme.surface,
                borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(12),
                ),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: scheme.primary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    context.tr('Computing diff…'),
                    style: Theme.of(context).textTheme.labelSmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    } else if (!f.collapsed && visible.isNotEmpty) {
      Widget buildItem(BuildContext context, int idx) {
        final row = visible[idx];
        if (row.kind == DiffRowKind.collapsed) {
          return buildCollapsedBar(context, f.uri, row);
        }
        final hunk = hunkStartRowToIdx[idx];
        return _reviewRow(
          f,
          row,
          hunk: hunk,
          hunkAccepted:
              hunk != null && (acceptedHunkIndices?.contains(hunk) ?? false),
          lang: lang,
          colors: colors,
          gutterWidth: gutterWidth,
          signWidth: signWidth,
          gutterStyle: gutterStyle,
          codeStyle: codeStyle,
          rowH: rowH,
          hunkHeaderH: hunkHeaderH,
        );
      }

      slivers.add(
        SliverPadding(
          padding: hPad,
          sliver: hasActiveCommentInFile || widget.wrapLines
              ? SliverList.builder(
                  itemCount: visible.length,
                  addAutomaticKeepAlives: false,
                  addRepaintBoundaries: false,
                  itemBuilder: buildItem,
                )
              : SliverVariedExtentList.builder(
                  itemCount: visible.length,
                  addAutomaticKeepAlives: false,
                  addRepaintBoundaries: false,
                  itemExtentBuilder: (idx, _) {
                    if (idx < 0 || idx >= visible.length) return null;
                    final row = visible[idx];
                    if (row.kind == DiffRowKind.collapsed) {
                      return collapsedBarH;
                    }
                    final hasHunkHeader =
                        widget.onRevertHunk != null &&
                        hunkStartRowToIdx.containsKey(idx);
                    return hasHunkHeader ? rowH + hunkHeaderH : rowH;
                  },
                  itemBuilder: buildItem,
                ),
        ),
      );
      slivers.add(
        SliverPadding(
          padding: hPad,
          sliver: SliverToBoxAdapter(
            child: Container(
              height: 8,
              decoration: BoxDecoration(
                color: scheme.surface,
                borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(12),
                ),
              ),
            ),
          ),
        ),
      );
    }
    slivers.add(const SliverToBoxAdapter(child: SizedBox(height: _kFileGap)));
  }

  Widget _reviewRow(
    ReviewDiffFile f,
    DiffRow row, {
    required int? hunk,
    required bool hunkAccepted,
    required String lang,
    required ({
      ColorScheme scheme,
      Brightness brightness,
      Color added,
      Color removed,
      Color addedFg,
      Color removedFg,
      Color addedWordHi,
      Color removedWordHi,
    })
    colors,
    required double gutterWidth,
    required double signWidth,
    required TextStyle gutterStyle,
    required TextStyle codeStyle,
    required double rowH,
    required double hunkHeaderH,
  }) {
    final scheme = colors.scheme;
    final bg = switch (row.kind) {
      DiffRowKind.added => colors.added,
      DiffRowKind.removed => colors.removed,
      _ => scheme.surface,
    };
    final sign = switch (row.kind) {
      DiffRowKind.added => '+',
      DiffRowKind.removed => '-',
      _ => ' ',
    };
    final signColor = switch (row.kind) {
      DiffRowKind.added => colors.addedFg,
      DiffRowKind.removed => colors.removedFg,
      _ => Colors.transparent,
    };
    final wordHiBg = switch (row.kind) {
      DiffRowKind.added => colors.addedWordHi,
      DiffRowKind.removed => colors.removedWordHi,
      _ => null,
    };
    final lineNo = row.newLine ?? row.oldLine;
    final isCommenting =
        lineNo != null &&
        commentTarget?.uri == f.uri &&
        commentTarget?.kind == row.kind &&
        commentTarget?.oldLine == row.oldLine &&
        commentTarget?.newLine == row.newLine;

    final diffLineRow = DiffLineRow(
      row: row,
      bg: bg,
      wordHighlightBg: wordHiBg,
      hScrollOffset: _hScrollOffset,
      sign: sign,
      signColor: signColor,
      lineNo: lineNo,
      canComment: lineNo != null,
      isCommenting: isCommenting,
      brightness: colors.brightness,
      lang: lang,
      gutterWidth: gutterWidth,
      signWidth: signWidth,
      primaryColor: scheme.primary,
      onPrimaryColor: scheme.onPrimary,
      gutterStyle: gutterStyle,
      codeStyle: codeStyle,
      height: rowH,
      wrapLines: widget.wrapLines,
      onToggleComment: lineNo != null
          ? () => setState(() {
              if (isCommenting) {
                commentTarget = null;
              } else {
                commentTarget = (
                  uri: f.uri,
                  kind: row.kind,
                  oldLine: row.oldLine,
                  newLine: row.newLine,
                  lineNo: lineNo,
                );
                commentCtrl.clear();
                widget.onStartLineComment?.call();
              }
            })
          : null,
    );

    final showHunkHeader = hunk != null && widget.onRevertHunk != null;
    if (!showHunkHeader && !isCommenting) {
      return diffLineRow;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showHunkHeader)
          _ReviewHunkActions(
            index: hunk,
            height: hunkHeaderH,
            hunkAccepted: hunkAccepted,
            onAccept: () => setState(() {
              final set = _acceptedHunksByUri
                  .putIfAbsent(f.uri, () => (diff: f.diff, indices: <int>{}))
                  .indices;
              if (!set.add(hunk)) {
                set.remove(hunk);
              }
            }),
            onRevert: () => widget.onRevertHunk!(f.uri, hunk),
          ),
        diffLineRow,
        if (isCommenting)
          ColoredBox(
            color: scheme.surface,
            child: DiffLineComment(
              lineNo: lineNo,
              controller: commentCtrl,
              onSubmit: () => submitComment(f),
              onCancel: () => setState(() => commentTarget = null),
              isOriginalLine: row.kind == DiffRowKind.removed,
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final addedBg = addedDiffBackground(scheme);
    final removedBg = removedDiffBackground(scheme);
    final gutterStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize - 1,
      height: codeHeight,
      color: scheme.onSurfaceVariant,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final codeStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: codeHeight,
    );
    final rowH = _rowHeight;
    final collapsedBarH = _collapsedBarHeight;
    final hunkHeaderH = _hunkHeaderHeight;
    final gutterWidth = _gutterWidth;
    final signWidth = diffSignWidth(context, widget.fontSize);
    final hPad = EdgeInsets.only(
      left: widget.padding.left,
      right: widget.padding.right,
    );

    final slivers = <Widget>[
      if (widget.padding.top > 0)
        SliverToBoxAdapter(child: SizedBox(height: widget.padding.top)),
    ];

    final colors = (
      scheme: scheme,
      brightness: brightness,
      added: addedBg,
      removed: removedBg,
      addedFg: diffAddedForeground(brightness),
      removedFg: diffRemovedForeground(brightness),
      addedWordHi: brightness == Brightness.dark
          ? const Color(0xFF2EA043).withValues(alpha: 0.30)
          : const Color(0xFF86EFAC).withValues(alpha: 0.72),
      removedWordHi: brightness == Brightness.dark
          ? const Color(0xFFF85149).withValues(alpha: 0.30)
          : const Color(0xFFFCA5A5).withValues(alpha: 0.72),
    );
    for (final file in widget.files) {
      _appendReviewFile(
        context,
        file,
        slivers,
        hPad: hPad,
        colors: colors,
        gutterWidth: gutterWidth,
        signWidth: signWidth,
        gutterStyle: gutterStyle,
        codeStyle: codeStyle,
        rowH: rowH,
        collapsedBarH: collapsedBarH,
        hunkHeaderH: hunkHeaderH,
      );
    }

    if (widget.padding.bottom > 0) {
      slivers.add(
        SliverToBoxAdapter(child: SizedBox(height: widget.padding.bottom)),
      );
    }

    return Listener(
      onPointerSignal: (signal) {
        if (signal is PointerScrollEvent) {
          final isShift = HardwareKeyboard.instance.isShiftPressed;
          final dx = signal.scrollDelta.dx != 0
              ? signal.scrollDelta.dx
              : (isShift ? signal.scrollDelta.dy : 0.0);
          if (dx != 0) {
            final maxScroll = _maxHorizontalScroll(context);
            _hScrollOffset.value =
                (_hScrollOffset.value + dx).clamp(0.0, maxScroll);
          }
        }
      },
      child: SelectionArea(
        child: CustomScrollView(
          controller: scrollCtrl,
          slivers: slivers,
        ),
      ),
    );
  }
}

class _ReviewFileActions extends StatelessWidget {
  const _ReviewFileActions({
    required this.f,
    required this.onAcceptFile,
    required this.onRevertFile,
    required this.onCopyPath,
    required this.onOpenFile,
  });

  final ReviewDiffFile f;
  final VoidCallback? onAcceptFile;
  final VoidCallback? onRevertFile;
  final VoidCallback onCopyPath;
  final VoidCallback onOpenFile;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (onAcceptFile != null) ...[
          const SizedBox(width: 6),
          Tooltip(
            message: f.accepted ? context.tr('Accepted (click to unmark)') : context.tr('Accept file'),
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => onAcceptFile!(),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  f.accepted ? Icons.check_circle_rounded : Icons.check_rounded,
                  size: 14,
                  color: f.accepted
                      ? diffAddedForeground(scheme.brightness)
                      : scheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
        if (onRevertFile != null) ...[
          const SizedBox(width: 2),
          Tooltip(
            message: context.tr('Revert file changes'),
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => onRevertFile!(),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  Icons.undo_rounded,
                  size: 14,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
        const SizedBox(width: 4),
        Tooltip(
          message: context.tr('Copy path'),
          child: InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: onCopyPath,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(
                Icons.content_copy_rounded,
                size: 13,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
        const SizedBox(width: 2),
        Tooltip(
          message: context.tr('Open file'),
          child: InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: onOpenFile,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(
                Icons.open_in_new_rounded,
                size: 13,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ReviewHunkActions extends StatelessWidget {
  const _ReviewHunkActions({
    required this.index,
    required this.height,
    required this.hunkAccepted,
    required this.onAccept,
    required this.onRevert,
  });

  final int index;
  final double height;
  final bool hunkAccepted;
  final VoidCallback onAccept;
  final VoidCallback onRevert;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final added = diffAddedForeground(scheme.brightness);
    final removed = diffRemovedForeground(scheme.brightness);
    return SelectionContainer.disabled(
      child: Container(
        height: height,
        color: scheme.surfaceContainerLow,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.centerLeft,
        child: LayoutBuilder(
          builder: (context, constraints) => FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: constraints.maxWidth),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    context.tr('Hunk {0}', [index + 1]),
                    maxLines: 1,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontSize: 10.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      InkWell(
                        borderRadius: BorderRadius.circular(5),
                        onTap: onAccept,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                hunkAccepted
                                    ? Icons.check_circle_rounded
                                    : Icons.check_rounded,
                                size: 12,
                                color: added,
                              ),
                              const SizedBox(width: 3),
                              Text(
                                hunkAccepted ? context.tr('Accepted') : context.tr('Accept'),
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(fontSize: 10.5, color: added),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      InkWell(
                        borderRadius: BorderRadius.circular(5),
                        onTap: onRevert,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.undo_rounded, size: 12, color: removed),
                              const SizedBox(width: 3),
                              Text(
                                context.tr('Revert'),
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(fontSize: 10.5, color: removed),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
