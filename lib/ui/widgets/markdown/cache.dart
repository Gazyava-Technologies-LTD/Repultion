part of '../markdown_view.dart';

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

