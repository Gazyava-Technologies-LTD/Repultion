import 'dart:collection';

import '../models.dart';

/// Immutable snapshot of a conversation's parsed timeline and metadata so
/// switching back to recently viewed conversations renders immediately before
/// background server revalidation completes.
class ConversationSnapshot {
  ConversationSnapshot({
    required this.serverContext,
    required Map<int, ChatStep> steps,
    Map<int, StepTokenUsage> stepTokenUsage = const {},
    Map<String, ({int maxStep, StepTokenUsage usage})> genCallUsage = const {},
    this.contextUsage,
    List<FileDiffItem> diffs = const [],
    this.lastWaitingStepIndex = -1,
  }) : steps = Map<int, ChatStep>.unmodifiable(steps),
       stepTokenUsage = Map<int, StepTokenUsage>.unmodifiable(stepTokenUsage),
       genCallUsage =
           Map<String, ({int maxStep, StepTokenUsage usage})>.unmodifiable(
             genCallUsage,
           ),
       diffs = List<FileDiffItem>.unmodifiable(diffs),
       estimatedBytes = _estimateSnapshotBytes(steps, diffs);

  final int serverContext;
  final Map<int, ChatStep> steps;
  final Map<int, StepTokenUsage> stepTokenUsage;
  final Map<String, ({int maxStep, StepTokenUsage usage})> genCallUsage;
  final ContextUsage? contextUsage;
  final List<FileDiffItem> diffs;
  final int lastWaitingStepIndex;
  final int estimatedBytes;

  static int _estimateSnapshotBytes(
    Map<int, ChatStep> steps,
    List<FileDiffItem> diffs,
  ) {
    var bytes = 512;
    for (final step in steps.values) {
      bytes += step.estimatedBytes;
    }
    for (final diff in diffs) {
      bytes +=
          128 +
          2 *
              (diff.originalContent.length +
                  diff.modifiedContent.length +
                  diff.uri.length);
    }
    return bytes;
  }
}

/// Bounded LRU cache of recently opened or prefetched conversations.
///
/// Entries are strictly scoped to [ConversationSnapshot.serverContext] so a
/// server restart, profile switch, or SSH remote switch never restores stale
/// data from another session, and bounded by entry count, step count, and
/// estimated Dart heap bytes to prevent unbounded RAM growth.
class ConversationSnapshotCache {
  ConversationSnapshotCache({
    this.maxEntries = 6,
    this.maxTotalSteps = 1500,
    this.maxTotalBytes = 20 * 1024 * 1024,
  });

  final int maxEntries;
  final int maxTotalSteps;
  final int maxTotalBytes;

  final LinkedHashMap<String, ConversationSnapshot> _entries =
      LinkedHashMap<String, ConversationSnapshot>();
  int _totalSteps = 0;
  int _totalBytes = 0;

  int get length => _entries.length;
  int get totalSteps => _totalSteps;
  int get totalBytes => _totalBytes;

  bool hasValid(String cascadeId, {required int serverContext}) {
    final existing = _entries[cascadeId];
    return existing != null && existing.serverContext == serverContext;
  }

  /// Returns a valid snapshot for [cascadeId] and promotes it to MRU.
  ConversationSnapshot? get(String cascadeId, {required int serverContext}) {
    final existing = _entries.remove(cascadeId);
    if (existing == null) return null;
    if (existing.serverContext != serverContext) {
      _totalSteps -= existing.steps.length;
      _totalBytes -= existing.estimatedBytes;
      if (_totalSteps < 0) _totalSteps = 0;
      if (_totalBytes < 0) _totalBytes = 0;
      return null;
    }
    _entries[cascadeId] = existing;
    return existing;
  }

  /// Stores [snapshot] as MRU and evicts oldest entries until [maxEntries],
  /// [maxTotalSteps], and [maxTotalBytes] bounds hold.
  void put(String cascadeId, ConversationSnapshot snapshot) {
    final prev = _entries.remove(cascadeId);
    if (prev != null) {
      _totalSteps -= prev.steps.length;
      _totalBytes -= prev.estimatedBytes;
      if (_totalSteps < 0) _totalSteps = 0;
      if (_totalBytes < 0) _totalBytes = 0;
    }
    final stepCount = snapshot.steps.length;
    final byteCount = snapshot.estimatedBytes;
    if (stepCount == 0 ||
        stepCount > maxTotalSteps ||
        byteCount > maxTotalBytes ||
        maxEntries <= 0) {
      return;
    }
    while (_entries.isNotEmpty &&
        (_entries.length >= maxEntries ||
            _totalSteps + stepCount > maxTotalSteps ||
            _totalBytes + byteCount > maxTotalBytes)) {
      final oldestKey = _entries.keys.first;
      final oldest = _entries.remove(oldestKey)!;
      _totalSteps -= oldest.steps.length;
      _totalBytes -= oldest.estimatedBytes;
    }
    if (_totalSteps < 0) _totalSteps = 0;
    if (_totalBytes < 0) _totalBytes = 0;
    _entries[cascadeId] = snapshot;
    _totalSteps += stepCount;
    _totalBytes += byteCount;
  }

  /// Updates cached steps (used by background hover prefetch), preserving any
  /// existing token/diff metadata for the same [serverContext].
  void putStepsOnly(
    String cascadeId, {
    required int serverContext,
    required Map<int, ChatStep> steps,
  }) {
    if (steps.isEmpty) return;
    final existing = _entries[cascadeId];
    final keepMeta =
        existing != null && existing.serverContext == serverContext;
    var lastWaiting = -1;
    for (final entry in steps.entries) {
      if (entry.value.waitingForInteraction && entry.key > lastWaiting) {
        lastWaiting = entry.key;
      }
    }
    put(
      cascadeId,
      ConversationSnapshot(
        serverContext: serverContext,
        steps: steps,
        stepTokenUsage: keepMeta ? existing.stepTokenUsage : const {},
        genCallUsage: keepMeta ? existing.genCallUsage : const {},
        contextUsage: keepMeta ? existing.contextUsage : null,
        diffs: keepMeta ? existing.diffs : const [],
        lastWaitingStepIndex: lastWaiting,
      ),
    );
  }

  void remove(String cascadeId) {
    final removed = _entries.remove(cascadeId);
    if (removed != null) {
      _totalSteps -= removed.steps.length;
      _totalBytes -= removed.estimatedBytes;
      if (_totalSteps < 0) _totalSteps = 0;
      if (_totalBytes < 0) _totalBytes = 0;
    }
  }

  void clear() {
    _entries.clear();
    _totalSteps = 0;
    _totalBytes = 0;
  }
}
