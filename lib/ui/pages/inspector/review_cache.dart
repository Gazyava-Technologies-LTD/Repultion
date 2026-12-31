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

const _sharedDiffCacheMaxEntries = 128;
const _sharedDiffCacheMaxBytes = 16 * 1024 * 1024;
final _sharedDiffCache =
    <
      (int, int, int, int),
      ({String original, String modified, ComputedDiff diff, int bytes})
    >{};
var _sharedDiffCacheBytes = 0;
var _sharedDiffCacheGeneration = 0;
const _maxWarmDiffChars = 400 * 1024;
Future<void>? _warmDiffsInFlight;
var _warmDiffsGeneration = 0;

(int, int, int, int) _sharedDiffKey(String original, String modified) => (
  original.length,
  modified.length,
  original.hashCode,
  modified.hashCode,
);

/// Looks up a previously computed diff by exact `(original, modified)` content
/// so closing and reopening Review (or revisiting a file whose stats were
/// already computed) completes immediately with zero isolate work.
ComputedDiff? lookupSharedInspectorDiff(String original, String modified) {
  if (_sharedDiffCache.isEmpty) return null;
  final key = _sharedDiffKey(original, modified);
  final hit = _sharedDiffCache.remove(key);
  if (hit == null) return null;
  if (hit.original == original && hit.modified == modified) {
    _sharedDiffCache[key] = hit;
    return hit.diff;
  }
  _sharedDiffCacheBytes -= hit.bytes;
  return null;
}

const _sharedDiffStatsMaxEntries = 512;
final _sharedDiffStatsCache =
    <(int, int, int, int), ({String original, String modified, int added, int removed})>{};

({int added, int removed})? lookupSharedInspectorDiffStats(
  String original,
  String modified,
) {
  final hit = _sharedDiffStatsCache.remove(_sharedDiffKey(original, modified));
  if (hit != null) {
    if (hit.original == original && hit.modified == modified) {
      _sharedDiffStatsCache[_sharedDiffKey(original, modified)] = hit;
      return (added: hit.added, removed: hit.removed);
    }
  }
  final diff = lookupSharedInspectorDiff(original, modified);
  if (diff != null) {
    storeSharedInspectorDiffStats(original, modified, diff.addedCount, diff.removedCount);
    return (added: diff.addedCount, removed: diff.removedCount);
  }
  return null;
}

void storeSharedInspectorDiffStats(
  String original,
  String modified,
  int added,
  int removed,
) {
  final key = _sharedDiffKey(original, modified);
  _sharedDiffStatsCache.remove(key);
  while (_sharedDiffStatsCache.length >= _sharedDiffStatsMaxEntries) {
    _sharedDiffStatsCache.remove(_sharedDiffStatsCache.keys.first);
  }
  _sharedDiffStatsCache[key] = (
    original: original,
    modified: modified,
    added: added,
    removed: removed,
  );
}

void storeSharedInspectorDiff(
  String original,
  String modified,
  ComputedDiff diff,
) {
  storeSharedInspectorDiffStats(
    original,
    modified,
    diff.addedCount,
    diff.removedCount,
  );
  final bytes = estimatedDiffBytes(
    '',
    (original: original, modified: modified),
  );
  if (bytes > _sharedDiffCacheMaxBytes) return;
  final key = _sharedDiffKey(original, modified);
  final prev = _sharedDiffCache.remove(key);
  if (prev != null) _sharedDiffCacheBytes -= prev.bytes;
  while (_sharedDiffCache.length >= _sharedDiffCacheMaxEntries ||
      _sharedDiffCacheBytes + bytes > _sharedDiffCacheMaxBytes) {
    final oldest = _sharedDiffCache.remove(_sharedDiffCache.keys.first)!;
    _sharedDiffCacheBytes -= oldest.bytes;
  }
  _sharedDiffCache[key] = (
    original: original,
    modified: modified,
    diff: diff,
    bytes: bytes,
  );
  _sharedDiffCacheBytes += bytes;
}

void clearReviewDiffSharedCache() {
  _sharedDiffCacheGeneration++;
  _warmDiffsGeneration++;
  _sharedDiffCache.clear();
  _sharedDiffStatsCache.clear();
  _sharedDiffCacheBytes = 0;
}

/// Persistent lazy worker pool for Review diff computation.
///
/// Reuses up to 2 background isolates instead of spawning and tearing down a
/// fresh Dart isolate for every single modified file on Review open. Each
/// worker shuts itself down after 20s of inactivity (timer lives inside the
/// worker isolate, never on the main isolate).
class _ReviewDiffWorker {
  _ReviewDiffWorker._(this._sendPort, this._receivePort);

  final SendPort _sendPort;
  final ReceivePort _receivePort;
  final Map<int, Completer<ComputedDiff>> _pending = {};
  int _nextId = 1;
  bool _closed = false;

  int get inFlight => _pending.length;
  bool get isClosed => _closed;

  static Future<_ReviewDiffWorker> spawn() => Zone.root.run(() async {
    final receive = ReceivePort();
    final ready = Completer<SendPort>();
    late final _ReviewDiffWorker worker;
    receive.listen((message) {
      if (!ready.isCompleted && message is SendPort) {
        ready.complete(message);
        return;
      }
      if (message == null) {
        worker._onClosed();
        return;
      }
      if (message is List && message.length == 3) {
        final id = message[0] as int;
        final completer = worker._pending.remove(id);
        if (completer == null) return;
        final error = message[2];
        if (error != null) {
          completer.completeError(StateError(error.toString()));
        } else {
          completer.complete(message[1] as ComputedDiff);
        }
      }
    });
    try {
      await Isolate.spawn(
        _workerEntry,
        receive.sendPort,
        debugName: 'review_diff',
      );
      final sendPort = await ready.future;
      worker = _ReviewDiffWorker._(sendPort, receive);
      return worker;
    } catch (_) {
      receive.close();
      rethrow;
    }
  });

  void dispose() {
    if (_closed) return;
    _sendPort.send(null);
    _onClosed();
  }

  Future<ComputedDiff> compute(String original, String modified) {
    if (_closed) {
      return Future.error(StateError('Review diff worker closed'));
    }
    final id = _nextId++;
    final completer = Completer<ComputedDiff>();
    _pending[id] = completer;
    _sendPort.send([id, original, modified]);
    return completer.future;
  }

  void _onClosed() {
    if (_closed) return;
    _closed = true;
    _receivePort.close();
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('Review diff worker exited'));
      }
    }
    _pending.clear();
  }

  static void _workerEntry(SendPort replyTo) {
    final inbox = ReceivePort();
    replyTo.send(inbox.sendPort);
    Timer? idleTimer;

    void armIdle() {
      idleTimer?.cancel();
      idleTimer = Timer(const Duration(seconds: 20), () {
        inbox.close();
        replyTo.send(null);
      });
    }

    armIdle();
    inbox.listen((message) {
      if (message == null) {
        idleTimer?.cancel();
        inbox.close();
        return;
      }
      if (message is! List || message.length != 3) return;
      idleTimer?.cancel();
      final id = message[0] as int;
      final original = message[1] as String;
      final modified = message[2] as String;
      try {
        final diff = computeUnifiedDiff(original, modified);
        replyTo.send([id, diff, null]);
      } catch (e) {
        replyTo.send([id, null, e.toString()]);
      } finally {
        armIdle();
      }
    });
  }
}

class _ReviewDiffWorkerPool {
  static const int _maxWorkers = 2;
  final List<_ReviewDiffWorker> _workers = [];
  Future<_ReviewDiffWorker>? _spawning;
  int _generation = 0;

  Future<ComputedDiff> compute(String original, String modified) async {
    final gen = _generation;
    _workers.removeWhere((w) => w.isClosed);
    _ReviewDiffWorker? chosen;
    for (final w in _workers) {
      if (w.inFlight == 0) {
        chosen = w;
        break;
      }
    }
    if (chosen == null && _workers.length < _maxWorkers) {
      _spawning ??= _ReviewDiffWorker.spawn().whenComplete(() {
        _spawning = null;
      });
      final spawned = await _spawning!;
      if (gen != _generation) {
        spawned.dispose();
        throw StateError('Review diff worker pool disposed');
      }
      if (!spawned.isClosed && !_workers.contains(spawned)) {
        _workers.add(spawned);
      }
      chosen = spawned;
    }
    if (gen != _generation) {
      throw StateError('Review diff worker pool disposed');
    }
    chosen ??= _workers.reduce((a, b) => a.inFlight <= b.inFlight ? a : b);
    try {
      return await chosen.compute(original, modified);
    } catch (_) {
      if (gen != _generation) rethrow;
      // Fallback to a one-shot isolate if a worker shut down right as we sent.
      return Isolate.run(() => computeUnifiedDiff(original, modified));
    }
  }

  void disposeAll() {
    _generation++;
    final inFlight = _spawning;
    _spawning = null;
    if (inFlight != null) {
      unawaited(inFlight.then((w) => w.dispose(), onError: (_) {}));
    }
    for (final w in _workers) {
      w.dispose();
    }
    _workers.clear();
  }
}

final _reviewDiffWorkerPool = _ReviewDiffWorkerPool();

void disposeReviewDiffWorkers() {
  _warmDiffsGeneration++;
  _reviewDiffWorkerPool.disposeAll();
}

/// Proactively computes and caches the first [maxFiles] non-image text diffs in
/// the background worker pool so opening Review renders immediately without a
/// "Computing diff..." placeholder or mid-slide layout jump.
Future<void> warmSharedInspectorDiffs(
  List<FileDiffItem> diffs, {
  int maxFiles = 12,
}) {
  if (diffs.isEmpty || maxFiles <= 0) return Future<void>.value();
  final cacheGen = _sharedDiffCacheGeneration;
  final warmGen = ++_warmDiffsGeneration;
  final candidates = <({String original, String modified})>[];
  for (final d in diffs) {
    if (candidates.length >= maxFiles) break;
    if (d.isNoop) continue;
    final totalLen = d.originalContent.length + d.modifiedContent.length;
    if (totalLen == 0 || totalLen > _maxWarmDiffChars) continue;
    if (AgyController.classifyFilePreviewKind(fileUriToPath(d.uri)) ==
        FilePreviewKind.image) {
      continue;
    }
    if (lookupSharedInspectorDiff(d.originalContent, d.modifiedContent) !=
        null) {
      continue;
    }
    candidates.add((original: d.originalContent, modified: d.modifiedContent));
  }
  if (candidates.isEmpty) return Future<void>.value();

  final prev = _warmDiffsInFlight ?? Future<void>.value();
  final task = prev.then((_) async {
    for (final item in candidates) {
      if (cacheGen != _sharedDiffCacheGeneration ||
          warmGen != _warmDiffsGeneration) {
        return;
      }
      if (lookupSharedInspectorDiff(item.original, item.modified) != null) {
        continue;
      }
      try {
        await computeInspectorDiff(item.original, item.modified);
      } catch (_) {
        // Worker pool disposed or aborted during background warm-up.
        return;
      }
    }
  });
  _warmDiffsInFlight = task;
  unawaited(
    task.whenComplete(() {
      if (identical(_warmDiffsInFlight, task)) _warmDiffsInFlight = null;
    }),
  );
  return task;
}

Future<ComputedDiff> computeInspectorDiff(String original, String modified) {
  final cached = lookupSharedInspectorDiff(original, modified);
  if (cached != null) return Future<ComputedDiff>.value(cached);
  if (original.length + modified.length < asyncInspectorDiffThreshold) {
    final diff = computeUnifiedDiff(original, modified);
    storeSharedInspectorDiff(original, modified, diff);
    return Future<ComputedDiff>.value(diff);
  }
  final cacheGen = _sharedDiffCacheGeneration;
  final result = Completer<ComputedDiff>();
  Zone.root.run(() {
    _reviewDiffWorkerPool
        .compute(original, modified)
        .then(
          (diff) {
            if (cacheGen == _sharedDiffCacheGeneration) {
              storeSharedInspectorDiff(original, modified, diff);
            }
            if (!result.isCompleted) result.complete(diff);
          },
          onError: (Object error, StackTrace stack) {
            if (!result.isCompleted) result.completeError(error, stack);
          },
        );
  });
  return result.future;
}

final _diffBytesExpando = Expando<int>('estimatedDiffBytes');

int estimatedDiffBytesForItem(FileDiffItem diff) {
  final cached = _diffBytesExpando[diff];
  if (cached != null) return cached;
  final bytes = estimatedDiffBytes(diff.uri, snapshotOf(diff));
  _diffBytesExpando[diff] = bytes;
  return bytes;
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
