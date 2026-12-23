import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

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
    this.isNoNewlineMarker = false,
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
  final bool isNoNewlineMarker;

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
        isNoNewlineMarker: isNoNewlineMarker,
      );
}

class ComputedDiff {
  const ComputedDiff({
    required this.rawRows,
    required this.addedCount,
    required this.removedCount,
    this.originalEndsWithNewline = false,
    this.modifiedEndsWithNewline = false,
  });

  final List<DiffRow> rawRows;
  final int addedCount;
  final int removedCount;
  final bool originalEndsWithNewline;
  final bool modifiedEndsWithNewline;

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

List<String> _splitLines(String text) {
  if (text.isEmpty) return const [];
  final lines = text.split('\n');
  if (text.endsWith('\n')) lines.removeLast();
  return lines;
}

/// Computes an ordered line-by-line unified diff between [original] and [modified]
/// using unique-line Patience anchors (O(N log N)) + flat Int32List LCS DP per gap,
/// falling back to budgeted Myers O(ND) when no unique anchors exist.
ComputedDiff computeUnifiedDiff(String original, String modified) {
  final origEndsWithNewline = original.endsWith('\n');
  final modEndsWithNewline = modified.endsWith('\n');
  final a = _splitLines(original);
  final b = _splitLines(modified);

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
        // Fallback to budgeted Myers O(ND) so repetitive files with a few edits
        // still yield minimal hunks instead of replacing the whole slice.
        final myersResult = _myersDiffSlice(a, amStart, m, b, bmStart, n);
        if (myersResult != null) {
          rows.addAll(myersResult.rows);
          added += myersResult.added;
          removed += myersResult.removed;
        } else {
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

  if (a.isNotEmpty &&
      b.isNotEmpty &&
      added == 0 &&
      removed == 0 &&
      origEndsWithNewline != modEndsWithNewline) {
    rows.add(
      DiffRow(
        kind: modEndsWithNewline ? DiffRowKind.removed : DiffRowKind.added,
        text: r'\ No newline at end of file',
        isNoNewlineMarker: true,
      ),
    );
  }

  // Compute O(line.length) word-level changed ranges for paired removed/added blocks.
  _annotateWordDiffRanges(rows);

  return ComputedDiff(
    rawRows: rows,
    addedCount: added,
    removedCount: removed,
    originalEndsWithNewline: origEndsWithNewline,
    modifiedEndsWithNewline: modEndsWithNewline,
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

const int _kMyersMaxEditDistance = 512;

({List<DiffRow> rows, int added, int removed})? _myersDiffSlice(
  List<String> a,
  int amStart,
  int m,
  List<String> b,
  int bmStart,
  int n,
) {
  final maxD = math.min(m + n, _kMyersMaxEditDistance);
  final offset = maxD;
  final v = Int32List(2 * maxD + 1);
  final trace = <Int32List>[];
  var foundD = -1;

  for (var d = 0; d <= maxD; d++) {
    final snap = Int32List(2 * d + 1);
    for (var i = 0; i < snap.length; i++) {
      snap[i] = v[offset - d + i];
    }
    trace.add(snap);

    for (var k = -d; k <= d; k += 2) {
      final kIdx = offset + k;
      final int startX;
      if (k == -d || (k != d && v[kIdx - 1] < v[kIdx + 1])) {
        startX = v[kIdx + 1];
      } else {
        startX = v[kIdx - 1] + 1;
      }
      var x = startX;
      var y = x - k;
      while (x < m && y < n && a[amStart + x] == b[bmStart + y]) {
        x++;
        y++;
      }
      v[kIdx] = x;
      if (x >= m && y >= n) {
        foundD = d;
        break;
      }
    }
    if (foundD >= 0) break;
  }
  if (foundD < 0) return null;

  final emitted = <DiffRow>[];
  var added = 0;
  var removed = 0;
  var x = m;
  var y = n;
  for (var d = foundD; d >= 0; d--) {
    final prevV = trace[d];
    final k = x - y;
    final int prevK;
    if (d == 0) {
      prevK = 0;
    } else if (k == -d ||
        (k != d && prevV[k - 1 + d] < prevV[k + 1 + d])) {
      prevK = k + 1;
    } else {
      prevK = k - 1;
    }
    final prevX = d == 0 ? 0 : prevV[prevK + d];
    final prevY = d == 0 ? 0 : prevX - prevK;

    while (x > prevX && y > prevY) {
      x--;
      y--;
      emitted.add(DiffRow(
        kind: DiffRowKind.context,
        oldLine: amStart + x + 1,
        newLine: bmStart + y + 1,
        text: a[amStart + x],
      ));
    }
    if (d > 0) {
      if (x == prevX) {
        y--;
        emitted.add(DiffRow(
          kind: DiffRowKind.added,
          newLine: bmStart + y + 1,
          text: b[bmStart + y],
        ));
        added++;
      } else {
        x--;
        emitted.add(DiffRow(
          kind: DiffRowKind.removed,
          oldLine: amStart + x + 1,
          text: a[amStart + x],
        ));
        removed++;
      }
    }
  }
  return (rows: emitted.reversed.toList(), added: added, removed: removed);
}

bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

bool _splitsSurrogatePair(String s, int index) =>
    index > 0 &&
    index < s.length &&
    _isHighSurrogate(s.codeUnitAt(index - 1)) &&
    _isLowSurrogate(s.codeUnitAt(index));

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
      if (pre > 0 &&
          (_splitsSurrogatePair(s1, pre) || _splitsSurrogatePair(s2, pre))) {
        pre--;
      }
      var suf = 0;
      while (suf < (minL - pre) &&
          s1.codeUnitAt(s1.length - 1 - suf) ==
              s2.codeUnitAt(s2.length - 1 - suf)) {
        suf++;
      }
      while (suf > 0 &&
          (_splitsSurrogatePair(s1, s1.length - suf) ||
              _splitsSurrogatePair(s2, s2.length - suf))) {
        suf--;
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
