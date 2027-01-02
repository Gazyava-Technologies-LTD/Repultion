part of '../markdown_view.dart';

class _QuietCopyButton extends StatefulWidget {
  const _QuietCopyButton({required this.text, this.iconOnly = false});

  final String text;
  final bool iconOnly;

  @override
  State<_QuietCopyButton> createState() => _QuietCopyButtonState();
}

class _QuietCopyButtonState extends State<_QuietCopyButton> {
  bool _copied = false;
  Timer? _copyReset;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    _copyReset?.cancel();
    _copyReset = Timer(const Duration(milliseconds: 1600), () {
      setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _copyReset?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final label = _copied ? context.tr('Copied') : context.tr('Copy');
    if (widget.iconOnly) {
      return Tooltip(
        message: label,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: _copy,
          child: Padding(
            padding: const EdgeInsets.all(5),
            child: Icon(
              _copied ? Symbols.check_rounded : Symbols.content_copy_rounded,
              size: 14,
              color: _copied ? scheme.primary : scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: _copy,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _copied ? Symbols.check_rounded : Symbols.content_copy_rounded,
              size: 14,
              color: _copied ? scheme.primary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: textTheme.labelSmall?.copyWith(
                color: _copied ? scheme.primary : scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

@visibleForTesting
Future<bool> launchSafeMarkdownLink(
  String target, {
  ValueChanged<String>? onOpenFile,
  Future<bool> Function(Uri uri)? launcher,
  String? baseDirectory,
  String? workspaceRoot,
}) async {
  final trimmed = target.trim();
  if (trimmed.isEmpty) return false;
  if (trimmed.toLowerCase().startsWith('file://')) {
    if (trimmed.startsWith('file://') && onOpenFile != null) {
      final cleanUri = trimmed.split('#').first;
      if (fileUriToPath(cleanUri).isEmpty) return false;
      onOpenFile(cleanUri);
      return true;
    }
    return false;
  }
  final isRelativeLocal =
      !trimmed.startsWith('#') &&
      !trimmed.startsWith('/') &&
      !trimmed.startsWith(r'\') &&
      !_markdownUriSchemeRe.hasMatch(trimmed);
  if (isRelativeLocal) {
    if (baseDirectory == null || baseDirectory.isEmpty || onOpenFile == null) {
      return false;
    }
    final resolved = resolveRelativeMarkdownPath(
      trimmed,
      baseDirectory: baseDirectory,
      workspaceRoot: workspaceRoot,
    );
    if (resolved == null) return false;
    if (!await _isResolvedPathWithinBound(resolved.path, resolved.bound)) {
      return false;
    }
    final hashIdx = trimmed.indexOf('#');
    final frag = hashIdx >= 0 ? trimmed.substring(hashIdx + 1) : '';
    final lineFrag = _markdownLineFragmentRe.hasMatch(frag) ? '#$frag' : '';
    onOpenFile('${pathToFileUri(resolved.path)}$lineFrag');
    return true;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return false;
  return launchSafeExternalUri(
    uri,
    allowMailto: true,
    launcher: launcher,
  );
}

bool _looksLikeRelativeFileTarget(String target) {
  final trimmed = target.trim();
  if (trimmed.isEmpty ||
      trimmed.startsWith('#') ||
      _markdownUriSchemeRe.hasMatch(trimmed)) {
    return false;
  }
  final pathOnly = trimmed.split('#').first;
  return pathOnly.contains('/') ||
      pathOnly.contains(r'\') ||
      RegExp(
        r'\.(?:dart|rs|md|txt|json|ya?ml|toml|ts|tsx|js|jsx|py|go|sh|ps1|css|html|xml|sql|c|cpp|h|hpp|java|kt)$',
        caseSensitive: false,
      ).hasMatch(pathOnly);
}

class _MarkdownCodeBlock extends StatefulWidget {
  const _MarkdownCodeBlock({
    required this.block,
    required this.codeFontSize,
    this.previewDepth = 0,
  });

  final _MdBlock block;
  final double codeFontSize;
  final int previewDepth;

  @override
  State<_MarkdownCodeBlock> createState() => _MarkdownCodeBlockState();
}

class _MarkdownCodeBlockState extends State<_MarkdownCodeBlock> {
  static const int _maxPreviewDepth = 2;

  late bool _previewMarkdown = _canPreviewMarkdown;
  late bool _wrapLines = _defaultWrapForLanguage;

  String? _cachedSpanText;
  String? _cachedSpanLang;
  Brightness? _cachedSpanBrightness;
  TextStyle? _cachedSpanStyle;
  TextSpan? _cachedSpan;
  List<String> _cachedLines = const [];
  List<List<TextSpan>> _cachedLineTokenSpans = const [];

  String get _lang => widget.block.language.trim().toLowerCase();

  bool get _canPreviewMarkdown =>
      (_lang == 'markdown' || _lang == 'md') &&
      widget.previewDepth < _maxPreviewDepth;

  bool get _defaultWrapForLanguage =>
      _lang == 'markdown' ||
      _lang == 'md' ||
      _lang == 'text' ||
      _lang == 'txt' ||
      _lang == 'plaintext' ||
      _lang == 'plain';

  @override
  void didUpdateWidget(covariant _MarkdownCodeBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.block.language != widget.block.language ||
        oldWidget.previewDepth != widget.previewDepth) {
      _previewMarkdown = _canPreviewMarkdown;
      _wrapLines = _defaultWrapForLanguage;
      _cachedSpan = null;
      _cachedLines = const [];
      _cachedLineTokenSpans = const [];
    }
  }

  static List<TextSpan> _buildLineSpans(
    String line, {
    required Brightness brightness,
    required String language,
  }) => [
    for (final span in highlightCodeLineCached(
      line,
      brightness: brightness,
      baseStyle: const TextStyle(),
      language: language,
    ))
      // The shared cache supplies token colors. The block owns typography.
      TextSpan(
        text: span.text,
        style: TextStyle(
          color: span.style?.color,
          fontWeight: span.style?.fontWeight,
        ),
      ),
  ];

  TextSpan _highlightedCode(Brightness brightness, TextStyle style) {
    final text = widget.block.text;
    final language = _lang;
    if (_cachedSpan != null &&
        _cachedSpanText == text &&
        _cachedSpanLang == language &&
        _cachedSpanBrightness == brightness &&
        _cachedSpanStyle == style) {
      return _cachedSpan!;
    }

    final lines = text.split('\n');
    final canReuseLines =
        _cachedSpanLang == language &&
        _cachedSpanBrightness == brightness &&
        _cachedLines.isNotEmpty;
    final nextLineSpans = List<List<TextSpan>>.generate(lines.length, (i) {
      if (canReuseLines &&
          i < _cachedLines.length &&
          lines[i] == _cachedLines[i]) {
        return _cachedLineTokenSpans[i];
      }
      return _buildLineSpans(
        lines[i],
        brightness: brightness,
        language: language,
      );
    }, growable: false);

    final built = TextSpan(
      style: style,
      children: [
        for (var i = 0; i < nextLineSpans.length; i++) ...[
          if (i > 0) const TextSpan(text: '\n'),
          ...nextLineSpans[i],
        ],
      ],
    );

    _cachedSpanText = text;
    _cachedSpanLang = language;
    _cachedSpanBrightness = brightness;
    _cachedSpanStyle = style;
    _cachedLines = lines;
    _cachedLineTokenSpans = nextLineSpans;
    _cachedSpan = built;
    return built;
  }

  Widget _modeChip(
    BuildContext context, {
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
        decoration: BoxDecoration(
          color: active ? scheme.surfaceContainerHighest : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          label,
          style: textTheme.labelSmall?.copyWith(
            color: active ? scheme.onSurface : scheme.onSurfaceVariant,
            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final block = widget.block;
    if (_lang == 'mermaid') {
      return _MermaidDiagramCard(
        source: block.text,
        codeFontSize: widget.codeFontSize,
      );
    }
    final showPreview = _canPreviewMarkdown && _previewMarkdown;
    final scope = context
        .dependOnInheritedWidgetOfExactType<_MarkdownLinkScope>();
    final codeSpan = showPreview
        ? null
        : _highlightedCode(
            Theme.of(context).brightness,
            TextStyle(
              fontFamily: kCodeFontFamily,
              fontSize: widget.codeFontSize,
              height: 1.5,
              color: scheme.onSurface,
            ),
          );

    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.28)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: scheme.surfaceContainer,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    block.language.isEmpty ? 'code' : block.language,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFamily: kCodeFontFamily,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (_canPreviewMarkdown) ...[
                  Container(
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _modeChip(
                          context,
                          label: context.tr('Preview'),
                          active: _previewMarkdown,
                          onTap: () => setState(() => _previewMarkdown = true),
                        ),
                        _modeChip(
                          context,
                          label: context.tr('Raw'),
                          active: !_previewMarkdown,
                          onTap: () => setState(() => _previewMarkdown = false),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                if (!showPreview) ...[
                  Tooltip(
                    message: _wrapLines
                        ? context.tr('Disable line wrap')
                        : context.tr('Wrap long lines'),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: () => setState(() => _wrapLines = !_wrapLines),
                      child: Padding(
                        padding: const EdgeInsets.all(5),
                        child: Icon(
                          Symbols.wrap_text_rounded,
                          size: 14,
                          color: _wrapLines
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                _QuietCopyButton(
                  text: block.text,
                  iconOnly: widget.previewDepth > 0,
                ),
              ],
            ),
          ),
          if (showPreview)
            Padding(
              padding: const EdgeInsets.all(14),
              child: AgyMarkdownView(
                data: block.text,
                codeFontSize: widget.codeFontSize,
                controller: scope?.view.controller,
                onOpenFile: scope?.view.onOpenFile,
                onAddToChat: scope?.view.onAddToChat,
                onOpenCustomization: scope?.view.onOpenCustomization,
                onOpenSidecar: scope?.view.onOpenSidecar,
                onOpenConversation: scope?.view.onOpenConversation,
                baseDirectory: scope?.view.baseDirectory,
                workspaceRoot: scope?.view.workspaceRoot,
                untrustedReadme: scope?.view.untrustedReadme ?? false,
                allowedImageBaseDir: scope?.view.allowedImageBaseDir,
                markdownPreviewDepth: widget.previewDepth + 1,
              ),
            )
          else if (_wrapLines)
            Padding(
              padding: const EdgeInsets.all(14),
              child: Text.rich(codeSpan!),
            )
          else
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(14),
              child: Text.rich(codeSpan!),
            ),
        ],
      ),
    );
  }
}

List<TextAlign> _parseTableAlignments(String sepLine) {
  return [
    for (final raw in _splitTableRow(sepLine))
      () {
        final t = raw.trim();
        final left = t.startsWith(':');
        final right = t.endsWith(':');
        if (left && right) return TextAlign.center;
        if (right) return TextAlign.right;
        return TextAlign.left;
      }(),
  ];
}

({String plain, bool hasFileIcon, bool hasCode}) _extractTableCellMetrics(
  String raw,
) {
  final links = _scanInlineLinks(raw);
  final buf = StringBuffer();
  var hasFileIcon = false;
  var i = 0;
  while (i < raw.length) {
    final bounds = links[i];
    if (bounds != null) {
      final label = raw.substring(i + 1, bounds.labelEnd);
      final target = raw.substring(bounds.labelEnd + 2, bounds.targetEnd);
      final lower = target.toLowerCase();
      if (lower.startsWith('file://') ||
          lower.startsWith('sidecar://') ||
          lower.startsWith('conversation://') ||
          lower.startsWith('customization://')) {
        hasFileIcon = true;
      }
      buf.write(label);
      i = bounds.targetEnd + 1;
      continue;
    }
    buf.writeCharCode(raw.codeUnitAt(i));
    i++;
  }
  final hasCode = raw.contains('`');
  var s = buf
      .toString()
      .replaceAll('`', '')
      .replaceAll('**', '')
      .replaceAll('~~', '')
      .replaceAll('*', '');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return (plain: s, hasFileIcon: hasFileIcon, hasCode: hasCode);
}

String _serializeTableAsMarkdown(
  List<List<String>> rows,
  List<TextAlign> alignments,
  int colCount,
) {
  if (rows.isEmpty || colCount == 0) return '';
  String cell(List<String> row, int idx) =>
      idx < row.length ? row[idx].replaceAll('|', r'\|') : '';
  String alignToken(int idx) {
    final a = idx < alignments.length ? alignments[idx] : TextAlign.left;
    return switch (a) {
      TextAlign.center => ':---:',
      TextAlign.right => '---:',
      _ => '---',
    };
  }

  final buf = StringBuffer();
  buf.writeln('| ${[for (var c = 0; c < colCount; c++) cell(rows[0], c)].join(' | ')} |');
  buf.writeln('| ${[for (var c = 0; c < colCount; c++) alignToken(c)].join(' | ')} |');
  for (var r = 1; r < rows.length; r++) {
    buf.writeln('| ${[for (var c = 0; c < colCount; c++) cell(rows[r], c)].join(' | ')} |');
  }
  return buf.toString().trimRight();
}

class _MarkdownTableCard extends StatefulWidget {
  const _MarkdownTableCard({
    required this.rows,
    required this.alignments,
    required this.colCount,
    required this.buildCell,
  });

  final List<List<String>> rows;
  final List<TextAlign> alignments;
  final int colCount;
  final Widget Function(
    BuildContext context,
    String text,
    bool isHeader,
    TextAlign align,
  )
  buildCell;

  @override
  State<_MarkdownTableCard> createState() => _MarkdownTableCardState();
}

class _MarkdownTableCardState extends State<_MarkdownTableCard> {
  bool _hovered = false;
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  Future<void> _copyMarkdown() async {
    final md = _serializeTableAsMarkdown(
      widget.rows,
      widget.alignments,
      widget.colCount,
    );
    await Clipboard.setData(ClipboardData(text: md));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  void _openMaximized(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final linkScope =
        context.getInheritedWidgetOfExactType<_MarkdownLinkScope>();
    final scrollCtrl = ScrollController();
    Timer? dialogCopiedTimer;
    showDialog<void>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (dialogCtx) {
        final mq = MediaQuery.sizeOf(dialogCtx);
        var dialogCopied = _copied;
        return StatefulBuilder(
          builder: (dialogCtx, setDialogState) {
            Widget tableBody = SelectionArea(
              child: _buildTableBody(dialogCtx, allowToolbar: false),
            );
            if (linkScope != null) {
              tableBody = _MarkdownLinkScope(
                view: linkScope.view,
                state: linkScope.state,
                sidecarItems: linkScope.sidecarItems,
                child: tableBody,
              );
            }
            return Dialog(
              backgroundColor: scheme.surfaceContainerLow,
              insetPadding: const EdgeInsets.all(24),
              clipBehavior: Clip.antiAlias,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: (mq.width * 0.92).clamp(320.0, 1440.0),
                  maxHeight: (mq.height * 0.85).clamp(240.0, 960.0),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 10, 6),
                      child: Row(
                        children: [
                          Icon(
                            Symbols.table_chart_rounded,
                            size: 18,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              dialogCtx.tr('Maximize Width'),
                              style: Theme.of(dialogCtx).textTheme.titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          IconButton(
                            tooltip: dialogCtx.tr('Copy as Markdown'),
                            onPressed: () {
                              unawaited(_copyMarkdown());
                              dialogCopiedTimer?.cancel();
                              setDialogState(() => dialogCopied = true);
                              dialogCopiedTimer = Timer(
                                const Duration(seconds: 2),
                                () {
                                  if (dialogCtx.mounted) {
                                    setDialogState(() => dialogCopied = false);
                                  }
                                },
                              );
                            },
                            icon: Icon(
                              dialogCopied
                                  ? Symbols.check_rounded
                                  : Symbols.content_copy_rounded,
                              size: 18,
                            ),
                          ),
                          IconButton(
                            tooltip: dialogCtx.tr('Close'),
                            onPressed: () => Navigator.of(dialogCtx).pop(),
                            icon: const Icon(Symbols.close_rounded, size: 18),
                          ),
                        ],
                      ),
                    ),
                    Divider(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.35),
                    ),
                    Flexible(
                      child: Scrollbar(
                        controller: scrollCtrl,
                        child: SingleChildScrollView(
                          controller: scrollCtrl,
                          padding: const EdgeInsets.all(16),
                          child: tableBody,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    ).whenComplete(() {
      dialogCopiedTimer?.cancel();
      scrollCtrl.dispose();
    });
  }

  ({List<double> minPx, List<double> prefPx}) _computeColumnMetrics(
    double textScale,
  ) {
    final scale = textScale.clamp(1.0, 2.0);
    const cellHorizontalPadding = 22.0;
    final minPx = List<double>.filled(widget.colCount, 54.0);
    final prefPx = List<double>.filled(widget.colCount, 60.0);

    for (var r = 0; r < widget.rows.length; r++) {
      final row = widget.rows[r];
      final isHeader = r == 0;
      for (var c = 0; c < widget.colCount; c++) {
        final raw = c < row.length ? row[c] : '';
        final cell = _extractTableCellMetrics(raw);
        final text = cell.plain;
        if (text.isEmpty) continue;

        final charPx = (cell.hasCode ? 7.7 : (isHeader ? 7.3 : 6.9)) * scale;
        final iconPx = cell.hasFileIcon ? 22.0 : 0.0;
        final codePadPx = cell.hasCode ? 10.0 : 0.0;

        var longestToken = 0;
        for (final token in text.split(' ')) {
          if (token.length > longestToken) longestToken = token.length;
        }
        final tokenWidth =
            (longestToken * charPx + iconPx + codePadPx + cellHorizontalPadding)
                .clamp(54.0, 240.0 * scale);
        if (tokenWidth > minPx[c]) minPx[c] = tokenWidth;

        // Allow multi-word headers to wrap cleanly onto two lines without
        // starving narrow or filename columns.
        final multiWordHeader = isHeader && text.contains(' ');
        final desiredContent = multiWordHeader
            ? (text.length * charPx * 0.62 + codePadPx)
            : (text.length * charPx + iconPx + codePadPx);
        final desired = (desiredContent + cellHorizontalPadding).clamp(
          tokenWidth,
          280.0 * scale,
        );
        if (desired > prefPx[c]) prefPx[c] = desired;
      }
    }

    for (var c = 0; c < widget.colCount; c++) {
      if (prefPx[c] < minPx[c]) prefPx[c] = minPx[c];
    }
    return (minPx: minPx, prefPx: prefPx);
  }

  Widget _buildTableBody(BuildContext context, {required bool allowToolbar}) {
    final scheme = Theme.of(context).colorScheme;
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final metrics = _computeColumnMetrics(textScale);
    final minPx = metrics.minPx;
    final prefPx = metrics.prefPx;
    final totalMinWidth = minPx.fold<double>(0.0, (a, b) => a + b);
    final totalPrefWidth = prefPx.fold<double>(0.0, (a, b) => a + b);

    Table buildTableWidget(List<double> widths) => Table(
      columnWidths: <int, TableColumnWidth>{
        for (var c = 0; c < widget.colCount; c++)
          c: FixedColumnWidth(widths[c]),
      },
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      border: TableBorder.symmetric(
        inside: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.25),
          width: 0.8,
        ),
      ),
      children: [
        for (var rIdx = 0; rIdx < widget.rows.length; rIdx++)
          TableRow(
            decoration: rIdx == 0
                ? BoxDecoration(color: scheme.surfaceContainer)
                : null,
            children: [
              for (var cIdx = 0; cIdx < widget.colCount; cIdx++)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 9,
                  ),
                  child: widget.buildCell(
                    context,
                    cIdx < widget.rows[rIdx].length
                        ? widget.rows[rIdx][cIdx]
                        : '',
                    rIdx == 0,
                    cIdx < widget.alignments.length
                        ? widget.alignments[cIdx]
                        : TextAlign.left,
                  ),
                ),
            ],
          ),
      ],
    );

    final content = LayoutBuilder(
      builder: (context, constraints) {
        final avail = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : totalPrefWidth;
        if (totalMinWidth <= avail) {
          final extra = avail - totalMinWidth;
          final wants = [
            for (var c = 0; c < widget.colCount; c++)
              (prefPx[c] - minPx[c]).clamp(0.0, double.infinity),
          ];
          final totalWant = wants.fold<double>(0.0, (a, b) => a + b);
          final widths = [
            for (var c = 0; c < widget.colCount; c++)
              minPx[c] +
                  (totalWant > 0
                      ? extra * (wants[c] / totalWant)
                      : extra * (minPx[c] / totalMinWidth)),
          ];
          return buildTableWidget(widths);
        }

        // Viewport is genuinely narrower than the unbreakable tokens: keep
        // every column at its readable minimum and enable horizontal scroll.
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: totalMinWidth,
            child: buildTableWidget(minPx),
          ),
        );
      },
    );

    final card = Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.35)),
      ),
      clipBehavior: Clip.antiAlias,
      child: content,
    );

    if (!allowToolbar) return card;

    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: Stack(
        children: [
          card,
          Positioned(
            top: 4,
            right: 4,
            child: AnimatedOpacity(
              opacity: _hovered || _copied ? 1.0 : 0.0,
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : ExpressiveMotion.durationFast,
              child: IgnorePointer(
                ignoring: !_hovered && !_copied,
                child: Material(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.92),
                  elevation: 2,
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
                  clipBehavior: Clip.antiAlias,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: context.tr('Copy as Markdown'),
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints.tightFor(
                          width: 30,
                          height: 30,
                        ),
                        padding: EdgeInsets.zero,
                        iconSize: 15,
                        onPressed: () => unawaited(_copyMarkdown()),
                        icon: Icon(
                          _copied
                              ? Symbols.check_rounded
                              : Symbols.content_copy_rounded,
                          color: _copied
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                      IconButton(
                        tooltip: context.tr('Maximize Width'),
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints.tightFor(
                          width: 30,
                          height: 30,
                        ),
                        padding: EdgeInsets.zero,
                        iconSize: 15,
                        onPressed: () => _openMaximized(context),
                        icon: Icon(
                          Symbols.open_in_full_rounded,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      _buildTableBody(context, allowToolbar: true);
}
