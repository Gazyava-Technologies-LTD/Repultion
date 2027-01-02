part of '../markdown_view.dart';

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

