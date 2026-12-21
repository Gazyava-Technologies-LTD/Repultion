import '../../../core/models.dart';
import '../../widgets/chat_timeline_view.dart';
import 'changes.dart';

class TimelineIndex {
  List<ChatStep>? _cachedTimelineSteps;
  List<ChatTimelineEntry> _cachedTimelineEntries = const [];
  Map<ChatTimelineEntry, String> _timelineIds = const {};
  final _stepSearchFields = Expando<List<String>>();
  final _entrySearchFields = Expando<List<String>>();
  List<ChatStep>? _turnChangeSteps;
  Map<int, TurnChanges> _turnChangesByStep = const {};
  static final _changeStatPattern = RegExp(r'\+(\d+)\s*-(\d+)');
  List<ChatTimelineEntry> _buildTimelineEntries(List<ChatStep> steps) {
    // Each focus starts a work group. Only the latest checklist per turn
    // remains visible when subsequent step updates arrive.
    final entries = <ChatTimelineEntry>[];
    var workBuf = <ChatStep>[];
    String? activeFocus;
    int? turnChecklistEntryIdx;

    void flushWork() {
      if (workBuf.isNotEmpty) {
        entries.add(
          ChatTimelineEntry.workGroup(
            List<ChatStep>.unmodifiable(workBuf),
            focusTitle: activeFocus,
          ),
        );
        workBuf = <ChatStep>[];
      }
    }

    for (final step in steps) {
      if (step.kind == ChatStepKind.updateSteps) {
        flushWork();
        if (turnChecklistEntryIdx != null &&
            turnChecklistEntryIdx < entries.length) {
          entries[turnChecklistEntryIdx] = ChatTimelineEntry.single(step);
        } else {
          turnChecklistEntryIdx = entries.length;
          entries.add(ChatTimelineEntry.single(step));
        }
        continue;
      }

      if (step.kind == ChatStepKind.updateFocus) {
        flushWork();
        activeFocus = step.text.trim().isNotEmpty
            ? step.text.trim()
            : activeFocus;
        continue;
      }

      final hasVisibleAssistantReply =
          step.kind == ChatStepKind.plannerResponse &&
          (step.text.trim().isNotEmpty || step.mediaBase64.isNotEmpty);
      final staysOutside =
          step.waitingForInteraction ||
          step.kind == ChatStepKind.userInput ||
          step.kind == ChatStepKind.notifyUser ||
          step.kind == ChatStepKind.error ||
          step.mcpAppView != null ||
          hasVisibleAssistantReply;

      if (!staysOutside) {
        workBuf.add(step);
      } else {
        flushWork();
        if (step.kind == ChatStepKind.userInput) {
          activeFocus = null;
          turnChecklistEntryIdx = null;
        }
        entries.add(ChatTimelineEntry.single(step));
      }
    }
    flushWork();
    return entries;
  }

  List<String> _searchFieldsForStep(ChatStep step) =>
      _stepSearchFields[step] ??= [
        step.text.toLowerCase(),
        step.title.toLowerCase(),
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
    _turnChangeSteps = null;
    _turnChangesByStep = const {};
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
        final key = (uri.isNotEmpty ? uri : step.text).toLowerCase();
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

  List<ChatTimelineEntry> entries(
    List<ChatStep> steps,
    List<ChatStep> allSteps,
    String query,
  ) {
    if (!identical(_cachedTimelineSteps, steps)) {
      _cachedTimelineSteps = steps;
      _cachedTimelineEntries = _buildTimelineEntries(steps);
      _timelineIds = ChatTimelineEntry.idsFor(_cachedTimelineEntries);
    }

    if (!identical(_turnChangeSteps, allSteps)) {
      _turnChangeSteps = allSteps;
      _turnChangesByStep = _buildTurnChangeStats(allSteps);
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
