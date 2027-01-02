import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/chat/state.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/timeline_index.dart';

ChatStep _step(
  int index,
  ChatStepKind kind, {
  String text = '',
  String title = '',
  String subtitle = '',
  String status = 'CORTEX_STEP_STATUS_DONE',
  String? fileUri,
  DateTime? startedAt,
  DateTime? completedAt,
}) => ChatStep(
  index: index,
  kind: kind,
  rawType: kind.name,
  status: status,
  text: text,
  title: title,
  subtitle: subtitle,
  fileUri: fileUri,
  startedAt: startedAt,
  completedAt: completedAt,
);

void main() {
  group('TimelineIndex incremental tail rebuild', () {
    test('matches full rebuild across streaming updates and new turns', () {
      final t0 = DateTime.utc(2026, 1, 1, 12, 0, 0);
      final base = <ChatStep>[
        _step(0, ChatStepKind.userInput, text: 'First prompt', startedAt: t0),
        _step(
          1,
          ChatStepKind.codeAction,
          fileUri: 'file:///repo/a.dart',
          subtitle: '+10 -2',
          startedAt: t0.add(const Duration(seconds: 1)),
        ),
        _step(
          2,
          ChatStepKind.plannerResponse,
          text: 'Done turn 1',
          startedAt: t0.add(const Duration(seconds: 2)),
          completedAt: t0.add(const Duration(seconds: 3)),
        ),
        _step(
          3,
          ChatStepKind.userInput,
          text: 'Second prompt',
          startedAt: t0.add(const Duration(seconds: 10)),
        ),
        _step(
          4,
          ChatStepKind.codeAction,
          fileUri: 'file:///repo/b.dart',
          subtitle: '+4 -1',
          startedAt: t0.add(const Duration(seconds: 11)),
        ),
        _step(
          5,
          ChatStepKind.plannerResponse,
          text: 'Streaming...',
          status: 'CORTEX_STEP_STATUS_RUNNING',
          startedAt: t0.add(const Duration(seconds: 12)),
        ),
      ];

      final incremental = TimelineIndex();
      final initialEntries = incremental.entries(base, base, '');
      expect(initialEntries.length, 6);

      // Stream token update on the last step only.
      final streamed = <ChatStep>[
        ...base.sublist(0, base.length - 1),
        _step(
          5,
          ChatStepKind.plannerResponse,
          text: 'Streaming... more tokens',
          status: 'CORTEX_STEP_STATUS_RUNNING',
          startedAt: t0.add(const Duration(seconds: 12)),
        ),
      ];
      final incEntries1 = incremental.entries(streamed, streamed, '');
      final full1 = TimelineIndex();
      final fullEntries1 = full1.entries(streamed, streamed, '');

      expect(incEntries1.length, fullEntries1.length);
      for (var i = 0; i < fullEntries1.length; i++) {
        expect(
          incremental.idFor(incEntries1[i]),
          full1.idFor(fullEntries1[i]),
        );
        expect(incEntries1[i].step?.text, fullEntries1[i].step?.text);
      }
      // Prefix entries before the second userInput are reused by identity.
      expect(identical(incEntries1[0], initialEntries[0]), isTrue);
      expect(identical(incEntries1[1], initialEntries[1]), isTrue);
      expect(identical(incEntries1[2], initialEntries[2]), isTrue);
      for (final stepIdx in [2, 5]) {
        final incChange = incremental.changesFor(stepIdx);
        final fullChange = full1.changesFor(stepIdx);
        expect(incChange?.files, fullChange?.files);
        expect(incChange?.added, fullChange?.added);
        expect(incChange?.removed, fullChange?.removed);
        expect(incChange?.entries, fullChange?.entries);
      }

      // Append a brand-new turn and verify anchor advances cleanly.
      final withTurn3 = <ChatStep>[
        ...streamed,
        _step(
          6,
          ChatStepKind.userInput,
          text: 'Third prompt',
          startedAt: t0.add(const Duration(seconds: 20)),
        ),
        _step(
          7,
          ChatStepKind.plannerResponse,
          text: 'Reply 3',
          startedAt: t0.add(const Duration(seconds: 21)),
          completedAt: t0.add(const Duration(seconds: 22)),
        ),
      ];
      final incEntries2 = incremental.entries(withTurn3, withTurn3, '');
      final full2 = TimelineIndex();
      final fullEntries2 = full2.entries(withTurn3, withTurn3, '');
      expect(incEntries2.length, fullEntries2.length);
      for (var i = 0; i < fullEntries2.length; i++) {
        expect(
          incremental.idFor(incEntries2[i]),
          full2.idFor(fullEntries2[i]),
        );
      }
    });
  });

  group('ConversationState cached O(N) getters', () {
    ConversationState makeState() {
      late final ConversationState state;
      state = ConversationState(
        readActiveAccount: () =>
            const AccountProfile(id: 'default', appDataDir: ''),
        readSelectedModelOption: () => null,
        readSplitSteps: () => state.splitSteps,
        readActiveSteps: () => state.activeSteps,
        readSettings: () => const ClientSettings(),
        readIsKnowledgeLayout: () => false,
        readActiveConversationSummary: () => null,
        readActiveRunStatus: () => 'IDLE',
        readIsCloudMode: () => false,
      );
      return state;
    }

    test('activeGoals detects active and concluded /goal runs in O(N)', () {
      final state = makeState();
      state.activeStepsByIndex[0] = _step(
        0,
        ChatStepKind.userInput,
        text: '/goal first goal',
      );
      state.activeStepsByIndex[1] = _step(
        1,
        ChatStepKind.plannerResponse,
        text: 'All done <!-- GOAL_COMPLETE -->',
      );
      state.activeStepsByIndex[2] = _step(
        2,
        ChatStepKind.userInput,
        text: '/goal second goal',
      );
      state.invalidateSteps(split: false);

      final goals = state.activeGoals;
      expect(goals.length, 2);
      expect(goals[0].isActive, isFalse);
      expect(goals[1].isActive, isTrue);
      expect(state.activeGoalCount, 1);

      // Cached instance is returned while activeSteps is unchanged.
      expect(identical(state.activeGoals, goals), isTrue);

      // New /goal supersedes previous open goal after invalidateSteps.
      state.activeStepsByIndex[3] = _step(
        3,
        ChatStepKind.userInput,
        text: '/goal third goal',
      );
      state.invalidateSteps(split: false);
      final updated = state.activeGoals;
      expect(updated.length, 3);
      expect(updated[1].isActive, isFalse);
      expect(updated[2].isActive, isTrue);
      expect(state.activeGoalCount, 1);
    });

    test('turnElapsedForStep matches TurnElapsedTiming.forStep', () {
      final state = makeState();
      final t0 = DateTime.utc(2026, 1, 1, 12, 0, 0);
      state.activeStepsByIndex[0] = _step(
        0,
        ChatStepKind.userInput,
        text: 'Turn 1',
        startedAt: t0,
      );
      state.activeStepsByIndex[1] = _step(
        1,
        ChatStepKind.plannerResponse,
        text: 'Out 1',
        startedAt: t0.add(const Duration(seconds: 2)),
        completedAt: t0.add(const Duration(seconds: 5)),
      );
      state.activeStepsByIndex[2] = _step(
        2,
        ChatStepKind.userInput,
        text: 'Turn 2',
        startedAt: t0.add(const Duration(seconds: 10)),
      );
      state.activeStepsByIndex[3] = _step(
        3,
        ChatStepKind.plannerResponse,
        text: 'Out 2',
        startedAt: t0.add(const Duration(seconds: 12)),
        completedAt: t0.add(const Duration(seconds: 18)),
      );
      state.invalidateSteps(split: false);

      for (final idx in [1, 3]) {
        final expected = TurnElapsedTiming.forStep(
          state.activeStepsByIndex.values,
          idx,
        );
        final actual = state.turnElapsedForStep(idx);
        expect(actual?.startedAt, expected?.startedAt);
        expect(actual?.completedAt, expected?.completedAt);
        expect(actual?.duration, expected?.duration);
      }
    });
  });

  group('AgyCoreFfi persistent decode worker', () {
    test('decodes large event payloads across calls and disposes cleanly', () async {
      final bigPadding = 'x' * (AgyCoreFfi.pollEventsIsolateThresholdBytes + 1024);
      final raw = jsonEncode({
        'ok': true,
        'data': [
          {
            'type': 'logLine',
            'line': bigPadding,
          },
        ],
      });
      try {
        final first = await AgyCoreFfi.decodePollEventsAsync(
          raw,
          byteLength: raw.length,
          usePersistentWorker: true,
        );
        final second = await AgyCoreFfi.decodePollEventsAsync(
          raw,
          byteLength: raw.length,
          usePersistentWorker: true,
        );
        expect(first, hasLength(1));
        expect(first.first.type, 'logLine');
        expect(second, hasLength(1));
        expect(second.first.raw['line'], bigPadding);
      } finally {
        AgyCoreFfi.disposeEventDecodeWorker();
      }
    });
  });
}
