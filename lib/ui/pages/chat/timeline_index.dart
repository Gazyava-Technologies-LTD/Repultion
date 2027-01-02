import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;

import '../../../core/models.dart';
import '../../widgets/chat_timeline_view.dart';
import 'changes.dart';

ChatStep _checklistFromStep(ChatStep step) => ChatStep(
  index: step.index,
  kind: ChatStepKind.updateSteps,
  rawType: step.rawType,
  status: step.status,
  title: 'Steps',
  startedAt: step.startedAt,
  completedAt: step.completedAt,
  checklistItems: step.inlineChecklistItems,
  raw: step.raw,
);

ChatStep _focusFromStep(ChatStep step) => ChatStep(
  index: step.index,
  kind: ChatStepKind.updateFocus,
  rawType: step.rawType,
  status: step.status,
  title: 'Focus',
  text: step.inlineFocus,
  startedAt: step.startedAt,
  completedAt: step.completedAt,
  raw: step.raw,
);

/// Builds grouped timeline entries for both main and split chat views.
/// Keeps only the latest checklist per turn, merges completed work groups
/// above an updated checklist, and appends a live focus row when no tool
/// steps have followed the latest focus update yet.
List<ChatTimelineEntry> buildChatTimelineEntries(List<ChatStep> steps) {
  final entries = <ChatTimelineEntry>[];
  var workBuf = <ChatStep>[];
  String? activeFocus;
  ChatStep? activeFocusStep;
  int? turnChecklistEntryIdx;

  void flushWork({DateTime? phaseEndAt}) {
    if (workBuf.isNotEmpty) {
      entries.add(
        ChatTimelineEntry.workGroup(
          List<ChatStep>.unmodifiable(workBuf),
          focusTitle: activeFocus,
          phaseEndAt: phaseEndAt,
        ),
      );
      workBuf = <ChatStep>[];
    }
  }

  void upsertChecklist(ChatStep checklistStep) {
    if (turnChecklistEntryIdx != null &&
        turnChecklistEntryIdx! < entries.length) {
      final existing = entries[turnChecklistEntryIdx!].step;
      if (existing != null &&
          listEquals(existing.checklistItems, checklistStep.checklistItems)) {
        entries[turnChecklistEntryIdx!] = ChatTimelineEntry.single(
          checklistStep,
        );
        return;
      }
      flushWork();
      final removedIdx = turnChecklistEntryIdx!;
      entries.removeAt(removedIdx);
      if (removedIdx > 0 &&
          removedIdx < entries.length &&
          entries[removedIdx - 1].workGroup != null &&
          entries[removedIdx].workGroup != null) {
        final merged = ChatTimelineEntry.workGroup(
          List<ChatStep>.unmodifiable([
            ...entries[removedIdx - 1].workGroup!,
            ...entries[removedIdx].workGroup!,
          ]),
          focusTitle:
              entries[removedIdx].focusTitle ??
              entries[removedIdx - 1].focusTitle,
          phaseEndAt:
              entries[removedIdx].phaseEndAt ??
              entries[removedIdx - 1].phaseEndAt,
        );
        entries[removedIdx - 1] = merged;
        entries.removeAt(removedIdx);
      }
      turnChecklistEntryIdx = entries.length;
      entries.add(ChatTimelineEntry.single(checklistStep));
      return;
    }
    flushWork();
    turnChecklistEntryIdx = entries.length;
    entries.add(ChatTimelineEntry.single(checklistStep));
  }

  for (final step in steps) {
    if (step.kind == ChatStepKind.updateSteps) {
      upsertChecklist(step);
      continue;
    }

    if (step.kind == ChatStepKind.updateFocus) {
      // Keep consecutive work steps in a single Antigravity-style phase group
      // instead of fragmenting into multiple `Worked for ...` rows per focus.
      final focus = step.text.trim();
      if (focus.isNotEmpty) {
        activeFocus = focus;
        activeFocusStep = step;
      }
      continue;
    }

    final hasVisibleAssistantReply =
        step.kind == ChatStepKind.plannerResponse &&
        (step.text.trim().isNotEmpty || step.mediaBase64.isNotEmpty);
    final staysOutside =
        step.waitingForInteraction ||
        (step.isArtifact &&
            (step.requestFeedback || step.userFacing || step.isUrlArtifact)) ||
        step.kind == ChatStepKind.userInput ||
        step.kind == ChatStepKind.notifyUser ||
        step.kind == ChatStepKind.error ||
        step.mcpAppView != null ||
        hasVisibleAssistantReply;

    if (!staysOutside) {
      if (step.kind == ChatStepKind.plannerResponse) {
        if (step.inlineChecklistItems.isNotEmpty) {
          upsertChecklist(_checklistFromStep(step));
        }
        if (step.inlineFocus.isNotEmpty) {
          activeFocus = step.inlineFocus;
          activeFocusStep = _focusFromStep(step);
        }
      }
      workBuf.add(step);
    } else {
      final closesAgentPhase =
          step.kind == ChatStepKind.plannerResponse ||
          step.kind == ChatStepKind.notifyUser;
      flushWork(
        phaseEndAt: closesAgentPhase ? (step.completedAt ?? step.startedAt) : null,
      );
      if (step.kind == ChatStepKind.userInput) {
        activeFocus = null;
        activeFocusStep = null;
        turnChecklistEntryIdx = null;
      }
      entries.add(ChatTimelineEntry.single(step));
      if (step.kind == ChatStepKind.plannerResponse) {
        if (step.inlineChecklistItems.isNotEmpty) {
          upsertChecklist(_checklistFromStep(step));
        }
        if (step.inlineFocus.isNotEmpty) {
          activeFocus = step.inlineFocus;
          activeFocusStep = _focusFromStep(step);
        } else {
          activeFocus = null;
          activeFocusStep = null;
        }
      }
    }
  }
  flushWork();
  if (activeFocus != null && activeFocusStep != null) {
    final last = entries.isNotEmpty ? entries.last : null;
    if (last == null ||
        last.workGroup == null ||
        last.focusTitle != activeFocus) {
      entries.add(
        ChatTimelineEntry.workGroup(
          List<ChatStep>.unmodifiable([activeFocusStep]),
          focusTitle: activeFocus,
        ),
      );
    }
  }
  return entries;
}

class TimelineIndex {
  List<ChatStep>? _cachedTimelineSteps;
  List<ChatTimelineEntry> _cachedTimelineEntries = const [];
  Map<ChatTimelineEntry, String> _timelineIds = const {};
  int _lastTurnStepStart = -1;
  int _lastTurnEntryStart = -1;
  Map<String, int> _prefixIdCounts = const {};
  List<ChatTimelineEntry>? _cachedReversedIdsSource;
  List<String> _cachedReversedIds = const [];
  List<ChatTimelineEntry>? _cachedTurnsSource;
  List<ConversationChapter> _cachedTurnsChapters = const [];
  List<({int turnNumber, String preview, String entryId})> _cachedTurns =
      const [];
  List<ChatStep>? _cachedTaskTimingSteps;
  DateTime? _cachedTaskTimingCreated;
  DateTime? _cachedTaskTimingModified;
  TaskElapsedTiming? _cachedTaskTiming;
  final _stepSearchFields = Expando<List<String>>();
  final _entrySearchFields = Expando<List<String>>();
  List<ChatStep>? _turnChangeSteps;
  int _lastTurnChangeStepStart = -1;
  Map<int, TurnChanges> _turnChangesByStep = const {};
  static final _changeStatPattern = RegExp(r'\+(\d+)\s*-(\d+)');
  static final _whitespacePattern = RegExp(r'\s+');

  List<ChatTimelineEntry> _buildTimelineEntries(List<ChatStep> steps) =>
      buildChatTimelineEntries(steps);

  List<String> _searchFieldsForStep(ChatStep step) =>
      _stepSearchFields[step] ??= [
        step.text.toLowerCase(),
        step.title.toLowerCase(),
        if (step.subtitle.isNotEmpty) step.subtitle.toLowerCase(),
        if (step.codeOrOutput.isNotEmpty) step.codeOrOutput.toLowerCase(),
        for (final item in step.checklistItems) item.title.toLowerCase(),
      ];

  List<String> _searchFieldsFor(ChatTimelineEntry entry) =>
      _entrySearchFields[entry] ??= switch (entry.step) {
        final step? => _searchFieldsForStep(step),
        null => [
          if (entry.focusTitle case final title?) title.toLowerCase(),
          for (final step in entry.workGroup!) ..._searchFieldsForStep(step),
        ],
      };

  void clear() {
    _cachedTimelineSteps = null;
    _cachedTimelineEntries = const [];
    _timelineIds = const {};
    _lastTurnStepStart = -1;
    _lastTurnEntryStart = -1;
    _prefixIdCounts = const {};
    _cachedReversedIdsSource = null;
    _cachedReversedIds = const [];
    _cachedTurnsSource = null;
    _cachedTurns = const [];
    _cachedTaskTimingSteps = null;
    _cachedTaskTimingCreated = null;
    _cachedTaskTimingModified = null;
    _cachedTaskTiming = null;
    _turnChangeSteps = null;
    _lastTurnChangeStepStart = -1;
    _turnChangesByStep = const {};
  }

  static bool _prefixIdentical(
    List<ChatStep> prev,
    List<ChatStep> next,
    int prefixLen,
  ) {
    if (prefixLen <= 0 ||
        prev.length < prefixLen ||
        next.length < prefixLen) {
      return false;
    }
    for (var i = 0; i < prefixLen; i++) {
      if (!identical(prev[i], next[i])) return false;
    }
    return true;
  }

  static int _lastUserStepOffset(List<ChatStep> steps) {
    for (var i = steps.length - 1; i >= 0; i--) {
      if (steps[i].kind == ChatStepKind.userInput) return i;
    }
    return -1;
  }

  static int _lastUserEntryOffset(List<ChatTimelineEntry> entries) {
    for (var i = entries.length - 1; i >= 0; i--) {
      if (entries[i].step?.kind == ChatStepKind.userInput) return i;
    }
    return -1;
  }

  void _recordTimelineTurnAnchor(
    List<ChatStep> steps,
    List<ChatTimelineEntry> entries,
  ) {
    final stepStart = _lastUserStepOffset(steps);
    final entryStart = _lastUserEntryOffset(entries);
    if (stepStart > 0 && entryStart > 0) {
      _lastTurnStepStart = stepStart;
      _lastTurnEntryStart = entryStart;
      final counts = <String, int>{};
      for (var i = 0; i < entryStart; i++) {
        entries[i].baseIdAndCount(counts);
      }
      _prefixIdCounts = counts;
    } else {
      _lastTurnStepStart = -1;
      _lastTurnEntryStart = -1;
      _prefixIdCounts = const {};
    }
  }

  void _rebuildTimelineEntriesIncremental(List<ChatStep> steps) {
    final prevSteps = _cachedTimelineSteps;
    final stepStart = _lastTurnStepStart;
    final entryStart = _lastTurnEntryStart;
    if (prevSteps != null &&
        stepStart > 0 &&
        stepStart < steps.length &&
        entryStart > 0 &&
        entryStart <= _cachedTimelineEntries.length &&
        _prefixIdentical(prevSteps, steps, stepStart)) {
      final tailEntries = _buildTimelineEntries(steps.sublist(stepStart));
      final combined = List<ChatTimelineEntry>.unmodifiable([
        for (var i = 0; i < entryStart; i++) _cachedTimelineEntries[i],
        ...tailEntries,
      ]);
      final nextIds = <ChatTimelineEntry, String>{
        for (var i = 0; i < entryStart; i++)
          _cachedTimelineEntries[i]: _timelineIds[_cachedTimelineEntries[i]]!,
      };
      final counts = Map<String, int>.of(_prefixIdCounts);
      for (final entry in tailEntries) {
        nextIds[entry] = entry.baseIdAndCount(counts);
      }
      // If a brand-new userInput was appended in the tail, advance the anchor.
      final newStepStart = _lastUserStepOffset(steps);
      final newEntryStart = _lastUserEntryOffset(combined);
      _cachedTimelineSteps = steps;
      _cachedTimelineEntries = combined;
      _timelineIds = nextIds;
      _cachedReversedIdsSource = null;
      _cachedTurnsSource = null;
      if (newStepStart != stepStart || newEntryStart != entryStart) {
        _recordTimelineTurnAnchor(steps, combined);
      }
      return;
    }

    _cachedTimelineSteps = steps;
    _cachedTimelineEntries = _buildTimelineEntries(steps);
    _timelineIds = ChatTimelineEntry.idsFor(_cachedTimelineEntries);
    _cachedReversedIdsSource = null;
    _cachedTurnsSource = null;
    _recordTimelineTurnAnchor(steps, _cachedTimelineEntries);
  }

  void _rebuildTurnChangeStatsIncremental(List<ChatStep> allSteps) {
    final prevSteps = _turnChangeSteps;
    final stepStart = _lastTurnChangeStepStart;
    if (prevSteps != null &&
        stepStart > 0 &&
        stepStart < allSteps.length &&
        _prefixIdentical(prevSteps, allSteps, stepStart)) {
      final cutoffStepIndex = allSteps[stepStart].index;
      final nextStats = <int, TurnChanges>{
        for (final entry in _turnChangesByStep.entries)
          if (entry.key < cutoffStepIndex) entry.key: entry.value,
      };
      final tailStats = _buildTurnChangeStats(allSteps.sublist(stepStart));
      nextStats.addAll(tailStats);
      _turnChangeSteps = allSteps;
      _turnChangesByStep = nextStats;
      _lastTurnChangeStepStart = _lastUserStepOffset(allSteps);
      return;
    }
    _turnChangeSteps = allSteps;
    _turnChangesByStep = _buildTurnChangeStats(allSteps);
    _lastTurnChangeStepStart = _lastUserStepOffset(allSteps);
  }

  Map<int, TurnChanges> _buildTurnChangeStats(List<ChatStep> steps) {
    final stats = <int, TurnChanges>{};
    final byKey = <String, TurnFileChange>{};
    var added = 0;
    var removed = 0;
    TurnChanges? turnChanges;
    for (final step in steps) {
      if (step.kind == ChatStepKind.userInput) {
        byKey.clear();
        added = 0;
        removed = 0;
        turnChanges = null;
      } else if (step.kind == ChatStepKind.plannerResponse &&
          byKey.isNotEmpty) {
        // Search can make an intermediate response the last visible one in a turn.
        stats[step.index] = turnChanges ??= (
          files: byKey.length,
          added: added,
          removed: removed,
          entries: byKey.values.toList(growable: false),
        );
      } else if (step.kind == ChatStepKind.codeAction && !step.isArtifact) {
        final uri = step.fileUri ?? '';
        final rawKey = uri.isNotEmpty ? uri : step.text;
        final key = Platform.isWindows ? rawKey.toLowerCase() : rawKey;
        if (key.isEmpty) continue;

        final match = _changeStatPattern.firstMatch(step.subtitle);
        final stepAdded = int.tryParse(match?.group(1) ?? '') ?? 0;
        final stepRemoved = int.tryParse(match?.group(2) ?? '') ?? 0;
        added += stepAdded;
        removed += stepRemoved;
        turnChanges = null;

        final previous = byKey[key];
        if (previous != null) {
          byKey[key] = (
            uri: previous.uri,
            fileName: previous.fileName,
            dirPath: previous.dirPath,
            added: previous.added + stepAdded,
            removed: previous.removed + stepRemoved,
          );
        } else {
          final path = (uri.isNotEmpty ? fileUriToPath(uri) : step.text)
              .replaceAll(r'\', '/');
          final parts = path
              .split('/')
              .where((part) => part.isNotEmpty)
              .toList();
          byKey[key] = (
            uri: uri,
            fileName: parts.isEmpty ? step.text : parts.last,
            dirPath: parts.take(parts.isEmpty ? 0 : parts.length - 1).join('/'),
            added: stepAdded,
            removed: stepRemoved,
          );
        }
      }
    }
    return stats;
  }

  String idFor(ChatTimelineEntry entry) => _timelineIds[entry]!;
  TurnChanges? changesFor(int stepIndex) => _turnChangesByStep[stepIndex];

  List<String> reversedIds(List<ChatTimelineEntry> entries) {
    if (identical(entries, _cachedReversedIdsSource)) {
      return _cachedReversedIds;
    }
    _cachedReversedIdsSource = entries;
    _cachedReversedIds = List<String>.unmodifiable([
      for (var i = entries.length - 1; i >= 0; i--) _timelineIds[entries[i]]!,
    ]);
    return _cachedReversedIds;
  }

  List<({int turnNumber, String preview, String entryId})> turnNavItems(
    List<ChatTimelineEntry> entries, {
    List<ConversationChapter> chapters = const [],
  }) {
    if (identical(entries, _cachedTurnsSource) &&
        identical(chapters, _cachedTurnsChapters)) {
      return _cachedTurns;
    }
    final turns = <({int turnNumber, String preview, String entryId})>[];
    var turnNo = 0;
    for (var i = 0; i < entries.length; i++) {
      final step = entries[i].step;
      if (step?.kind != ChatStepKind.userInput) continue;
      turnNo++;
      String? chapterTitle;
      for (final ch in chapters) {
        if (ch.containsStep(step!.index)) {
          chapterTitle = ch.title;
          break;
        }
      }
      final raw = (chapterTitle != null && chapterTitle.isNotEmpty)
          ? chapterTitle
          : step!.displayUserText.trim();
      final nl = raw.indexOf('\n');
      final firstLine = (nl == -1 ? raw : raw.substring(0, nl))
          .replaceAll(_whitespacePattern, ' ')
          .trim();
      final preview = firstLine.length > 64
          ? '${firstLine.substring(0, 64)}…'
          : firstLine;
      turns.add((
        turnNumber: turnNo,
        preview: preview,
        entryId: _timelineIds[entries[i]]!,
      ));
    }
    _cachedTurnsSource = entries;
    _cachedTurnsChapters = chapters;
    _cachedTurns = List.unmodifiable(turns);
    return _cachedTurns;
  }

  /// Computes `[startStepIndex, endStepIndexExclusive)` ranges for each turn
  /// in [entries] so callers can query `GetChapterTitles`.
  List<({int startStepIndex, int endStepIndexExclusive})> turnStepRanges(
    List<ChatTimelineEntry> entries,
  ) {
    final userStarts = <int>[];
    var maxStepIndex = 0;
    for (final entry in entries) {
      final s = entry.step;
      if (s != null) {
        if (s.index > maxStepIndex) maxStepIndex = s.index;
        if (s.kind == ChatStepKind.userInput) userStarts.add(s.index);
      } else if (entry.workGroup != null) {
        for (final ws in entry.workGroup!) {
          if (ws.index > maxStepIndex) maxStepIndex = ws.index;
        }
      }
    }
    if (userStarts.isEmpty) return const [];
    final ranges = <({int startStepIndex, int endStepIndexExclusive})>[];
    for (var i = 0; i < userStarts.length; i++) {
      final start = userStarts[i];
      final end = (i + 1 < userStarts.length)
          ? userStarts[i + 1]
          : maxStepIndex + 1;
      if (end > start) {
        ranges.add((startStepIndex: start, endStepIndexExclusive: end));
      }
    }
    return ranges;
  }

  TaskElapsedTiming? taskTiming(
    List<ChatStep> allSteps, {
    DateTime? fallbackCreatedAt,
    DateTime? fallbackLastModifiedAt,
  }) {
    if (identical(allSteps, _cachedTaskTimingSteps) &&
        fallbackCreatedAt == _cachedTaskTimingCreated &&
        fallbackLastModifiedAt == _cachedTaskTimingModified) {
      return _cachedTaskTiming;
    }
    _cachedTaskTimingSteps = allSteps;
    _cachedTaskTimingCreated = fallbackCreatedAt;
    _cachedTaskTimingModified = fallbackLastModifiedAt;
    _cachedTaskTiming = TaskElapsedTiming.fromSteps(
      allSteps,
      fallbackCreatedAt: fallbackCreatedAt,
      fallbackLastModifiedAt: fallbackLastModifiedAt,
    );
    return _cachedTaskTiming;
  }

  List<ChatTimelineEntry> entries(
    List<ChatStep> steps,
    List<ChatStep> allSteps,
    String query,
  ) {
    if (!identical(_cachedTimelineSteps, steps)) {
      _rebuildTimelineEntriesIncremental(steps);
    }

    if (!identical(_turnChangeSteps, allSteps)) {
      _rebuildTurnChangeStatsIncremental(allSteps);
    }

    return query.isEmpty
        ? _cachedTimelineEntries
        : _cachedTimelineEntries
              .where(
                (entry) =>
                    _searchFieldsFor(entry)
                        .any((field) => field.contains(query)),
              )
              .toList();
  }
}
