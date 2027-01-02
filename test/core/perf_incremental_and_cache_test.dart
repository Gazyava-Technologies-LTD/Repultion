import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/chat/cache.dart';
import 'package:agy_client/core/chat/history.dart';
import 'package:agy_client/core/chat/state.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/timeline_index.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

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

      // Rolling back an optimistic userInput shrinks length back to stepStart
      // and must not throw RangeError.
      final optimistic = <ChatStep>[
        ...withTurn3,
        _step(-1, ChatStepKind.userInput, text: 'Optimistic'),
      ];
      incremental.entries(optimistic, optimistic, '');
      final rolledBack = incremental.entries(withTurn3, withTurn3, '');
      expect(rolledBack.length, fullEntries2.length);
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

    test('conversation and turn usage sum mixed output formats per call', () {
      final state = makeState();
      state.activeStepsByIndex[0] = _step(0, ChatStepKind.userInput);
      state.activeStepsByIndex[1] = _step(1, ChatStepKind.plannerResponse);
      state.activeStepsByIndex[2] = _step(2, ChatStepKind.plannerResponse);
      state.genCallUsage['total'] = (
        maxStep: 1,
        usage: StepTokenUsage.fromUsageJson({'outputTokens': 100}),
      );
      state.genCallUsage['breakdown'] = (
        maxStep: 2,
        usage: StepTokenUsage.fromUsageJson({
          'thinkingOutputTokens': 20,
          'responseOutputTokens': 30,
        }),
      );
      expect(state.conversationTokenUsage!.totalTokens, 150);
      expect(state.turnTokenUsageForStep(2)!.totalTokens, 150);
      expect(state.turnTokenUsageForStep(2)!.llmCalls, 2);
    });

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

  group('RAM optimization: ChatStep.raw compaction & byte-bounded cache', () {
    test('compacts heavy duplicate fields on terminal steps while preserving dedup', () {
      final bigResponse = 'A' * 4096;
      final bigThinking = 'T' * 4096;
      final rawJson = <String, dynamic>{
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'metadata': {'generatorModel': 'MODEL_TEST'},
        'plannerResponse': {
          'response': bigResponse,
          'thinking': bigThinking,
        },
      };

      final step = ChatStep.fromJson(7, rawJson);
      expect(step.text, bigResponse);
      expect(step.thinking, bigThinking);
      expect(step.rawCompacted, isTrue);
      // Heavy duplicates stripped from raw map, metadata preserved.
      final pr = step.raw['plannerResponse'] as Map<String, dynamic>;
      expect(pr.containsKey('response'), isFalse);
      expect(pr.containsKey('thinking'), isFalse);
      expect(step.raw['metadata'], {'generatorModel': 'MODEL_TEST'});
      // Deduplication matches identical payload even with different key order,
      // and rejects modified payload.
      expect(step.matchesRawJson(rawJson), isTrue);
      expect(
        step.matchesRawJson({
          'plannerResponse': {
            'thinking': bigThinking,
            'response': bigResponse,
          },
          'metadata': {'generatorModel': 'MODEL_TEST'},
          'status': 'CORTEX_STEP_STATUS_DONE',
          'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        }),
        isTrue,
      );
      expect(
        step.matchesRawJson({
          ...rawJson,
          'plannerResponse': {
            'response': '${bigResponse}X',
            'thinking': bigThinking,
          },
        }),
        isFalse,
      );

      // Running (non-terminal) step is NOT compacted.
      final running = ChatStep.fromJson(8, {
        ...rawJson,
        'status': 'CORTEX_STEP_STATUS_RUNNING',
      });
      expect(running.rawCompacted, isFalse);
      expect(
        (running.raw['plannerResponse'] as Map<String, dynamic>)['response'],
        bigResponse,
      );
    });

    test('ConversationSnapshotCache enforces maxTotalBytes budget', () {
      final cache = ConversationSnapshotCache(
        maxEntries: 10,
        maxTotalSteps: 1000,
        maxTotalBytes: 20 * 1024,
      );
      ConversationSnapshot makeSnap(int textLen) => ConversationSnapshot(
        serverContext: 1,
        steps: {
          0: _step(0, ChatStepKind.plannerResponse, text: 'x' * textLen),
        },
      );

      // Each ~12 KiB snapshot fits individually, but two exceed 20 KiB budget.
      final s1 = makeSnap(5000);
      final s2 = makeSnap(5000);
      expect(s1.estimatedBytes, greaterThan(10 * 1024));
      expect(s1.estimatedBytes, lessThan(20 * 1024));

      cache.put('c1', s1);
      expect(cache.length, 1);
      expect(cache.totalBytes, s1.estimatedBytes);

      cache.put('c2', s2);
      // c1 must be evicted to stay within maxTotalBytes.
      expect(cache.length, 1);
      expect(cache.hasValid('c1', serverContext: 1), isFalse);
      expect(cache.hasValid('c2', serverContext: 1), isTrue);
      expect(cache.totalBytes, s2.estimatedBytes);

      // Oversized single snapshot is skipped without evicting existing entries.
      final huge = makeSnap(15000);
      expect(huge.estimatedBytes, greaterThan(20 * 1024));
      cache.put('huge', huge);
      expect(cache.hasValid('huge', serverContext: 1), isFalse);
      expect(cache.hasValid('c2', serverContext: 1), isTrue);
    });
  });

  group('Large-chat history pagination', () {
    test('a changing running tail uses a stable overlap without a full fetch', () async {
      Map<String, dynamic> raw(String text, String status) => {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': status,
        'plannerResponse': {'response': text},
      };
      final terminal = raw('Done', 'CORTEX_STEP_STATUS_DONE');
      final oldTail = raw('Generating', 'CORTEX_STEP_STATUS_RUNNING');
      final newTail = raw('Generating more', 'CORTEX_STEP_STATUS_RUNNING');
      final calls = <int>[];
      final page = await ConversationHistory.verifyTrajectoryPageOffset(
        steps: [
          raw('Previous', 'CORTEX_STEP_STATUS_DONE'),
          terminal,
          oldTail,
        ],
        requestedOffset: 120,
        fetch: (offset) async {
          calls.add(offset);
          return {'steps': [terminal, newTail]};
        },
        isCurrent: () => true,
      );
      expect(calls, [121]);
      expect(page!.stepOffset, 120);
      expect(page.steps, hasLength(3));
      expect(page.steps.last, newTail);
    });

    test('ignored offsets with a shrinking repeated history fall back to index zero', () async {
      Map<String, dynamic> raw(String text) => {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': text},
      };
      final repeated = raw('Repeated response');
      final middle = raw('Middle response');
      final calls = <int>[];
      final fullAfterRewind = [repeated, middle, repeated];
      final page = await ConversationHistory.verifyTrajectoryPageOffset(
        steps: [repeated, middle, repeated, repeated],
        requestedOffset: 120,
        fetch: (offset) async {
          calls.add(offset);
          // A legacy backend ignores both offsets after a rewind removed
          // one step. The shorter reply is still the complete history.
          return {'steps': fullAfterRewind};
        },
        isCurrent: () => true,
      );
      expect(calls, [121, 0]);
      expect(page!.stepOffset, 0);
      expect(page.steps, fullAfterRewind);
    });

    test(
      'requests stepOffset on open for large chats and falls back on older page load',
      () async {
        const totalSteps = 320;
        final backend = _PagedHistoryBackend(totalSteps: totalSteps);
        final ctrl = HermeticTestController(backend: backend);
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.refreshConversations();

        await ctrl.selectConversation('big-chat');

        final expectedOffset =
            totalSteps - ConversationHistory.initialHistoryPageSize;
        final initialFetch = backend.rpcCalls.firstWhere(
          (c) => c.$1 == 'GetCascadeTrajectorySteps',
        );
        expect(initialFetch.$2['stepOffset'], expectedOffset);
        expect(ctrl.activeEarliestLoadedStepIndex, expectedOffset);
        expect(ctrl.hasOlderSteps, isTrue);
        expect(
          ctrl.activeSteps.length,
          ConversationHistory.initialHistoryPageSize,
        );
        expect(ctrl.activeSteps.first.index, expectedOffset);
        expect(ctrl.activeSteps.first.text, 'Step $expectedOffset');
        expect(ctrl.activeSteps.last.index, totalSteps - 1);

        // RequestAgentStatePageUpdate fails -> falls back to GetCascadeTrajectorySteps(stepOffset).
        final loaded = await ctrl.loadOlderTrajectorySteps(pageSize: 60);
        expect(loaded, isTrue);
        expect(ctrl.activeEarliestLoadedStepIndex, expectedOffset - 60);
        expect(
          ctrl.activeSteps.length,
          ConversationHistory.initialHistoryPageSize + 60,
        );
        expect(ctrl.activeSteps.first.text, 'Step ${expectedOffset - 60}');
      },
    );

    for (final totalSteps in [319, 320, 200]) {
      test(
        'ignoring stepOffset with actual $totalSteps and summary 320 loads each step once',
        () async {
          final backend = _PagedHistoryBackend(
            totalSteps: totalSteps,
            summarySteps: 320,
            honorsOffset: false,
          );
          final ctrl = HermeticTestController(backend: backend);
          addTearDown(ctrl.dispose);
          await ctrl.initialize();
          await ctrl.refreshConversations();
          await ctrl.selectConversation('big-chat');

          expect(ctrl.activeEarliestLoadedStepIndex, 0);
          expect(ctrl.hasOlderSteps, isFalse);
          expect(
            ctrl.activeSteps.map((s) => s.index),
            List.generate(totalSteps, (i) => i),
          );
          expect(
            ctrl.activeSteps.map((s) => s.text),
            List.generate(totalSteps, (i) => 'Step $i'),
          );
          expect(await ctrl.loadOlderTrajectorySteps(pageSize: 60), isFalse);
        },
      );
    }

    for (final totalSteps in [319, 321]) {
      test(
        'offset-supporting backend retains correct pagination when actual is $totalSteps and summary 320',
        () async {
          final backend = _PagedHistoryBackend(
            totalSteps: totalSteps,
            summarySteps: 320,
          );
          final ctrl = HermeticTestController(backend: backend);
          addTearDown(ctrl.dispose);
          await ctrl.initialize();
          await ctrl.refreshConversations();
          await ctrl.selectConversation('big-chat');
          expect(ctrl.activeEarliestLoadedStepIndex, 120);
          expect(ctrl.hasOlderSteps, isTrue);
          expect(ctrl.activeSteps.first.text, 'Step 120');
          expect(ctrl.activeSteps.last.index, totalSteps - 1);
          expect(
            backend.rpcCalls.where(
              (call) =>
                  call.$1 == 'GetCascadeTrajectorySteps' &&
                  (call.$2['stepOffset'] as int? ?? 0) == 0,
            ),
            isEmpty,
            reason: 'supported paging must not download the full history',
          );

          // If a compatibility backend ignores offsets on the fallback read,
          // select the correct absolute slice from its full response.
          backend.honorsOffset = false;
          expect(await ctrl.loadOlderTrajectorySteps(pageSize: 60), isTrue);
          expect(ctrl.activeEarliestLoadedStepIndex, 60);
          expect(
            ctrl.activeSteps.map((s) => s.index),
            List.generate(totalSteps - 60, (i) => i + 60),
          );
          expect(
            ctrl.activeSteps.map((s) => s.text),
            List.generate(totalSteps - 60, (i) => 'Step ${i + 60}'),
          );
        },
      );
    }
  });
}

class _PagedHistoryBackend extends FakeNativeBackend {
  _PagedHistoryBackend({
    required this.totalSteps,
    this.summarySteps,
    this.honorsOffset = true,
  }) : super(serverState: 'running', supportsEventWakeup: true);

  final int totalSteps;
  final int? summarySteps;
  bool honorsOffset;
  final List<(String method, Map<String, dynamic> body)> rpcCalls = [];

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((method, Map<String, dynamic>.from(body)));
    String? err;
    Map<String, dynamic> data = const {};
    if (method == 'GetAllCascadeTrajectories') {
      data = {
        'trajectorySummaries': {
          'big-chat': {
            'summary': 'Huge chat',
            'stepCount': summarySteps ?? totalSteps,
            'status': 'IDLE',
            'trajectoryId': 'traj-big',
          },
        },
      };
    } else if (method == 'GetCascadeTrajectorySteps') {
      final offset = honorsOffset
          ? (body['stepOffset'] as num?)?.toInt() ?? 0
          : 0;
      data = {
        'steps': [
          for (var i = offset; i < totalSteps; i++)
            {
              'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
              'status': 'CORTEX_STEP_STATUS_DONE',
              'plannerResponse': {'response': 'Step $i'},
            },
        ],
      };
    } else if (method == 'RequestAgentStatePageUpdate') {
      err = 'unimplemented';
    }
    scheduleMicrotask(() {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'requestId': requestId,
            'ok': err == null,
            if (err == null) 'data': data,
            'error': ?err,
          },
        ),
      );
    });
  }
}
