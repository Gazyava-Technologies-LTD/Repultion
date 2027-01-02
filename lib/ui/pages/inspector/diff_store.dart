import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../widgets/code_syntax.dart';
import 'images.dart';
import 'review_cache.dart';

typedef ReviewDiffComputer = Future<ComputedDiff> Function(String, String);

class ReviewDiffStore {
  ReviewDiffStore({
    required this.readController,
    required this.isMounted,
    required this.showsDiffs,
    required this.showsOverview,
    required this.readDiffComputer,
    required this.onChanged,
  });

  final AgyController Function() readController;
  final bool Function() isMounted;
  final bool Function() showsDiffs;
  final bool Function() showsOverview;
  final ReviewDiffComputer? Function() readDiffComputer;
  final VoidCallback onChanged;

  String? selectedDiffUri;
  int? selectedTurnStepIndex;
  final Map<int, List<FileDiffItem>> serverTurnDiffsByStep = {};
  int _turnDiffRequestSeq = 0;

  void selectTurn(int? stepIndex) {
    selectedTurnStepIndex = stepIndex;
    if (stepIndex == null || serverTurnDiffsByStep.containsKey(stepIndex)) {
      return;
    }
    final ctrl = readController();
    final cascadeId = ctrl.activeCascadeId;
    if (cascadeId == null || cascadeId.isEmpty) return;
    final reqSeq = ++_turnDiffRequestSeq;
    unawaited(
      ctrl.getTurnDiff(stepIndex, cascadeId: cascadeId).then((result) {
        if (!isMounted() ||
            reqSeq != _turnDiffRequestSeq ||
            readController().activeCascadeId != cascadeId) {
          return;
        }
        if (result != null && result.fileDiffs.isNotEmpty) {
          serverTurnDiffsByStep[stepIndex] = result.fileDiffs;
          onChanged();
        }
      }),
    );
  }
  final Set<String> collapsedDiffUris = {};
  final Map<String, ReviewDiffSnapshot> acceptedDiffsByUri = {};
  GlobalKey<VirtualizedReviewDiffListState> reviewListKey = GlobalKey();
  ({String? cascadeId, int diffVersion, int added, int removed})?
  lastStableOverviewTotals;
  int _diffVersion = 0;
  int get diffVersion => _diffVersion;
  final reviewImageCache = ReviewImageCache();
  final _diffJobs = <String, ReviewDiffCacheEntry>{};
  final _reviewDiffRequests = <String>{};
  final _evictedDiffUris = <String>{};
  // Avoid recomputing evicted results on every frame of the same view.
  final _oversizedDiffUris = <String>{};
  Set<String> _lastVisibleUris = const {};
  (AgyController, int, String?, String?)? _reviewScope;
  static const _diffCacheMaxEntries = 64;
  static const _diffCacheMaxBytes = 8 * 1024 * 1024;
  static const _diffStatsMaxEntries = 2048;
  static const _visibleDiffMaxEntries = 16;
  static const visibleDiffMaxBytes = 8 * 1024 * 1024;
  static const _visibleDiffMaxBytes = visibleDiffMaxBytes;
  static const _diffConcurrency = 2;
  final _diffCache = <String, ReviewDiffCacheEntry>{};
  final _diffStatsCache =
      <String, ({ReviewDiffSnapshot snapshot, int added, int removed})>{};
  final _diffStatsJobs = <String, ReviewDiffSnapshot>{};
  final _runningDiffStatsUris = <String>{};
  final _oversizedStatsSnapshots = <String, ReviewDiffSnapshot>{};

  final _addedLinesCache =
      <String, ({ReviewDiffSnapshot snapshot, Set<int> lines})>{};

  int _diffCacheBytes = 0;
  List<FileDiffItem>? _diffInputs;
  bool _asyncDiffsFitInCache = true;
  final _visibleDiffs = <String, ReviewDiffCacheEntry>{};
  int _visibleDiffBytes = 0;

  final _runningDiffUris = <String>{};
  bool _notifyScheduled = false;

  void _notifyChanged() {
    if (_notifyScheduled) return;
    _notifyScheduled = true;
    scheduleMicrotask(() {
      _notifyScheduled = false;
      if (isMounted() && !readController().isInTray) {
        onChanged();
      }
    });
  }

  (AgyController, int, String?, String?)? get scope => _reviewScope;

  ({int entries, int bytes}) get cacheStats =>
      (entries: _diffCache.length, bytes: _diffCacheBytes);

  ({int entries, int bytes, int queued, int running}) get jobStats => (
    entries: _visibleDiffs.length,
    bytes: _visibleDiffBytes,
    queued: _diffJobs.values.where((job) => !job.started).length,
    running: _runningDiffUris.length,
  );

  bool isPending(String uri) => _diffJobs.containsKey(uri);
  bool isOversized(String uri) => _oversizedDiffUris.contains(uri);
  bool wasRequested(String uri) => _reviewDiffRequests.contains(uri);
  bool wasEvicted(String uri) => _evictedDiffUris.contains(uri);
  void allowRetry(String uri) {
    _reviewDiffRequests.remove(uri);
    _evictedDiffUris.remove(uri);
  }

  /// Fast check used during scroll so frames where every expanded large diff is
  /// already cached (or failed/oversized) skip viewport sliver walks entirely.
  bool needsVisibilityScheduling() {
    if (_diffJobs.isNotEmpty || _diffStatsJobs.isNotEmpty) return true;
    for (final diff in readController().activeDiffs) {
      if (collapsedDiffUris.contains(diff.uri)) continue;
      if (AgyController.classifyFilePreviewKind(fileUriToPath(diff.uri)) ==
          FilePreviewKind.image) {
        continue;
      }
      if (_oversizedDiffUris.contains(diff.uri) ||
          estimatedDiffBytesForItem(diff) > _visibleDiffMaxBytes) {
        continue;
      }
      final cached = _diffCache[diff.uri] ?? _visibleDiffs[diff.uri];
      if (cached == null ||
          (cached.diff == null && !cached.failed) ||
          cached.snapshot != snapshotOf(diff)) {
        return true;
      }
    }
    return false;
  }

  void pruneJobs(int? turn) {
    if (turn != selectedTurnStepIndex) {
      _diffJobs.clear();
      _reviewDiffRequests.clear();
    } else {
      _diffJobs.removeWhere((uri, _) => collapsedDiffUris.contains(uri));
      _reviewDiffRequests.removeWhere(collapsedDiffUris.contains);
    }
  }

  bool scheduleVisible(Set<String> wanted) {
    final oversizedBefore = _oversizedDiffUris.length;
    final evictedBefore = _evictedDiffUris.length;
    final diffs = readController().activeDiffs;
    // Cap concurrent visible requests to the overflow slot budget so a tall
    // viewport full of short loading cards never evicts the topmost visible
    // files before they even finish expanding.
    final prioritized = <String>{};
    if (selectedDiffUri != null && wanted.contains(selectedDiffUri)) {
      prioritized.add(selectedDiffUri!);
    }
    final maxWanted = _asyncDiffsFitInCache
        ? wanted.length
        : _visibleDiffMaxEntries;
    for (final diff in diffs) {
      if (prioritized.length >= maxWanted) break;
      if (wanted.contains(diff.uri)) prioritized.add(diff.uri);
    }
    _lastVisibleUris = prioritized;

    _diffJobs.removeWhere(
      (uri, job) => !job.started && !prioritized.contains(uri),
    );
    _reviewDiffRequests.retainAll(prioritized);
    _oversizedDiffUris.retainAll(prioritized);
    // Clear evicted flags once a file scrolls out of the viewport so returning
    // to it later reloads cleanly (without ping-ponging files evicted by the
    // byte cap while still visible).
    _evictedDiffUris.retainAll(prioritized);
    var changed = oversizedBefore != _oversizedDiffUris.length;
    for (final diff in diffs) {
      if (!prioritized.contains(diff.uri) ||
          AgyController.classifyFilePreviewKind(fileUriToPath(diff.uri)) ==
              FilePreviewKind.image) {
        continue;
      }
      final isLarge =
          diff.originalContent.length + diff.modifiedContent.length >=
          asyncInspectorDiffThreshold;
      if (!isLarge) {
        final snap = snapshotOf(diff);
        final existing = _diffCache[diff.uri] ?? _visibleDiffs[diff.uri];
        final alreadyReady =
            existing != null &&
            existing.diff != null &&
            existing.snapshot == snap;
        if (!alreadyReady && cachedDiffOrScheduleAsync(diff) != null) {
          changed = true;
        }
        continue;
      }
      if (!_reviewDiffRequests.add(diff.uri)) {
        continue;
      }
      final oversizedNow = _oversizedDiffUris.length;
      final syncHit = cachedDiffOrScheduleAsync(diff);
      if (syncHit != null || _oversizedDiffUris.length != oversizedNow) {
        changed = true;
      }
    }
    if (_evictedDiffUris.length != evictedBefore) changed = true;
    return changed;
  }

  void resetVisibleJobs() {
    _clearVisibleDiffs();
    _diffJobs.clear();
    _diffStatsJobs.clear();
    _reviewDiffRequests.clear();
    _evictedDiffUris.clear();
    _oversizedDiffUris.clear();
    _lastVisibleUris = const {};
  }

  void syncScope() {
    final ctrl = readController();
    final reviewScope = (
      ctrl,
      ctrl.workspaceGeneration,
      ctrl.activeCascadeId,
      ctrl.settings.activeWorkspaceUri,
    );
    if (reviewScope != _reviewScope) {
      _reviewScope = reviewScope;
      selectedTurnStepIndex = null;
      serverTurnDiffsByStep.clear();
      _turnDiffRequestSeq++;
      selectedDiffUri = null;
      collapsedDiffUris.clear();
      acceptedDiffsByUri.clear();
      clear();
      reviewListKey = GlobalKey();
    }
    final diffs = ctrl.activeDiffs;
    if (identical(diffs, _diffInputs)) return;
    final previousDiffs = _diffInputs;
    final previousSnapshots = previousDiffs == null
        ? null
        : {for (final diff in previousDiffs) diff.uri: snapshotOf(diff)};
    _diffInputs = diffs;
    final snapshots = {for (final diff in diffs) diff.uri: snapshotOf(diff)};
    final diffsChanged =
        previousSnapshots == null ||
        previousSnapshots.length != snapshots.length ||
        snapshots.entries.any((e) => previousSnapshots[e.key] != e.value);
    if (diffsChanged) {
      _diffVersion++;
      lastStableOverviewTotals = null;
    }
    for (final uri in _diffCache.keys.toList()) {
      if (_diffCache[uri]!.snapshot != snapshots[uri]) _removeCachedDiff(uri);
    }
    for (final uri in _visibleDiffs.keys.toList()) {
      if (_visibleDiffs[uri]!.snapshot != snapshots[uri]) {
        _removeVisibleDiff(uri);
      }
    }
    _diffJobs.removeWhere((uri, entry) => entry.snapshot != snapshots[uri]);
    _diffStatsCache.removeWhere(
      (uri, entry) => entry.snapshot != snapshots[uri],
    );
    _diffStatsJobs.removeWhere((uri, snap) => snap != snapshots[uri]);
    _addedLinesCache.removeWhere(
      (uri, entry) => entry.snapshot != snapshots[uri],
    );
    for (final diff in previousDiffs ?? const <FileDiffItem>[]) {
      if (snapshotOf(diff) == snapshots[diff.uri]) continue;
      _reviewDiffRequests.remove(diff.uri);
      _evictedDiffUris.remove(diff.uri);
      _oversizedDiffUris.remove(diff.uri);
      _oversizedStatsSnapshots.remove(diff.uri);
    }
    acceptedDiffsByUri.removeWhere((uri, snapshot) {
      if (snapshot == snapshots[uri]) return false;
      collapsedDiffUris.remove(uri);
      return true;
    });

    // Keep large results out of the main cache when the full set won't fit.
    _asyncDiffsFitInCache = diffs.length <= _diffCacheMaxEntries;
    if (_asyncDiffsFitInCache) {
      var bytes = 0;
      for (final diff in diffs) {
        bytes +=
            _diffCache[diff.uri]?.bytes ?? estimatedDiffBytesForItem(diff);
        if (bytes > _diffCacheMaxBytes) {
          _asyncDiffsFitInCache = false;
          break;
        }
      }
    }
  }

  void clear() {
    _diffCache.clear();
    _diffStatsCache.clear();
    _diffStatsJobs.clear();
    _oversizedStatsSnapshots.clear();
    lastStableOverviewTotals = null;
    _diffVersion++;
    _addedLinesCache.clear();
    _clearVisibleDiffs();
    _diffJobs.clear();
    _reviewDiffRequests.clear();
    _evictedDiffUris.clear();
    _oversizedDiffUris.clear();
    reviewImageCache.clear();
    _diffCacheBytes = 0;
    _diffInputs = null;
  }

  void _removeCachedDiff(String uri) {
    _diffCacheBytes -= _diffCache.remove(uri)?.bytes ?? 0;
  }

  void _clearVisibleDiffs() {
    _visibleDiffs.clear();
    _visibleDiffBytes = 0;
  }

  void _removeVisibleDiff(String uri) {
    _visibleDiffBytes -= _visibleDiffs.remove(uri)?.bytes ?? 0;
  }

  ComputedDiff? cachedDiffOrScheduleAsync(
    FileDiffItem d, {
    bool schedule = true,
  }) {
    if (readController().isInTray) return null;
    final snapshot = snapshotOf(d);
    final hit = _diffCache.remove(d.uri);
    if (hit != null && hit.snapshot == snapshot) {
      _diffCache[d.uri] = hit;
      return hit.diff;
    }
    if (hit != null) _diffCacheBytes -= hit.bytes;
    final visible = _visibleDiffs[d.uri];
    if (visible?.snapshot == snapshot) return visible!.diff;
    final isLarge =
        snapshot.original.length + snapshot.modified.length >=
        asyncInspectorDiffThreshold;
    if (readDiffComputer() == null) {
      final sharedHit = lookupSharedInspectorDiff(
        snapshot.original,
        snapshot.modified,
      );
      if (sharedHit != null) {
        final entry = ReviewDiffCacheEntry(
          snapshot,
          estimatedDiffBytesForItem(d),
        )..diff = sharedHit;
        final overflow =
            isLarge &&
            (!_asyncDiffsFitInCache || entry.bytes > _diffCacheMaxBytes);
        _storeDiff(d.uri, entry, overflow: overflow);
        _recordDiffStats(
          d.uri,
          snapshot,
          sharedHit.addedCount,
          sharedHit.removedCount,
        );
        return sharedHit;
      }
    }
    if (isLarge &&
        (!schedule ||
            _diffJobs[d.uri]?.snapshot == snapshot ||
            _oversizedDiffUris.contains(d.uri))) {
      return null;
    }
    if (!isLarge && !schedule) {
      return null;
    }
    final entry = ReviewDiffCacheEntry(
      snapshot,
      estimatedDiffBytesForItem(d),
    );
    if (!isLarge) {
      entry.diff = computeUnifiedDiff(snapshot.original, snapshot.modified);
      if (readDiffComputer() == null) {
        storeSharedInspectorDiff(
          snapshot.original,
          snapshot.modified,
          entry.diff!,
        );
      }
      _storeDiff(d.uri, entry, overflow: false);
      _recordDiffStats(
        d.uri,
        snapshot,
        entry.diff!.addedCount,
        entry.diff!.removedCount,
      );
      return entry.diff;
    }
    if (entry.bytes > _visibleDiffMaxBytes) {
      _oversizedDiffUris.add(d.uri);
      return null;
    }
    _diffJobs[d.uri] = entry;
    _pumpDiffQueue();
    return null;
  }

  void _storeDiff(
    String uri,
    ReviewDiffCacheEntry entry, {
    required bool overflow,
  }) {
    if (overflow) {
      _removeVisibleDiff(uri);
      final selectedBytes = _visibleDiffs[selectedDiffUri]?.bytes ?? 0;
      if (selectedBytes + entry.bytes > _visibleDiffMaxBytes) return;
      while (_visibleDiffs.length >= _visibleDiffMaxEntries ||
          _visibleDiffBytes + entry.bytes > _visibleDiffMaxBytes) {
        final oldest = _visibleDiffs.keys.firstWhere(
          (key) => key != selectedDiffUri && !_lastVisibleUris.contains(key),
          orElse: () =>
              _visibleDiffs.keys.firstWhere((key) => key != selectedDiffUri),
        );
        _removeVisibleDiff(oldest);
        if (_lastVisibleUris.contains(oldest)) {
          _evictedDiffUris.add(oldest);
        } else {
          _reviewDiffRequests.remove(oldest);
        }
      }
      _evictedDiffUris.remove(uri);
      _visibleDiffs[uri] = entry;
      _visibleDiffBytes += entry.bytes;
      return;
    }
    _removeCachedDiff(uri);
    while (_diffCache.length >= _diffCacheMaxEntries ||
        _diffCacheBytes + entry.bytes > _diffCacheMaxBytes) {
      final oldest = _diffCache.keys.first;
      _removeCachedDiff(oldest);
      _evictedDiffUris.add(oldest);
    }
    _evictedDiffUris.remove(uri);
    _diffCache[uri] = entry;
    _diffCacheBytes += entry.bytes;
  }

  void _pumpDiffQueue() {
    if (!isMounted() || readController().isInTray || !showsDiffs()) return;
    while (_runningDiffUris.length + _runningDiffStatsUris.length <
        _diffConcurrency) {
      final next = _diffJobs.entries
          .where(
            (job) =>
                !job.value.started &&
                !_runningDiffUris.contains(job.key) &&
                !_runningDiffStatsUris.contains(job.key),
          )
          .firstOrNull;
      if (next == null) return;
      next.value.started = true;
      _runningDiffUris.add(next.key);
      unawaited(_runDiffJob(next.key, next.value));
    }
  }

  Future<void> _runDiffJob(String uri, ReviewDiffCacheEntry entry) async {
    try {
      try {
        final compute = readDiffComputer() ?? computeInspectorDiff;
        final snapshot = entry.snapshot;
        entry.diff = await compute(snapshot.original, snapshot.modified);
      } catch (error, stack) {
        if (isMounted()) {
          reportCaughtError('REVIEW_DIFF', error, stack);
        }
        entry.failed = true;
      }
      if (isMounted() &&
          !readController().isInTray &&
          identical(_diffJobs[uri], entry)) {
        if (entry.diff != null) {
          _recordDiffStats(
            uri,
            entry.snapshot,
            entry.diff!.addedCount,
            entry.diff!.removedCount,
          );
          if (_diffStatsJobs[uri] == entry.snapshot) {
            _diffStatsJobs.remove(uri);
          }
        }
        final overflow =
            !_asyncDiffsFitInCache || entry.bytes > _diffCacheMaxBytes;
        _storeDiff(uri, entry, overflow: overflow);
        _notifyChanged();
      }
    } finally {
      if (identical(_diffJobs[uri], entry)) _diffJobs.remove(uri);
      _runningDiffUris.remove(uri);
      _pumpDiffQueue();
      _pumpDiffStatsQueue();
    }
  }

  void _recordDiffStats(
    String uri,
    ReviewDiffSnapshot snapshot,
    int added,
    int removed,
  ) {
    _diffStatsCache.remove(uri);
    while (_diffStatsCache.length >= _diffStatsMaxEntries) {
      _diffStatsCache.remove(_diffStatsCache.keys.first);
    }
    _diffStatsCache[uri] = (snapshot: snapshot, added: added, removed: removed);
  }

  /// Lightweight `(added, removed)` lookup for Overview and Review that never
  /// evicts or re-queues heavy `ComputedDiff` rows, eliminating stale counts.
  ({int added, int removed})? diffStatsOrScheduleAsync(
    FileDiffItem d, {
    bool pump = true,
  }) {
    if (readController().isInTray) return null;
    final snapshot = snapshotOf(d);
    final statsHit = _diffStatsCache[d.uri];
    if (statsHit != null && statsHit.snapshot == snapshot) {
      _oversizedStatsSnapshots.remove(d.uri);
      return (added: statsHit.added, removed: statsHit.removed);
    }
    final cached = _diffCache[d.uri];
    if (cached != null && cached.snapshot == snapshot && cached.diff != null) {
      _oversizedStatsSnapshots.remove(d.uri);
      _recordDiffStats(
        d.uri,
        snapshot,
        cached.diff!.addedCount,
        cached.diff!.removedCount,
      );
      return (
        added: cached.diff!.addedCount,
        removed: cached.diff!.removedCount,
      );
    }
    final visible = _visibleDiffs[d.uri];
    if (visible != null &&
        visible.snapshot == snapshot &&
        visible.diff != null) {
      _oversizedStatsSnapshots.remove(d.uri);
      _recordDiffStats(
        d.uri,
        snapshot,
        visible.diff!.addedCount,
        visible.diff!.removedCount,
      );
      return (
        added: visible.diff!.addedCount,
        removed: visible.diff!.removedCount,
      );
    }
    if (readDiffComputer() == null) {
      final sharedStats = lookupSharedInspectorDiffStats(
        snapshot.original,
        snapshot.modified,
      );
      if (sharedStats != null) {
        _oversizedStatsSnapshots.remove(d.uri);
        _recordDiffStats(
          d.uri,
          snapshot,
          sharedStats.added,
          sharedStats.removed,
        );
        return sharedStats;
      }
    }
    final isLarge =
        snapshot.original.length + snapshot.modified.length >=
        asyncInspectorDiffThreshold;
    if (!isLarge) {
      _oversizedStatsSnapshots.remove(d.uri);
      final diff = computeUnifiedDiff(snapshot.original, snapshot.modified);
      if (readDiffComputer() == null) {
        storeSharedInspectorDiff(snapshot.original, snapshot.modified, diff);
      }
      _recordDiffStats(d.uri, snapshot, diff.addedCount, diff.removedCount);
      return (added: diff.addedCount, removed: diff.removedCount);
    }
    if (_oversizedStatsSnapshots[d.uri] == snapshot) {
      return null;
    }
    if (estimatedDiffBytesForItem(d) > _visibleDiffMaxBytes) {
      _oversizedStatsSnapshots[d.uri] = snapshot;
      return null;
    }
    _oversizedStatsSnapshots.remove(d.uri);
    if (_diffStatsJobs[d.uri] != snapshot &&
        !_runningDiffStatsUris.contains(d.uri)) {
      _diffStatsJobs[d.uri] = snapshot;
    }
    if (pump) _pumpDiffStatsQueue();
    return null;
  }

  bool isStatsOversized(String uri) =>
      _oversizedStatsSnapshots.containsKey(uri);

  void pumpDiffStatsQueue() => _pumpDiffStatsQueue();

  void _pumpDiffStatsQueue() {
    if (!isMounted() ||
        readController().isInTray ||
        (!showsOverview() && !showsDiffs())) {
      return;
    }
    while (_runningDiffUris.length + _runningDiffStatsUris.length <
        _diffConcurrency) {
      final next = _diffStatsJobs.entries
          .where(
            (job) =>
                !_runningDiffStatsUris.contains(job.key) &&
                !_runningDiffUris.contains(job.key) &&
                !_diffJobs.containsKey(job.key),
          )
          .firstOrNull;
      if (next == null) return;
      _runningDiffStatsUris.add(next.key);
      unawaited(_runDiffStatsJob(next.key, next.value));
    }
  }

  Future<void> _runDiffStatsJob(String uri, ReviewDiffSnapshot snapshot) async {
    ({int added, int removed})? counts;
    try {
      final customCompute = readDiffComputer();
      if (customCompute != null) {
        final diff = await customCompute(snapshot.original, snapshot.modified);
        counts = (added: diff.addedCount, removed: diff.removedCount);
      } else {
        final diff = await computeInspectorDiff(
          snapshot.original,
          snapshot.modified,
        );
        counts = (added: diff.addedCount, removed: diff.removedCount);
      }
    } catch (error, stack) {
      reportCaughtError('REVIEW_DIFF_STATS', error, stack);
    } finally {
      final stillCurrent = _diffStatsJobs[uri] == snapshot;
      if (stillCurrent) _diffStatsJobs.remove(uri);
      _runningDiffStatsUris.remove(uri);
      if (isMounted() &&
          !readController().isInTray &&
          stillCurrent &&
          counts != null) {
        _recordDiffStats(uri, snapshot, counts.added, counts.removed);
      }
      _pumpDiffQueue();
      _pumpDiffStatsQueue();
      // Batch UI rebuild until the stats batch finishes so the Overview/Review
      // counter transitions atomically without intermediate jumps.
      if (isMounted() &&
          !readController().isInTray &&
          _diffStatsJobs.isEmpty &&
          _runningDiffStatsUris.isEmpty) {
        _notifyChanged();
      }
    }
  }

  bool diffFailed(String uri) =>
      (_visibleDiffs[uri] ?? _diffCache[uri])?.failed ?? false;

  Set<int> addedLinesForUri(
    AgyController ctrl,
    String uri, {
    String? content,
  }) {
    final norm = reviewPathKey(fileUriToPath(uri));
    final match = ctrl.activeDiffs
        .where((d) => reviewPathKey(fileUriToPath(d.uri)) == norm)
        .firstOrNull;
    if (match == null) return const {};
    if (content != null && content != match.modifiedContent) return const {};
    final snapshot = snapshotOf(match);
    final hit = _addedLinesCache[match.uri];
    if (hit != null && hit.snapshot == snapshot) return hit.lines;
    final diff = cachedDiffOrScheduleAsync(match);
    if (diff == null) return const {};
    final out = <int>{};
    for (final r in diff.rawRows) {
      if (r.kind == DiffRowKind.added && r.newLine != null) {
        out.add(r.newLine!);
      }
    }
    _addedLinesCache[match.uri] = (snapshot: snapshot, lines: out);
    return out;
  }
}
