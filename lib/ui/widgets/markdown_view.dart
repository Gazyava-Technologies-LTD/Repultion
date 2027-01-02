import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart' show AgyController, launchSafeExternalUri;
import '../../core/diag_reporter.dart';
import '../../core/models.dart'
    show
        SidecarStatusItem,
        boundedImageCachePxForDpr,
        fileUriToPath,
        pathToFileUri,
        safeDecodeUri;
import '../theme.dart' show kCodeFontFamily;
import 'code_syntax.dart';
import 'file_icon.dart';
import 'plugin_chat_widgets.dart';
import 'remote_image_gate.dart';
import 'rich_renderers.dart';

final _mdBlockCache = <String, _MdCacheEntry>{};
const _mdBlockCacheMaxEntries = 96;
const _mdBlockCacheMaxBytes = 2 * 1024 * 1024;
var _mdBlockCacheBytes = 0;

final _mdStreamingCache = <_MdStreamingEntry>[];
const _mdStreamingCacheMaxEntries = 8;
const _mdStreamingCacheMaxBytes = 4 * 1024 * 1024;
const _mdStreamingInlineMaxBytes = 2 * 1024 * 1024;
var _mdStreamingCacheBytes = 0;

var _markdownFullParseCount = 0;
var _markdownBlocksParsedCount = 0;
var _markdownCompletedBlocksReusedCount = 0;

void clearMarkdownBlockCache() {
  for (final entry in _mdBlockCache.values) {
    entry.cacheKey = null;
  }
  _mdBlockCache.clear();
  _mdBlockCacheBytes = 0;
  for (final entry in _mdStreamingCache) {
    entry.lastEntry.streamOwner = null;
  }
  _mdStreamingCache.clear();
  _mdStreamingCacheBytes = 0;
  clearRichRendererCaches();
  clearPluginLogoCache();
}

@visibleForTesting
int get markdownBlockCacheEntryCount => _mdBlockCache.length;

@visibleForTesting
int get markdownBlockCacheBytes => _mdBlockCacheBytes;

@visibleForTesting
int get markdownStreamingCacheEntryCount => _mdStreamingCache.length;

@visibleForTesting
int get markdownStreamingCacheBytes => _mdStreamingCacheBytes;

@visibleForTesting
int get markdownStreamingInlineSpanCount =>
    _mdStreamingCache.fold(0, (sum, e) => sum + e.lastEntry.inlineSpans.length);

@visibleForTesting
int get markdownFullParseCount => _markdownFullParseCount;

@visibleForTesting
int get markdownBlocksParsedCount => _markdownBlocksParsedCount;

@visibleForTesting
int get markdownCompletedBlocksReusedCount =>
    _markdownCompletedBlocksReusedCount;

@visibleForTesting
void resetMarkdownParseDebugCounters() {
  _markdownFullParseCount = 0;
  _markdownBlocksParsedCount = 0;
  _markdownCompletedBlocksReusedCount = 0;
}

class _MdCacheEntry {
  _MdCacheEntry(
    this.blocks, {
    this.bytes = 0,
    this.isStreaming = false,
    this.cacheKey,
    this.committedBlockCount = 0,
    this.streamOwner,
    Map<(String, TextStyle?, TextStyle), List<InlineSpan>>? inlineSpans,
    Map<(String, TextStyle?, TextStyle), int>? inlineSpanBytes,
  }) : inlineSpans = inlineSpans ?? {},
       inlineSpanBytes = inlineSpanBytes ?? {};

  final List<_MdBlock> blocks;
  final Map<(String, TextStyle?, TextStyle), List<InlineSpan>> inlineSpans;
  final Map<(String, TextStyle?, TextStyle), int> inlineSpanBytes;
  // For streaming entries, tracks only inlineSpans bytes (baseBytes lives on _MdStreamingEntry).
  // For regular cache entries, tracks blockBytes + inlineSpans bytes.
  int bytes;
  final bool isStreaming;
  String? cacheKey;
  int committedBlockCount;
  _MdStreamingEntry? streamOwner;
}

class _MdStreamingEntry {
  _MdStreamingEntry({
    required this.committedBlocks,
    required this.committedBlocksBytes,
    required this.committedOffset,
    required this.committedPrefix,
    required this.listContentIndent,
    required this.listIndentLevel,
    required this.sawBlankAfterList,
    required this.lastRawData,
    required this.baseBytes,
    required this.lastEntry,
  });

  final List<_MdBlock> committedBlocks;
  int committedBlocksBytes;
  int committedOffset;
  String committedPrefix;
  int? listContentIndent;
  int? listIndentLevel;
  bool sawBlankAfterList;
  String lastRawData;
  int baseBytes;
  _MdCacheEntry lastEntry;

  int get totalBytes => baseBytes + lastEntry.bytes;
}

void _evictOldestMarkdownEntry() {
  final oldest = _mdBlockCache.remove(_mdBlockCache.keys.first)!;
  oldest.cacheKey = null;
  _mdBlockCacheBytes -= oldest.bytes;
}

void _removeStreamingEntryAt(int index) {
  final removed = _mdStreamingCache.removeAt(index);
  _mdStreamingCacheBytes -= removed.totalBytes;
  removed.lastEntry.streamOwner = null;
}

void _evictOldestStreamingInline(_MdCacheEntry entry) {
  final oldestKey = entry.inlineSpans.keys.first;
  entry.inlineSpans.remove(oldestKey);
  final removedBytes = entry.inlineSpanBytes.remove(oldestKey) ?? 0;
  entry.bytes -= removedBytes;
  _mdStreamingCacheBytes -= removedBytes;
}

void _trimStreamingCacheBytes({required _MdStreamingEntry keep}) {
  while (_mdStreamingCache.length > _mdStreamingCacheMaxEntries ||
      (_mdStreamingCache.length > 1 &&
          _mdStreamingCacheBytes > _mdStreamingCacheMaxBytes)) {
    final evictIdx = identical(_mdStreamingCache.first, keep) ? 1 : 0;
    _removeStreamingEntryAt(evictIdx);
  }
  while (keep.lastEntry.inlineSpans.isNotEmpty &&
      _mdStreamingCacheBytes > _mdStreamingCacheMaxBytes) {
    _evictOldestStreamingInline(keep.lastEntry);
  }
  if (_mdStreamingCacheBytes > _mdStreamingCacheMaxBytes) {
    final keepIdx = _mdStreamingCache.indexWhere((e) => identical(e, keep));
    if (keepIdx != -1) {
      _removeStreamingEntryAt(keepIdx);
    }
  }
}

int _estimateBlockBytes(_MdBlock block) {
  var bytes =
      96 +
      2 * (block.text.length + block.language.length + block.prefix.length);
  for (final row in block.tableRows) {
    bytes += 32;
    for (final cell in row) {
      bytes += 32 + 2 * cell.length;
    }
  }
  return bytes;
}

int _estimateBlockListBytes(List<_MdBlock> blocks, [int start = 0, int? end]) {
  final stop = end ?? blocks.length;
  var bytes = 0;
  for (var i = start; i < stop; i++) {
    bytes += _estimateBlockBytes(blocks[i]);
  }
  return bytes;
}

int _estimateBlocksBytes(String data, List<_MdBlock> parsed) =>
    64 + 2 * data.length + _estimateBlockListBytes(parsed);

int _estimateStreamingBaseBytes({
  required String data,
  required String committedPrefix,
  required int committedBlocksBytes,
  required int tailBlocksBytes,
}) =>
    128 +
    2 * data.length +
    2 * committedPrefix.length +
    committedBlocksBytes +
    tailBlocksBytes;

_MdCacheEntry _parseStreamingCached(String data) {
  _MdStreamingEntry? bestExtend;
  var bestExtendIdx = -1;
  _MdStreamingEntry? bestBranch;
  for (var i = _mdStreamingCache.length - 1; i >= 0; i--) {
    final entry = _mdStreamingCache[i];
    if (entry.lastRawData == data) {
      _mdStreamingCache.removeAt(i);
      _mdStreamingCache.add(entry);
      _markdownCompletedBlocksReusedCount += entry.committedBlocks.length;
      return entry.lastEntry;
    }
    if (data.length >= entry.lastRawData.length &&
        data.startsWith(entry.lastRawData)) {
      if (bestExtend == null ||
          entry.lastRawData.length > bestExtend.lastRawData.length ||
          (entry.lastRawData.length == bestExtend.lastRawData.length &&
              entry.committedOffset > bestExtend.committedOffset)) {
        bestExtend = entry;
        bestExtendIdx = i;
      }
    } else if (entry.committedOffset > 0 &&
        data.length >= entry.committedOffset &&
        (bestBranch == null ||
            entry.committedOffset > bestBranch.committedOffset) &&
        data.startsWith(entry.committedPrefix)) {
      bestBranch = entry;
    }
  }

  if (bestExtend != null) {
    _mdStreamingCache.removeAt(bestExtendIdx);
    _mdStreamingCacheBytes -= bestExtend.totalBytes;
    final tail = _parseBlocksRange(
      data,
      startOffset: bestExtend.committedOffset,
      initialListContentIndent: bestExtend.listContentIndent,
      initialListIndentLevel: bestExtend.listIndentLevel,
      initialSawBlankAfterList: bestExtend.sawBlankAfterList,
      trackCommitPoint: true,
    );
    _markdownBlocksParsedCount += tail.blocks.length;
    _markdownCompletedBlocksReusedCount += bestExtend.committedBlocks.length;
    final combined = <_MdBlock>[...bestExtend.committedBlocks, ...tail.blocks];
    if (tail.safeOffset > bestExtend.committedOffset) {
      if (tail.safeBlockCount > 0) {
        bestExtend.committedBlocksBytes += _estimateBlockListBytes(
          tail.blocks,
          0,
          tail.safeBlockCount,
        );
        bestExtend.committedBlocks.addAll(
          tail.blocks.sublist(0, tail.safeBlockCount),
        );
      }
      bestExtend.committedOffset = tail.safeOffset;
      bestExtend.committedPrefix = data.substring(0, tail.safeOffset);
      bestExtend.listContentIndent = tail.safeListContentIndent;
      bestExtend.listIndentLevel = tail.safeListIndentLevel;
      bestExtend.sawBlankAfterList = tail.safeSawBlankAfterList;
    }
    final tailBlocksBytes = _estimateBlockListBytes(
      tail.blocks,
      tail.safeBlockCount,
    );
    final prev = bestExtend.lastEntry;
    final nextEntry = _MdCacheEntry(
      combined,
      bytes: prev.bytes,
      isStreaming: true,
      committedBlockCount: bestExtend.committedBlocks.length,
      streamOwner: bestExtend,
      inlineSpans: prev.inlineSpans,
      inlineSpanBytes: prev.inlineSpanBytes,
    );
    prev.streamOwner = null;
    bestExtend.lastRawData = data;
    bestExtend.baseBytes = _estimateStreamingBaseBytes(
      data: data,
      committedPrefix: bestExtend.committedPrefix,
      committedBlocksBytes: bestExtend.committedBlocksBytes,
      tailBlocksBytes: tailBlocksBytes,
    );
    bestExtend.lastEntry = nextEntry;
    _mdStreamingCache.add(bestExtend);
    _mdStreamingCacheBytes += bestExtend.totalBytes;
    _trimStreamingCacheBytes(keep: bestExtend);
    return nextEntry;
  }

  if (bestBranch != null) {
    // Clone committed state so concurrent streams sharing committedPrefix never mutate each other.
    final tail = _parseBlocksRange(
      data,
      startOffset: bestBranch.committedOffset,
      initialListContentIndent: bestBranch.listContentIndent,
      initialListIndentLevel: bestBranch.listIndentLevel,
      initialSawBlankAfterList: bestBranch.sawBlankAfterList,
      trackCommitPoint: true,
    );
    _markdownBlocksParsedCount += tail.blocks.length;
    _markdownCompletedBlocksReusedCount += bestBranch.committedBlocks.length;
    final committedBlocks = List<_MdBlock>.of(bestBranch.committedBlocks);
    var committedBlocksBytes = bestBranch.committedBlocksBytes;
    var committedOffset = bestBranch.committedOffset;
    var committedPrefix = bestBranch.committedPrefix;
    var listContentIndent = bestBranch.listContentIndent;
    var listIndentLevel = bestBranch.listIndentLevel;
    var sawBlankAfterList = bestBranch.sawBlankAfterList;
    final combined = <_MdBlock>[...committedBlocks, ...tail.blocks];
    if (tail.safeOffset > committedOffset) {
      if (tail.safeBlockCount > 0) {
        committedBlocksBytes += _estimateBlockListBytes(
          tail.blocks,
          0,
          tail.safeBlockCount,
        );
        committedBlocks.addAll(tail.blocks.sublist(0, tail.safeBlockCount));
      }
      committedOffset = tail.safeOffset;
      committedPrefix = data.substring(0, tail.safeOffset);
      listContentIndent = tail.safeListContentIndent;
      listIndentLevel = tail.safeListIndentLevel;
      sawBlankAfterList = tail.safeSawBlankAfterList;
    }
    final tailBlocksBytes = _estimateBlockListBytes(
      tail.blocks,
      tail.safeBlockCount,
    );
    final nextEntry = _MdCacheEntry(
      combined,
      isStreaming: true,
      committedBlockCount: committedBlocks.length,
    );
    final branchEntry = _MdStreamingEntry(
      committedBlocks: committedBlocks,
      committedBlocksBytes: committedBlocksBytes,
      committedOffset: committedOffset,
      committedPrefix: committedPrefix,
      listContentIndent: listContentIndent,
      listIndentLevel: listIndentLevel,
      sawBlankAfterList: sawBlankAfterList,
      lastRawData: data,
      baseBytes: _estimateStreamingBaseBytes(
        data: data,
        committedPrefix: committedPrefix,
        committedBlocksBytes: committedBlocksBytes,
        tailBlocksBytes: tailBlocksBytes,
      ),
      lastEntry: nextEntry,
    );
    nextEntry.streamOwner = branchEntry;
    _mdStreamingCache.add(branchEntry);
    _mdStreamingCacheBytes += branchEntry.totalBytes;
    _trimStreamingCacheBytes(keep: branchEntry);
    return nextEntry;
  }

  final parsed = _parseBlocksRange(data, trackCommitPoint: true);
  _markdownFullParseCount++;
  _markdownBlocksParsedCount += parsed.blocks.length;
  final committedBlocks = parsed.safeBlockCount > 0
      ? List<_MdBlock>.of(parsed.blocks.sublist(0, parsed.safeBlockCount))
      : <_MdBlock>[];
  final committedBlocksBytes = _estimateBlockListBytes(committedBlocks);
  final tailBlocksBytes = _estimateBlockListBytes(
    parsed.blocks,
    parsed.safeBlockCount,
  );
  final committedPrefix = parsed.safeOffset > 0
      ? data.substring(0, parsed.safeOffset)
      : '';
  final entry = _MdCacheEntry(
    parsed.blocks,
    isStreaming: true,
    committedBlockCount: committedBlocks.length,
  );
  final streamEntry = _MdStreamingEntry(
    committedBlocks: committedBlocks,
    committedBlocksBytes: committedBlocksBytes,
    committedOffset: parsed.safeOffset,
    committedPrefix: committedPrefix,
    listContentIndent: parsed.safeListContentIndent,
    listIndentLevel: parsed.safeListIndentLevel,
    sawBlankAfterList: parsed.safeSawBlankAfterList,
    lastRawData: data,
    baseBytes: _estimateStreamingBaseBytes(
      data: data,
      committedPrefix: committedPrefix,
      committedBlocksBytes: committedBlocksBytes,
      tailBlocksBytes: tailBlocksBytes,
    ),
    lastEntry: entry,
  );
  entry.streamOwner = streamEntry;
  _mdStreamingCache.add(streamEntry);
  _mdStreamingCacheBytes += streamEntry.totalBytes;
  _trimStreamingCacheBytes(keep: streamEntry);
  return entry;
}

_MdCacheEntry _parseBlocksCached(String data, {required bool isStreaming}) {
  if (isStreaming) {
    return _parseStreamingCached(data);
  }
  final cached = _mdBlockCache.remove(data);
  if (cached != null) {
    _mdBlockCache[data] = cached;
    return cached;
  }
  _MdStreamingEntry? finished;
  for (var i = _mdStreamingCache.length - 1; i >= 0; i--) {
    if (_mdStreamingCache[i].lastRawData == data) {
      finished = _mdStreamingCache.removeAt(i);
      _mdStreamingCacheBytes -= finished.totalBytes;
      finished.lastEntry.streamOwner = null;
      break;
    }
  }
  final parsed = finished?.lastEntry.blocks ?? _parseBlocks(data);
  if (finished == null) {
    _markdownFullParseCount++;
    _markdownBlocksParsedCount += parsed.length;
  }
  if (parsed.isEmpty) return _MdCacheEntry(parsed);
  final blockBytes = _estimateBlocksBytes(data, parsed);
  if (blockBytes > _mdBlockCacheMaxBytes) return _MdCacheEntry(parsed);

  final canPromoteInline = finished != null &&
      finished.lastEntry.inlineSpans.isNotEmpty &&
      blockBytes + finished.lastEntry.bytes <= _mdBlockCacheMaxBytes;
  final totalBytes = canPromoteInline
      ? blockBytes + finished.lastEntry.bytes
      : blockBytes;

  while (_mdBlockCache.length >= _mdBlockCacheMaxEntries ||
      _mdBlockCacheBytes + totalBytes > _mdBlockCacheMaxBytes) {
    _evictOldestMarkdownEntry();
  }
  final entry = _MdCacheEntry(
    parsed,
    bytes: totalBytes,
    cacheKey: data,
    inlineSpans: canPromoteInline ? finished.lastEntry.inlineSpans : null,
    inlineSpanBytes: canPromoteInline ? finished.lastEntry.inlineSpanBytes : null,
  );
  _mdBlockCache[data] = entry;
  _mdBlockCacheBytes += totalBytes;
  return entry;
}

List<InlineSpan> _parseInlineCached(
  _MdCacheEntry entry,
  String text,
  TextStyle? base,
  TextStyle code, {
  bool cacheInline = true,
}) {
  if (!cacheInline ||
      (entry.isStreaming && entry.streamOwner == null) ||
      (!entry.isStreaming && entry.bytes == 0)) {
    return _parseInline(text, base, code);
  }
  final key = (text, base, code);
  final cached = entry.inlineSpans.remove(key);
  if (cached != null) {
    entry.inlineSpans[key] = cached;
    final sz = entry.inlineSpanBytes.remove(key);
    if (sz != null) entry.inlineSpanBytes[key] = sz;
    return cached;
  }

  final spans = _parseInline(text, base, code);
  // Account for the key, styles, span objects and text slices.
  final bytes = 256 + 2 * text.length + 192 * spans.length;
  if (entry.isStreaming) {
    final owner = entry.streamOwner;
    if (owner == null ||
        bytes > _mdStreamingInlineMaxBytes ||
        owner.baseBytes + bytes > _mdStreamingCacheMaxBytes) {
      return spans;
    }
    while (entry.inlineSpans.isNotEmpty &&
        entry.bytes + bytes > _mdStreamingInlineMaxBytes) {
      _evictOldestStreamingInline(entry);
    }
    while (_mdStreamingCache.length > 1 &&
        _mdStreamingCacheBytes + bytes > _mdStreamingCacheMaxBytes) {
      final evictIdx = identical(_mdStreamingCache.first, owner) ? 1 : 0;
      _removeStreamingEntryAt(evictIdx);
    }
    while (entry.inlineSpans.isNotEmpty &&
        _mdStreamingCacheBytes + bytes > _mdStreamingCacheMaxBytes) {
      _evictOldestStreamingInline(entry);
    }
    if (_mdStreamingCacheBytes + bytes <= _mdStreamingCacheMaxBytes &&
        entry.streamOwner != null) {
      entry.inlineSpans[key] = spans;
      entry.inlineSpanBytes[key] = bytes;
      entry.bytes += bytes;
      _mdStreamingCacheBytes += bytes;
    }
    return spans;
  }
  final cacheKey = entry.cacheKey;
  if (entry.bytes + bytes <= _mdBlockCacheMaxBytes &&
      cacheKey != null &&
      identical(_mdBlockCache[cacheKey], entry)) {
    while (_mdBlockCache.length > 1 &&
        _mdBlockCacheBytes + bytes > _mdBlockCacheMaxBytes) {
      _evictOldestMarkdownEntry();
    }
    if (identical(_mdBlockCache[cacheKey], entry) &&
        _mdBlockCacheBytes + bytes <= _mdBlockCacheMaxBytes) {
      entry.inlineSpans[key] = spans;
      entry.inlineSpanBytes[key] = bytes;
      entry.bytes += bytes;
      _mdBlockCacheBytes += bytes;
    }
  }
  return spans;
}

/// Borderless Material 3 Expressive Markdown renderer matching Antigravity 2.0:
/// - Clickable file chips with language-colored icons for `[name](file:///...)`
/// - Clickable web links for `[text](https://...)`
/// - Recursive inline parser (nested `` `code` `` and links inside `**bold**` / `*italic*`)
/// - Selectable inline code with a tonal background
/// - Nested bullet & numbered lists with real indentation, tables, dividers, and code cards
class AgyMarkdownView extends StatefulWidget {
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
    this.baseDirectory,
    this.workspaceRoot,
    this.untrustedReadme = false,
    this.allowedImageBaseDir,
    this.markdownPreviewDepth = 0,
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
  final String? baseDirectory;
  final String? workspaceRoot;
  final bool untrustedReadme;
  final String? allowedImageBaseDir;
  final int markdownPreviewDepth;

  @override
  State<AgyMarkdownView> createState() => _AgyMarkdownViewState();
}

class _AgyMarkdownViewState extends State<AgyMarkdownView> {
  String _selectedPlainText = '';

  @override
  void didUpdateWidget(covariant AgyMarkdownView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.data != oldWidget.data && _selectedPlainText.isNotEmpty) {
      _selectedPlainText = '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = _parseBlocksCached(
      widget.data,
      isStreaming: widget.isStreaming,
    );
    final blocks = entry.blocks;
    if (blocks.isEmpty) {
      return const SizedBox.shrink();
    }
    final body = _MarkdownLinkScope(
      view: widget,
      state: this,
      sidecarItems: widget.controller?.sidecarItems ?? const [],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < blocks.length; i++) ...[
            if (i > 0)
              SizedBox(height: _spacingBefore(blocks[i - 1], blocks[i])),
            _buildBlock(
              context,
              blocks[i],
              entry,
              cacheInline: !entry.isStreaming || i < entry.committedBlockCount,
            ),
          ],
        ],
      ),
    );
    if (widget.markdownPreviewDepth > 0) {
      return body;
    }
    return SelectionArea(
      onSelectionChanged: (content) {
        _selectedPlainText = content?.plainText.trim() ?? '';
      },
      contextMenuBuilder: (ctx, selectableRegionState) {
        final items = List<ContextMenuButtonItem>.from(
          selectableRegionState.contextMenuButtonItems,
        );
        if (widget.onAddToChat != null && _selectedPlainText.isNotEmpty) {
          final quote = _selectedPlainText;
          items.insert(
            0,
            ContextMenuButtonItem(
              label: context.tr('Add to Chat'),
              onPressed: () {
                ContextMenuController.removeAny();
                widget.onAddToChat!(quote);
              },
            ),
          );
        }
        return AdaptiveTextSelectionToolbar.buttonItems(
          anchors: selectableRegionState.contextMenuAnchors,
          buttonItems: items,
        );
      },
      child: body,
    );
  }

  double _spacingBefore(_MdBlock prev, _MdBlock next) {
    if (next.kind == _MdKind.heading) return 16;
    if (prev.kind == _MdKind.listItem && next.kind == _MdKind.listItem) {
      return 6;
    }
    return 10;
  }

  Widget _buildBlock(
    BuildContext context,
    _MdBlock block,
    _MdCacheEntry entry, {
    bool cacheInline = true,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    switch (block.kind) {
      case _MdKind.code:
        final card = _MarkdownCodeBlock(
          block: block,
          codeFontSize: widget.codeFontSize,
          previewDepth: widget.markdownPreviewDepth,
        );
        if (block.indentLevel <= 0) return card;
        return Padding(
          padding: EdgeInsets.only(left: block.indentLevel * 20.0),
          child: card,
        );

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
          3 || 4 => textTheme.titleSmall?.copyWith(
              fontSize: 15,
              fontWeight: FontWeight.w700,
            ),
          5 => textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          _ => textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: scheme.onSurfaceVariant,
            ),
        };
        return Text.rich(
          _inlineSpans(
            context,
            entry,
            block.text,
            style,
            cacheInline: cacheInline,
          ),
        );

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
          child: block.text.isEmpty
              ? const SizedBox(height: 12)
              : Text.rich(
                  _inlineSpans(
                    context,
                    entry,
                    block.text,
                    textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      height: 1.5,
                    ),
                    cacheInline: cacheInline,
                  ),
                ),
        );

      case _MdKind.listItem:
        final indentPx = block.indentLevel * 20.0;
        final isTask = block.taskChecked != null;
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
        final markerWidth = isTask
            ? 22.0
            : TextPainter.computeWidth(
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
                width: isTask
                    ? 22.0
                    : (markerWidth + 4).clamp(
                        isBullet ? 18.0 : 24.0,
                        double.infinity,
                      ),
                child: isTask
                    ? Semantics(
                        checked: block.taskChecked!,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: Icon(
                            block.taskChecked!
                                ? Symbols.check_box_rounded
                                : Symbols.check_box_outline_blank_rounded,
                            size: 16,
                            color: block.taskChecked!
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    : Text(marker, style: markerStyle),
              ),
              Expanded(
                child: Text.rich(
                  _inlineSpans(
                    context,
                    entry,
                    block.text,
                    textTheme.bodyMedium?.copyWith(
                      height: 1.55,
                      color: scheme.onSurface,
                    ),
                    cacheInline: cacheInline,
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
          onOpenFile: widget.untrustedReadme ? null : widget.onOpenFile,
          baseDirectory: widget.baseDirectory,
          workspaceRoot: widget.workspaceRoot,
          untrustedReadme: widget.untrustedReadme,
          allowedImageBaseDir: widget.allowedImageBaseDir,
        );

      case _MdKind.pluginCard:
        if (widget.untrustedReadme) {
          return const SizedBox.shrink();
        }
        return InlinePluginMarketplaceCard(
          catalogId: block.text,
          controller: widget.controller,
          onOpenPlugin: widget.onOpenCustomization,
        );

      case _MdKind.table:
        return _buildTable(
          context,
          block.tableRows,
          block.tableAlignments,
          entry,
          cacheInline: cacheInline,
        );

      case _MdKind.paragraph:
        return Text.rich(
          _inlineSpans(
            context,
            entry,
            block.text,
            textTheme.bodyMedium?.copyWith(
              height: 1.55,
              color: scheme.onSurface,
            ),
            cacheInline: cacheInline,
          ),
        );
    }
  }

  Widget _buildTable(
    BuildContext context,
    List<List<String>> rows,
    List<TextAlign> alignments,
    _MdCacheEntry entry, {
    bool cacheInline = true,
  }) {
    if (rows.isEmpty) return const SizedBox.shrink();
    final colCount = rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
    if (colCount == 0) return const SizedBox.shrink();

    return _MarkdownTableCard(
      rows: rows,
      alignments: alignments,
      colCount: colCount,
      buildCell: (ctx, text, isHeader, align) => Text.rich(
        _inlineSpans(
          ctx,
          entry,
          text,
          Theme.of(ctx).textTheme.bodySmall?.copyWith(
            fontWeight: isHeader ? FontWeight.w700 : FontWeight.w400,
            height: 1.45,
          ),
          cacheInline: cacheInline,
        ),
        textAlign: align,
      ),
    );
  }

  TextSpan _inlineSpans(
    BuildContext context,
    _MdCacheEntry entry,
    String text,
    TextStyle? base, {
    bool cacheInline = true,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final code = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: (widget.codeFontSize - 0.5).clamp(11.0, 16.0),
      height: 1.3,
      color: scheme.primary,
      // Translucent tint so RenderParagraph's selection highlight (painted
      // underneath TextStyle.backgroundColor) remains clearly visible.
      backgroundColor: scheme.onSurface.withValues(
        alpha: scheme.brightness == Brightness.dark ? 0.10 : 0.07,
      ),
    );
    return TextSpan(
      style: base,
      children: _parseInlineCached(
        entry,
        text,
        base,
        code,
        cacheInline: cacheInline,
      ),
    );
  }

  Widget _buildLink(
    BuildContext context,
    String label,
    String target,
    TextStyle? base,
  ) {
    final lowerTarget = target.trimLeft().toLowerCase();
    if (widget.untrustedReadme &&
        (lowerTarget.startsWith('customization://') ||
            lowerTarget.startsWith('sidecar://') ||
            lowerTarget.startsWith('conversation://') ||
            lowerTarget.startsWith('file://'))) {
      return Text(label, textScaler: TextScaler.noScaling, style: base);
    }
    if (target.startsWith('customization://')) {
      final dir = parseCustomizationDir(target);
      if (dir != null) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
          child: InlineCustomizationPill(
            label: label,
            dirName: dir,
            controller: widget.controller,
            onTap: widget.onOpenCustomization == null
                ? null
                : () => widget.onOpenCustomization!(dir),
          ),
        );
      }
    }
    if (target.startsWith('sidecar://')) {
      final parsed = parseSidecarUri(
        target,
        knownSidecarIds:
            widget.controller?.sidecarItems.map((s) => s.sidecarId) ?? const [],
      );
      if (parsed != null) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
          child: InlineSidecarPill(
            label: label,
            sidecarId: parsed.sidecarId,
            viewPath: parsed.viewPath,
            controller: widget.controller,
            onTap: widget.onOpenSidecar == null
                ? null
                : () => widget.onOpenSidecar!(parsed.sidecarId, parsed.viewPath),
          ),
        );
      }
    }
    if (target.startsWith('conversation://')) {
      final convId = parseConversationId(target);
      if (convId != null) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
          child: InlineConversationPill(
            label: label,
            conversationId: convId,
            onTap: widget.onOpenConversation == null
                ? null
                : () => widget.onOpenConversation!(convId),
          ),
        );
      }
    }

    final scheme = Theme.of(context).colorScheme;
    final isFile =
        target.startsWith('file://') || _looksLikeRelativeFileTarget(target);

    return Tooltip(
      message: target.startsWith('file://')
          ? safeDecodeUri(target.replaceFirst('file:///', ''))
          : target,
      waitDuration: const Duration(milliseconds: 450),
      child: Semantics(
        link: true,
        child: InkWell(
          mouseCursor: SystemMouseCursors.click,
          onTap: () => _handleLinkTap(target),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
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
                    height: 1.15,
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
    );
  }

  Future<void> _handleLinkTap(String target) {
    final lowerTarget = target.trimLeft().toLowerCase();
    if (widget.untrustedReadme &&
        (lowerTarget.startsWith('customization://') ||
            lowerTarget.startsWith('sidecar://') ||
            lowerTarget.startsWith('conversation://') ||
            lowerTarget.startsWith('file://'))) {
      return Future.value();
    }
    if (target.startsWith('customization://')) {
      final dir = parseCustomizationDir(target);
      if (dir != null && widget.onOpenCustomization != null) {
        widget.onOpenCustomization!(dir);
        return Future.value();
      }
    }
    if (target.startsWith('sidecar://')) {
      final parsed = parseSidecarUri(
        target,
        knownSidecarIds:
            widget.controller?.sidecarItems.map((s) => s.sidecarId) ?? const [],
      );
      if (parsed != null && widget.onOpenSidecar != null) {
        widget.onOpenSidecar!(parsed.sidecarId, parsed.viewPath);
        return Future.value();
      }
    }
    if (target.startsWith('conversation://')) {
      final convId = parseConversationId(target);
      if (convId != null && widget.onOpenConversation != null) {
        widget.onOpenConversation!(convId);
        return Future.value();
      }
    }
    return launchSafeMarkdownLink(
      target,
      onOpenFile: widget.untrustedReadme ? null : widget.onOpenFile,
      baseDirectory: widget.baseDirectory,
      workspaceRoot: widget.workspaceRoot,
    );
  }
}

class _MarkdownLinkScope extends InheritedWidget {
  const _MarkdownLinkScope({
    required this.view,
    required this.state,
    required this.sidecarItems,
    required super.child,
  });

  final AgyMarkdownView view;
  final _AgyMarkdownViewState state;
  final List<SidecarStatusItem> sidecarItems;

  @override
  bool updateShouldNotify(_MarkdownLinkScope oldWidget) =>
      sidecarItems != oldWidget.sidecarItems ||
      view.controller != oldWidget.view.controller ||
      view.onOpenFile != oldWidget.view.onOpenFile ||
      view.onOpenCustomization != oldWidget.view.onOpenCustomization ||
      view.onOpenSidecar != oldWidget.view.onOpenSidecar ||
      view.onOpenConversation != oldWidget.view.onOpenConversation ||
      view.baseDirectory != oldWidget.view.baseDirectory ||
      view.workspaceRoot != oldWidget.view.workspaceRoot ||
      view.untrustedReadme != oldWidget.view.untrustedReadme ||
      view.allowedImageBaseDir != oldWidget.view.allowedImageBaseDir;
}

// Cached spans carry only the link data. Each mounted link uses its own view.
class _MarkdownLink extends StatelessWidget {
  const _MarkdownLink(this.label, this.target, this.style, {super.key});

  final String label;
  final String target;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<_MarkdownLinkScope>();
    if (scope == null) {
      return Text(label, textScaler: TextScaler.noScaling, style: style);
    }
    return scope.state._buildLink(context, label, target, style);
  }
}

const _inlineLinkPartLimit = 2048;
final _inlineWhitespace = RegExp(r'\s');
final _inlineFormatting = RegExp(
  r'`([^`\n]+)`|\*\*((?:(?!\*\*).)+)\*\*|~~((?:(?!~~).)+)~~|\*([^*\n]+)\*',
);
final _inlineHtmlSubSup = RegExp(
  r'<(sub|sup)>([\s\S]*?)</\1>',
  caseSensitive: false,
);

@visibleForTesting
List<InlineSpan> parseInlineForTest(String text) =>
    _parseInline(text, null, const TextStyle());

typedef _InlineLinkBounds = ({int labelEnd, int targetEnd});

Map<int, _InlineLinkBounds> _scanInlineLinks(String text) {
  final links = <int, _InlineLinkBounds>{};
  if (!text.contains('[')) return links;

  // Scanning backwards gives each opening bracket its matching closing bracket
  // on the same line while supporting balanced inner `[...]` pairs inside link
  // labels (for example `[13. Poppy - new way out [E].flac](file:///...)`).
  final parentheses = <int>[];
  var matchedParenthesis = -1;
  var labelEnd = -1;
  var targetEnd = -1;
  var innerBracketDepth = 0;
  for (var i = text.length - 1; i >= 0; i--) {
    switch (text.codeUnitAt(i)) {
      case 0x29: // )
        parentheses.add(i);
      case 0x28: // (
        matchedParenthesis = parentheses.isEmpty
            ? -1
            : parentheses.removeLast();
      case 0x5d: // ]
        final nextIsParen =
            i + 1 < text.length &&
            text.codeUnitAt(i + 1) == 0x28 &&
            matchedParenthesis > i + 2;
        if (nextIsParen) {
          labelEnd = i;
          targetEnd = matchedParenthesis;
          innerBracketDepth = 0;
        } else if (labelEnd != -1) {
          innerBracketDepth++;
        }
      case 0x5b: // [
        if (innerBracketDepth > 0) {
          innerBracketDepth--;
        } else if (labelEnd != -1) {
          final labelLength = labelEnd - i - 1;
          final targetLength = targetEnd - labelEnd - 2;
          if (labelLength > 0 &&
              labelLength <= _inlineLinkPartLimit &&
              targetLength > 0 &&
              targetLength <= _inlineLinkPartLimit) {
            links[i] = (labelEnd: labelEnd, targetEnd: targetEnd);
          }
          labelEnd = -1;
          targetEnd = -1;
        }
      case 0x0a || 0x0d || 0x2028 || 0x2029:
        labelEnd = -1;
        targetEnd = -1;
        innerBracketDepth = 0;
        parentheses.clear();
      default:
        if (parentheses.isNotEmpty &&
            _inlineWhitespace.matchAsPrefix(text, i) != null) {
          parentheses.clear();
        }
    }
  }
  return links;
}

typedef _InlineMathBounds = ({int contentStart, int contentEnd, int end});

Map<int, _InlineMathBounds> _scanInlineMath(
  String text,
  Map<int, _InlineLinkBounds> links,
) {
  if (!text.contains(r'$') && !text.contains(r'\(')) return const {};
  final math = <int, _InlineMathBounds>{};
  var nextParenClose = -2;
  var nextNewline = -2;
  var failedDollarLineEnd = -1;
  var offset = 0;

  while (offset < text.length) {
    final link = links[offset];
    if (link != null) {
      offset = link.targetEnd + 1;
      continue;
    }
    final cu = text.codeUnitAt(offset);
    if (cu == 0x60) {
      final code = _inlineFormatting.matchAsPrefix(text, offset);
      offset = code?.end ?? offset + 1;
      continue;
    }
    if (cu == 0x5c && offset + 1 < text.length) {
      if (nextParenClose != -1 && text.codeUnitAt(offset + 1) == 0x28) {
        final searchFrom = offset + 2;
        if (nextParenClose < searchFrom) {
          nextParenClose = text.indexOf(r'\)', searchFrom);
        }
        if (nextParenClose == -1) {
          offset += 2;
          continue;
        }
        if (nextNewline != -1 && nextNewline < searchFrom) {
          nextNewline = text.indexOf('\n', searchFrom);
        }
        if (nextNewline == -1 || nextNewline > nextParenClose) {
          final inner = text.substring(searchFrom, nextParenClose).trim();
          if (inner.isNotEmpty) {
            math[offset] = (
              contentStart: searchFrom,
              contentEnd: nextParenClose,
              end: nextParenClose + 2,
            );
            offset = nextParenClose + 2;
            continue;
          }
        }
      }
      offset += 2;
      continue;
    }
    if (cu == 0x24 && offset >= failedDollarLineEnd) {
      final prevIsDollar = offset > 0 && text.codeUnitAt(offset - 1) == 0x24;
      final next = offset + 1 < text.length ? text.codeUnitAt(offset + 1) : -1;
      final nextInvalid =
          next == -1 ||
          next == 0x24 ||
          next == 0x20 ||
          next == 0x09 ||
          next == 0x0a ||
          next == 0x0d;
      if (!prevIsDollar && !nextInvalid) {
        var scan = offset + 1;
        var close = -1;
        while (scan < text.length) {
          final s = text.codeUnitAt(scan);
          if (s == 0x0a || s == 0x0d) break;
          if (s == 0x5c && scan + 1 < text.length) {
            scan += 2;
            continue;
          }
          if (s == 0x24) {
            final before = text.codeUnitAt(scan - 1);
            final after = scan + 1 < text.length ? text.codeUnitAt(scan + 1) : -1;
            final beforeSpace = before == 0x20 || before == 0x09;
            final afterDigit = after >= 0x30 && after <= 0x39;
            final afterDollar = after == 0x24;
            if (scan > offset + 1 &&
                !beforeSpace &&
                !afterDigit &&
                !afterDollar) {
              close = scan;
              break;
            }
          }
          scan++;
        }
        if (close != -1) {
          final inner = text.substring(offset + 1, close).trim();
          if (inner.isNotEmpty) {
            math[offset] = (
              contentStart: offset + 1,
              contentEnd: close,
              end: close + 1,
            );
            offset = close + 1;
            continue;
          }
        } else {
          failedDollarLineEnd = scan;
        }
      }
    }
    offset++;
  }
  return math;
}

String _maskLinksAndMathForFormatting(
  String text,
  Map<int, _InlineLinkBounds> links,
  Map<int, _InlineMathBounds> mathSpans,
) {
  if (links.isEmpty && mathSpans.isEmpty) return text;

  // Keep the original offsets while hiding delimiters inside whole link/math tokens.
  // Inline code consumes its contents before a later link or math start can match.
  final masked = StringBuffer();
  var last = 0;
  var offset = 0;
  while (offset < text.length) {
    final link = links[offset];
    if (link != null) {
      final end = link.targetEnd + 1;
      masked
        ..write(text.substring(last, offset))
        ..write('x' * (end - offset));
      last = offset = end;
      continue;
    }
    final math = mathSpans[offset];
    if (math != null) {
      masked
        ..write(text.substring(last, offset))
        ..write('x' * (math.end - offset));
      last = offset = math.end;
      continue;
    }
    final code = text.codeUnitAt(offset) == 0x60
        ? _inlineFormatting.matchAsPrefix(text, offset)
        : null;
    offset = code?.end ?? offset + 1;
  }
  if (last == 0) return text;
  masked.write(text.substring(last));
  return masked.toString();
}

List<InlineSpan> _parseInline(
  String text,
  TextStyle? base,
  TextStyle codeStyle, {
  Map<(String, String), int>? linkOccurrences,
}) {
  final occurrences = linkOccurrences ?? <(String, String), int>{};
  final spans = <InlineSpan>[];
  final links = _scanInlineLinks(text);
  final mathSpans = _scanInlineMath(text, links);
  final formattingText = _maskLinksAndMathForFormatting(text, links, mathSpans);
  var last = 0;
  var offset = 0;

  while (offset < text.length) {
    final link = links[offset];
    final math = link == null ? mathSpans[offset] : null;
    final formatting = (link == null && math == null)
        ? switch (text.codeUnitAt(offset)) {
            0x60 => _inlineFormatting.matchAsPrefix(text, offset),
            0x2a || 0x7e => _inlineFormatting.matchAsPrefix(
              formattingText,
              offset,
            ),
            0x3c => _inlineHtmlSubSup.matchAsPrefix(formattingText, offset),
            _ => null,
          }
        : null;
    var isEscapedPipe = false;
    if (link == null &&
        math == null &&
        text.codeUnitAt(offset) == 0x5c &&
        offset + 1 < text.length &&
        text.codeUnitAt(offset + 1) == 0x7c) {
      var backslashes = 0;
      for (var i = offset; i >= 0 && text.codeUnitAt(i) == 0x5c; i--) {
        backslashes++;
      }
      isEscapedPipe = backslashes.isOdd;
    }
    if (link == null && math == null && formatting == null && !isEscapedPipe) {
      offset++;
      continue;
    }
    if (offset > last) {
      spans.add(TextSpan(text: text.substring(last, offset), style: base));
    }

    if (isEscapedPipe) {
      spans.add(TextSpan(text: '|', style: base));
      offset += 2;
    } else if (math != null) {
      final expr = text.substring(math.contentStart, math.contentEnd).trim();
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: InlineLatexMathView(
            source: expr,
            fontSize: base?.fontSize ?? 14,
          ),
        ),
      );
      offset = math.end;
    } else if (link != null) {
      final label = text.substring(offset + 1, link.labelEnd);
      final target = text.substring(link.labelEnd + 2, link.targetEnd);
      final occKey = (target, label);
      final occurrence = occurrences[occKey] ?? 0;
      occurrences[occKey] = occurrence + 1;
      final isPillTarget =
          target.startsWith('customization://') ||
          target.startsWith('sidecar://') ||
          target.startsWith('conversation://');
      spans.add(
        WidgetSpan(
          alignment: isPillTarget
              ? PlaceholderAlignment.middle
              : PlaceholderAlignment.baseline,
          baseline: isPillTarget ? null : TextBaseline.alphabetic,
          child: _MarkdownLink(
            label,
            target,
            base,
            key: ValueKey<(String, String, int)>((target, label, occurrence)),
          ),
        ),
      );
      offset = link.targetEnd + 1;
    } else {
      final match = formatting!;
      if (identical(match.pattern, _inlineHtmlSubSup)) {
        final tag = match.group(1)!.toLowerCase();
        final openLen = tag.length + 2; // <sub> / <sup>
        final closeLen = tag.length + 3; // </sub> / </sup>
        final inner = text.substring(offset + openLen, match.end - closeLen);
        final style = base ?? const TextStyle();
        final baseSize = style.fontSize ?? 14.0;
        final isSub = tag == 'sub';
        final scaledSize = (baseSize * (isSub ? 0.84 : 0.78)).clamp(10.0, 14.0);
        final subStyle = style.copyWith(
          fontSize: scaledSize,
          color: isSub ? style.color?.withValues(alpha: 0.78) : style.color,
        );
        final subCodeSize =
            ((codeStyle.fontSize ?? 12.0) * 0.86).clamp(10.0, 14.0);
        spans.addAll(
          _parseInline(
            inner,
            subStyle,
            codeStyle.copyWith(fontSize: subCodeSize),
            linkOccurrences: occurrences,
          ),
        );
      } else {
        final code = match.group(1);
        if (code != null) {
          final style = codeStyle.copyWith(
            fontWeight: base?.fontWeight ?? FontWeight.w500,
          );
          spans.add(TextSpan(text: code, style: base?.merge(style) ?? style));
        } else {
          final style = base ?? const TextStyle();
          if (match.group(2) != null) {
            spans.addAll(
              _parseInline(
                text.substring(offset + 2, match.end - 2),
                style.copyWith(fontWeight: FontWeight.w700),
                codeStyle,
                linkOccurrences: occurrences,
              ),
            );
          } else if (match.group(3) != null) {
            spans.addAll(
              _parseInline(
                text.substring(offset + 2, match.end - 2),
                style.copyWith(decoration: TextDecoration.lineThrough),
                codeStyle,
                linkOccurrences: occurrences,
              ),
            );
          } else {
            spans.addAll(
              _parseInline(
                text.substring(offset + 1, match.end - 1),
                style.copyWith(fontStyle: FontStyle.italic),
                codeStyle,
                linkOccurrences: occurrences,
              ),
            );
          }
        }
      }
      offset = match.end;
    }
    last = offset;
  }

  if (last < text.length) {
    spans.add(TextSpan(text: text.substring(last), style: base));
  }
  return spans;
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
    this.tableAlignments = const [],
    this.taskChecked,
  });

  final _MdKind kind;
  final String text;
  final String language;
  final int level;
  final String prefix;
  final int indentLevel;
  final List<List<String>> tableRows;
  final List<TextAlign> tableAlignments;
  final bool? taskChecked;
}

int _countLeadingSpaces(String line) {
  var count = 0;
  while (count < line.length && line.codeUnitAt(count) == 0x20) {
    count++;
  }
  return count;
}

String _stripLeadingSpaces(String line, int maxSpaces) {
  var count = 0;
  while (count < maxSpaces &&
      count < line.length &&
      line.codeUnitAt(count) == 0x20) {
    count++;
  }
  return count == 0 ? line : line.substring(count);
}

({String char, int length, String language, int indent})? _matchOpeningFence(
  String line, {
  int maxLeadingSpaces = 3,
}) {
  final indent = _countLeadingSpaces(line);
  if (indent > maxLeadingSpaces || indent >= line.length) return null;
  final ch = line[indent];
  if (ch != '`' && ch != '~') return null;
  var len = 0;
  while (indent + len < line.length && line[indent + len] == ch) {
    len++;
  }
  if (len < 3) return null;
  final info = line.substring(indent + len).trim();
  if (ch == '`' && info.contains('`')) return null;
  return (char: ch, length: len, language: info, indent: indent);
}

bool _isClosingFence(String line, String fenceChar, int minLength) {
  final indent = _countLeadingSpaces(line);
  if (indent > 3 || indent >= line.length || line[indent] != fenceChar) {
    return false;
  }
  var len = 0;
  while (indent + len < line.length && line[indent + len] == fenceChar) {
    len++;
  }
  return len >= minLength && line.substring(indent + len).trim().isEmpty;
}

bool _endsWithUnescapedPipe(String s) {
  if (!s.endsWith('|')) return false;
  var backslashes = 0;
  for (var i = s.length - 2; i >= 0 && s.codeUnitAt(i) == 0x5c; i--) {
    backslashes++;
  }
  return backslashes.isEven;
}

String _stripQuotePrefix(String trimmed) {
  if (trimmed == '>') return '';
  final after = trimmed.substring(1);
  return after.startsWith(' ') ? after.substring(1) : after;
}

final _mdDividerRe = RegExp(r'^(-{3,}|\*{3,}|_{3,})$');
final _mdTableSepRe = RegExp(r'^\|[\s:|-]+\|$');
final _mdPluginCardsOnlyRe = RegExp(
  r'''^(?:<plugin-card\s+catalog-id=["']([^"']+)["']\s*(?:/>|>\s*</plugin-card>)\s*)+$''',
);
final _mdPluginCardRe = RegExp(
  r'''<plugin-card\s+catalog-id=["']([^"']+)["']\s*(?:/>|>\s*</plugin-card>)''',
);
({String alt, String url})? _parseStandaloneImage(String trimmed) {
  if (!trimmed.startsWith('![') || !trimmed.endsWith(')')) return null;
  final closeBracket = trimmed.indexOf(']', 2);
  if (closeBracket < 2 ||
      closeBracket + 1 >= trimmed.length ||
      trimmed.codeUnitAt(closeBracket + 1) != 0x28) {
    return null;
  }
  final alt = trimmed.substring(2, closeBracket);
  final urlStart = closeBracket + 2;
  var depth = 1;
  var i = urlStart;
  while (i < trimmed.length) {
    final cu = trimmed.codeUnitAt(i);
    if (cu == 0x5c && i + 1 < trimmed.length) {
      i += 2;
      continue;
    }
    if (cu == 0x28) {
      depth++;
    } else if (cu == 0x29) {
      depth--;
      if (depth == 0) {
        if (i != trimmed.length - 1) return null;
        final url = trimmed.substring(urlStart, i).trim();
        if (url.isEmpty) return null;
        return (alt: alt.trim(), url: url);
      }
    }
    i++;
  }
  return null;
}
final _mdHeadingRe = RegExp(r'^(#{1,6})\s+(.+)$');
final _mdBulletRe = RegExp(r'^([-*+])(\s+)(.+)$');
final _mdTaskRe = RegExp(r'^\[([ xX])\](?:\s+(.*)|$)');
final _mdOrderedRe = RegExp(r'^(\d+[.)])(\s+)(.+)$');

typedef _ParseTailResult = ({
  List<_MdBlock> blocks,
  int safeOffset,
  int safeBlockCount,
  int? safeListContentIndent,
  int? safeListIndentLevel,
  bool safeSawBlankAfterList,
});

_ParseTailResult _parseBlocksRange(
  String raw, {
  int startOffset = 0,
  int? initialListContentIndent,
  int? initialListIndentLevel,
  bool initialSawBlankAfterList = false,
  bool trackCommitPoint = false,
}) {
  if (startOffset >= raw.length) {
    return (
      blocks: const [],
      safeOffset: startOffset,
      safeBlockCount: 0,
      safeListContentIndent: initialListContentIndent,
      safeListIndentLevel: initialListIndentLevel,
      safeSawBlankAfterList: initialSawBlankAfterList,
    );
  }

  final lines = <String>[];
  final lineStarts = <int>[];
  final lineEnds = <int>[];
  var pos = startOffset;
  while (pos < raw.length) {
    final nl = raw.indexOf('\n', pos);
    if (nl == -1) {
      final end = raw.codeUnitAt(raw.length - 1) == 0x0d
          ? raw.length - 1
          : raw.length;
      lineStarts.add(pos);
      lines.add(raw.substring(pos, end));
      lineEnds.add(-1);
      break;
    }
    final end = (nl > pos && raw.codeUnitAt(nl - 1) == 0x0d) ? nl - 1 : nl;
    lineStarts.add(pos);
    lines.add(raw.substring(pos, end));
    lineEnds.add(nl + 1);
    pos = nl + 1;
  }

  final blocks = <_MdBlock>[];
  var inCode = false;
  var codeLang = '';
  var codeFenceChar = '';
  var codeFenceLen = 0;
  var codeStripIndent = 0;
  var codeIndentLevel = 0;
  int? activeListContentIndent = initialListContentIndent;
  int? activeListIndentLevel = initialListIndentLevel;
  var sawBlankAfterList = initialSawBlankAfterList;
  final codeBuf = StringBuffer();
  final paraBuf = StringBuffer();

  var safeOffset = startOffset;
  var safeBlockCount = 0;
  var safeListContentIndent = initialListContentIndent;
  var safeListIndentLevel = initialListIndentLevel;
  var safeSawBlankAfterList = initialSawBlankAfterList;
  var unclosedMathOpen = false;
  var unclosedMathStartLine = -1;
  var unclosedMathBlankLines = 0;
  const maxUnclosedMathLines = 16;
  var noClosingDoubleDollar = false;
  var noClosingDisplayBracket = false;

  void clearListContext() {
    activeListContentIndent = null;
    activeListIndentLevel = null;
    sawBlankAfterList = false;
  }

  void flushParagraph() {
    final p = paraBuf.toString().trim();
    if (p.isNotEmpty) {
      blocks.add(_MdBlock(kind: _MdKind.paragraph, text: p));
    }
    paraBuf.clear();
  }

  void markSafeAfterLine(int lineIdx) {
    if (!trackCommitPoint) return;
    if (unclosedMathOpen) {
      if (lineIdx - unclosedMathStartLine < maxUnclosedMathLines) return;
      unclosedMathOpen = false;
      unclosedMathStartLine = -1;
      unclosedMathBlankLines = 0;
    }
    final endOffset = lineEnds[lineIdx];
    if (endOffset == -1) return;
    safeOffset = endOffset;
    safeBlockCount = blocks.length;
    safeListContentIndent = activeListContentIndent;
    safeListIndentLevel = activeListIndentLevel;
    safeSawBlankAfterList = sawBlankAfterList;
  }

  void markSafeBeforeLine(int lineIdx) {
    if (!trackCommitPoint) return;
    if (unclosedMathOpen) {
      if (lineIdx - unclosedMathStartLine < maxUnclosedMathLines) return;
      unclosedMathOpen = false;
      unclosedMathStartLine = -1;
      unclosedMathBlankLines = 0;
    }
    final start = lineStarts[lineIdx];
    if (start <= safeOffset) return;
    safeOffset = start;
    safeBlockCount = blocks.length;
    safeListContentIndent = activeListContentIndent;
    safeListIndentLevel = activeListIndentLevel;
    safeSawBlankAfterList = sawBlankAfterList;
  }

  var idx = 0;
  while (idx < lines.length) {
    final cur = idx;
    final line = lines[idx];
    idx++;

    if (inCode) {
      final contentLine = _stripLeadingSpaces(line, codeStripIndent);
      if (_isClosingFence(contentLine, codeFenceChar, codeFenceLen)) {
        inCode = false;
        blocks.add(
          _MdBlock(
            kind: _MdKind.code,
            text: codeBuf.toString().trimRight(),
            language: codeLang,
            indentLevel: codeIndentLevel,
          ),
        );
        codeBuf.clear();
        // Safe even inside a list: blocks.last is code, not listItem, so a
        // continuation line cannot mutate it; list scalars are preserved.
        markSafeAfterLine(cur);
      } else {
        codeBuf.writeln(contentLine);
      }
      continue;
    }

    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      flushParagraph();
      if (activeListContentIndent != null) {
        sawBlankAfterList = true;
      }
      if (unclosedMathOpen) {
        unclosedMathBlankLines++;
        if (unclosedMathBlankLines >= 2 ||
            cur - unclosedMathStartLine >= maxUnclosedMathLines) {
          unclosedMathOpen = false;
          unclosedMathStartLine = -1;
          unclosedMathBlankLines = 0;
        }
      }
      markSafeAfterLine(cur);
      continue;
    }

    final leadingSpaces = _countLeadingSpaces(line);
    final inListFence =
        activeListContentIndent != null &&
        (leadingSpaces >= activeListContentIndent! ||
            (!sawBlankAfterList && leadingSpaces >= 2));
    final listStripBase = inListFence
        ? (leadingSpaces >= activeListContentIndent!
              ? activeListContentIndent!
              : leadingSpaces)
        : 0;
    final openingFence = _matchOpeningFence(
      inListFence ? _stripLeadingSpaces(line, listStripBase) : line,
    );
    if (openingFence != null) {
      flushParagraph();
      inCode = true;
      codeFenceChar = openingFence.char;
      codeFenceLen = openingFence.length;
      codeLang = openingFence.language;
      codeStripIndent = listStripBase + openingFence.indent;
      codeIndentLevel = inListFence
          ? (activeListIndentLevel! + 1).clamp(0, 4)
          : 0;
      codeBuf.clear();
      continue;
    }

    if (trimmed.startsWith(r'$$') || trimmed.startsWith(r'\[')) {
      final isDoubleDollar = trimmed.startsWith(r'$$');
      final closeDelim = isDoubleDollar ? r'$$' : r'\]';
      final firstRest = trimmed.substring(2).trim();
      if (trimmed.length >= 4 && trimmed.endsWith(closeDelim)) {
        final inner = trimmed.substring(2, trimmed.length - 2).trim();
        if (inner.isNotEmpty) {
          flushParagraph();
          clearListContext();
          blocks.add(_MdBlock(kind: _MdKind.math, text: inner));
          markSafeAfterLine(cur);
          continue;
        }
      }
      final alreadyNoClose = isDoubleDollar
          ? noClosingDoubleDollar
          : noClosingDisplayBracket;
      var closeIdx = -1;
      if (!alreadyNoClose) {
        for (var scan = idx; scan < lines.length; scan++) {
          if (lines[scan].trim().endsWith(closeDelim)) {
            closeIdx = scan;
            break;
          }
        }
      }
      if (closeIdx >= 0) {
        flushParagraph();
        clearListContext();
        final mathBuf = StringBuffer();
        if (firstRest.isNotEmpty) mathBuf.writeln(firstRest);
        while (idx < closeIdx) {
          mathBuf.writeln(lines[idx++]);
        }
        final mTrim = lines[idx++].trim();
        final beforeEnd = mTrim.substring(0, mTrim.length - 2).trim();
        if (beforeEnd.isNotEmpty) mathBuf.writeln(beforeEnd);
        blocks.add(
          _MdBlock(kind: _MdKind.math, text: mathBuf.toString().trim()),
        );
        markSafeAfterLine(closeIdx);
        continue;
      }
      if (isDoubleDollar) {
        noClosingDoubleDollar = true;
      } else {
        noClosingDisplayBracket = true;
      }
      if (!unclosedMathOpen) {
        unclosedMathOpen = true;
        unclosedMathStartLine = cur;
      }
    }

    if (_mdDividerRe.hasMatch(trimmed)) {
      flushParagraph();
      clearListContext();
      blocks.add(const _MdBlock(kind: _MdKind.divider));
      markSafeAfterLine(cur);
      continue;
    }

    // Markdown pipe table
    if (trimmed.length > 1 &&
        trimmed.startsWith('|') &&
        _endsWithUnescapedPipe(trimmed) &&
        idx < lines.length &&
        _mdTableSepRe.hasMatch(lines[idx].trim())) {
      flushParagraph();
      clearListContext();
      final tableRows = <List<String>>[_splitTableRow(trimmed)];
      final tableAlignments = _parseTableAlignments(lines[idx].trim());
      var lastTableLine = idx;
      idx++; // skip separator row
      var tableClosed = false;
      while (idx < lines.length) {
        final nextTrim = lines[idx].trim();
        if (nextTrim.length <= 1 ||
            !nextTrim.startsWith('|') ||
            !_endsWithUnescapedPipe(nextTrim)) {
          if (lineEnds[idx] != -1) tableClosed = true;
          break;
        }
        tableRows.add(_splitTableRow(nextTrim));
        lastTableLine = idx;
        idx++;
      }
      blocks.add(
        _MdBlock(
          kind: _MdKind.table,
          tableRows: tableRows,
          tableAlignments: tableAlignments,
        ),
      );
      if (tableClosed) markSafeAfterLine(lastTableLine);
      continue;
    }

    if (_mdPluginCardsOnlyRe.hasMatch(trimmed)) {
      final pluginCardMatch = _mdPluginCardRe.allMatches(trimmed);
      flushParagraph();
      clearListContext();
      for (final m in pluginCardMatch) {
        final cid = m.group(1)?.trim() ?? '';
        if (cid.isNotEmpty) {
          blocks.add(_MdBlock(kind: _MdKind.pluginCard, text: cid));
        }
      }
      markSafeAfterLine(cur);
      continue;
    }

    final imgMatch = _parseStandaloneImage(trimmed);
    if (imgMatch != null) {
      flushParagraph();
      clearListContext();
      blocks.add(
        _MdBlock(
          kind: _MdKind.image,
          language: imgMatch.alt,
          text: imgMatch.url,
        ),
      );
      markSafeAfterLine(cur);
      continue;
    }

    final headingMatch = _mdHeadingRe.firstMatch(trimmed);
    if (headingMatch != null) {
      flushParagraph();
      clearListContext();
      blocks.add(
        _MdBlock(
          kind: _MdKind.heading,
          level: headingMatch.group(1)!.length,
          text: headingMatch.group(2)!,
        ),
      );
      markSafeAfterLine(cur);
      continue;
    }

    if (trimmed.startsWith('>')) {
      flushParagraph();
      clearListContext();
      final quoteLines = <String>[_stripQuotePrefix(trimmed)];
      var lastQuoteLine = cur;
      var quoteClosed = false;
      while (idx < lines.length) {
        final qTrim = lines[idx].trim();
        if (qTrim.startsWith('>')) {
          quoteLines.add(_stripQuotePrefix(qTrim));
          lastQuoteLine = idx;
          idx++;
        } else {
          if (lineEnds[idx] != -1) quoteClosed = true;
          break;
        }
      }
      blocks.add(_MdBlock(kind: _MdKind.quote, text: quoteLines.join('\n')));
      if (quoteClosed) markSafeAfterLine(lastQuoteLine);
      continue;
    }

    final indentLevel = (leadingSpaces ~/ 2).clamp(0, 4);

    final bulletMatch = _mdBulletRe.firstMatch(trimmed);
    if (bulletMatch != null) {
      flushParagraph();
      if (lineEnds[cur] != -1) markSafeBeforeLine(cur);
      final rawItem = bulletMatch.group(3)!;
      final taskMatch = _mdTaskRe.firstMatch(rawItem);
      final isTask = taskMatch != null;
      final checked = isTask && taskMatch.group(1)!.toLowerCase() == 'x';
      activeListContentIndent =
          leadingSpaces +
          bulletMatch.group(1)!.length +
          bulletMatch.group(2)!.length;
      activeListIndentLevel = indentLevel;
      sawBlankAfterList = false;
      blocks.add(
        _MdBlock(
          kind: _MdKind.listItem,
          prefix: isTask ? (checked ? '☑' : '☐') : '•',
          indentLevel: indentLevel,
          text: isTask ? (taskMatch.group(2) ?? '') : rawItem,
          taskChecked: isTask ? checked : null,
        ),
      );
      continue;
    }

    final numMatch = _mdOrderedRe.firstMatch(trimmed);
    if (numMatch != null) {
      flushParagraph();
      if (lineEnds[cur] != -1) markSafeBeforeLine(cur);
      activeListContentIndent =
          leadingSpaces +
          numMatch.group(1)!.length +
          numMatch.group(2)!.length;
      activeListIndentLevel = indentLevel;
      sawBlankAfterList = false;
      blocks.add(
        _MdBlock(
          kind: _MdKind.listItem,
          prefix: numMatch.group(1)!,
          indentLevel: indentLevel,
          text: numMatch.group(3)!,
        ),
      );
      continue;
    }

    if (paraBuf.isEmpty &&
        !sawBlankAfterList &&
        activeListContentIndent != null &&
        leadingSpaces >= 2 &&
        blocks.isNotEmpty &&
        blocks.last.kind == _MdKind.listItem) {
      final prev = blocks.last;
      blocks[blocks.length - 1] = _MdBlock(
        kind: _MdKind.listItem,
        prefix: prev.prefix,
        indentLevel: prev.indentLevel,
        text: '${prev.text}\n$trimmed',
        taskChecked: prev.taskChecked,
      );
      continue;
    }

    clearListContext();
    if (paraBuf.isNotEmpty) paraBuf.write('\n');
    paraBuf.write(trimmed);
  }

  if (inCode && codeBuf.isNotEmpty) {
    blocks.add(
      _MdBlock(
        kind: _MdKind.code,
        text: codeBuf.toString().trimRight(),
        language: codeLang,
        indentLevel: codeIndentLevel,
      ),
    );
  }
  flushParagraph();
  return (
    blocks: blocks,
    safeOffset: safeOffset,
    safeBlockCount: safeBlockCount,
    safeListContentIndent: safeListContentIndent,
    safeListIndentLevel: safeListIndentLevel,
    safeSawBlankAfterList: safeSawBlankAfterList,
  );
}

List<_MdBlock> _parseBlocks(String input) =>
    _parseBlocksRange(input, trackCommitPoint: false).blocks;

@visibleForTesting
List<
  ({
    String kind,
    String text,
    String language,
    int level,
    String prefix,
    int indentLevel,
    List<List<String>> tableRows,
    bool? taskChecked,
  })
>
parseBlocksForTest(String input, {bool streaming = false}) => [
  for (final b in _parseBlocksCached(input, isStreaming: streaming).blocks)
    (
      kind: b.kind.name,
      text: b.text,
      language: b.language,
      level: b.level,
      prefix: b.prefix,
      indentLevel: b.indentLevel,
      tableRows: b.tableRows,
      taskChecked: b.taskChecked,
    ),
];

List<String> _splitTableRow(String line) {
  final start = line.startsWith('|') ? 1 : 0;
  final end = _endsWithUnescapedPipe(line) ? line.length - 1 : line.length;
  if (start >= end) return const [];
  final inner = line.substring(start, end);

  final remainingTicks = <int, int>{};
  if (inner.contains('`')) {
    var j = 0;
    while (j < inner.length) {
      if (inner.codeUnitAt(j) == 0x60) {
        var run = 1;
        while (j + run < inner.length && inner.codeUnitAt(j + run) == 0x60) {
          run++;
        }
        remainingTicks[run] = (remainingTicks[run] ?? 0) + 1;
        j += run;
      } else {
        j++;
      }
    }
  }

  final cells = <String>[];
  final cell = StringBuffer();
  var codeTickLen = 0;
  var i = 0;
  while (i < inner.length) {
    final cu = inner.codeUnitAt(i);
    if (cu == 0x5c && i + 1 < inner.length) {
      final next = inner.codeUnitAt(i + 1);
      if (next == 0x7c) {
        cell.write('|');
        i += 2;
        continue;
      }
      if (next == 0x5c) {
        cell.write(r'\\');
        i += 2;
        continue;
      }
    }
    if (cu == 0x60) {
      var run = 1;
      while (i + run < inner.length && inner.codeUnitAt(i + run) == 0x60) {
        run++;
      }
      final rem = (remainingTicks[run] ?? 1) - 1;
      remainingTicks[run] = rem;
      if (codeTickLen == 0) {
        if (rem > 0) codeTickLen = run;
      } else if (run == codeTickLen) {
        codeTickLen = 0;
      }
      for (var k = 0; k < run; k++) {
        cell.write('`');
      }
      i += run;
      continue;
    }
    if (cu == 0x7c && codeTickLen == 0) {
      cells.add(cell.toString().trim());
      cell.clear();
      i++;
      continue;
    }
    cell.writeCharCode(cu);
    i++;
  }
  cells.add(cell.toString().trim());
  return cells;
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
  late MermaidGraph _graph;

  @override
  void initState() {
    super.initState();
    _graph = parseMermaidDiagram(widget.source);
  }

  @override
  void didUpdateWidget(covariant _MermaidDiagramCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _graph = parseMermaidDiagram(widget.source);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final graph = _graph;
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
                Icon(Symbols.account_tree_rounded, size: 14, color: scheme.primary),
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
                    child: Text(_showSource ? context.tr('Diagram') : context.tr('Source')),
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
            NativeMermaidCanvas(graph: graph, source: widget.source),
        ],
      ),
    );
  }
}

final RegExp _markdownUriSchemeRe = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:');
final RegExp _markdownLineFragmentRe = RegExp(
  r'^L?\d+(?:-L?\d+)?$',
  caseSensitive: false,
);

/// Resolves a relative Markdown file target from [baseDirectory], strictly
/// bounded within [workspaceRoot] (when [baseDirectory] lies inside it) or
/// [baseDirectory] itself. Never reads the process CWD.
({String path, String bound})? resolveRelativeMarkdownPath(
  String raw, {
  required String baseDirectory,
  String? workspaceRoot,
}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      !p.isAbsolute(baseDirectory) ||
      p.isRootRelative(baseDirectory) ||
      trimmed.startsWith('#') ||
      trimmed.startsWith('/') ||
      trimmed.startsWith(r'\') ||
      _markdownUriSchemeRe.hasMatch(trimmed)) {
    return null;
  }
  final hashIdx = trimmed.indexOf('#');
  final withoutHash = hashIdx >= 0 ? trimmed.substring(0, hashIdx) : trimmed;
  final queryIdx = withoutHash.indexOf('?');
  final pathPart = queryIdx >= 0
      ? withoutHash.substring(0, queryIdx)
      : withoutHash;
  final decoded = safeDecodeUri(pathPart);
  if (decoded.isEmpty ||
      decoded.contains('\x00') ||
      decoded.startsWith('/') ||
      decoded.startsWith(r'\') ||
      _markdownUriSchemeRe.hasMatch(decoded) ||
      fileUriToPath(decoded).isEmpty) {
    return null;
  }
  final baseNorm = p.normalize(baseDirectory);
  var bound = baseNorm;
  if (workspaceRoot != null &&
      workspaceRoot.isNotEmpty &&
      p.isAbsolute(workspaceRoot) &&
      !p.isRootRelative(workspaceRoot)) {
    final wsNorm = p.normalize(workspaceRoot);
    if (p.equals(wsNorm, baseNorm) || p.isWithin(wsNorm, baseNorm)) {
      bound = wsNorm;
    }
  }
  final normalizedRel = decoded.replaceAll('\\', '/');
  final candidate = p.normalize(p.join(baseNorm, normalizedRel));
  if (!p.isWithin(bound, candidate)) return null;
  return (path: candidate, bound: bound);
}

/// Resolves a Markdown image target (`file:///...`, absolute path, or relative
/// path when [baseDirectory] is supplied) to a local absolute filesystem path,
/// or returns `null` for unsupported or out-of-bounds targets.
String? resolveMarkdownImagePath(
  String raw, {
  String? baseDirectory,
  String? workspaceRoot,
}) {
  final cleaned = raw.replaceAll('"', '').trim();
  final path = fileUriToPath(cleaned);
  if (p.isAbsolute(path) && !p.isRootRelative(path)) return path;
  if (baseDirectory == null || baseDirectory.isEmpty) return null;
  return resolveRelativeMarkdownPath(
    cleaned,
    baseDirectory: baseDirectory,
    workspaceRoot: workspaceRoot,
  )?.path;
}

const int kMaxMarkdownLocalImageBytes = 15 * 1024 * 1024;

Future<File?> checkLocalImageFile(String target) =>
    _statLocalImageFile(fileUriToPath(target));

Future<bool> _isResolvedPathWithinBound(
  String targetPath,
  String bound, {
  String tag = 'MARKDOWN_LINK_RESOLVE',
}) async {
  try {
    final resolvedRoot = await Directory(bound).resolveSymbolicLinks();
    final resolvedFile = await File(targetPath).resolveSymbolicLinks();
    return p.isWithin(resolvedRoot, resolvedFile);
  } on FileSystemException catch (error, stack) {
    reportCaughtError(tag, error, stack, 'DEBUG');
    return false;
  }
}

Future<File?> _statLocalImageFile(
  String localPath, {
  String? allowedRoot,
}) async {
  if (!p.isAbsolute(localPath) || p.isRootRelative(localPath)) return null;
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
    if (allowedRoot != null &&
        allowedRoot.isNotEmpty &&
        !await _isResolvedPathWithinBound(
          localPath,
          allowedRoot,
          tag: 'LOCAL_IMAGE_STAT',
        )) {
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
    this.allowedRoot,
  });

  /// A native path already checked by [fileUriToPath].
  final String path;
  final String? allowedRoot;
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
    _file = _statLocalImageFile(widget.path, allowedRoot: widget.allowedRoot);
  }

  @override
  void didUpdateWidget(covariant CheckedLocalImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.allowedRoot != widget.allowedRoot) {
      _file = _statLocalImageFile(widget.path, allowedRoot: widget.allowedRoot);
    }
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

class _CheckedLocalMarkdownImageCard extends StatefulWidget {
  const _CheckedLocalMarkdownImageCard({
    required this.path,
    required this.allowedRoot,
    required this.builder,
  });

  final String path;
  final String? allowedRoot;
  final Widget Function(BuildContext context, File? verifiedFile) builder;

  @override
  State<_CheckedLocalMarkdownImageCard> createState() =>
      _CheckedLocalMarkdownImageCardState();
}

class _CheckedLocalMarkdownImageCardState
    extends State<_CheckedLocalMarkdownImageCard> {
  late Future<File?> _file;

  @override
  void initState() {
    super.initState();
    _file = _statLocalImageFile(widget.path, allowedRoot: widget.allowedRoot);
  }

  @override
  void didUpdateWidget(covariant _CheckedLocalMarkdownImageCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.allowedRoot != widget.allowedRoot) {
      _file = _statLocalImageFile(widget.path, allowedRoot: widget.allowedRoot);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<File?>(
    future: _file,
    builder: (context, snapshot) => widget.builder(
      context,
      snapshot.connectionState == ConnectionState.done ? snapshot.data : null,
    ),
  );
}

class _MarkdownImageCard extends StatelessWidget {
  const _MarkdownImageCard({
    required this.source,
    required this.alt,
    this.onOpenFile,
    this.baseDirectory,
    this.workspaceRoot,
    this.untrustedReadme = false,
    this.allowedImageBaseDir,
  });

  final String source;
  final String alt;
  final ValueChanged<String>? onOpenFile;
  final String? baseDirectory;
  final String? workspaceRoot;
  final bool untrustedReadme;
  final String? allowedImageBaseDir;

  @override
  Widget build(BuildContext context) {
    final uri = Uri.tryParse(source);
    final remoteUri =
        uri != null && (uri.isScheme('http') || uri.isScheme('https'))
        ? uri
        : null;
    String? localPath;
    String? allowedRoot;
    var openTarget = source;
    if (remoteUri == null) {
      final cleaned = source.replaceAll('"', '').trim();
      final directPath = fileUriToPath(cleaned);
      if (allowedImageBaseDir != null && allowedImageBaseDir!.isNotEmpty) {
        if (p.isAbsolute(directPath) && !p.isRootRelative(directPath)) {
          final normBase = p.normalize(allowedImageBaseDir!);
          final normPath = p.normalize(directPath);
          if (p.isAbsolute(normBase) &&
              !p.isRootRelative(normBase) &&
              p.isWithin(normBase, normPath)) {
            localPath = normPath;
            allowedRoot = normBase;
            openTarget = pathToFileUri(normPath);
          }
        } else {
          final resolved = resolveRelativeMarkdownPath(
            cleaned,
            baseDirectory: allowedImageBaseDir!,
          );
          if (resolved != null) {
            localPath = resolved.path;
            allowedRoot = resolved.bound;
            openTarget = pathToFileUri(resolved.path);
          }
        }
      } else if (untrustedReadme) {
        // Fail closed: disallow local images without allowedImageBaseDir.
      } else if (p.isAbsolute(directPath) && !p.isRootRelative(directPath)) {
        localPath = directPath;
      } else if (baseDirectory != null && baseDirectory!.isNotEmpty) {
        final resolved = resolveRelativeMarkdownPath(
          cleaned,
          baseDirectory: baseDirectory!,
          workspaceRoot: workspaceRoot,
        );
        if (resolved != null) {
          localPath = resolved.path;
          allowedRoot = resolved.bound;
          openTarget = pathToFileUri(resolved.path);
        }
      }
    }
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
            context.tr('Unable to load image from {0}', [remoteUri.host]),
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

    Future<void> openVerifiedFile() async {
      final opener = onOpenFile;
      if (opener == null || localPath == null) return;
      if (allowedRoot != null &&
          !await _isResolvedPathWithinBound(
            localPath,
            allowedRoot,
            tag: 'LOCAL_IMAGE_STAT',
          )) {
        return;
      }
      opener(openTarget);
    }

    Widget buildCard(BuildContext context, File? verifiedFile) {
      final canOpen =
          onOpenFile != null && localPath != null && verifiedFile != null;
      return Material(
        color: scheme.surfaceContainerLow,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            guardPreview((context) => ChatImagePreview(
              label: label,
              onTap: (remoteUri != null || (localPath != null && verifiedFile != null))
                  ? () async {
                      final file = localPath == null
                          ? null
                          : await _statLocalImageFile(
                              localPath,
                              allowedRoot: allowedRoot,
                            );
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
                                          Navigator.of(dialogContext).pop();
                                          unawaited(openVerifiedFile());
                                        },
                                        child: Text(dialogContext.tr('Open in Inspector')),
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
                    : (verifiedFile == null
                        ? _brokenPlaceholder(context, localPath)
                        : buildImage(context, file: verifiedFile)),
              ),
            )),
            if (alt.isNotEmpty || canOpen)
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
                    if (canOpen)
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => unawaited(openVerifiedFile()),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          child: Text(
                            context.tr('Inspect'),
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

    if (localPath == null) return buildCard(context, null);
    return _CheckedLocalMarkdownImageCard(
      path: localPath,
      allowedRoot: allowedRoot,
      builder: buildCard,
    );
  }

  Widget _brokenPlaceholder(BuildContext context, String label) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          Icon(Symbols.broken_image_rounded, size: 18, color: scheme.onSurfaceVariant),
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
    }
  }

  TextSpan _highlightedCode(Brightness brightness, TextStyle style) {
    final lines = widget.block.text.split('\n');
    final language = _lang;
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
              style: TextStyle(
                color: span.style?.color,
                fontWeight: span.style?.fontWeight,
              ),
            ),
        ],
      ],
    );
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
