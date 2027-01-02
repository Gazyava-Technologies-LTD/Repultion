import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/heading.dart';
import 'package:agy_client/ui/pages/chat/timeline_index.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _TokenTestController extends HermeticTestController {
  _TokenTestController({required super.backend, required this.rpcHandler});

  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
    String service,
    Duration timeout,
  )
  rpcHandler;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) => rpcHandler(method, body, service, timeout);
}

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

Map<String, dynamic> _userStep(String text) => {
  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'userInput': {
    'items': [
      {'text': text},
    ],
  },
};

Map<String, dynamic> _toolStep(String cmd) => {
  'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'runCommand': {'commandLine': cmd},
};

Map<String, dynamic> _replyStep(String text) => {
  'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'plannerResponse': {'response': text},
};

void main() {
  group('Antigravity 1:1 Worked duration & grouping', () {
    test('formatWorkedDuration matches Antigravity 2.0 collapsed format', () {
      expect(formatWorkedDuration(const Duration(milliseconds: 400)), '<1s');
      expect(formatWorkedDuration(const Duration(seconds: 16)), '16s');
      expect(formatWorkedDuration(const Duration(seconds: 57)), '57s');
      expect(formatWorkedDuration(const Duration(seconds: 59)), '59s');
      expect(formatWorkedDuration(const Duration(seconds: 60)), '1m');
      expect(
        formatWorkedDuration(const Duration(minutes: 2, seconds: 45)),
        '3m',
      );
      expect(
        formatWorkedDuration(const Duration(minutes: 5, seconds: 15)),
        '5m',
      );
      expect(
        formatWorkedDuration(const Duration(minutes: 7, seconds: 12)),
        '7m',
      );
      expect(
        formatWorkedDuration(const Duration(minutes: 59, seconds: 40)),
        '1h',
      );
      expect(
        formatWorkedDuration(const Duration(hours: 1, minutes: 5, seconds: 20)),
        '1h 5m',
      );
    });

    test(
      'buildChatTimelineEntries merges work steps across multiple updateFocus updates and attaches closing phaseEndAt',
      () {
        final t0 = DateTime.utc(2026, 12, 26, 12, 0, 0);
        final entries = buildChatTimelineEntries([
          ChatStep(
            index: 0,
            kind: ChatStepKind.userInput,
            rawType: 'USER_INPUT',
            status: 'DONE',
            text: 'Fix bug',
            startedAt: t0,
            completedAt: t0,
          ),
          ChatStep(
            index: 1,
            kind: ChatStepKind.updateFocus,
            rawType: 'UPDATE_FOCUS',
            status: 'DONE',
            text: 'Inspecting files',
            startedAt: t0.add(const Duration(seconds: 1)),
            completedAt: t0.add(const Duration(seconds: 2)),
          ),
          ChatStep(
            index: 2,
            kind: ChatStepKind.viewFile,
            rawType: 'VIEW_FILE',
            status: 'DONE',
            text: 'storage.rs',
            startedAt: t0.add(const Duration(seconds: 2)),
            completedAt: t0.add(const Duration(seconds: 40)),
          ),
          ChatStep(
            index: 3,
            kind: ChatStepKind.updateFocus,
            rawType: 'UPDATE_FOCUS',
            status: 'DONE',
            text: 'Running checks',
            startedAt: t0.add(const Duration(seconds: 41)),
            completedAt: t0.add(const Duration(seconds: 42)),
          ),
          ChatStep(
            index: 4,
            kind: ChatStepKind.runCommand,
            rawType: 'RUN_COMMAND',
            status: 'DONE',
            title: 'cargo test',
            startedAt: t0.add(const Duration(seconds: 42)),
            completedAt: t0.add(const Duration(minutes: 2, seconds: 50)),
          ),
          ChatStep(
            index: 5,
            kind: ChatStepKind.plannerResponse,
            rawType: 'PLANNER_RESPONSE',
            status: 'DONE',
            text: 'Checked storage.rs.',
            startedAt: t0.add(const Duration(minutes: 2, seconds: 50)),
            completedAt: t0.add(const Duration(minutes: 3, seconds: 5)),
          ),
          // Fast tool followed by 18s thinking reply (must show Worked for 18s, not Ran 1 command).
          ChatStep(
            index: 6,
            kind: ChatStepKind.runCommand,
            rawType: 'RUN_COMMAND',
            status: 'DONE',
            title: 'where cargo',
            startedAt: t0.add(const Duration(minutes: 3, seconds: 6)),
            completedAt: t0.add(const Duration(minutes: 3, seconds: 6)),
          ),
          ChatStep(
            index: 7,
            kind: ChatStepKind.plannerResponse,
            rawType: 'PLANNER_RESPONSE',
            status: 'DONE',
            text: 'Found cargo.',
            startedAt: t0.add(const Duration(minutes: 3, seconds: 6)),
            completedAt: t0.add(const Duration(minutes: 3, seconds: 24)),
          ),
        ]);

        // userInput -> single merged workGroup -> reply -> single workGroup -> reply
        expect(entries.length, 5);
        expect(entries[0].step?.kind, ChatStepKind.userInput);
        expect(entries[1].workGroup, isNotNull);
        expect(entries[1].workGroup!.length, 2);
        expect(
          entries[1].phaseEndAt,
          t0.add(const Duration(minutes: 3, seconds: 5)),
        );
        expect(entries[2].step?.text, 'Checked storage.rs.');
        expect(entries[3].workGroup, isNotNull);
        expect(
          entries[3].phaseEndAt,
          t0.add(const Duration(minutes: 3, seconds: 24)),
        );
        expect(entries[4].step?.text, 'Found cargo.');
      },
    );

    testWidgets(
      'WorkStepsGroupCard displays Antigravity 1:1 rounded minutes and phaseEndAt seconds',
      (tester) async {
        final t0 = DateTime.utc(2026, 12, 26, 12, 0, 0);
        await tester.pumpWidget(
          _wrap(
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                WorkStepsGroupCard(
                  steps: [
                    ChatStep(
                      index: 1,
                      kind: ChatStepKind.viewFile,
                      rawType: 'VIEW_FILE',
                      status: 'DONE',
                      text: 'a.dart',
                      startedAt: t0,
                      completedAt: t0.add(
                        const Duration(minutes: 5, seconds: 15),
                      ),
                    ),
                  ],
                  showThinking: false,
                  codeFontSize: 13,
                  isActiveTurn: false,
                ),
                WorkStepsGroupCard(
                  steps: [
                    ChatStep(
                      index: 2,
                      kind: ChatStepKind.runCommand,
                      rawType: 'RUN_COMMAND',
                      status: 'DONE',
                      title: 'where cargo',
                      startedAt: t0,
                      completedAt: t0,
                    ),
                  ],
                  phaseEndAt: t0.add(const Duration(seconds: 18)),
                  showThinking: false,
                  codeFontSize: 13,
                  isActiveTurn: false,
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Worked for 5m'), findsOneWidget);
        expect(find.text('Worked for 18s'), findsOneWidget);
        expect(find.text('Ran 1 command'), findsNothing);
      },
    );
  });

  group('Task stopwatch (first input -> last output)', () {
    test('TaskElapsedTiming sums active worked time across turns and excludes idle gaps', () {
      final t0 = DateTime.utc(2026, 11, 29, 16, 27, 29);
      final day2 = DateTime.utc(2026, 11, 30, 21, 17, 7);
      final timing = TaskElapsedTiming.fromSteps([
        ChatStep(
          index: 0,
          kind: ChatStepKind.userInput,
          rawType: 'USER_INPUT',
          status: 'DONE',
          text: 'Turn 1',
          startedAt: t0,
        ),
        ChatStep(
          index: 1,
          kind: ChatStepKind.plannerResponse,
          rawType: 'PLANNER_RESPONSE',
          status: 'DONE',
          text: 'Reply 1',
          startedAt: t0.add(const Duration(seconds: 10)),
          completedAt: t0.add(const Duration(minutes: 2, seconds: 5)),
        ),
        // Next turn happens >28 hours later — idle gap must NOT be counted!
        ChatStep(
          index: 2,
          kind: ChatStepKind.userInput,
          rawType: 'USER_INPUT',
          status: 'DONE',
          text: 'Turn 2',
          startedAt: day2,
        ),
        ChatStep(
          index: 3,
          kind: ChatStepKind.plannerResponse,
          rawType: 'PLANNER_RESPONSE',
          status: 'DONE',
          text: 'Reply 2',
          startedAt: day2.add(const Duration(seconds: 1)),
          completedAt: day2.add(const Duration(seconds: 13)),
        ),
      ])!;

      // Idle: 2m 05s + 13s = 2m 18s (excludes the 28h inter-turn gap).
      expect(
        timing.elapsed(
          day2.add(const Duration(hours: 5)),
          isRunning: false,
        ),
        const Duration(minutes: 2, seconds: 18),
      );
      // While turn 2 is still running 20s after day2: 2m 05s + 20s = 2m 25s.
      expect(
        timing.elapsed(
          day2.add(const Duration(seconds: 20)),
          isRunning: true,
        ),
        const Duration(minutes: 2, seconds: 25),
      );
      expect(
        timing.latestTurnElapsed(
          day2.add(const Duration(hours: 5)),
          isRunning: false,
        ),
        const Duration(seconds: 13),
      );
      expect(
        formatStopwatchDuration(const Duration(minutes: 4, seconds: 5)),
        '4m 05s',
      );
      expect(
        formatStopwatchDuration(
          const Duration(hours: 1, minutes: 5, seconds: 9),
        ),
        '1h 05m 09s',
      );
    });

    test(
      'TaskElapsedTiming handles createdAt-only steps (no 0s), excludes late internal steps and >10m wait gaps',
      () {
        final t0 = DateTime.utc(2026, 12, 26, 20, 17, 1);
        final timing = TaskElapsedTiming.fromSteps([
          ChatStep(
            index: 0,
            kind: ChatStepKind.userInput,
            rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
            status: 'DONE',
            text: 'Speed up builds after neighbor chat finishes',
            startedAt: t0,
          ),
          // CreatedAt-only steps (completedAt == null, common in language_server).
          ChatStep(
            index: 1,
            kind: ChatStepKind.viewFile,
            rawType: 'CORTEX_STEP_TYPE_VIEW_FILE',
            status: 'DONE',
            startedAt: t0.add(const Duration(seconds: 15)),
          ),
          ChatStep(
            index: 2,
            kind: ChatStepKind.plannerResponse,
            rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            status: 'DONE',
            text: 'Waiting for neighbor conversation...',
            startedAt: t0.add(const Duration(minutes: 2)),
          ),
          // 45-minute wait gap inside the same turn (must be excluded!).
          ChatStep(
            index: 3,
            kind: ChatStepKind.runCommand,
            rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
            status: 'DONE',
            startedAt: t0.add(const Duration(minutes: 47)),
            completedAt: t0.add(const Duration(minutes: 48)),
          ),
          ChatStep(
            index: 4,
            kind: ChatStepKind.plannerResponse,
            rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            status: 'DONE',
            text: 'Done!',
            startedAt: t0.add(const Duration(minutes: 49)),
          ),
          // Late internal bookkeeping steps (must be ignored completely).
          ChatStep(
            index: 5,
            kind: ChatStepKind.other,
            rawType: 'CORTEX_STEP_TYPE_CHECKPOINT',
            status: 'DONE',
            startedAt: t0.add(const Duration(minutes: 55)),
            completedAt: t0.add(const Duration(minutes: 56)),
          ),
        ])!;

        // 2m before the 45m wait + 2m after the wait = 4m (NOT 0s, NOT 56m!).
        expect(
          timing.elapsed(t0.add(const Duration(hours: 2)), isRunning: false),
          const Duration(minutes: 4),
        );
        expect(timing.lastOutputAt, t0.add(const Duration(minutes: 49)));
      },
    );

    test(
      'TurnElapsedTiming.forStep computes independent input-to-output duration for each turn',
      () {
        final t0 = DateTime.utc(2026, 12, 26, 10, 0, 0);
        final steps = [
          ChatStep(
            index: 0,
            kind: ChatStepKind.userInput,
            rawType: 'USER_INPUT',
            status: 'DONE',
            text: 'Task 1',
            startedAt: t0,
          ),
          ChatStep(
            index: 1,
            kind: ChatStepKind.runCommand,
            rawType: 'RUN_COMMAND',
            status: 'DONE',
            startedAt: t0.add(const Duration(seconds: 2)),
            completedAt: t0.add(const Duration(minutes: 1, seconds: 20)),
          ),
          ChatStep(
            index: 2,
            kind: ChatStepKind.plannerResponse,
            rawType: 'PLANNER_RESPONSE',
            status: 'DONE',
            text: 'Task 1 done',
            startedAt: t0.add(const Duration(minutes: 1, seconds: 20)),
            completedAt: t0.add(const Duration(minutes: 2, seconds: 5)),
          ),
          // User came back 2 hours later for Task 2.
          ChatStep(
            index: 3,
            kind: ChatStepKind.userInput,
            rawType: 'USER_INPUT',
            status: 'DONE',
            text: 'Task 2',
            startedAt: t0.add(const Duration(hours: 2)),
          ),
          ChatStep(
            index: 4,
            kind: ChatStepKind.plannerResponse,
            rawType: 'PLANNER_RESPONSE',
            status: 'DONE',
            text: 'Task 2 done',
            startedAt: t0.add(const Duration(hours: 2, seconds: 1)),
            completedAt: t0.add(const Duration(hours: 2, seconds: 47)),
          ),
        ];

        final turn1 = TurnElapsedTiming.forStep(steps, 2);
        final turn2 = TurnElapsedTiming.forStep(steps, 4);
        expect(turn1, isNotNull);
        expect(turn1!.duration, const Duration(minutes: 2, seconds: 5));
        expect(turn1.label, '2m 05s');
        expect(turn2, isNotNull);
        expect(turn2!.duration, const Duration(seconds: 47));
        expect(turn2.label, '47s');
      },
    );

    testWidgets(
      'ChatStepCard displays per-turn input-to-output timing alongside tokens',
      (tester) async {
        final t0 = DateTime.utc(2026, 12, 26, 10, 0, 0);
        final turnTiming = TurnElapsedTiming(
          startedAt: t0,
          completedAt: t0.add(const Duration(minutes: 3, seconds: 14)),
        );
        await tester.pumpWidget(
          _wrap(
            ChatStepCard(
              step: ChatStep(
                index: 2,
                kind: ChatStepKind.plannerResponse,
                rawType: 'PLANNER_RESPONSE',
                status: 'DONE',
                text: 'Done',
                completedAt: t0.add(const Duration(minutes: 3, seconds: 14)),
              ),
              tokenUsage: const StepTokenUsage(
                inputTokens: 10000,
                outputTokens: 5000,
                llmCalls: 4,
              ),
              turnTiming: turnTiming,
              showThinking: false,
              codeFontSize: 13,
            ),
          ),
        );
        await tester.pump();
        expect(find.text('3m 14s'), findsOneWidget);
        expect(find.byTooltip(turnTiming.tooltipText), findsOneWidget);
      },
    );

    testWidgets(
      'ConversationHeading ticks task stopwatch while running and freezes without timers when idle',
      (tester) async {
        final t0 = DateTime.utc(2026, 12, 26, 12, 0, 0);
        var now = t0.add(const Duration(minutes: 1, seconds: 2));
        final fakeClock = Clock(() => now);
        final timing = TaskElapsedTiming(
          firstInputAt: t0,
          lastOutputAt: t0.add(const Duration(seconds: 45)),
          lastTurnStartAt: t0,
          userTurnCount: 1,
        );

        await withClock(fakeClock, () async {
          await tester.pumpWidget(
            _wrap(
              ConversationHeading(
                projectName: 'Repultion',
                active: const ConversationSummary(
                  cascadeId: 'c1',
                  trajectoryId: 't1',
                  title: 'Test task',
                ),
                contextUsage: null,
                showFullContext: true,
                taskTiming: timing,
                isRunning: true,
              ),
            ),
          );
          await tester.pump();
          expect(find.text('1m 02s'), findsOneWidget);

          now = now.add(const Duration(seconds: 1));
          await tester.pump(const Duration(seconds: 1));
          expect(find.text('1m 03s'), findsOneWidget);

          // Once idle, it freezes at lastOutputAt - firstInputAt (45s) and stops timers.
          final timers = <Timer>[];
          await runZoned(
            () async {
              await tester.pumpWidget(
                _wrap(
                  ConversationHeading(
                    projectName: 'Repultion',
                    active: const ConversationSummary(
                      cascadeId: 'c1',
                      trajectoryId: 't1',
                      title: 'Test task',
                    ),
                    contextUsage: null,
                    showFullContext: true,
                    taskTiming: timing,
                    isRunning: false,
                  ),
                ),
              );
              await tester.pump();
              expect(find.text('45s'), findsOneWidget);
              expect(timers.where((t) => t.isActive), isEmpty);
            },
            zoneSpecification: ZoneSpecification(
              createPeriodicTimer: (self, parent, zone, d, cb) {
                final t = parent.createPeriodicTimer(zone, d, cb);
                timers.add(t);
                return t;
              },
            ),
          );
        });
      },
    );
  });

  group('Token accounting across multi-call turns', () {
    test('StepTokenUsage parses toolCallOutputTokens and snake_case fields', () {
      final usage = StepTokenUsage.fromUsageJson({
        'input_tokens': '12000',
        'cache_read_tokens': '40000',
        'thinking_output_tokens': '8000',
        'response_output_tokens': '2500',
        'tool_call_output_tokens': '35000',
      });
      expect(usage.totalInputTokens, 52000);
      expect(usage.toolCallOutputTokens, 35000);
      expect(usage.effectiveOutputTokens, 45500);
      expect(usage.tooltipText, contains('Tool calls: 35.0k (35000)'));
    });

    test('mixed output formats sum per call without double counting', () {
      final totalOnly = StepTokenUsage.fromUsageJson({'outputTokens': 100});
      final breakdownOnly = StepTokenUsage.fromUsageJson({
        'thinkingOutputTokens': 20,
        'responseOutputTokens': 30,
      });
      final both = StepTokenUsage.fromUsageJson({
        'outputTokens': 60,
        'thinkingOutputTokens': 10,
        'responseOutputTokens': 50,
      });
      expect((totalOnly + breakdownOnly).totalTokens, 150);
      expect((totalOnly + breakdownOnly + both).totalTokens, 210);
      expect((totalOnly + (breakdownOnly + both)).totalTokens, 210);
      expect((totalOnly + breakdownOnly + both).responseOutputTokens, 80);
      expect((totalOnly + breakdownOnly + both).llmCalls, 3);
    });

    test(
      'does not overwrite earlier LLM calls when executionId is shared across a turn',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _TokenTestController(
          backend: backend,
          rpcHandler: (method, payload, _, _) async {
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'c1': {'summary': 'Big edit', 'stepCount': 6},
                },
              };
            }
            if (method == 'GetCascadeTrajectorySteps') {
              return {
                'steps': [
                  _userStep('Add 10k lines'),
                  _toolStep('edit 1'),
                  _toolStep('edit 2'),
                  _replyStep('Done!'),
                  _toolStep('trailing checkpoint'),
                ],
              };
            }
            if (method == 'GetCascadeTrajectoryGeneratorMetadata') {
              return {
                'generatorMetadata': [
                  {
                    'executionId': 'shared-exec-1',
                    'stepIndices': [1],
                    'chatModel': {
                      'usage': {
                        'inputTokens': '10000',
                        'outputTokens': '28000',
                        'toolCallOutputTokens': '26000',
                      },
                    },
                  },
                  {
                    'executionId': 'shared-exec-1',
                    'stepIndices': [2],
                    'chatModel': {
                      'usage': {
                        'inputTokens': '15000',
                        'outputTokens': '31000',
                        'toolCallOutputTokens': '29000',
                      },
                    },
                  },
                  {
                    'executionId': 'shared-exec-1',
                    'stepIndices': [3, 4],
                    'chatModel': {
                      'usage': {
                        'inputTokens': '20000',
                        'outputTokens': '3000',
                        'responseOutputTokens': '3000',
                      },
                    },
                  },
                ],
              };
            }
            return const {};
          },
        );
        try {
          await ctrl.initialize();
          await ctrl.selectConversation('c1');
          await Future<void>.delayed(const Duration(milliseconds: 50));

          final turnUsage = ctrl.turnTokenUsageForStep(3);
          expect(turnUsage, isNotNull);
          expect(turnUsage!.llmCalls, 3);
          expect(turnUsage.inputTokens, 45000);
          expect(turnUsage.effectiveOutputTokens, 62000);
          expect(turnUsage.toolCallOutputTokens, 55000);

          final convUsage = ctrl.conversationTokenUsage;
          expect(convUsage, isNotNull);
          expect(convUsage!.effectiveOutputTokens, 62000);
          expect(convUsage.llmCalls, 3);
        } finally {
          ctrl.dispose();
        }
      },
    );
  });
}
