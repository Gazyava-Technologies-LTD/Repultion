import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../theme.dart' show kCodeFontFamily;
import 'file_icon.dart';

const _codeHeight = 1.45;

double _codeLineHeight(BuildContext context, double fontSize) =>
    (MediaQuery.textScalerOf(context).scale(fontSize) * _codeHeight).ceilToDouble();

double _diffSignWidth(BuildContext context, double fontSize) =>
    math.max(20, MediaQuery.textScalerOf(context).scale(fontSize - 1) * 0.65 + 4);

// The monospace gutter must fit the largest possible line number at the
// current text scale. Measure once for the viewer, never per visible line.
double _lineNumberWidth(BuildContext context, int count, double fontSize) {
  final width = TextPainter.computeWidth(
    text: TextSpan(
      text: count.toString(),
      style: TextStyle(fontFamily: kCodeFontFamily, fontSize: fontSize),
    ),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  );
  return math.max(38, width.ceilToDouble() + 6);
}

Color diffAddedForeground(Brightness brightness) =>
    brightness == Brightness.dark
        ? const Color(0xFF91DAA3)
        : const Color(0xFF136332);

Color diffRemovedForeground(Brightness brightness) =>
    brightness == Brightness.dark
        ? const Color(0xFFFFB4AB)
        : const Color(0xFFA82329);

Color _addedDiffBackground(ColorScheme scheme) =>
    scheme.brightness == Brightness.dark
        ? Color.alphaBlend(
            const Color(0xFF1D4D2E).withValues(alpha: 0.45),
            scheme.surface,
          )
        : const Color(0xFFDCFCE7);

Color _removedDiffBackground(ColorScheme scheme) =>
    scheme.brightness == Brightness.dark
        ? Color.alphaBlend(
            const Color(0xFF5F1E24).withValues(alpha: 0.45),
            scheme.surface,
          )
        : const Color(0xFFFEE2E2);

// =============================================================================
// 1. Lightweight Native Syntax Highlighter (VS Code Dark+ / Light+ palette)
// =============================================================================

const Set<String> _kKeywords = {
  // C / C++ / C#
  'auto', 'bool', 'break', 'case', 'catch', 'char', 'class', 'const',
  'constexpr', 'continue', 'default', 'delete', 'do', 'double', 'else', 'enum',
  'explicit', 'export', 'extern', 'false', 'float', 'for', 'friend', 'goto',
  'if', 'inline', 'int', 'long', 'mutable', 'namespace', 'new', 'noexcept',
  'nullptr', 'operator', 'override', 'private', 'protected', 'public', 'return',
  'short', 'signed', 'sizeof', 'static', 'struct', 'switch', 'template', 'this',
  'throw', 'true', 'try', 'typedef', 'typename', 'union', 'unsigned', 'using',
  'virtual', 'void', 'volatile', 'while', 'final', 'sealed', 'abstract',
  'async', 'await', 'internal', 'readonly', 'ref', 'out', 'in', 'is', 'as',
  'var', 'object', 'string', 'decimal', 'byte', 'uint', 'ulong', 'ushort',
  // Dart / JS / TS
  'import', 'part', 'library', 'extends', 'implements', 'with', 'mixin', 'get',
  'set', 'late', 'required', 'super', 'yield', 'sync', 'factory', 'covariant',
  'function', 'let', 'typeof', 'instanceof', 'interface', 'type', 'declare',
  'from', 'null', 'undefined', 'of', 'package',
  // Rust
  'fn', 'pub', 'mod', 'use', 'crate', 'impl', 'trait', 'where', 'match', 'loop',
  'move', 'mut', 'unsafe', 'dyn', 'Self', 'self', 'Some', 'None', 'Ok', 'Err',
  // Python / Go
  'def', 'elif', 'except', 'finally', 'global', 'lambda', 'nonlocal', 'not',
  'or', 'and', 'pass', 'raise', 'True', 'False', 'func', 'go', 'defer',
  'chan', 'select', 'range', 'map', 'fallthrough',
};

class _SyntaxPalette {
  const _SyntaxPalette({
    required this.plain,
    required this.keyword,
    required this.typeName,
    required this.string,
    required this.comment,
    required this.number,
    required this.preprocessor,
    required this.functionName,
  });

  final Color plain;
  final Color keyword;
  final Color typeName;
  final Color string;
  final Color comment;
  final Color number;
  final Color preprocessor;
  final Color functionName;

  static _SyntaxPalette of(Brightness brightness) {
    if (brightness == Brightness.dark) {
      return const _SyntaxPalette(
        plain: Color(0xFFD4D4D4),
        keyword: Color(0xFF569CD6),
        typeName: Color(0xFF4EC9B0),
        string: Color(0xFFCE9178),
        comment: Color(0xFF6A9955),
        number: Color(0xFFB5CEA8),
        preprocessor: Color(0xFFC586C0),
        functionName: Color(0xFFDCDCAA),
      );
    }
    return const _SyntaxPalette(
      plain: Color(0xFF1F2328),
      keyword: Color(0xFF0000FF),
      typeName: Color(0xFF206B81),
      string: Color(0xFFA31515),
      comment: Color(0xFF007000),
      number: Color(0xFF08744C),
      preprocessor: Color(0xFFAF00DB),
      functionName: Color(0xFF795E26),
    );
  }
}

final RegExp _kTokenRe = RegExp(
  r'(//[^\n]*|#\s*(?:include|define|ifdef|ifndef|endif|pragma|if|else|elif)\b|"(?:\\.|[^"\\])*"|'
  r"'(?:\\.|[^'\\])*'|"
  r'@[A-Za-z_][A-Za-z0-9_]*|\b0[xX][0-9a-fA-F_]+\b|\b\d+(?:\.\d+)?\b|'
  r'\b[A-Za-z_][A-Za-z0-9_]*\b)',
);

final RegExp _kNumberRe = RegExp(r'^(?:0[xX][0-9a-fA-F_]+|\d)');

final _syntaxLineCache = <String, ({List<TextSpan> spans, int bytes})>{};
const _syntaxLineCacheMaxEntries = 2048;
const _syntaxLineCacheMaxBytes = 2 * 1024 * 1024;
var _syntaxLineCacheBytes = 0;

void clearSyntaxLineCache() {
  _syntaxLineCache.clear();
  _syntaxLineCacheBytes = 0;
}

@visibleForTesting
int get syntaxLineCacheEntryCount => _syntaxLineCache.length;

@visibleForTesting
int get syntaxLineCacheBytes => _syntaxLineCacheBytes;

/// Cached version of [highlightCodeLine] keyed by line, language, brightness,
/// and font size so scrolling/hovering/resizing performs zero regex work.
List<TextSpan> highlightCodeLineCached(
  String line, {
  required Brightness brightness,
  required TextStyle baseStyle,
  String language = '',
}) {
  if (line.isEmpty) {
    return [TextSpan(text: '', style: baseStyle)];
  }
  if (line.length > 512) {
    return highlightCodeLine(
      line,
      brightness: brightness,
      baseStyle: baseStyle,
      language: language,
    );
  }
  final key =
      '${brightness.index}|${baseStyle.fontSize?.toStringAsFixed(1) ?? ''}|$language|$line';
  final cached = _syntaxLineCache.remove(key);
  if (cached != null) {
    _syntaxLineCache[key] = cached;
    return cached.spans;
  }
  final spans = highlightCodeLine(
    line,
    brightness: brightness,
    baseStyle: baseStyle,
    language: language,
  );
  final bytes = spans.fold(
    64 + 2 * key.length,
    (total, span) => total + 128 + 2 * (span.text?.length ?? 0),
  );
  if (bytes <= _syntaxLineCacheMaxBytes) {
    while (_syntaxLineCache.length >= _syntaxLineCacheMaxEntries ||
        _syntaxLineCacheBytes + bytes > _syntaxLineCacheMaxBytes) {
      final oldest = _syntaxLineCache.remove(_syntaxLineCache.keys.first)!;
      _syntaxLineCacheBytes -= oldest.bytes;
    }
    _syntaxLineCache[key] = (spans: spans, bytes: bytes);
    _syntaxLineCacheBytes += bytes;
  }
  return spans;
}

/// Highlights a single line of source code into colored [TextSpan]s.
List<TextSpan> highlightCodeLine(
  String line, {
  required Brightness brightness,
  TextStyle? baseStyle,
  String language = '',
}) {
  final pal = _SyntaxPalette.of(brightness);
  final style = (baseStyle ?? const TextStyle(fontFamily: kCodeFontFamily)).copyWith(
    color: pal.plain,
  );
  if (line.isEmpty) return [TextSpan(text: '', style: style)];

  final trimmed = line.trimLeft();
  // Full-line comments for Python/Shell/YAML/CMake or C block comment continuations.
  if (trimmed.startsWith('//') ||
      trimmed.startsWith('/*') ||
      trimmed.startsWith('* ') ||
      trimmed == '*' ||
      trimmed.startsWith('*/') ||
      ((language == 'python' ||
              language == 'py' ||
              language == 'yaml' ||
              language == 'yml' ||
              language == 'sh' ||
              language == 'bash' ||
              language == 'powershell' ||
              language == 'ps1') &&
          trimmed.startsWith('#'))) {
    return [TextSpan(text: line, style: style.copyWith(color: pal.comment))];
  }

  final spans = <TextSpan>[];
  var cursor = 0;
  for (final m in _kTokenRe.allMatches(line)) {
    if (m.start > cursor) {
      spans.add(TextSpan(text: line.substring(cursor, m.start), style: style));
    }
    final tok = m.group(0)!;
    Color color = pal.plain;

    if (tok.startsWith('//')) {
      color = pal.comment;
    } else if (tok.startsWith('#') || tok.startsWith('@')) {
      color = pal.preprocessor;
    } else if (tok.startsWith('"') || tok.startsWith("'")) {
      color = pal.string;
    } else if (_kNumberRe.hasMatch(tok)) {
      color = pal.number;
    } else if (_kKeywords.contains(tok)) {
      color = pal.keyword;
    } else if (m.end < line.length && line[m.end] == '(') {
      color = pal.functionName;
    } else if (tok.length > 1 &&
        tok[0] == tok[0].toUpperCase() &&
        tok[0] != tok[0].toLowerCase()) {
      color = pal.typeName;
    }

    spans.add(TextSpan(text: tok, style: style.copyWith(color: color)));
    cursor = m.end;
  }

  if (cursor < line.length) {
    spans.add(TextSpan(text: line.substring(cursor), style: style));
  }
  return spans;
}

/// Highlights a multi-line code snippet into a single [TextSpan] tree.
TextSpan highlightCodeBlock(
  String code, {
  required Brightness brightness,
  required TextStyle baseStyle,
  String language = '',
}) {
  final lines = code.split('\n');
  final children = <TextSpan>[];
  for (var i = 0; i < lines.length; i++) {
    children.addAll(
      highlightCodeLine(
        lines[i],
        brightness: brightness,
        baseStyle: baseStyle,
        language: language,
      ),
    );
    if (i + 1 < lines.length) {
      children.add(TextSpan(text: '\n', style: baseStyle));
    }
  }
  return TextSpan(style: baseStyle, children: children);
}

String languageFromPath(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.dart')) return 'dart';
  if (lower.endsWith('.rs')) return 'rust';
  if (lower.endsWith('.cpp') ||
      lower.endsWith('.cc') ||
      lower.endsWith('.h') ||
      lower.endsWith('.hpp') ||
      lower.endsWith('.c')) {
    return 'cpp';
  }
  if (lower.endsWith('.cs')) return 'csharp';
  if (lower.endsWith('.py')) return 'python';
  if (lower.endsWith('.ts') || lower.endsWith('.tsx')) return 'ts';
  if (lower.endsWith('.js') || lower.endsWith('.jsx')) return 'js';
  if (lower.endsWith('.json')) return 'json';
  if (lower.endsWith('.yaml') || lower.endsWith('.yml')) return 'yaml';
  if (lower.endsWith('.ps1')) return 'ps1';
  if (lower.endsWith('.sh') || lower.endsWith('.bash')) return 'sh';
  return '';
}

// =============================================================================
// 2. Real Line-based LCS Diff Engine + Collapsible Unchanged Context Blocks
// =============================================================================

enum DiffRowKind { context, added, removed, collapsed }

class DiffRow {
  const DiffRow({
    required this.kind,
    this.oldLine,
    this.newLine,
    this.text = '',
    this.collapsedCount = 0,
    this.hunkId = -1,
    this.hasUpperContext = true,
    this.hasLowerContext = true,
    this.changedStart,
    this.changedEnd,
  });

  final DiffRowKind kind;
  final int? oldLine;
  final int? newLine;
  final String text;
  final int collapsedCount;
  final int hunkId;
  final bool hasUpperContext;
  final bool hasLowerContext;
  final int? changedStart;
  final int? changedEnd;

  DiffRow copyWithChangedRange(int start, int end) => DiffRow(
        kind: kind,
        oldLine: oldLine,
        newLine: newLine,
        text: text,
        collapsedCount: collapsedCount,
        hunkId: hunkId,
        hasUpperContext: hasUpperContext,
        hasLowerContext: hasLowerContext,
        changedStart: start,
        changedEnd: end,
      );
}

class ComputedDiff {
  const ComputedDiff({
    required this.rawRows,
    required this.addedCount,
    required this.removedCount,
  });

  final List<DiffRow> rawRows;
  final int addedCount;
  final int removedCount;

  /// Collapses long stretches of unchanged context lines (leaving [contextLines]
  /// around every edit) unless their hunk index is in [expandedHunks].
  /// [partialHunkExpansions] maps hunkId -> (top lines revealed, bottom lines revealed).
  List<DiffRow> buildVisibleRows({
    Set<int> expandedHunks = const {},
    Map<int, ({int top, int bottom})> partialHunkExpansions = const {},
    int contextLines = 3,
  }) {
    if (rawRows.isEmpty) return const [];
    final n = rawRows.length;
    final keep = List<bool>.filled(n, false);
    var anyChange = false;
    for (var i = 0; i < n; i++) {
      if (rawRows[i].kind != DiffRowKind.context) {
        anyChange = true;
        final lo = math.max(0, i - contextLines);
        final hi = math.min(n - 1, i + contextLines);
        for (var j = lo; j <= hi; j++) {
          keep[j] = true;
        }
      }
    }
    if (!anyChange) return rawRows;

    final out = <DiffRow>[];
    var i = 0;
    var hunkCounter = 0;
    while (i < n) {
      if (keep[i]) {
        out.add(rawRows[i]);
        i++;
      } else {
        final start = i;
        while (i < n && !keep[i]) {
          i++;
        }
        final end = i;
        final count = end - start;
        final hid = hunkCounter++;
        if (count <= 2 || expandedHunks.contains(hid)) {
          for (var k = start; k < end; k++) {
            out.add(rawRows[k]);
          }
        } else {
          final partial = partialHunkExpansions[hid];
          final topExtra = math.min(count, partial?.top ?? 0);
          final bottomExtra = math.min(count - topExtra, partial?.bottom ?? 0);
          final remaining = count - topExtra - bottomExtra;
          if (remaining <= 2) {
            for (var k = start; k < end; k++) {
              out.add(rawRows[k]);
            }
          } else {
            for (var k = start; k < start + topExtra; k++) {
              out.add(rawRows[k]);
            }
            out.add(DiffRow(
              kind: DiffRowKind.collapsed,
              collapsedCount: remaining,
              hunkId: hid,
              hasUpperContext: start > 0,
              hasLowerContext: end < n,
            ));
            for (var k = end - bottomExtra; k < end; k++) {
              out.add(rawRows[k]);
            }
          }
        }
      }
    }
    return out;
  }
}

/// Runs [computeUnifiedDiff] on a background Dart Isolate so opening Review on
/// dozens of large files never freezes the UI thread.
Future<ComputedDiff> computeUnifiedDiffAsync(
  String original,
  String modified,
) {
  // Tiny files (< 8 KB total) finish in < 0.2ms inline without Isolate overhead.
  if (original.length + modified.length < 8192) {
    return Future.value(computeUnifiedDiff(original, modified));
  }
  return Isolate.run(() => computeUnifiedDiff(original, modified));
}

/// Computes an ordered line-by-line unified diff between [original] and [modified]
/// using unique-line Patience anchors (O(N log N)) + flat Int32List LCS DP per gap.
ComputedDiff computeUnifiedDiff(String original, String modified) {
  final a = original.isEmpty ? const <String>[] : original.split('\n');
  final b = modified.isEmpty ? const <String>[] : modified.split('\n');

  final rows = <DiffRow>[];
  var added = 0;
  var removed = 0;

  void diffSlice(int aStart, int aEnd, int bStart, int bEnd) {
    // 1. Trim common prefix & suffix in O(N).
    var pre = 0;
    final minLen = math.min(aEnd - aStart, bEnd - bStart);
    while (pre < minLen && a[aStart + pre] == b[bStart + pre]) {
      pre++;
    }
    var suf = 0;
    while (suf < (minLen - pre) &&
        a[aEnd - 1 - suf] == b[bEnd - 1 - suf]) {
      suf++;
    }

    for (var i = 0; i < pre; i++) {
      rows.add(DiffRow(
        kind: DiffRowKind.context,
        oldLine: aStart + i + 1,
        newLine: bStart + i + 1,
        text: a[aStart + i],
      ));
    }

    final amStart = aStart + pre;
    final amEnd = aEnd - suf;
    final bmStart = bStart + pre;
    final bmEnd = bEnd - suf;
    final m = amEnd - amStart;
    final n = bmEnd - bmStart;

    if (m == 0) {
      for (var j = bmStart; j < bmEnd; j++) {
        rows.add(DiffRow(kind: DiffRowKind.added, newLine: j + 1, text: b[j]));
        added++;
      }
    } else if (n == 0) {
      for (var i = amStart; i < amEnd; i++) {
        rows.add(DiffRow(kind: DiffRowKind.removed, oldLine: i + 1, text: a[i]));
        removed++;
      }
    } else if (m * n <= 30000) {
      // Fast flat Int32List LCS DP (zero nested List allocations).
      final stride = n + 1;
      final dp = Int32List((m + 1) * stride);
      for (var i = m - 1; i >= 0; i--) {
        final ai = a[amStart + i];
        final rowOff = i * stride;
        final nextOff = (i + 1) * stride;
        for (var j = n - 1; j >= 0; j--) {
          if (ai == b[bmStart + j]) {
            dp[rowOff + j] = dp[nextOff + j + 1] + 1;
          } else {
            final down = dp[nextOff + j];
            final right = dp[rowOff + j + 1];
            dp[rowOff + j] = down >= right ? down : right;
          }
        }
      }
      var i = 0;
      var j = 0;
      while (i < m && j < n) {
        if (a[amStart + i] == b[bmStart + j]) {
          rows.add(DiffRow(
            kind: DiffRowKind.context,
            oldLine: amStart + i + 1,
            newLine: bmStart + j + 1,
            text: a[amStart + i],
          ));
          i++;
          j++;
        } else if (dp[(i + 1) * stride + j] >= dp[i * stride + j + 1]) {
          rows.add(DiffRow(
            kind: DiffRowKind.removed,
            oldLine: amStart + i + 1,
            text: a[amStart + i],
          ));
          removed++;
          i++;
        } else {
          rows.add(DiffRow(
            kind: DiffRowKind.added,
            newLine: bmStart + j + 1,
            text: b[bmStart + j],
          ));
          added++;
          j++;
        }
      }
      while (i < m) {
        rows.add(DiffRow(
          kind: DiffRowKind.removed,
          oldLine: amStart + i + 1,
          text: a[amStart + i],
        ));
        removed++;
        i++;
      }
      while (j < n) {
        rows.add(DiffRow(
          kind: DiffRowKind.added,
          newLine: bmStart + j + 1,
          text: b[bmStart + j],
        ));
        added++;
        j++;
      }
    } else {
      // Patience unique-line anchors: split large files into tiny independent slices.
      final aCounts = <String, int>{};
      final aPos = <String, int>{};
      for (var i = amStart; i < amEnd; i++) {
        final s = a[i];
        final c = (aCounts[s] ?? 0) + 1;
        aCounts[s] = c;
        if (c == 1) aPos[s] = i;
      }
      final bCounts = <String, int>{};
      final bPos = <String, int>{};
      for (var j = bmStart; j < bmEnd; j++) {
        final s = b[j];
        final c = (bCounts[s] ?? 0) + 1;
        bCounts[s] = c;
        if (c == 1) bPos[s] = j;
      }
      final pairs = <({int ai, int bi})>[];
      for (var i = amStart; i < amEnd; i++) {
        final s = a[i];
        if (aCounts[s] == 1 && bCounts[s] == 1) {
          pairs.add((ai: i, bi: bPos[s]!));
        }
      }
      // Longest Increasing Subsequence on bi in O(K log K).
      final anchors = _lisAnchors(pairs);
      if (anchors.isNotEmpty) {
        var curA = amStart;
        var curB = bmStart;
        for (final anc in anchors) {
          diffSlice(curA, anc.ai, curB, anc.bi);
          rows.add(DiffRow(
            kind: DiffRowKind.context,
            oldLine: anc.ai + 1,
            newLine: anc.bi + 1,
            text: a[anc.ai],
          ));
          curA = anc.ai + 1;
          curB = anc.bi + 1;
        }
        diffSlice(curA, amEnd, curB, bmEnd);
      } else {
        // Pure fallback if zero unique anchors exist.
        for (var i = amStart; i < amEnd; i++) {
          rows.add(DiffRow(kind: DiffRowKind.removed, oldLine: i + 1, text: a[i]));
          removed++;
        }
        for (var j = bmStart; j < bmEnd; j++) {
          rows.add(DiffRow(kind: DiffRowKind.added, newLine: j + 1, text: b[j]));
          added++;
        }
      }
    }

    for (var k = 0; k < suf; k++) {
      final oldIdx = aEnd - suf + k;
      final newIdx = bEnd - suf + k;
      rows.add(DiffRow(
        kind: DiffRowKind.context,
        oldLine: oldIdx + 1,
        newLine: newIdx + 1,
        text: a[oldIdx],
      ));
    }
  }

  diffSlice(0, a.length, 0, b.length);

  // Compute O(line.length) word-level changed ranges for paired removed/added blocks.
  _annotateWordDiffRanges(rows);

  return ComputedDiff(
    rawRows: rows,
    addedCount: added,
    removedCount: removed,
  );
}

List<({int ai, int bi})> _lisAnchors(List<({int ai, int bi})> pairs) {
  if (pairs.isEmpty) return const [];
  final n = pairs.length;
  final tailsIdx = <int>[];
  final prev = Int32List(n);
  for (var i = 0; i < n; i++) {
    prev[i] = -1;
    final bi = pairs[i].bi;
    var lo = 0;
    var hi = tailsIdx.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (pairs[tailsIdx[mid]].bi < bi) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo > 0) prev[i] = tailsIdx[lo - 1];
    if (lo == tailsIdx.length) {
      tailsIdx.add(i);
    } else {
      tailsIdx[lo] = i;
    }
  }
  final res = <({int ai, int bi})>[];
  var cur = tailsIdx.last;
  while (cur >= 0) {
    res.add(pairs[cur]);
    cur = prev[cur];
  }
  return res.reversed.toList();
}

void _annotateWordDiffRanges(List<DiffRow> rows) {
  var i = 0;
  final n = rows.length;
  while (i < n) {
    if (rows[i].kind != DiffRowKind.removed) {
      i++;
      continue;
    }
    final remStart = i;
    while (i < n && rows[i].kind == DiffRowKind.removed) {
      i++;
    }
    final remEnd = i;
    final addStart = i;
    while (i < n && rows[i].kind == DiffRowKind.added) {
      i++;
    }
    final addEnd = i;
    final pairs = math.min(remEnd - remStart, addEnd - addStart);
    for (var k = 0; k < pairs; k++) {
      final r = rows[remStart + k];
      final a = rows[addStart + k];
      final s1 = r.text;
      final s2 = a.text;
      final minL = math.min(s1.length, s2.length);
      var pre = 0;
      while (pre < minL && s1.codeUnitAt(pre) == s2.codeUnitAt(pre)) {
        pre++;
      }
      var suf = 0;
      while (suf < (minL - pre) &&
          s1.codeUnitAt(s1.length - 1 - suf) ==
              s2.codeUnitAt(s2.length - 1 - suf)) {
        suf++;
      }
      final rEnd = s1.length - suf;
      final aEnd = s2.length - suf;
      // Only annotate when lines share meaningful context (not a total rewrite).
      if (pre + suf > 0) {
        if (rEnd > pre) {
          rows[remStart + k] = r.copyWithChangedRange(pre, rEnd);
        }
        if (aEnd > pre) {
          rows[addStart + k] = a.copyWithChangedRange(pre, aEnd);
        }
      }
    }
  }
}

const _diffTokenColorCacheMax = 256;
final _diffTokenColors = <(Color, Color), Color>{};

Color _contrastingDiffToken(Color foreground, Color background) {
  final key = (foreground, background);
  final cached = _diffTokenColors[key];
  if (cached != null) return cached;
  if (_diffTokenColors.length >= _diffTokenColorCacheMax) {
    _diffTokenColors.remove(_diffTokenColors.keys.first);
  }
  return _diffTokenColors[key] = _adjustDiffTokenContrast(foreground, background);
}

Color _adjustDiffTokenContrast(Color foreground, Color background) {
  final luminance = background.computeLuminance();
  final withOffset = luminance + 0.05;
  bool passes(Color color, double contrast) {
    final foregroundLuminance = color.computeLuminance() + 0.05;
    return foregroundLuminance <= withOffset / contrast ||
        foregroundLuminance >= withOffset * contrast;
  }

  if (passes(foreground, 4.5)) return foreground;
  // Keep a small margin for rounding the adjusted color to display channels.
  const adjustedContrast = 4.55;
  final target = luminance > 0.18 ? Colors.black : Colors.white;
  var low = 0.0;
  var high = 1.0;
  for (var i = 0; i < 10; i++) {
    final factor = (low + high) / 2;
    if (passes(Color.lerp(foreground, target, factor)!, adjustedContrast)) {
      high = factor;
    } else {
      low = factor;
    }
  }
  return Color.lerp(foreground, target, high)!;
}

/// Keeps syntax colors readable against the actual row and intraline colors.
List<TextSpan> _applyDiffHighlight(
  List<TextSpan> spans,
  int? start,
  int? end,
  Color rowBackground,
  Color? highlightBg,
) {
  final wordBackground = highlightBg == null
      ? null
      : Color.alphaBlend(highlightBg, rowBackground);
  final out = <TextSpan>[];
  var offset = 0;
  for (final sp in spans) {
    final t = sp.text ?? '';
    final spStart = offset;
    final spEnd = offset + t.length;
    offset = spEnd;
    final color = sp.style?.color;
    if (t.isEmpty || color == null) {
      out.add(sp);
      continue;
    }
    final rowColor = _contrastingDiffToken(color, rowBackground);
    final style = sp.style!;
    final rowStyle = rowColor == color ? style : style.copyWith(color: rowColor);
    if (start == null ||
        end == null ||
        start >= end ||
        wordBackground == null ||
        spEnd <= start ||
        spStart >= end) {
      out.add(rowColor == color ? sp : TextSpan(text: t, style: rowStyle));
      continue;
    }
    final hiStart = math.max(spStart, start) - spStart;
    final hiEnd = math.min(spEnd, end) - spStart;
    if (hiStart > 0) {
      out.add(TextSpan(text: t.substring(0, hiStart), style: rowStyle));
    }
    final wordColor = _contrastingDiffToken(color, wordBackground);
    out.add(TextSpan(
      text: t.substring(hiStart, hiEnd),
      style: style.copyWith(color: wordColor, backgroundColor: highlightBg),
    ));
    if (hiEnd < t.length) {
      out.add(TextSpan(text: t.substring(hiEnd), style: rowStyle));
    }
  }
  return out;
}

// =============================================================================
// 3. 1:1 Antigravity Unified Diff Viewer & Syntax-Highlighted Code Viewer
// =============================================================================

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

  @override
  State<UnifiedDiffViewer> createState() => _UnifiedDiffViewerState();
}

class _UnifiedDiffViewerState extends State<UnifiedDiffViewer> {
  final Set<int> _expandedHunks = {};
  final Map<int, ({int top, int bottom})> _partialHunks = {};
  late ComputedDiff _diff;
  ({DiffRowKind kind, int? oldLine, int? newLine, int lineNo})?
      _commentTarget;
  final TextEditingController _commentCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _diff = widget.precomputedDiff ??
        computeUnifiedDiff(widget.original, widget.modified);
  }

  @override
  void dispose() {
    _commentCtrl.dispose();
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
      _commentTarget = null;
      _diff = widget.precomputedDiff ??
          computeUnifiedDiff(widget.original, widget.modified);
    }
    if (oldWidget.expandAllHunks != widget.expandAllHunks &&
        !widget.expandAllHunks) {
      _expandedHunks.clear();
      _partialHunks.clear();
    }
  }

  void _expandPartial(int hunkId, {bool fromTop = false, int step = 10}) {
    setState(() {
      final cur = _partialHunks[hunkId] ?? (top: 0, bottom: 0);
      _partialHunks[hunkId] = fromTop
          ? (top: cur.top + step, bottom: cur.bottom)
          : (top: cur.top, bottom: cur.bottom + step);
    });
  }

  void _submitComment() {
    final target = _commentTarget;
    final text = _commentCtrl.text.trim();
    if (target != null && text.isNotEmpty) {
      widget.onAddLineComment?.call(target.lineNo, text);
    }
    setState(() {
      _commentTarget = null;
      _commentCtrl.clear();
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
                      ? Icons.keyboard_arrow_right_rounded
                      : Icons.keyboard_arrow_down_rounded,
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
                  message: 'Copy path',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: widget.onCopyPath,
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
              ],
              if (widget.onOpenFile != null) ...[
                const SizedBox(width: 2),
                Tooltip(
                  message: 'Open file',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: widget.onOpenFile,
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
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCollapsedBar(BuildContext context, DiffRow row) {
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
                      Icons.unfold_more_rounded,
                      size: 13,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        '+${row.collapsedCount} more ${row.collapsedCount == 1 ? 'line' : 'lines'}',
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
                tooltip: 'Show 10 lines down',
                onTap: () => _expandPartial(row.hunkId, fromTop: true),
              ),
            if (row.hasUpperContext && row.hasLowerContext)
              const SizedBox(width: 4),
            if (row.hasLowerContext)
              _hunkStepButton(
                context,
                label: '↑10',
                tooltip: 'Show 10 lines up',
                onTap: () => _expandPartial(row.hunkId, fromTop: false),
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
      return _buildCollapsedBar(context, row);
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
    final canComment = widget.onAddLineComment != null && lineNo != null;
    final isCommenting = canComment &&
        _commentTarget?.kind == row.kind &&
        _commentTarget?.oldLine == row.oldLine &&
        _commentTarget?.newLine == row.newLine;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _DiffLineRow(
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
                      _commentTarget = null;
                    } else {
                      _commentTarget = (
                        kind: row.kind,
                        oldLine: row.oldLine,
                        newLine: row.newLine,
                        lineNo: lineNo,
                      );
                      _commentCtrl.clear();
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
                    controller: _commentCtrl,
                    autofocus: true,
                    onSubmitted: (_) => _submitComment(),
                    style: Theme.of(context).textTheme.bodySmall,
                    decoration: InputDecoration(
                      hintText: 'Comment on line $lineNo for agent…',
                      border: InputBorder.none,
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                FilledButton.tonal(
                  onPressed: _submitComment,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                  ),
                  child: const Text('Add'),
                ),
                const SizedBox(width: 2),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  iconSize: 15,
                  onPressed: () => setState(() => _commentTarget = null),
                  icon: const Icon(Icons.close_rounded),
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

    final addedBg = _addedDiffBackground(scheme);
    final removedBg = _removedDiffBackground(scheme);
    final gutterStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize - 1,
      height: _codeHeight,
      color: scheme.onSurfaceVariant,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final codeStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: _codeHeight,
    );

    final gutterWidth = _lineNumberWidth(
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
  final TextEditingController _commentCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  late List<String> _lines;

  double get _lineHeight => _codeLineHeight(context, widget.fontSize);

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
      if (!mounted || !_scrollCtrl.hasClients) return;
      final desired = ((targetLine - 4).clamp(0, 1000000) * _lineHeight);
      final clamped = desired.clamp(0.0, _scrollCtrl.position.maxScrollExtent);
      if (MediaQuery.disableAnimationsOf(context)) {
        _scrollCtrl.jumpTo(clamped);
        return;
      }
      _scrollCtrl.animateTo(
        clamped,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  void dispose() {
    _commentCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _submitComment() {
    final line = _commentingLine;
    final text = _commentCtrl.text.trim();
    if (line != null && text.isNotEmpty) {
      widget.onAddLineComment?.call(line, text);
    }
    setState(() {
      _commentingLine = null;
      _commentCtrl.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final lang = languageFromPath(widget.filePath);
    final lines = _lines;
    final lineHeight = _lineHeight;
    final gutterWidth = _lineNumberWidth(context, lines.length, widget.fontSize - 1);
    final hiStart = widget.highlightStartLine;
    final hiEnd = widget.highlightEndLine ?? hiStart;

    final gutterStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize - 1,
      height: _codeHeight,
      color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final codeStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: _codeHeight,
    );

    return SelectionArea(
      child: ListView.builder(
        controller: _scrollCtrl,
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
                                      _commentCtrl.clear();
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
              _DiffLineComment(
                lineNo: lineNo,
                controller: _commentCtrl,
                onSubmit: _submitComment,
                onCancel: () => setState(() => _commentingLine = null),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Single diff code row with isolated hover state and zero nested Scrollables.
/// Hovering a row rebuilds ONLY this single row, keeping 60-120 FPS on huge diffs.
class _DiffLineRow extends StatefulWidget {
  const _DiffLineRow({
    required this.row,
    required this.bg,
    required this.sign,
    required this.signColor,
    required this.lineNo,
    required this.canComment,
    required this.isCommenting,
    required this.brightness,
    required this.lang,
    required this.gutterWidth,
    required this.gutterStyle,
    required this.codeStyle,
    this.wordHighlightBg,
    this.hScrollOffset,
    this.height,
    this.onToggleComment,
  });

  final DiffRow row;
  final Color? bg;
  final String sign;
  final Color signColor;
  final int? lineNo;
  final bool canComment;
  final bool isCommenting;
  final Brightness brightness;
  final String lang;
  final double gutterWidth;
  final TextStyle gutterStyle;
  final TextStyle codeStyle;
  final Color? wordHighlightBg;
  final ValueNotifier<double>? hScrollOffset;
  final double? height;
  final VoidCallback? onToggleComment;

  @override
  State<_DiffLineRow> createState() => _DiffLineRowState();
}

class _DiffLineRowState extends State<_DiffLineRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final showAddBtn = widget.canComment && (_hovered || widget.isCommenting);
    final baseSpans = highlightCodeLineCached(
      widget.row.text,
      brightness: widget.brightness,
      baseStyle: widget.codeStyle,
      language: widget.lang,
    );
    final spans = switch (widget.row.kind) {
      DiffRowKind.added || DiffRowKind.removed => _applyDiffHighlight(
        baseSpans,
        widget.row.changedStart,
        widget.row.changedEnd,
        widget.bg!,
        widget.wordHighlightBg,
      ),
      _ => baseSpans,
    };

    final codeWidget = Text.rich(
      TextSpan(children: spans),
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.clip,
    );

    return MouseRegion(
      onEnter: widget.canComment ? (_) => setState(() => _hovered = true) : null,
      onExit: widget.canComment ? (_) => setState(() => _hovered = false) : null,
      child: Container(
        height: widget.height,
        color: widget.bg,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        alignment: Alignment.centerLeft,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SelectionContainer.disabled(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: widget.gutterWidth,
                    child: Text(
                      widget.lineNo?.toString() ?? '',
                      maxLines: 1,
                      textAlign: TextAlign.right,
                      style: widget.gutterStyle,
                    ),
                  ),
                  SizedBox(
                    width: _diffSignWidth(context, widget.codeStyle.fontSize!),
                    child: showAddBtn
                        ? Tooltip(
                            message: 'Comment on line ${widget.lineNo}',
                            child: InkWell(
                              borderRadius: BorderRadius.circular(4),
                              onTap: widget.onToggleComment,
                              child: Center(
                                child: Container(
                                  width: 15,
                                  height: 15,
                                  decoration: BoxDecoration(
                                    color: scheme.primary,
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Icon(
                                    Icons.add_rounded,
                                    size: 12,
                                    color: scheme.onPrimary,
                                  ),
                                ),
                              ),
                            ),
                          )
                        : Text(
                            widget.sign,
                            textAlign: TextAlign.center,
                            style: widget.gutterStyle.copyWith(
                              color: widget.signColor,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: ClipRect(
                child: UnconstrainedBox(
                  alignment: Alignment.centerLeft,
                  constrainedAxis: Axis.vertical,
                  clipBehavior: Clip.hardEdge,
                  child: widget.hScrollOffset == null
                      ? codeWidget
                      : ValueListenableBuilder<double>(
                          valueListenable: widget.hScrollOffset!,
                          child: codeWidget,
                          builder: (_, dx, child) => Transform.translate(
                            offset: Offset(-dx, 0),
                            child: child,
                          ),
                        ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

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
    this.onStartLineComment,
    this.onAcceptFile,
    this.onRevertFile,
    this.onRevertHunk,
    this.scrollController,
    this.padding = EdgeInsets.zero,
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
  final ValueChanged<String>? onAcceptFile;
  final ValueChanged<String>? onRevertFile;
  final void Function(String uri, int hunkIndex)? onRevertHunk;
  final ScrollController? scrollController;
  final EdgeInsets padding;

  @override
  State<VirtualizedReviewDiffList> createState() =>
      VirtualizedReviewDiffListState();
}

class VirtualizedReviewDiffListState extends State<VirtualizedReviewDiffList> {
  double get _headerHeight =>
      math.max(36, MediaQuery.textScalerOf(context).scale(16) + 8);
  double get _collapsedBarHeight =>
      math.max(28, MediaQuery.textScalerOf(context).scale(16) + 10);
  static const double _kFileGap = 10.0;

  late final ScrollController _scrollCtrl;
  bool _ownsScrollCtrl = false;
  final Map<String, Set<int>> _expandedHunksByUri = {};
  final Map<String, Map<int, ({int top, int bottom})>> _partialHunksByUri = {};
  final Map<String, ({ComputedDiff diff, Set<int> indices})>
      _acceptedHunksByUri = {};
  ({
    String uri,
    DiffRowKind kind,
    int? oldLine,
    int? newLine,
    int lineNo,
  })? _commentTarget;
  final TextEditingController _commentCtrl = TextEditingController();
  final ValueNotifier<double> _hScrollOffset = ValueNotifier<double>(0.0);

  double get _rowHeight => _codeLineHeight(context, widget.fontSize) + 2;

  double get _gutterWidth {
    final longest = widget.files.fold<int>(
      0,
      (count, file) => math.max(count, file.diff.rawRows.length),
    );
    return _lineNumberWidth(context, longest, widget.fontSize - 1);
  }

  @override
  void initState() {
    super.initState();
    if (widget.scrollController != null) {
      _scrollCtrl = widget.scrollController!;
    } else {
      _scrollCtrl = ScrollController();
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
    }
    if (_commentTarget != null) {
      final target = _commentTarget!;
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
        _commentTarget = null;
      }
    }
  }

  @override
  void dispose() {
    _commentCtrl.dispose();
    _hScrollOffset.dispose();
    if (_ownsScrollCtrl) {
      _scrollCtrl.dispose();
    }
    super.dispose();
  }

  List<DiffRow> _visibleRowsFor(ReviewDiffFile f) {
    if (f.collapsed) return const [];
    if (widget.expandAllHunks) return f.diff.rawRows;
    return f.diff.buildVisibleRows(
      expandedHunks: _expandedHunksByUri[f.uri] ?? const {},
      partialHunkExpansions: _partialHunksByUri[f.uri] ?? const {},
    );
  }

  double _maxHorizontalScroll(BuildContext context) {
    var longest = '';
    for (final f in widget.files) {
      if (f.collapsed) continue;
      for (final r in f.diff.rawRows) {
        if (r.text.length > longest.length) {
          longest = r.text;
        }
      }
    }
    if (longest.isEmpty) return 0.0;
    final baseStyle = DefaultTextStyle.of(context).style.merge(
          TextStyle(
            fontFamily: kCodeFontFamily,
            fontSize: widget.fontSize,
            height: _codeHeight,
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

    final boxWidth = (context.findRenderObject() as RenderBox?)?.size.width;
    if (boxWidth == null || !boxWidth.isFinite) {
      return math.max(1600.0, contentWidth);
    }
    // Per row: horizontal padding (12), gutter, diff sign and code gap (4).
    final rowInsets = 16 + _gutterWidth + _diffSignWidth(context, widget.fontSize);
    final viewportCodeWidth =
        math.max(0.0, boxWidth - widget.padding.horizontal - rowInsets);
    return math.max(0.0, contentWidth - viewportCodeWidth + 24.0);
  }

  /// Smoothly scrolls to [uri] in O(N_files) using exact row/header heights
  /// even when the target file is offscreen and not yet mounted.
  void scrollToFile(String uri) {
    if (!_scrollCtrl.hasClients) return;
    double offset = widget.padding.top;
    final rowH = _rowHeight;
    for (final f in widget.files) {
      if (f.uri == uri) break;
      offset += _headerHeight;
      if (!f.collapsed) {
        final rows = _visibleRowsFor(f);
        for (final r in rows) {
          offset += r.kind == DiffRowKind.collapsed ? _collapsedBarHeight : rowH;
        }
        offset += 8.0; // bottom card padding
      }
      offset += _kFileGap;
    }
    final maxExtent = _scrollCtrl.position.maxScrollExtent;
    final target = offset.clamp(0.0, maxExtent);
    if (MediaQuery.disableAnimationsOf(context)) {
      _scrollCtrl.jumpTo(target);
      return;
    }
    _scrollCtrl.animateTo(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void _expandPartial(String uri, int hunkId, {bool fromTop = false, int step = 10}) {
    setState(() {
      final map = _partialHunksByUri.putIfAbsent(uri, () => {});
      final cur = map[hunkId] ?? (top: 0, bottom: 0);
      map[hunkId] = fromTop
          ? (top: cur.top + step, bottom: cur.bottom)
          : (top: cur.top, bottom: cur.bottom + step);
    });
  }

  void _submitComment(ReviewDiffFile file) {
    final target = _commentTarget;
    final text = _commentCtrl.text.trim();
    if (target != null && target.uri == file.uri && text.isNotEmpty) {
      widget.onAddLineComment(file.uri, file.filePath, target.lineNo, text);
    }
    setState(() {
      _commentTarget = null;
      _commentCtrl.clear();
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

  Widget _buildCollapsedBar(BuildContext context, String uri, DiffRow row) {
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
                          '+${row.collapsedCount} more ${row.collapsedCount == 1 ? 'line' : 'lines'}',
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
                  tooltip: 'Show 10 lines down',
                  onTap: () => _expandPartial(uri, row.hunkId, fromTop: true),
                ),
              if (row.hasUpperContext && row.hasLowerContext)
                const SizedBox(width: 4),
              if (row.hasLowerContext)
                _stepPill(
                  context,
                  label: '↑10',
                  tooltip: 'Show 10 lines up',
                  onTap: () => _expandPartial(uri, row.hunkId, fromTop: false),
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
    })
    colors,
    required double gutterWidth,
    required TextStyle gutterStyle,
    required TextStyle codeStyle,
    required double rowH,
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
    final lang = languageFromPath(f.filePath);
    final visible = _visibleRowsFor(f);
    final acceptedHunkIndices = _acceptedHunksByUri[f.uri]?.indices;
    // Map the first visible row index of each contiguous change block to its hunk index.
    final hunkStartRowToIdx = <int, int>{};
    if (widget.onRevertHunk != null && visible.isNotEmpty) {
      var hIdx = 0;
      var inChange = false;
      for (var vi = 0; vi < visible.length; vi++) {
        final k = visible[vi].kind;
        if (k == DiffRowKind.added || k == DiffRowKind.removed) {
          if (!inChange) {
            hunkStartRowToIdx[vi] = hIdx++;
            inChange = true;
          }
        } else {
          inChange = false;
        }
      }
    }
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
                    'Computing diff…',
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
      slivers.add(
        SliverPadding(
          padding: hPad,
          sliver: SliverList.builder(
            itemCount: visible.length,
            itemBuilder: (context, idx) {
              final row = visible[idx];
              if (row.kind == DiffRowKind.collapsed) {
                return _buildCollapsedBar(context, f.uri, row);
              }
              final hunk = hunkStartRowToIdx[idx];
              return _reviewRow(
                f,
                row,
                hunk: hunk,
                hunkAccepted:
                    hunk != null &&
                    (acceptedHunkIndices?.contains(hunk) ?? false),
                lang: lang,
                colors: colors,
                gutterWidth: gutterWidth,
                gutterStyle: gutterStyle,
                codeStyle: codeStyle,
                rowH: rowH,
              );
            },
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
    })
    colors,
    required double gutterWidth,
    required TextStyle gutterStyle,
    required TextStyle codeStyle,
    required double rowH,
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
      DiffRowKind.added => diffAddedForeground(colors.brightness),
      DiffRowKind.removed => diffRemovedForeground(colors.brightness),
      _ => Colors.transparent,
    };
    final wordHiBg = switch (row.kind) {
      DiffRowKind.added =>
        colors.brightness == Brightness.dark
            ? const Color(0xFF2EA043).withValues(alpha: 0.30)
            : const Color(0xFF86EFAC).withValues(alpha: 0.72),
      DiffRowKind.removed =>
        colors.brightness == Brightness.dark
            ? const Color(0xFFF85149).withValues(alpha: 0.30)
            : const Color(0xFFFCA5A5).withValues(alpha: 0.72),
      _ => null,
    };
    final lineNo = row.newLine ?? row.oldLine;
    final isCommenting =
        lineNo != null &&
        _commentTarget?.uri == f.uri &&
        _commentTarget?.kind == row.kind &&
        _commentTarget?.oldLine == row.oldLine &&
        _commentTarget?.newLine == row.newLine;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hunk != null && widget.onRevertHunk != null)
          _ReviewHunkActions(
            index: hunk,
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
        ColoredBox(
          color: scheme.surface,
          child: _DiffLineRow(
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
            gutterStyle: gutterStyle,
            codeStyle: codeStyle,
            height: rowH,
            onToggleComment: lineNo != null
                ? () => setState(() {
                    if (isCommenting) {
                      _commentTarget = null;
                    } else {
                      _commentTarget = (
                        uri: f.uri,
                        kind: row.kind,
                        oldLine: row.oldLine,
                        newLine: row.newLine,
                        lineNo: lineNo,
                      );
                      _commentCtrl.clear();
                      widget.onStartLineComment?.call();
                    }
                  })
                : null,
          ),
        ),
        if (isCommenting)
          ColoredBox(
            color: scheme.surface,
            child: _DiffLineComment(
              lineNo: lineNo,
              controller: _commentCtrl,
              onSubmit: () => _submitComment(f),
              onCancel: () => setState(() => _commentTarget = null),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final addedBg = _addedDiffBackground(scheme);
    final removedBg = _removedDiffBackground(scheme);
    final gutterStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize - 1,
      height: _codeHeight,
      color: scheme.onSurfaceVariant,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final codeStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: _codeHeight,
    );
    final rowH = _rowHeight;
    final gutterWidth = _gutterWidth;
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
    );
    for (final file in widget.files) {
      _appendReviewFile(
        context,
        file,
        slivers,
        hPad: hPad,
        colors: colors,
        gutterWidth: gutterWidth,
        gutterStyle: gutterStyle,
        codeStyle: codeStyle,
        rowH: rowH,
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
          controller: _scrollCtrl,
          slivers: slivers,
        ),
      ),
    );
  }
}

class _DiffLineComment extends StatelessWidget {
  const _DiffLineComment({
    required this.lineNo,
    required this.controller,
    required this.onSubmit,
    required this.onCancel,
  });

  final int lineNo;
  final TextEditingController controller;
  final VoidCallback onSubmit;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(44, 4, 12, 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: controller,
              autofocus: true,
              onSubmitted: (_) => onSubmit(),
              style: Theme.of(context).textTheme.bodySmall,
              decoration: InputDecoration(
                hintText: 'Comment on line $lineNo for agent…',
                border: InputBorder.none,
                isDense: true,
              ),
            ),
          ),
          const SizedBox(width: 6),
          FilledButton.tonal(
            onPressed: onSubmit,
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            ),
            child: const Text('Add'),
          ),
          const SizedBox(width: 2),
          IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 15,
            onPressed: onCancel,
            icon: const Icon(Icons.close_rounded),
          ),
        ],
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
            message: f.accepted ? 'Accepted (click to unmark)' : 'Accept file',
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
            message: 'Revert file changes',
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
          message: 'Copy path',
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
          message: 'Open file',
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
    required this.hunkAccepted,
    required this.onAccept,
    required this.onRevert,
  });

  final int index;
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
        color: scheme.surfaceContainerLow,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          runSpacing: 4,
          children: [
            Text(
              'Hunk ${index + 1}',
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(fontSize: 10.5, color: scheme.onSurfaceVariant),
            ),
            InkWell(
              borderRadius: BorderRadius.circular(5),
              onTap: onAccept,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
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
                      hunkAccepted ? 'Accepted' : 'Accept',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        fontSize: 10.5,
                        color: added,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            InkWell(
              borderRadius: BorderRadius.circular(5),
              onTap: onRevert,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.undo_rounded, size: 12, color: removed),
                    const SizedBox(width: 3),
                    Text(
                      'Revert',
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
    );
  }
}
