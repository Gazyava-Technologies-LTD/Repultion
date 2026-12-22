import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart' show AgyController, launchSafeExternalUri;
import '../../core/diag_reporter.dart';
import '../../core/models.dart'
    show boundedImageCachePxForDpr, fileUriToPath, safeDecodeUri;
import '../theme.dart' show kCodeFontFamily;
import 'code_syntax.dart';
import 'file_icon.dart';
import 'plugin_chat_widgets.dart';
import 'remote_image_gate.dart';
import 'rich_renderers.dart';

final _mdBlockCache = <String, ({List<_MdBlock> blocks, int bytes})>{};
const _mdBlockCacheMaxEntries = 96;
const _mdBlockCacheMaxBytes = 2 * 1024 * 1024;
var _mdBlockCacheBytes = 0;

void clearMarkdownBlockCache() {
  _mdBlockCache.clear();
  _mdBlockCacheBytes = 0;
  clearRichRendererCaches();
  clearPluginLogoCache();
}

@visibleForTesting
int get markdownBlockCacheEntryCount => _mdBlockCache.length;

@visibleForTesting
int get markdownBlockCacheBytes => _mdBlockCacheBytes;

List<_MdBlock> _parseBlocksCached(String data, {required bool isStreaming}) {
  if (data.length > 32768) {
    return _parseBlocks(data);
  }
  final cached = _mdBlockCache.remove(data);
  if (cached != null) {
    _mdBlockCache[data] = cached;
    return cached.blocks;
  }
  final parsed = _parseBlocks(data);
  if (isStreaming || parsed.isEmpty) return parsed;
  var bytes = 64 + 2 * data.length;
  for (final block in parsed) {
    bytes +=
        96 + 2 * (block.text.length + block.language.length + block.prefix.length);
    for (final row in block.tableRows) {
      bytes += 32;
      for (final cell in row) {
        bytes += 32 + 2 * cell.length;
      }
    }
  }
  if (bytes <= _mdBlockCacheMaxBytes) {
    while (_mdBlockCache.length >= _mdBlockCacheMaxEntries ||
        _mdBlockCacheBytes + bytes > _mdBlockCacheMaxBytes) {
      final oldest = _mdBlockCache.remove(_mdBlockCache.keys.first)!;
      _mdBlockCacheBytes -= oldest.bytes;
    }
    _mdBlockCache[data] = (blocks: parsed, bytes: bytes);
    _mdBlockCacheBytes += bytes;
  }
  return parsed;
}

/// Borderless Material 3 Expressive Markdown renderer matching Antigravity 2.0:
/// - Clickable file chips with language-colored icons for `[name](file:///...)`
/// - Clickable web links for `[text](https://...)`
/// - Recursive inline parser (nested `` `code` `` and links inside `**bold**` / `*italic*`)
/// - Selectable inline code with a tonal background
/// - Nested bullet & numbered lists with real indentation, tables, dividers, and code cards
class AgyMarkdownView extends StatelessWidget {
  const AgyMarkdownView({
    super.key,
    required this.data,
    this.isStreaming = false,
    this.codeFontSize = 12.5,
    this.controller,
    this.onOpenFile,
    this.onAddToChat,
    this.onOpenCustomization,
    this.onOpenSidecar,
    this.onOpenConversation,
  });

  final String data;
  final bool isStreaming;
  final double codeFontSize;
  final AgyController? controller;
  final ValueChanged<String>? onOpenFile;
  final ValueChanged<String>? onAddToChat;
  final ValueChanged<String>? onOpenCustomization;
  final void Function(String sidecarId, String viewPath)? onOpenSidecar;
  final ValueChanged<String>? onOpenConversation;

  @override
  Widget build(BuildContext context) {
    final blocks = _parseBlocksCached(data, isStreaming: isStreaming);
    if (blocks.isEmpty) {
      return const SizedBox.shrink();
    }
    String selectedPlainText = '';
    return SelectionArea(
      onSelectionChanged: (content) {
        selectedPlainText = content?.plainText.trim() ?? '';
      },
      contextMenuBuilder: (ctx, selectableRegionState) {
        final items = List<ContextMenuButtonItem>.from(
          selectableRegionState.contextMenuButtonItems,
        );
        if (onAddToChat != null && selectedPlainText.isNotEmpty) {
          final quote = selectedPlainText;
          items.insert(
            0,
            ContextMenuButtonItem(
              label: 'Add to Chat',
              onPressed: () {
                ContextMenuController.removeAny();
                onAddToChat!(quote);
              },
            ),
          );
        }
        return AdaptiveTextSelectionToolbar.buttonItems(
          anchors: selectableRegionState.contextMenuAnchors,
          buttonItems: items,
        );
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < blocks.length; i++) ...[
            if (i > 0)
              SizedBox(
                height: _spacingBefore(blocks[i - 1], blocks[i]),
              ),
            _buildBlock(context, blocks[i]),
          ],
        ],
      ),
    );
  }

  double _spacingBefore(_MdBlock prev, _MdBlock next) {
    if (next.kind == _MdKind.heading) return 16;
    if (prev.kind == _MdKind.listItem && next.kind == _MdKind.listItem) {
      return 6;
    }
    return 10;
  }

  Widget _buildBlock(BuildContext context, _MdBlock block) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    switch (block.kind) {
      case _MdKind.code:
        return _MarkdownCodeBlock(block: block, codeFontSize: codeFontSize);

      case _MdKind.heading:
        final style = switch (block.level) {
          1 => textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w700,
              letterSpacing: -0.25,
            ),
          2 => textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
              letterSpacing: -0.15,
            ),
          _ => textTheme.titleSmall?.copyWith(
              fontSize: 15,
              fontWeight: FontWeight.w700,
            ),
        };
        return Text.rich(_inlineSpans(context, block.text, style));

      case _MdKind.divider:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Divider(
            height: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        );

      case _MdKind.quote:
        return Container(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
            border: Border(
              left: BorderSide(
                color: scheme.primary.withValues(alpha: 0.55),
                width: 3,
              ),
            ),
          ),
          child: Text.rich(
            _inlineSpans(
              context,
              block.text,
              textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.5,
              ),
            ),
          ),
        );

      case _MdKind.listItem:
        final indentPx = block.indentLevel * 20.0;
        final isBullet = block.prefix == '•';
        final marker = isBullet
            ? (block.indentLevel == 0
                ? '•'
                : (block.indentLevel == 1 ? '◦' : '▪'))
            : block.prefix;
        final markerStyle = textTheme.bodyMedium?.copyWith(
          color: isBullet ? scheme.onSurfaceVariant : scheme.onSurface,
          fontWeight: isBullet ? FontWeight.w700 : FontWeight.w500,
          height: 1.55,
        );
        final markerWidth = TextPainter.computeWidth(
          text: TextSpan(text: marker, style: markerStyle),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        ).ceilToDouble();
        return Padding(
          padding: EdgeInsets.only(left: indentPx),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: (markerWidth + 4).clamp(
                  isBullet ? 18.0 : 24.0,
                  double.infinity,
                ),
                child: Text(marker, style: markerStyle),
              ),
              Expanded(
                child: Text.rich(
                  _inlineSpans(
                    context,
                    block.text,
                    textTheme.bodyMedium?.copyWith(
                      height: 1.55,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );

      case _MdKind.math:
        return NativeLatexMathView(
          source: block.text,
          fontSize: (textTheme.bodyMedium?.fontSize ?? 14) + 1.5,
        );

      case _MdKind.image:
        return _MarkdownImageCard(
          source: block.text,
          alt: block.language,
          onOpenFile: onOpenFile,
        );

      case _MdKind.pluginCard:
        return InlinePluginMarketplaceCard(
          catalogId: block.text,
          controller: controller,
          onOpenPlugin: onOpenCustomization,
        );

      case _MdKind.table:
        return _buildTable(context, block.tableRows);

      case _MdKind.paragraph:
        return Text.rich(
          _inlineSpans(
            context,
            block.text,
            textTheme.bodyMedium?.copyWith(
              height: 1.55,
              color: scheme.onSurface,
            ),
          ),
        );
    }
  }

  Widget _buildTable(BuildContext context, List<List<String>> rows) {
    if (rows.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final colCount = rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
    if (colCount == 0) return const SizedBox.shrink();

    final table = Table(
      defaultColumnWidth:
          colCount <= 5 ? const FlexColumnWidth() : const IntrinsicColumnWidth(),
      defaultVerticalAlignment: TableCellVerticalAlignment.top,
      border: TableBorder.symmetric(
        inside: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.25),
          width: 0.8,
        ),
      ),
      children: [
        for (var rIdx = 0; rIdx < rows.length; rIdx++)
          TableRow(
            decoration: rIdx == 0
                ? BoxDecoration(color: scheme.surfaceContainer)
                : null,
            children: [
              for (var cIdx = 0; cIdx < colCount; cIdx++)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  child: Text.rich(
                    _inlineSpans(
                      context,
                      cIdx < rows[rIdx].length ? rows[rIdx][cIdx] : '',
                      textTheme.bodySmall?.copyWith(
                        fontWeight: rIdx == 0
                            ? FontWeight.w700
                            : FontWeight.w400,
                        height: 1.45,
                      ),
                    ),
                  ),
                ),
            ],
          ),
      ],
    );

    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: colCount <= 5
          ? table
          : SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: table,
            ),
    );
  }

  TextSpan _inlineSpans(BuildContext context, String text, TextStyle? base) {
    return TextSpan(
      style: base,
      children: _parseInline(context, text, base),
    );
  }

  List<InlineSpan> _parseInline(
    BuildContext context,
    String text,
    TextStyle? base,
  ) {
    final spans = <InlineSpan>[];
    // Matches in priority order:
    // 1. Inline code: `...`
    // 2. Markdown link: [label](target)
    // 3. Bold: **...**
    // 4. Strikethrough: ~~...~~
    // 5. Italic: *...*
    final pattern = RegExp(
      r'`([^`\n]+)`|\[([^\]]+)\]\(([^)\s]+)\)|\*\*((?:(?!\*\*).)+)\*\*|~~((?:(?!~~).)+)~~|\*([^*\n]+)\*',
    );

    var last = 0;
    for (final m in pattern.allMatches(text)) {
      if (m.start > last) {
        spans.add(TextSpan(text: text.substring(last, m.start), style: base));
      }

      final codeGroup = m.group(1);
      final linkLabel = m.group(2);
      final linkTarget = m.group(3);
      final boldGroup = m.group(4);
      final strikeGroup = m.group(5);
      final italicGroup = m.group(6);

      if (codeGroup != null) {
        spans.add(_inlineCodeSpan(context, codeGroup, base));
      } else if (linkLabel != null && linkTarget != null) {
        spans.add(_linkSpan(context, linkLabel, linkTarget, base));
      } else if (boldGroup != null) {
        final boldStyle = (base ?? const TextStyle()).copyWith(
          fontWeight: FontWeight.w700,
        );
        spans.addAll(_parseInline(context, boldGroup, boldStyle));
      } else if (strikeGroup != null) {
        final strikeStyle = (base ?? const TextStyle()).copyWith(
          decoration: TextDecoration.lineThrough,
        );
        spans.addAll(_parseInline(context, strikeGroup, strikeStyle));
      } else if (italicGroup != null) {
        final italicStyle = (base ?? const TextStyle()).copyWith(
          fontStyle: FontStyle.italic,
        );
        spans.addAll(_parseInline(context, italicGroup, italicStyle));
      }

      last = m.end;
    }

    if (last < text.length) {
      spans.add(TextSpan(text: text.substring(last), style: base));
    }
    return spans;
  }

  TextSpan _inlineCodeSpan(
    BuildContext context,
    String code,
    TextStyle? base,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return TextSpan(
      text: code,
      style: (base ?? const TextStyle()).copyWith(
        fontFamily: kCodeFontFamily,
        fontSize: (codeFontSize - 0.5).clamp(11.0, 16.0),
        height: 1.3,
        fontWeight: base?.fontWeight ?? FontWeight.w500,
        color: scheme.primary,
        backgroundColor: scheme.surfaceContainerHigh,
      ),
    );
  }

  InlineSpan _linkSpan(
    BuildContext context,
    String label,
    String target,
    TextStyle? base,
  ) {
    if (target.startsWith('customization://')) {
      final dir = parseCustomizationDir(target);
      if (dir != null) {
        return WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
            child: InlineCustomizationPill(
              label: label,
              dirName: dir,
              controller: controller,
              onTap: onOpenCustomization == null
                  ? null
                  : () => onOpenCustomization!(dir),
            ),
          ),
        );
      }
    }
    if (target.startsWith('sidecar://')) {
      final parsed = parseSidecarUri(
        target,
        knownSidecarIds:
            controller?.sidecarItems.map((s) => s.sidecarId) ?? const [],
      );
      if (parsed != null) {
        return WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
            child: InlineSidecarPill(
              label: label,
              sidecarId: parsed.sidecarId,
              viewPath: parsed.viewPath,
              controller: controller,
              onTap: onOpenSidecar == null
                  ? null
                  : () => onOpenSidecar!(parsed.sidecarId, parsed.viewPath),
            ),
          ),
        );
      }
    }
    if (target.startsWith('conversation://')) {
      final convId = parseConversationId(target);
      if (convId != null) {
        return WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
            child: InlineConversationPill(
              label: label,
              conversationId: convId,
              onTap: onOpenConversation == null
                  ? null
                  : () => onOpenConversation!(convId),
            ),
          ),
        );
      }
    }

    final scheme = Theme.of(context).colorScheme;
    final isFile = target.startsWith('file://');

    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Tooltip(
        message: isFile
            ? safeDecodeUri(target.replaceFirst('file:///', ''))
            : target,
        waitDuration: const Duration(milliseconds: 450),
        child: Semantics(
          link: true,
          child: InkWell(
            mouseCursor: SystemMouseCursors.click,
            onTap: () => _handleLinkTap(target),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (isFile) ...[
                    AgyFileIcon(target, size: 13.5),
                    const SizedBox(width: 3.5),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      textScaler: TextScaler.noScaling,
                      style: (base ?? const TextStyle()).copyWith(
                        color: scheme.primary,
                        fontWeight: isFile
                            ? FontWeight.w500
                            : (base?.fontWeight ?? FontWeight.w500),
                        decoration: isFile
                            ? TextDecoration.none
                            : TextDecoration.underline,
                        decorationColor: scheme.primary.withValues(alpha: 0.5),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _handleLinkTap(String target) {
    if (target.startsWith('customization://')) {
      final dir = parseCustomizationDir(target);
      if (dir != null && onOpenCustomization != null) {
        onOpenCustomization!(dir);
        return Future.value();
      }
    }
    if (target.startsWith('sidecar://')) {
      final parsed = parseSidecarUri(
        target,
        knownSidecarIds:
            controller?.sidecarItems.map((s) => s.sidecarId) ?? const [],
      );
      if (parsed != null && onOpenSidecar != null) {
        onOpenSidecar!(parsed.sidecarId, parsed.viewPath);
        return Future.value();
      }
    }
    if (target.startsWith('conversation://')) {
      final convId = parseConversationId(target);
      if (convId != null && onOpenConversation != null) {
        onOpenConversation!(convId);
        return Future.value();
      }
    }
    return launchSafeMarkdownLink(target, onOpenFile: onOpenFile);
  }

}

enum _MdKind { paragraph, heading, code, math, image, pluginCard, listItem, quote, divider, table }

class _MdBlock {
  const _MdBlock({
    required this.kind,
    this.text = '',
    this.language = '',
    this.level = 1,
    this.prefix = '•',
    this.indentLevel = 0,
    this.tableRows = const [],
  });

  final _MdKind kind;
  final String text;
  final String language;
  final int level;
  final String prefix;
  final int indentLevel;
  final List<List<String>> tableRows;
}

List<_MdBlock> _parseBlocks(String input) {
  final lines = input.replaceAll('\r\n', '\n').split('\n');
  final blocks = <_MdBlock>[];
  var inCode = false;
  var codeLang = '';
  final codeBuf = StringBuffer();
  final paraBuf = StringBuffer();

  void flushParagraph() {
    final p = paraBuf.toString().trim();
    if (p.isNotEmpty) {
      blocks.add(_MdBlock(kind: _MdKind.paragraph, text: p));
    }
    paraBuf.clear();
  }

  var idx = 0;
  while (idx < lines.length) {
    final line = lines[idx];
    idx++;

    if (line.trimLeft().startsWith('```')) {
      if (!inCode) {
        flushParagraph();
        inCode = true;
        codeLang = line.trimLeft().substring(3).trim();
        codeBuf.clear();
      } else {
        inCode = false;
        blocks.add(_MdBlock(
          kind: _MdKind.code,
          text: codeBuf.toString().trimRight(),
          language: codeLang,
        ));
        codeBuf.clear();
      }
      continue;
    }

    if (inCode) {
      codeBuf.writeln(line);
      continue;
    }

    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      flushParagraph();
      continue;
    }

    if (trimmed.startsWith(r'$$')) {
      flushParagraph();
      if (trimmed.length > 4 && trimmed.endsWith(r'$$')) {
        blocks.add(_MdBlock(
          kind: _MdKind.math,
          text: trimmed.substring(2, trimmed.length - 2).trim(),
        ));
        continue;
      }
      final mathBuf = StringBuffer();
      final firstRest = trimmed.substring(2).trim();
      if (firstRest.isNotEmpty) mathBuf.writeln(firstRest);
      while (idx < lines.length) {
        final ml = lines[idx++];
        final mTrim = ml.trim();
        if (mTrim.endsWith(r'$$')) {
          final beforeEnd = mTrim.substring(0, mTrim.length - 2).trim();
          if (beforeEnd.isNotEmpty) mathBuf.writeln(beforeEnd);
          break;
        }
        mathBuf.writeln(ml);
      }
      blocks.add(_MdBlock(kind: _MdKind.math, text: mathBuf.toString().trim()));
      continue;
    }

    if (RegExp(r'^(-{3,}|\*{3,}|_{3,})$').hasMatch(trimmed)) {
      flushParagraph();
      blocks.add(const _MdBlock(kind: _MdKind.divider));
      continue;
    }

    // Markdown pipe table
    if (trimmed.length > 1 &&
        trimmed.startsWith('|') &&
        trimmed.endsWith('|') &&
        idx < lines.length &&
        RegExp(r'^\|[\s:|-]+\|$').hasMatch(lines[idx].trim())) {
      flushParagraph();
      final tableRows = <List<String>>[_splitTableRow(trimmed)];
      idx++; // skip separator row
      while (idx < lines.length) {
        final nextTrim = lines[idx].trim();
        if (nextTrim.length <= 1 ||
            !nextTrim.startsWith('|') ||
            !nextTrim.endsWith('|')) {
          break;
        }
        tableRows.add(_splitTableRow(nextTrim));
        idx++;
      }
      blocks.add(_MdBlock(kind: _MdKind.table, tableRows: tableRows));
      continue;
    }

    final standalonePluginCards = RegExp(
      r'''^(?:<plugin-card\s+catalog-id=["']([^"']+)["']\s*(?:/>|>\s*</plugin-card>)\s*)+$''',
    ).hasMatch(trimmed);
    if (standalonePluginCards) {
      final pluginCardMatch = RegExp(
        r'''<plugin-card\s+catalog-id=["']([^"']+)["']\s*(?:/>|>\s*</plugin-card>)''',
      ).allMatches(trimmed);
      flushParagraph();
      for (final m in pluginCardMatch) {
        final cid = m.group(1)?.trim() ?? '';
        if (cid.isNotEmpty) {
          blocks.add(_MdBlock(kind: _MdKind.pluginCard, text: cid));
        }
      }
      continue;
    }

    final imgMatch = RegExp(r'^!\[([^\]]*)\]\(([^)]+)\)$').firstMatch(trimmed);
    if (imgMatch != null) {
      flushParagraph();
      blocks.add(_MdBlock(
        kind: _MdKind.image,
        language: imgMatch.group(1)?.trim() ?? '',
        text: imgMatch.group(2)?.trim() ?? '',
      ));
      continue;
    }

    final headingMatch = RegExp(r'^(#{1,4})\s+(.+)$').firstMatch(trimmed);
    if (headingMatch != null) {
      flushParagraph();
      blocks.add(_MdBlock(
        kind: _MdKind.heading,
        level: headingMatch.group(1)!.length,
        text: headingMatch.group(2)!,
      ));
      continue;
    }

    if (trimmed.startsWith('> ')) {
      flushParagraph();
      blocks.add(_MdBlock(kind: _MdKind.quote, text: trimmed.substring(2)));
      continue;
    }

    final leadingSpaces = line.length - line.trimLeft().length;
    final indentLevel = (leadingSpaces ~/ 2).clamp(0, 4);

    final bulletMatch = RegExp(r'^[-*]\s+(.+)$').firstMatch(trimmed);
    if (bulletMatch != null) {
      flushParagraph();
      blocks.add(_MdBlock(
        kind: _MdKind.listItem,
        prefix: '•',
        indentLevel: indentLevel,
        text: bulletMatch.group(1)!,
      ));
      continue;
    }

    final numMatch = RegExp(r'^(\d+\.)\s+(.+)$').firstMatch(trimmed);
    if (numMatch != null) {
      flushParagraph();
      blocks.add(_MdBlock(
        kind: _MdKind.listItem,
        prefix: numMatch.group(1)!,
        indentLevel: indentLevel,
        text: numMatch.group(2)!,
      ));
      continue;
    }

    if (paraBuf.isNotEmpty) paraBuf.write('\n');
    paraBuf.write(trimmed);
  }

  if (inCode && codeBuf.isNotEmpty) {
    blocks.add(_MdBlock(
      kind: _MdKind.code,
      text: codeBuf.toString().trimRight(),
      language: codeLang,
    ));
  }
  flushParagraph();
  return blocks;
}

List<String> _splitTableRow(String line) {
  if (line.length <= 1) return const [];
  final inner = line.substring(1, line.length - 1);
  return inner.split('|').map((c) => c.trim()).toList();
}

/// Converts common LaTeX math commands into clean Unicode mathematical typography
/// for 100% native rendering without embedding a WebView.
String formatLatexToReadable(String raw) {
  var s = raw.trim();
  const replacements = <String, String>{
    r'\alpha': 'α',
    r'\beta': 'β',
    r'\gamma': 'γ',
    r'\delta': 'δ',
    r'\epsilon': 'ε',
    r'\theta': 'θ',
    r'\lambda': 'λ',
    r'\mu': 'μ',
    r'\pi': 'π',
    r'\sigma': 'σ',
    r'\tau': 'τ',
    r'\phi': 'φ',
    r'\omega': 'ω',
    r'\Delta': 'Δ',
    r'\Sigma': 'Σ',
    r'\Omega': 'Ω',
    r'\infty': '∞',
    r'\sum': '∑',
    r'\prod': '∏',
    r'\int': '∫',
    r'\partial': '∂',
    r'\nabla': '∇',
    r'\pm': '±',
    r'\mp': '∓',
    r'\times': '×',
    r'\cdot': '·',
    r'\div': '÷',
    r'\leq': '≤',
    r'\le': '≤',
    r'\geq': '≥',
    r'\ge': '≥',
    r'\neq': '≠',
    r'\ne': '≠',
    r'\approx': '≈',
    r'\equiv': '≡',
    r'\in': '∈',
    r'\notin': '∉',
    r'\subset': '⊂',
    r'\subseteq': '⊆',
    r'\cup': '∪',
    r'\cap': '∩',
    r'\forall': '∀',
    r'\exists': '∃',
    r'\rightarrow': '→',
    r'\to': '→',
    r'\leftarrow': '←',
    r'\Rightarrow': '⇒',
    r'\Leftarrow': '⇐',
    r'\Leftrightarrow': '⇔',
    r'\sqrt': '√',
    r'\left': '',
    r'\right': '',
  };
  // Handle \frac{a}{b} -> (a)/(b)
  s = s.replaceAllMapped(
    RegExp(r'\\frac\{([^{}]+)\}\{([^{}]+)\}'),
    (m) => '(${m.group(1)}) / (${m.group(2)})',
  );
  // Handle \text{...} / \mathrm{...}
  s = s.replaceAllMapped(
    RegExp(r'\\(?:text|mathrm|mathbf)\{([^{}]+)\}'),
    (m) => m.group(1)!,
  );
  replacements.forEach((k, v) {
    s = s.replaceAll(k, v);
  });
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

class _MermaidDiagramCard extends StatefulWidget {
  const _MermaidDiagramCard({
    required this.source,
    required this.codeFontSize,
  });

  final String source;
  final double codeFontSize;

  @override
  State<_MermaidDiagramCard> createState() => _MermaidDiagramCardState();
}

class _MermaidDiagramCardState extends State<_MermaidDiagramCard> {
  bool _showSource = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final graph = parseMermaidDiagram(widget.source);
    final canRenderVisual = graph.isRenderable;

    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: scheme.surfaceContainer,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Row(
              children: [
                Icon(Icons.account_tree_outlined, size: 14, color: scheme.primary),
                const SizedBox(width: 6),
                Text(
                  'mermaid',
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFamily: kCodeFontFamily,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                if (canRenderVisual) ...[
                  TextButton(
                    onPressed: () => setState(() => _showSource = !_showSource),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    child: Text(_showSource ? 'Diagram' : 'Source'),
                  ),
                  const SizedBox(width: 4),
                ],
                _QuietCopyButton(text: widget.source),
              ],
            ),
          ),
          if (_showSource || !canRenderVisual)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(14),
              child: SelectableText(
                widget.source,
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: widget.codeFontSize,
                  height: 1.5,
                  color: scheme.onSurface,
                ),
              ),
            )
          else
            NativeMermaidCanvas(graph: graph),
        ],
      ),
    );
  }
}

/// Resolves a Markdown image target (`file:///...` or local path) to a local
/// absolute filesystem path, or returns `null` for unsupported targets.
String? resolveMarkdownImagePath(String raw) {
  final path = fileUriToPath(raw.replaceAll('"', '').trim());
  return p.isAbsolute(path) ? path : null;
}

const int kMaxMarkdownLocalImageBytes = 15 * 1024 * 1024;

Future<File?> checkLocalImageFile(String target) =>
    _statLocalImageFile(fileUriToPath(target));

Future<File?> _statLocalImageFile(String localPath) async {
  if (!p.isAbsolute(localPath)) return null;
  try {
    final file = File(localPath);
    final stat = await file.stat();
    // On POSIX, the mode also distinguishes regular files from devices.
    const fileTypeMask = 0xf000;
    const regularFileType = 0x8000;
    if (stat.type != FileSystemEntityType.file ||
        (!Platform.isWindows && (stat.mode & fileTypeMask) != regularFileType) ||
        stat.size > kMaxMarkdownLocalImageBytes) {
      return null;
    }
    return file;
  } on FileSystemException catch (error, stack) {
    reportCaughtError('LOCAL_IMAGE_STAT', error, stack, 'DEBUG');
    return null;
  }
}

class CheckedLocalImage extends StatefulWidget {
  const CheckedLocalImage({
    super.key,
    required this.path,
    required this.placeholder,
    required this.buildImage,
  });

  /// A native path already checked by [fileUriToPath].
  final String path;
  final Widget placeholder;
  final Widget Function(File) buildImage;

  @override
  State<CheckedLocalImage> createState() => _CheckedLocalImageState();
}

class _CheckedLocalImageState extends State<CheckedLocalImage> {
  late Future<File?> _file;

  @override
  void initState() {
    super.initState();
    _file = _statLocalImageFile(widget.path);
  }

  @override
  void didUpdateWidget(covariant CheckedLocalImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) _file = _statLocalImageFile(widget.path);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<File?>(
    future: _file,
    builder: (context, snapshot) {
      final file = snapshot.connectionState == ConnectionState.done
          ? snapshot.data
          : null;
      return file == null ? widget.placeholder : widget.buildImage(file);
    },
  );
}

class _MarkdownImageCard extends StatelessWidget {
  const _MarkdownImageCard({
    required this.source,
    required this.alt,
    this.onOpenFile,
  });

  final String source;
  final String alt;
  final ValueChanged<String>? onOpenFile;

  @override
  Widget build(BuildContext context) {
    final uri = Uri.tryParse(source);
    final remoteUri =
        uri != null && (uri.isScheme('http') || uri.isScheme('https'))
        ? uri
        : null;
    final localPath = remoteUri == null
        ? resolveMarkdownImagePath(source)
        : null;
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final label = alt.isNotEmpty ? alt : (remoteUri?.host ?? source);

    Widget buildImage(
      BuildContext context, {
      File? file,
      bool zoomable = false,
    }) {
      final cacheWidth = boundedImageCachePxForDpr(
        zoomable ? 1920 : 960,
        MediaQuery.devicePixelRatioOf(context),
        maxPx: zoomable ? 2560 : 1920,
      );
      if (remoteUri != null) {
        return Image(
          image: ResizeImage(CappedNetworkImage(remoteUri), width: cacheWidth),
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => _brokenPlaceholder(
            context,
            'Unable to load image from ${remoteUri.host}',
          ),
        );
      }
      if (file != null) {
        return Image.file(
          file,
          fit: BoxFit.contain,
          cacheWidth: cacheWidth,
          errorBuilder: (_, _, _) => _brokenPlaceholder(context, file.path),
        );
      }
      return _brokenPlaceholder(context, localPath ?? source);
    }

    Widget guardPreview(WidgetBuilder builder) => remoteUri == null
        ? builder(context)
        : RemoteImageGate(uri: remoteUri, builder: builder);

    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          guardPreview((context) => ChatImagePreview(
            label: label,
            onTap: (remoteUri != null || localPath != null)
                ? () async {
                    final file = localPath == null
                        ? null
                        : await _statLocalImageFile(localPath);
                    if (remoteUri == null && file == null) return;
                    if (!context.mounted) return;
                    await showDialog<void>(
                      context: context,
                      animationStyle: MediaQuery.disableAnimationsOf(context)
                          ? AnimationStyle.noAnimation
                          : null,
                      builder: (dialogContext) => Dialog(
                        backgroundColor: scheme.surface,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: InteractiveViewer(
                                minScale: 0.5,
                                maxScale: 4.0,
                                child: buildImage(
                                  dialogContext,
                                  file: file,
                                  zoomable: true,
                                ),
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 8,
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: textTheme.bodySmall,
                                    ),
                                  ),
                                  if (onOpenFile != null && localPath != null)
                                    TextButton(
                                      onPressed: () {
                                        Navigator.of(context).pop();
                                        onOpenFile!(source);
                                      },
                                      child: const Text('Open in Inspector'),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }
                : null,
            image: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 340),
              child: localPath == null
                  ? buildImage(context)
                  : CheckedLocalImage(
                      path: localPath,
                      placeholder: _brokenPlaceholder(context, localPath),
                      buildImage: (file) => buildImage(context, file: file),
                    ),
            ),
          )),
          if (alt.isNotEmpty || (onOpenFile != null && localPath != null))
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      alt.isNotEmpty ? alt : (localPath ?? source),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (onOpenFile != null && localPath != null)
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => onOpenFile!(source),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Text(
                          'Inspect',
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _brokenPlaceholder(BuildContext context, String label) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          Icon(Icons.broken_image_outlined, size: 18, color: scheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

class ChatImagePreview extends StatelessWidget {
  const ChatImagePreview({
    super.key,
    required this.image,
    required this.label,
    required this.onTap,
  });

  final Widget image;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: onTap != null,
    label: label,
    child: Stack(
      fit: StackFit.passthrough,
      children: [
        image,
        if (onTap != null)
          Positioned.fill(
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(onTap: onTap),
            ),
          ),
      ],
    ),
  );
}

class _QuietCopyButton extends StatefulWidget {
  const _QuietCopyButton({required this.text});

  final String text;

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
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: _copy,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _copied ? Icons.check_rounded : Icons.copy_rounded,
              size: 14,
              color: _copied ? scheme.primary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 4),
            Text(
              _copied ? 'Copied' : 'Copy',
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
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return false;
  return launchSafeExternalUri(
    uri,
    allowMailto: true,
    launcher: launcher,
  );
}

class _MarkdownCodeBlock extends StatelessWidget {
  const _MarkdownCodeBlock({required this.block, required this.codeFontSize});

  final _MdBlock block;
  final double codeFontSize;

  TextSpan _highlightedCode(Brightness brightness, TextStyle style) {
    final lines = block.text.split('\n');
    final language = block.language.toLowerCase();
    return TextSpan(
      style: style,
      children: [
        for (var i = 0; i < lines.length; i++) ...[
          if (i > 0) const TextSpan(text: '\n'),
          for (final span in highlightCodeLineCached(
            lines[i],
            brightness: brightness,
            baseStyle: const TextStyle(),
            language: language,
          ))
            // The shared cache supplies token colors. The block owns typography.
            TextSpan(
              text: span.text,
              style: TextStyle(color: span.style?.color),
            ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (block.language.toLowerCase() == 'mermaid') {
      return _MermaidDiagramCard(
        source: block.text,
        codeFontSize: codeFontSize,
      );
    }
    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: scheme.surfaceContainer,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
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
                const SizedBox(width: 8),
                _QuietCopyButton(text: block.text),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(14),
            child: Text.rich(
              _highlightedCode(
                Theme.of(context).brightness,
                TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: codeFontSize,
                  height: 1.5,
                  color: scheme.onSurface,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
