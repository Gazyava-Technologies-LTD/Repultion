import 'dart:io';
import 'dart:async';
import 'dart:isolate';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/code_syntax.dart';
import '../../widgets/editor_tools.dart';

String reviewPathKey(String path) =>
    Platform.isWindows ? path.replaceAll('\\', '/').toLowerCase() : path;

typedef ReviewDiffSnapshot = ({String original, String modified});

ReviewDiffSnapshot snapshotOf(FileDiffItem diff) =>
    (original: diff.originalContent, modified: diff.modifiedContent);

const asyncInspectorDiffThreshold = 4096;

Future<ComputedDiff> computeInspectorDiff(String original, String modified) {
  if (original.length + modified.length < asyncInspectorDiffThreshold) {
    return Future.value(computeUnifiedDiff(original, modified));
  }
  return Isolate.run(() => computeUnifiedDiff(original, modified));
}

class ReviewDiffCacheEntry {
  ReviewDiffCacheEntry(this.snapshot, this.bytes);

  final ReviewDiffSnapshot snapshot;
  final int bytes;
  ComputedDiff? diff;
  bool failed = false;
  bool started = false;
}

int estimatedDiffBytes(String uri, ReviewDiffSnapshot snapshot) {
  // Each input line can contribute at most one row, with its own text.
  var lines = 2;
  for (final text in [snapshot.original, snapshot.modified]) {
    for (var i = text.indexOf('\n'); i != -1; i = text.indexOf('\n', i + 1)) {
      lines++;
    }
  }
  return 128 +
      2 * uri.length +
      4 * (snapshot.original.length + snapshot.modified.length) +
      96 * lines;
}

/// Computes the replacement content for reverting [hunkIdx] in [target],
/// returning `null` when reverting the sole hunk of a newly created file so
/// [AgyController.revertFileDiff] deletes the file rather than leaving a stub.
String? revertReviewHunkContent(
  FileDiffItem target,
  int hunkIdx, {
  ComputedDiff? precomputedDiff,
}) {
  final diff =
      precomputedDiff ??
      computeUnifiedDiff(target.originalContent, target.modifiedContent);
  final hunks = extractDiffHunks(diff);
  if (hunkIdx < 0 || hunkIdx >= hunks.length) {
    throw RangeError.index(
      hunkIdx,
      hunks,
      'hunkIdx',
      hunks.isEmpty ? 'No hunks available to revert' : 'Hunk index out of range',
    );
  }
  if (target.isNewFile && target.originalContent.isEmpty && hunks.length == 1) {
    return null;
  }
  return revertComputedHunk(diff, hunks[hunkIdx]);
}
