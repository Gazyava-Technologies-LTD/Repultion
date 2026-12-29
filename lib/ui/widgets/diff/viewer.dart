import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../../l10n/strings.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../file_icon.dart';

import '../code/metrics.dart';
import 'colors.dart';
import '../code/highlighting.dart';
import 'computation.dart';
import 'line.dart';

class UnifiedDiffViewer extends StatefulWidget {
  const UnifiedDiffViewer({
    super.key,
    required this.filePath,
    required this.original,
    required this.modified,
    required this.fontSize,
    this.displayDir,
    this.embedded = false,
    this.collapsed = false,
    this.expandAllHunks = false,
    this.precomputedDiff,
    this.onToggleCollapse,
    this.onOpenFile,
    this.onCopyPath,
    this.onAddLineComment,
    this.onAddRemovedLineComment,
  });

  final String filePath;
  final String original;
  final String modified;
  final double fontSize;
  final String? displayDir;
  final bool embedded;
  final bool collapsed;
  final bool expandAllHunks;
  final ComputedDiff? precomputedDiff;
  final VoidCallback? onToggleCollapse;
  final VoidCallback? onOpenFile;
  final VoidCallback? onCopyPath;
  final void Function(int lineNumber, String comment)? onAddLineComment;
  final void Function(int lineNumber, String comment)? onAddRemovedLineComment;

  @override
  State<UnifiedDiffViewer> createState() => _UnifiedDiffViewerState();
}

class _UnifiedDiffViewerState extends State<UnifiedDiffViewer> {
  final Set<int> _expandedHunks = {};
  final Map<int, ({int top, int bottom})> _partialHunks = {};
  late ComputedDiff _diff;
  ({DiffRowKind kind, int? oldLine, int? newLine, int lineNo})?
      commentTarget;
  final TextEditingController commentCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _diff = widget.precomputedDiff ??
        computeUnifiedDiff(widget.original, widget.modified);
  }

  @override
  void dispose() {
    commentCtrl.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant UnifiedDiffViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.precomputedDiff != widget.precomputedDiff ||
        oldWidget.original != widget.original ||
        oldWidget.modified != widget.modified ||
        oldWidget.filePath != widget.filePath) {
      _expandedHunks.clear();
      _partialHunks.clear();
      commentTarget = null;
      _diff = widget.precomputedDiff ??
          computeUnifiedDiff(widget.original, widget.modified);
    }
    if (oldWidget.expandAllHunks != widget.expandAllHunks &&
        !widget.expandAllHunks) {
      _expandedHunks.clear();
      _partialHunks.clear();
    }
  }

  void expandPartial(int hunkId, {bool fromTop = false, int step = 10}) {
    setState(() {
      final cur = _partialHunks[hunkId] ?? (top: 0, bottom: 0);
      _partialHunks[hunkId] = fromTop
          ? (top: cur.top + step, bottom: cur.bottom)
          : (top: cur.top, bottom: cur.bottom + step);
    });
  }

  void submitComment() {
    final target = commentTarget;
    final text = commentCtrl.text.trim();
    if (target != null && text.isNotEmpty) {
      if (target.kind == DiffRowKind.removed &&
          widget.onAddRemovedLineComment != null) {
        widget.onAddRemovedLineComment!(target.lineNo, text);
      } else {
        widget.onAddLineComment?.call(target.lineNo, text);
      }
    }
    setState(() {
      commentTarget = null;
      commentCtrl.clear();
    });
  }

  ({String fileName, String dirPath}) _splitPath() {
    final normalized = widget.filePath.replaceAll('\\', '/');
    final parts = normalized.split('/').where((s) => s.isNotEmpty).toList();
    if (parts.isEmpty) return (fileName: widget.filePath, dirPath: '');
    final fileName = parts.last;
    if (widget.displayDir != null) {
      return (fileName: fileName, dirPath: widget.displayDir!);
    }
    if (parts.length <= 1) return (fileName: fileName, dirPath: '');
    final dirParts = parts.sublist(0, parts.length - 1);
    final shortDir = dirParts.length > 3
        ? dirParts.sublist(dirParts.length - 3).join('/')
        : dirParts.join('/');
    return (fileName: fileName, dirPath: shortDir);
  }

  Widget _buildHeader(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final (:fileName, :dirPath) = _splitPath();

    return Material(
      color: scheme.surfaceContainer,
      child: InkWell(
        onTap: widget.onToggleCollapse,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(
            children: [
              if (widget.onToggleCollapse != null) ...[
                Icon(
                  widget.collapsed
                      ? Symbols.keyboard_arrow_right_rounded
                      : Symbols.keyboard_arrow_down_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
              ],
              AgyFileIcon(widget.filePath, size: 15),
              const SizedBox(width: 7),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      flex: 2,
                      child: Text(
                        fileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                    if (dirPath.isNotEmpty) ...[
                      const SizedBox(width: 7),
                      Flexible(
                        child: Text(
                          dirPath,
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
              if (_diff.addedCount > 0)
                Text(
                  '+${_diff.addedCount}',
                  style: textTheme.labelSmall?.copyWith(
                    fontFamily: kCodeFontFamily,
                    fontWeight: FontWeight.w600,
                    color: diffAddedForeground(scheme.brightness),
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              if (_diff.removedCount > 0) ...[
                const SizedBox(width: 6),
                Text(
                  '-${_diff.removedCount}',
                  style: textTheme.labelSmall?.copyWith(
                    fontFamily: kCodeFontFamily,
                    fontWeight: FontWeight.w600,
                    color: diffRemovedForeground(scheme.brightness),
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              if (widget.onCopyPath != null) ...[
                const SizedBox(width: 6),
                Tooltip(
                  message: context.tr('Copy path'),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: widget.onCopyPath,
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
              ],
              if (widget.onOpenFile != null) ...[
                const SizedBox(width: 2),
                Tooltip(
                  message: context.tr('Open file'),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: widget.onOpenFile,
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
            ],
          ),
        ),
      ),
    );
  }

  Widget buildCollapsedBar(BuildContext context, DiffRow row) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final showStepButtons = row.collapsedCount > 10;

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 3),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      color: scheme.surfaceContainerHigh.withValues(alpha: 0.55),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => setState(() => _expandedHunks.add(row.hunkId)),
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
              _hunkStepButton(
                context,
                label: '+10',
                tooltip: context.tr('Show 10 lines down'),
                onTap: () => expandPartial(row.hunkId, fromTop: true),
              ),
            if (row.hasUpperContext && row.hasLowerContext)
              const SizedBox(width: 4),
            if (row.hasLowerContext)
              _hunkStepButton(
                context,
                label: '↑10',
                tooltip: context.tr('Show 10 lines up'),
                onTap: () => expandPartial(row.hunkId, fromTop: false),
              ),
          ],
        ],
      ),
    );
  }

  Widget _hunkStepButton(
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

  Widget _buildRow(
    BuildContext context, {
    required int index,
    required DiffRow row,
    required Brightness brightness,
    required String lang,
    required Color addedBg,
    required Color removedBg,
    required double gutterWidth,
    required TextStyle gutterStyle,
    required TextStyle codeStyle,
  }) {
    if (row.kind == DiffRowKind.collapsed) {
      return buildCollapsedBar(context, row);
    }

    final scheme = Theme.of(context).colorScheme;
    final bg = switch (row.kind) {
      DiffRowKind.added => addedBg,
      DiffRowKind.removed => removedBg,
      _ => null,
    };
    final sign = switch (row.kind) {
      DiffRowKind.added => '+',
      DiffRowKind.removed => '-',
      _ => ' ',
    };
    final signColor = switch (row.kind) {
      DiffRowKind.added => diffAddedForeground(brightness),
      DiffRowKind.removed => diffRemovedForeground(brightness),
      _ => Colors.transparent,
    };
    final lineNo = row.newLine ?? row.oldLine;
    final canComment =
        lineNo != null &&
        (row.kind == DiffRowKind.removed
            ? (widget.onAddRemovedLineComment != null ||
                widget.onAddLineComment != null)
            : widget.onAddLineComment != null);
    final isCommenting = canComment &&
        commentTarget?.kind == row.kind &&
        commentTarget?.oldLine == row.oldLine &&
        commentTarget?.newLine == row.newLine;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DiffLineRow(
          row: row,
          bg: bg,
          sign: sign,
          signColor: signColor,
          lineNo: lineNo,
          canComment: canComment,
          isCommenting: isCommenting,
          brightness: brightness,
          lang: lang,
          gutterWidth: gutterWidth,
          gutterStyle: gutterStyle,
          codeStyle: codeStyle,
          onToggleComment: canComment
              ? () => setState(() {
                    if (isCommenting) {
                      commentTarget = null;
                    } else {
                      commentTarget = (
                        kind: row.kind,
                        oldLine: row.oldLine,
                        newLine: row.newLine,
                        lineNo: lineNo,
                      );
                      commentCtrl.clear();
                    }
                  })
              : null,
        ),
        if (isCommenting)
          Container(
            margin: const EdgeInsets.fromLTRB(44, 4, 12, 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: scheme.primary.withValues(alpha: 0.45),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: commentCtrl,
                    autofocus: true,
                    onSubmitted: (_) => submitComment(),
                    style: Theme.of(context).textTheme.bodySmall,
                    decoration: InputDecoration(
                      hintText: row.kind == DiffRowKind.removed
                          ? context.tr('Comment on original line {0} for agent…', [lineNo])
                          : context.tr('Comment on line {0} for agent…', [lineNo]),
                      border: InputBorder.none,
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                FilledButton.tonal(
                  onPressed: submitComment,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                  ),
                  child: Text(context.tr('Add')),
                ),
                const SizedBox(width: 2),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  iconSize: 15,
                  onPressed: () => setState(() => commentTarget = null),
                  icon: const Icon(Symbols.close_rounded),
                ),
              ],
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final lang = languageFromPath(widget.filePath);
    final visible = widget.expandAllHunks
        ? _diff.rawRows
        : _diff.buildVisibleRows(
            expandedHunks: _expandedHunks,
            partialHunkExpansions: _partialHunks,
          );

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

    final gutterWidth = lineNumberWidth(
      context,
      _diff.rawRows.length,
      widget.fontSize - 1,
    );
    if (widget.embedded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildHeader(context),
          if (!widget.collapsed)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < visible.length; i++)
                    _buildRow(
                      context,
                      index: i,
                      row: visible[i],
                      brightness: brightness,
                      lang: lang,
                      addedBg: addedBg,
                      removedBg: removedBg,
                      gutterWidth: gutterWidth,
                      gutterStyle: gutterStyle,
                      codeStyle: codeStyle,
                    ),
                ],
              ),
            ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(context),
        if (!widget.collapsed)
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 6),
              itemCount: visible.length,
              itemBuilder: (context, i) => _buildRow(
                context,
                index: i,
                row: visible[i],
                brightness: brightness,
                lang: lang,
                addedBg: addedBg,
                removedBg: removedBg,
                gutterWidth: gutterWidth,
                gutterStyle: gutterStyle,
                codeStyle: codeStyle,
              ),
            ),
          ),
      ],
    );
  }
}
