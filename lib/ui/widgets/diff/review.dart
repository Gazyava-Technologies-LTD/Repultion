import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart'
    show
        RenderObject,
        RenderSliverMultiBoxAdaptor,
        RenderViewport,
        SliverMultiBoxAdaptorParentData;
import 'package:material_symbols_icons/symbols.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/strings.dart';
import '../../design/loading_indicator.dart';
import '../../design/smooth_scroll.dart';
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
  static const double _kLoadingCardHeight = 44.0;
  static const double _kBottomCapHeight = 8.0;

  final Map<int, GlobalKey> _runSliverKeys = {};
  final Map<String, GlobalKey> _customCardKeys = {};
  List<({int startFile, int endFile, List<int> itemStarts, bool dynamicList, List<double> yStarts, List<double> yEnds})>
  _codeRuns = const [];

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
      int collapsedRowCount,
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

  ({double fontSize, double textScale, double charWidth, double singleLineH})?
  _codeMetricsCache;
  final Map<(String, int, double, double), double> _wrappedRowHeightCache = {};
  double _lastCrossAxisExtent = 0.0;

  double get _rowHeight => codeLineHeight(context, widget.fontSize) + 2;

  ({double charWidth, double singleLineH}) _codeMetricsFor(
    TextStyle codeStyle,
    TextScaler textScaler,
  ) {
    final textScale = textScaler.scale(14) / 14;
    final cached = _codeMetricsCache;
    if (cached != null &&
        cached.fontSize == widget.fontSize &&
        cached.textScale == textScale) {
      return (charWidth: cached.charWidth, singleLineH: cached.singleLineH);
    }
    final tp = TextPainter(
      text: TextSpan(text: 'WWWWWWWWWW', style: codeStyle),
      maxLines: 1,
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
    )..layout();
    final charW = math.max(4.0, tp.width / 10.0);
    final singleH = tp.height;
    tp.dispose();
    _codeMetricsCache = (
      fontSize: widget.fontSize,
      textScale: textScale,
      charWidth: charW,
      singleLineH: singleH,
    );
    return (charWidth: charW, singleLineH: singleH);
  }

  static bool _isPureAscii(String text) {
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) >= 0x80) return false;
    }
    return true;
  }

  double _wrappedRowHeight(
    String text, {
    required double codeMaxWidth,
    required TextStyle codeStyle,
    required TextScaler textScaler,
    required double rowH,
  }) {
    final metrics = _codeMetricsFor(codeStyle, textScaler);
    final minWrapH = math.max(rowH, metrics.singleLineH + 3.0);
    if (text.isEmpty || codeMaxWidth <= 0 || !codeMaxWidth.isFinite) {
      return minWrapH;
    }
    // Fast path: pure-ASCII lines whose conservative ASCII-W width fits
    // strictly on 1 line skip TextPainter; non-ASCII (CJK, emoji, fullwidth)
    // is measured via cached TextPainter so wide glyphs never clip or overlap.
    if (_isPureAscii(text) &&
        text.length * metrics.charWidth <= codeMaxWidth - 8.0) {
      return minWrapH;
    }
    final widthBucket = codeMaxWidth.floor();
    final textScale = textScaler.scale(14) / 14;
    final key = (text, widthBucket, widget.fontSize, textScale);
    final hit = _wrappedRowHeightCache[key];
    if (hit != null) return hit;
    final tp = TextPainter(
      text: TextSpan(text: text, style: codeStyle),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
    )..layout(maxWidth: codeMaxWidth);
    final measured = math.max(minWrapH, tp.height.ceilToDouble() + 3.0);
    tp.dispose();
    if (_wrappedRowHeightCache.length >= 4096) {
      _wrappedRowHeightCache.clear();
    }
    return _wrappedRowHeightCache[key] = measured;
  }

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
      scrollCtrl = SmoothScrollController();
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
    int collapsedRowCount,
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
        collapsedRowCount: cached.collapsedRowCount,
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
    var collapsedRowCount = 0;
    if (visible.isNotEmpty) {
      var hIdx = 0;
      var inChange = false;
      for (var vi = 0; vi < visible.length; vi++) {
        final k = visible[vi].kind;
        if (k == DiffRowKind.collapsed) {
          collapsedRowCount++;
          inChange = false;
        } else if (hasHunkRevert &&
            (k == DiffRowKind.added || k == DiffRowKind.removed)) {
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
      collapsedRowCount: collapsedRowCount,
    );
    return (
      lang: lang,
      visible: visible,
      hunkStarts: hunkStarts,
      collapsedRowCount: collapsedRowCount,
    );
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

  static String _normPath(String path) =>
      Platform.isWindows ? path.replaceAll('\\', '/').toLowerCase() : path;

  static int _runFileIndexForFlatIndex(List<int> itemStarts, int flatIndex) {
    final fileCount = itemStarts.length - 1;
    if (fileCount <= 1) return 0;
    var lo = 0;
    var hi = fileCount - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (itemStarts[mid] <= flatIndex) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  RenderViewport? _findViewport() {
    RenderViewport? viewport;
    void walk(RenderObject object) {
      if (object is RenderViewport) {
        viewport = object;
      } else if (viewport == null) {
        object.visitChildren(walk);
      }
    }

    final root = context.findRenderObject();
    if (root != null) walk(root);
    return viewport;
  }

  /// Returns the URIs of expanded files currently intersecting the visible
  /// viewport (excluding cache-extent-only offscreen items).
  Set<String> visibleExpandedFileUris() {
    final wanted = <String>{};
    if (widget.files.isEmpty || !scrollCtrl.hasClients) return wanted;
    final position = scrollCtrl.position;
    if (!position.hasContentDimensions || !position.hasViewportDimension) {
      return wanted;
    }
    final top = position.pixels;
    final bottom = top + position.viewportDimension;
    // Fast path: single fixed-extent code run covering all files.
    if (_codeRuns.length == 1 &&
        !_codeRuns.first.dynamicList &&
        _codeRuns.first.yStarts.isNotEmpty &&
        _codeRuns.first.startFile == 0 &&
        _codeRuns.first.endFile == widget.files.length) {
      final run = _codeRuns.first;
      var lo = 0;
      var hi = widget.files.length;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (run.yEnds[mid] <= top) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      for (var i = lo; i < widget.files.length; i++) {
        if (run.yStarts[i] >= bottom) break;
        final file = widget.files[i];
        if (!file.collapsed) wanted.add(file.uri);
      }
      return wanted;
    }
    for (var runIdx = 0; runIdx < _codeRuns.length; runIdx++) {
      final run = _codeRuns[runIdx];
      final ro = _runSliverKeys[runIdx]?.currentContext?.findRenderObject();
      if (ro is! RenderSliverMultiBoxAdaptor) continue;
      final paintExtent = ro.geometry?.paintExtent ?? 0.0;
      if (paintExtent <= 0) continue;
      var child = ro.firstChild;
      while (child != null) {
        final pos = ro.childMainAxisPosition(child);
        final extent = child.size.height;
        if (pos + extent > 0 && pos < paintExtent) {
          final pd = child.parentData;
          if (pd is SliverMultiBoxAdaptorParentData && pd.index != null) {
            final localFi = _runFileIndexForFlatIndex(
              run.itemStarts,
              pd.index!,
            );
            final fi = run.startFile + localFi;
            if (fi >= run.startFile && fi < run.endFile) {
              final file = widget.files[fi];
              if (!file.collapsed) wanted.add(file.uri);
            }
          }
        }
        child = ro.childAfter(child);
      }
    }
    return wanted;
  }

  /// Smoothly scrolls to [uri] using exact geometry when available, falling
  /// back to precomputed row/header heights when the target file is offscreen.
  void scrollToFile(String uri, {String? filePath}) {
    if (!scrollCtrl.hasClients || widget.files.isEmpty) return;
    final position = scrollCtrl.position;
    if (!position.hasContentDimensions) return;
    final normTarget = filePath == null ? null : _normPath(filePath);
    final idx = widget.files.indexWhere(
      (f) =>
          f.uri == uri ||
          (normTarget != null && _normPath(f.filePath) == normTarget),
    );
    if (idx < 0) return;

    final file = widget.files[idx];
    double? exactOffset;
    if (file.customCardBuilder != null) {
      final sliver = _customCardKeys[file.uri]?.currentContext
          ?.findRenderObject();
      final viewport = _findViewport();
      if (sliver != null && viewport != null) {
        exactOffset = viewport.getOffsetToReveal(sliver, 0.0).offset;
      }
    } else if (_codeRuns.length == 1 &&
        !_codeRuns.first.dynamicList &&
        _codeRuns.first.yStarts.isNotEmpty &&
        _codeRuns.first.startFile == 0 &&
        _codeRuns.first.endFile == widget.files.length) {
      exactOffset = _codeRuns.first.yStarts[idx];
    }

    double offset;
    if (exactOffset != null) {
      offset = exactOffset;
    } else {
      offset = widget.padding.top;
      final rowH = _rowHeight;
      final hunkH = _hunkHeaderHeight;
      final collapsedH = _collapsedBarHeight;
      final wrap = widget.wrapLines;
      final textScaler = MediaQuery.textScalerOf(context);
      final codeStyle = TextStyle(
        fontFamily: kCodeFontFamily,
        fontSize: widget.fontSize,
        height: codeHeight,
      );
      final crossExtent = _lastCrossAxisExtent > 0
          ? _lastCrossAxisExtent
          : ((context.findRenderObject() as RenderBox?)?.size.width ?? 0.0);
      final codeMaxWidth = math.max(
        1.0,
        crossExtent -
            widget.padding.horizontal -
            16.0 -
            _gutterWidth -
            diffSignWidth(context, widget.fontSize),
      );
      for (var fi = 0; fi < idx; fi++) {
        final f = widget.files[fi];
        offset += _headerHeight;
        if (!f.collapsed && f.loading) {
          offset += _kLoadingCardHeight;
        } else if (!f.collapsed) {
          final (:visible, :hunkStarts, :collapsedRowCount, lang: _) =
              _fileLayoutFor(f);
          if (visible.isNotEmpty) {
            if (!wrap) {
              offset +=
                  collapsedRowCount * collapsedH +
                  (visible.length - collapsedRowCount) * rowH +
                  hunkStarts.length * hunkH +
                  _kBottomCapHeight;
            } else {
              for (var ri = 0; ri < visible.length; ri++) {
                final r = visible[ri];
                if (r.kind == DiffRowKind.collapsed) {
                  offset += collapsedH;
                } else {
                  offset += _wrappedRowHeight(
                    r.text,
                    codeMaxWidth: codeMaxWidth,
                    codeStyle: codeStyle,
                    textScaler: textScaler,
                    rowH: rowH,
                  );
                  if (hunkStarts.containsKey(ri)) offset += hunkH;
                }
              }
              offset += _kBottomCapHeight;
            }
          }
        }
        offset += _kFileGap;
      }
    }
    final target = offset.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (MediaQuery.disableAnimationsOf(context)) {
      scrollCtrl.jumpTo(target);
      return;
    }
    final delta = target - position.pixels;
    final viewport = position.hasViewportDimension
        ? position.viewportDimension
        : 800.0;
    // On far jumps across many files, teleport right next to the destination
    // and glide the final 140px smoothly so Flutter never inflates thousands
    // of intermediate code rows that flash past unseen.
    if (delta.abs() > viewport * 1.2) {
      final preTarget = (target - delta.sign * 140.0).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      scrollCtrl.jumpTo(preTarget);
      if ((target - preTarget).abs() > 1.0) {
        scrollCtrl.animateTo(
          target,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
        );
      }
      return;
    }
    scrollCtrl.animateTo(
      target,
      duration: const Duration(milliseconds: 200),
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
      animationDuration: Duration.zero,
      borderRadius: radius,
      clipBehavior: Clip.hardEdge,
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
                      ? Symbols.keyboard_arrow_right_rounded
                      : Symbols.keyboard_arrow_down_rounded,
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
                        Symbols.unfold_more_rounded,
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

  Widget _buildLoadingCard(BuildContext context, ColorScheme scheme) {
    return Container(
      height: _kLoadingCardHeight,
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: const BorderRadius.vertical(
          bottom: Radius.circular(12),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(
        children: [
          AgyLoadingIndicator(
            size: 15,
            strokeWidth: 1.8,
            color: scheme.primary,
          ),
          const SizedBox(width: 10),
          Text(
            context.tr('Computing diff…'),
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomCap(ColorScheme scheme) {
    return Container(
      height: _kBottomCapHeight,
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: const BorderRadius.vertical(
          bottom: Radius.circular(12),
        ),
      ),
    );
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
    required TextStyle addedSignStyle,
    required TextStyle removedSignStyle,
    required TextStyle contextSignStyle,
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
    final signStyle = switch (row.kind) {
      DiffRowKind.added => addedSignStyle,
      DiffRowKind.removed => removedSignStyle,
      _ => contextSignStyle,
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
      signStyle: signStyle,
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
    final headerH = _headerHeight;
    final rowH = _rowHeight;
    final collapsedBarH = _collapsedBarHeight;
    final hunkHeaderH = _hunkHeaderHeight;
    final gutterWidth = _gutterWidth;
    final signWidth = diffSignWidth(context, widget.fontSize);
    final hPad = EdgeInsets.only(
      left: widget.padding.left,
      right: widget.padding.right,
    );

    final colors = (
      scheme: scheme,
      brightness: brightness,
      added: addedBg,
      removed: removedBg,
      addedFg: diffAddedForeground(brightness),
      removedFg: diffRemovedForeground(brightness),
      addedWordHi: diffAddedWordHighlight(brightness),
      removedWordHi: diffRemovedWordHighlight(brightness),
    );
    final addedSignStyle = gutterStyle.copyWith(
      color: colors.addedFg,
      fontWeight: FontWeight.w700,
    );
    final removedSignStyle = gutterStyle.copyWith(
      color: colors.removedFg,
      fontWeight: FontWeight.w700,
    );
    final contextSignStyle = gutterStyle.copyWith(
      color: Colors.transparent,
      fontWeight: FontWeight.w700,
    );

    final files = widget.files;
    final fileLayouts = List<
      ({
        String lang,
        List<DiffRow> visible,
        Map<int, int> hunkStarts,
        int collapsedRowCount,
      })?
    >.filled(files.length, null);
    final slivers = <Widget>[
      if (widget.padding.top > 0)
        SliverToBoxAdapter(child: SizedBox(height: widget.padding.top)),
    ];
    final activeCustomUris = <String>{};
    final runs = <
      ({
        int startFile,
        int endFile,
        List<int> itemStarts,
        bool dynamicList,
        List<double> yStarts,
        List<double> yEnds,
      })
    >[];

    var cursor = 0;
    while (cursor < files.length) {
      final f = files[cursor];
      if (f.customCardBuilder != null) {
        activeCustomUris.add(f.uri);
        final cardKey = _customCardKeys.putIfAbsent(f.uri, () => GlobalKey());
        slivers.add(
          SliverPadding(
            padding: hPad,
            sliver: SliverToBoxAdapter(
              key: cardKey,
              child: f.customCardBuilder!(context),
            ),
          ),
        );
        slivers.add(
          const SliverToBoxAdapter(child: SizedBox(height: _kFileGap)),
        );
        cursor++;
        continue;
      }

      final startFile = cursor;
      while (cursor < files.length && files[cursor].customCardBuilder == null) {
        cursor++;
      }
      final endFile = cursor;
      final runLen = endFile - startFile;
      final itemStarts = List<int>.filled(runLen + 1, 0);
      // Use SliverVariedExtentList even with line-wrapping enabled (falling
      // back to SliverList only while an inline comment input is mounted) so
      // far jumps and scrollbars skip offscreen files in O(1) without ever
      // inflating unseen code rows.
      var dynamicList = false;
      for (var li = 0; li < runLen; li++) {
        final fi = startFile + li;
        final file = files[fi];
        if (commentTarget?.uri == file.uri) dynamicList = true;
        int count;
        if (file.collapsed) {
          count = 2; // header + trailing gap
        } else if (file.loading) {
          count = 3; // header + loading card + trailing gap
        } else {
          final layout = _fileLayoutFor(file);
          fileLayouts[fi] = layout;
          count = layout.visible.isEmpty
              ? 2 // header + trailing gap
              : layout.visible.length + 3; // header + rows + bottom cap + gap
        }
        itemStarts[li + 1] = itemStarts[li] + count;
      }

      List<double> yStarts = const [];
      List<double> yEnds = const [];
      if (!dynamicList &&
          !widget.wrapLines &&
          startFile == 0 &&
          endFile == files.length) {
        yStarts = List<double>.filled(runLen, 0.0);
        yEnds = List<double>.filled(runLen, 0.0);
        var y = widget.padding.top;
        final hasRevertHunk = widget.onRevertHunk != null;
        for (var li = 0; li < runLen; li++) {
          final fi = startFile + li;
          final file = files[fi];
          yStarts[li] = y;
          var h = headerH;
          if (!file.collapsed && file.loading) {
            h += _kLoadingCardHeight;
          } else if (!file.collapsed) {
            final layout = fileLayouts[fi];
            if (layout != null && layout.visible.isNotEmpty) {
              h +=
                  layout.collapsedRowCount * collapsedBarH +
                  (layout.visible.length - layout.collapsedRowCount) * rowH +
                  (hasRevertHunk ? layout.hunkStarts.length * hunkHeaderH : 0) +
                  _kBottomCapHeight;
            }
          }
          yEnds[li] = y + h;
          y += h + _kFileGap;
        }
      }

      final runIdx = runs.length;
      runs.add((
        startFile: startFile,
        endFile: endFile,
        itemStarts: itemStarts,
        dynamicList: dynamicList,
        yStarts: yStarts,
        yEnds: yEnds,
      ));
      final sliverKey = _runSliverKeys.putIfAbsent(runIdx, () => GlobalKey());
      final totalItems = itemStarts.last;

      Widget buildRunItem(BuildContext context, int flatIdx) {
        final li = _runFileIndexForFlatIndex(itemStarts, flatIdx);
        final fi = startFile + li;
        final file = files[fi];
        final local = flatIdx - itemStarts[li];
        final count = itemStarts[li + 1] - itemStarts[li];
        if (local == count - 1) {
          return const SizedBox(height: _kFileGap);
        }
        if (local == 0) {
          return Padding(padding: hPad, child: _buildFileHeader(context, file));
        }
        if (!file.collapsed && file.loading) {
          return Padding(
            padding: hPad,
            child: _buildLoadingCard(context, scheme),
          );
        }
        final layout = fileLayouts[fi] ?? _fileLayoutFor(file);
        final rowIdx = local - 1;
        if (rowIdx >= layout.visible.length) {
          return Padding(padding: hPad, child: _buildBottomCap(scheme));
        }
        final row = layout.visible[rowIdx];
        if (row.kind == DiffRowKind.collapsed) {
          return Padding(
            padding: hPad,
            child: buildCollapsedBar(context, file.uri, row),
          );
        }
        final hunk = layout.hunkStarts[rowIdx];
        final acceptedHunkIndices = _acceptedHunksByUri[file.uri]?.indices;
        return Padding(
          padding: hPad,
          child: _reviewRow(
            file,
            row,
            hunk: hunk,
            hunkAccepted:
                hunk != null && (acceptedHunkIndices?.contains(hunk) ?? false),
            lang: layout.lang,
            colors: colors,
            gutterWidth: gutterWidth,
            signWidth: signWidth,
            gutterStyle: gutterStyle,
            addedSignStyle: addedSignStyle,
            removedSignStyle: removedSignStyle,
            contextSignStyle: contextSignStyle,
            codeStyle: codeStyle,
            rowH: rowH,
            hunkHeaderH: hunkHeaderH,
          ),
        );
      }

      final textScaler = MediaQuery.textScalerOf(context);
      slivers.add(
        dynamicList
            ? SliverList.builder(
                key: sliverKey,
                itemCount: totalItems,
                addAutomaticKeepAlives: false,
                addRepaintBoundaries: false,
                itemBuilder: buildRunItem,
              )
            : SliverVariedExtentList.builder(
                key: sliverKey,
                itemCount: totalItems,
                addAutomaticKeepAlives: false,
                addRepaintBoundaries: false,
                itemExtentBuilder: (flatIdx, dimensions) {
                  if (flatIdx < 0 || flatIdx >= totalItems) return null;
                  final crossExtent = dimensions.crossAxisExtent;
                  if (crossExtent > 0) _lastCrossAxisExtent = crossExtent;
                  final li = _runFileIndexForFlatIndex(itemStarts, flatIdx);
                  final fi = startFile + li;
                  final file = files[fi];
                  final local = flatIdx - itemStarts[li];
                  final count = itemStarts[li + 1] - itemStarts[li];
                  if (local == count - 1) return _kFileGap;
                  if (local == 0) return headerH;
                  if (!file.collapsed && file.loading) {
                    return _kLoadingCardHeight;
                  }
                  final layout = fileLayouts[fi] ?? _fileLayoutFor(file);
                  final rowIdx = local - 1;
                  if (rowIdx >= layout.visible.length) {
                    return _kBottomCapHeight;
                  }
                  final row = layout.visible[rowIdx];
                  if (row.kind == DiffRowKind.collapsed) return collapsedBarH;
                  final hasHunkHeader =
                      widget.onRevertHunk != null &&
                      layout.hunkStarts.containsKey(rowIdx);
                  final effectiveRowH = widget.wrapLines
                      ? _wrappedRowHeight(
                          row.text,
                          codeMaxWidth: math.max(
                            1.0,
                            crossExtent -
                                widget.padding.horizontal -
                                16.0 -
                                gutterWidth -
                                signWidth,
                          ),
                          codeStyle: codeStyle,
                          textScaler: textScaler,
                          rowH: rowH,
                        )
                      : rowH;
                  return hasHunkHeader ? effectiveRowH + hunkHeaderH : effectiveRowH;
                },
                itemBuilder: buildRunItem,
              ),
      );
    }

    _codeRuns = runs;
    _runSliverKeys.removeWhere((k, _) => k >= runs.length);
    _customCardKeys.removeWhere((uri, _) => !activeCustomUris.contains(uri));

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
                  f.accepted ? Symbols.check_circle_rounded : Symbols.check_rounded,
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
                  Symbols.undo_rounded,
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
                Symbols.content_copy_rounded,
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
                Symbols.open_in_new_rounded,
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
        child: Row(
          children: [
            Expanded(
              child: Text(
                context.tr('Hunk {0}', [index + 1]),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontSize: 10.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Row(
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
                                  ? Symbols.check_circle_rounded
                                  : Symbols.check_rounded,
                              size: 12,
                              color: added,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              hunkAccepted
                                  ? context.tr('Accepted')
                                  : context.tr('Accept'),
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
                            Icon(Symbols.undo_rounded, size: 12, color: removed),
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
              ),
            ),
          ],
        ),
      ),
    );
  }
}
