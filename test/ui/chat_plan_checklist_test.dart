import 'package:agy_client/core/models.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/ui/pages/chat/timeline_index.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _PlanTestController extends HermeticTestController {
  _PlanTestController({ClientSettings? initialSettings})
    : super(backend: FakeNativeBackend(initialSettings: initialSettings));

  @override
  String? activeCascadeId = 'plan-chat';

  @override
  String? splitCascadeId = 'split-plan-chat';

  @override
  ServerStatus get serverStatus =>
      const ServerStatus(state: 'running', port: 9124);

  @override
  bool activeIsRunning = true;

  @override
  bool splitIsRunning = true;

  @override
  List<ChatStep> activeSteps = const [];

  @override
  List<ChatStep> splitVisibleSteps = const [];

  @override
  List<ChatStep> get activeVisibleSteps => activeSteps;

  List<ChatStep> setRawStepsAndReadVisible(List<ChatStep> steps) {
    conversationState.activeStepsByIndex.clear();
    for (final step in steps) {
      conversationState.activeStepsByIndex[step.index] = step;
    }
    conversationState.invalidateSteps(split: false);
    activeSteps = conversationState.activeSteps;
    return conversationState.activeVisibleSteps;
  }
}

Widget _wrap(
  Widget child, {
  double textScale = 1.0,
  bool disableAnimations = true,
}) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: MediaQuery(
    data: MediaQueryData(
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
    ),
    child: Scaffold(body: child),
  ),
);

void main() {
  test('ChatStep.fromJson parses all update_steps and update_focus wire shapes', () {
    // 1. Dedicated updateSteps field with proto enum statuses & alternative keys.
    final dedicated = ChatStep.fromJson(1, {
      'type': 'CORTEX_STEP_TYPE_UPDATE_STEPS',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'updateSteps': {
        'items': [
          {'text': 'Inspect repo', 'status': 'STEP_STATUS_DONE'},
          {'label': 'Write patch', 'status': 'IN_PROGRESS'},
          {'description': 'Verify CI', 'status': 1},
          {'task': 'Skipped item', 'status': 'CANCELLED'},
          {'name': 'Broken item', 'status': 'ERROR'},
        ],
      },
    });
    expect(dedicated.kind, ChatStepKind.updateSteps);
    expect(dedicated.isInternalStep, isFalse);
    expect(dedicated.checklistItems.map((e) => e.status), [
      'done',
      'in_progress',
      'pending',
      'skipped',
      'failed',
    ]);

    // 2. Namespaced metadata.toolCall with arguments map.
    final namespaced = ChatStep.fromJson(2, {
      'type': 'CORTEX_STEP_TYPE_GENERIC',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'metadata': {
        'toolCall': {
          'name': 'default_api:update_steps',
          'arguments': {
            'steps': [
              {'title': 'Step A', 'completed': true},
              {'title': 'Step B', 'status': 'active'},
            ],
          },
        },
      },
    });
    expect(namespaced.kind, ChatStepKind.updateSteps);
    expect(namespaced.checklistItems.first.status, 'done');
    expect(namespaced.checklistItems.last.status, 'in_progress');

    // 3. generic.argumentsJson + update_focus wire shape.
    final genericFocus = ChatStep.fromJson(3, {
      'type': 'CORTEX_STEP_TYPE_GENERIC',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'generic': {
        'toolName': 'set_focus',
        'argumentsJson': '{"focus":"Wiring voice controls"}',
      },
    });
    expect(genericFocus.kind, ChatStepKind.updateFocus);
    expect(genericFocus.text, 'Wiring voice controls');

    // 4. plannerResponse toolCalls carries inlineChecklistItems & inlineFocus.
    final planner = ChatStep.fromJson(4, {
      'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'plannerResponse': {
        'response': '',
        'toolCalls': [
          {
            'name': 'update_steps',
            'arguments': {
              'steps': [
                {'title': 'Plan step', 'status': 'in_progress'},
              ],
            },
          },
          {
            'name': 'update_focus',
            'arguments': {'focus': 'Reading files'},
          },
        ],
      },
    });
    expect(planner.kind, ChatStepKind.plannerResponse);
    expect(planner.inlineChecklistItems.length, 1);
    expect(planner.inlineChecklistItems.first.title, 'Plan step');
    expect(planner.inlineFocus, 'Reading files');
  });

  test('activeVisibleSteps preserves plans when showToolSteps is false or layout is knowledge', () async {
    final ctrl = _PlanTestController(
      initialSettings: const ClientSettings(
        showToolSteps: false,
        interfaceLayout: 'knowledge',
      ),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    final visible = ctrl.setRawStepsAndReadVisible(const [
      ChatStep(
        index: 0,
        kind: ChatStepKind.runCommand,
        rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
        status: 'DONE',
        text: 'ls',
      ),
      ChatStep(
        index: 1,
        kind: ChatStepKind.updateSteps,
        rawType: 'CORTEX_STEP_TYPE_GENERIC',
        status: 'DONE',
        checklistItems: [AgentChecklistItem(title: 'First', status: 'done')],
      ),
      ChatStep(
        index: 2,
        kind: ChatStepKind.updateFocus,
        rawType: 'CORTEX_STEP_TYPE_GENERIC',
        status: 'DONE',
        text: 'Checking plan',
      ),
    ]);
    expect(visible.map((s) => s.kind), [
      ChatStepKind.updateSteps,
      ChatStepKind.updateFocus,
    ]);
  });

  test('buildChatTimelineEntries deduplicates checklists, merges work groups, appends live focus, and resets on userInput', () {
    final t0 = DateTime(2026, 12, 22, 12, 0, 0);
    final entries = buildChatTimelineEntries([
      ChatStep(
        index: 0,
        kind: ChatStepKind.userInput,
        rawType: 'USER_INPUT',
        status: 'DONE',
        text: 'Implement feature',
      ),
      ChatStep(
        index: 1,
        kind: ChatStepKind.runCommand,
        rawType: 'RUN_COMMAND',
        status: 'DONE',
        title: 'Scan repo',
        startedAt: t0,
        completedAt: t0.add(const Duration(seconds: 5)),
      ),
      ChatStep(
        index: 2,
        kind: ChatStepKind.plannerResponse,
        rawType: 'PLANNER_RESPONSE',
        status: 'DONE',
        inlineChecklistItems: const [
          AgentChecklistItem(title: 'Step 1', status: 'in_progress'),
          AgentChecklistItem(title: 'Step 2', status: 'pending'),
        ],
      ),
      // Duplicate standalone update_steps with identical items.
      const ChatStep(
        index: 3,
        kind: ChatStepKind.updateSteps,
        rawType: 'UPDATE_STEPS',
        status: 'DONE',
        checklistItems: [
          AgentChecklistItem(title: 'Step 1', status: 'in_progress'),
          AgentChecklistItem(title: 'Step 2', status: 'pending'),
        ],
      ),
      ChatStep(
        index: 4,
        kind: ChatStepKind.viewFile,
        rawType: 'VIEW_FILE',
        status: 'DONE',
        text: 'main.dart',
        startedAt: t0.add(const Duration(seconds: 5)),
        completedAt: t0.add(const Duration(seconds: 12)),
      ),
      // Updated checklist merges both workGroups above it.
      const ChatStep(
        index: 5,
        kind: ChatStepKind.updateSteps,
        rawType: 'UPDATE_STEPS',
        status: 'DONE',
        checklistItems: [
          AgentChecklistItem(title: 'Step 1', status: 'done'),
          AgentChecklistItem(title: 'Step 2', status: 'in_progress'),
        ],
      ),
      // Final live focus with no tool steps following it.
      const ChatStep(
        index: 6,
        kind: ChatStepKind.updateFocus,
        rawType: 'UPDATE_FOCUS',
        status: 'DONE',
        text: 'Wiring voice controls',
      ),
    ]);

    expect(entries.length, 4);
    expect(entries[0].step?.kind, ChatStepKind.userInput);
    expect(entries[1].workGroup, isNotNull);
    expect(
      entries[1].workGroup!.length,
      3,
    ); // runCommand + planner + viewFile merged
    expect(entries[1].focusTitle, isNull);
    expect(entries[2].step?.kind, ChatStepKind.updateSteps);
    expect(entries[2].step!.checklistItems.first.status, 'done');
    expect(entries[3].workGroup, isNotNull);
    expect(entries[3].focusTitle, 'Wiring voice controls');

    // Next user turn resets checklist & focus.
    final twoTurns = buildChatTimelineEntries([
      const ChatStep(
        index: 0,
        kind: ChatStepKind.updateSteps,
        rawType: 'UPDATE_STEPS',
        status: 'DONE',
        checklistItems: [AgentChecklistItem(title: 'Old', status: 'done')],
      ),
      const ChatStep(
        index: 1,
        kind: ChatStepKind.updateFocus,
        rawType: 'UPDATE_FOCUS',
        status: 'DONE',
        text: 'Old focus',
      ),
      const ChatStep(
        index: 2,
        kind: ChatStepKind.userInput,
        rawType: 'USER_INPUT',
        status: 'DONE',
        text: 'Next turn',
      ),
      const ChatStep(
        index: 3,
        kind: ChatStepKind.updateSteps,
        rawType: 'UPDATE_STEPS',
        status: 'DONE',
        checklistItems: [AgentChecklistItem(title: 'New', status: 'pending')],
      ),
    ]);
    expect(
      twoTurns.where((e) => e.step?.kind == ChatStepKind.updateSteps).length,
      2,
    );
    expect(twoTurns.last.step?.checklistItems.first.title, 'New');
  });

  testWidgets(
    'ChatPage renders checklist card and live focus row with reduced motion and no overflow at 2x scale',
    (tester) async {
      final t0 = DateTime.now().subtract(const Duration(seconds: 20));
      final ctrl = _PlanTestController()
        ..activeSteps = [
          ChatStep(
            index: 0,
            kind: ChatStepKind.runCommand,
            rawType: 'RUN_COMMAND',
            status: 'DONE',
            title: 'Scan',
            startedAt: t0,
            completedAt: t0.add(const Duration(seconds: 12)),
          ),
          const ChatStep(
            index: 1,
            kind: ChatStepKind.updateSteps,
            rawType: 'UPDATE_STEPS',
            status: 'DONE',
            checklistItems: [
              AgentChecklistItem(title: 'Prepare branch', status: 'done'),
              AgentChecklistItem(
                title: 'Build voice UI',
                status: 'in_progress',
              ),
              AgentChecklistItem(title: 'Run CI checks', status: 'pending'),
              AgentChecklistItem(title: 'Skipped item', status: 'skipped'),
              AgentChecklistItem(title: 'Failed check', status: 'failed'),
            ],
          ),
          const ChatStep(
            index: 2,
            kind: ChatStepKind.updateFocus,
            rawType: 'UPDATE_FOCUS',
            status: 'DONE',
            text: 'Wiring voice controls into chat composer',
          ),
        ];
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 380,
            height: 700,
            child: ChatPage(
              controller: ctrl,
              sidebarCollapsed: false,
              onToggleSidebar: () {},
              inspectorOpen: false,
              inspectorTab: InspectorTab.overview,
              onOpenInspectorTab: (_) {},
            ),
          ),
          textScale: 2.0,
          disableAnimations: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);
      expect(tester.binding.transientCallbackCount, 0);
      expect(find.text('Prepare branch'), findsOneWidget);
      expect(find.text('Build voice UI'), findsOneWidget);
      expect(find.text('Run CI checks'), findsOneWidget);
      expect(find.text('Skipped item'), findsOneWidget);
      expect(find.text('Failed check'), findsOneWidget);
      expect(
        find.textContaining('Wiring voice controls into chat composer'),
        findsOneWidget,
      );

      // Tear down active ElapsedDurationLabel timer.
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('SplitChatPane deduplicates checklists and renders live focus', (
    tester,
  ) async {
    final ctrl = _PlanTestController()
      ..splitVisibleSteps = const [
        ChatStep(
          index: 0,
          kind: ChatStepKind.updateSteps,
          rawType: 'UPDATE_STEPS',
          status: 'DONE',
          checklistItems: [
            AgentChecklistItem(title: 'Old step', status: 'done'),
          ],
        ),
        ChatStep(
          index: 1,
          kind: ChatStepKind.updateSteps,
          rawType: 'UPDATE_STEPS',
          status: 'DONE',
          checklistItems: [
            AgentChecklistItem(title: 'Old step', status: 'done'),
            AgentChecklistItem(title: 'Current step', status: 'in_progress'),
          ],
        ),
        ChatStep(
          index: 2,
          kind: ChatStepKind.updateFocus,
          rawType: 'UPDATE_FOCUS',
          status: 'DONE',
          text: 'Inspecting split view',
        ),
      ];
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 420,
          height: 540,
          child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Old step'), findsOneWidget);
    expect(find.text('Current step'), findsOneWidget);
    expect(find.textContaining('Inspecting split view'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('buildChatTimelineEntries handles multi-turn interleaving with waitingForInteraction', () {
    final entries = buildChatTimelineEntries([
      const ChatStep(
        index: 0,
        kind: ChatStepKind.userInput,
        rawType: 'USER_INPUT',
        status: 'DONE',
        text: 'Turn 1',
      ),
      const ChatStep(
        index: 1,
        kind: ChatStepKind.updateSteps,
        rawType: 'UPDATE_STEPS',
        status: 'DONE',
        checklistItems: [
          AgentChecklistItem(title: 'T1 step', status: 'in_progress'),
        ],
      ),
      const ChatStep(
        index: 2,
        kind: ChatStepKind.updateFocus,
        rawType: 'UPDATE_FOCUS',
        status: 'DONE',
        text: 'Working on turn 1',
      ),
      const ChatStep(
        index: 3,
        kind: ChatStepKind.runCommand,
        rawType: 'RUN_COMMAND',
        status: 'WAITING',
        title: 'Approve command',
        waitingForInteraction: true,
      ),
      const ChatStep(
        index: 4,
        kind: ChatStepKind.plannerResponse,
        rawType: 'PLANNER_RESPONSE',
        status: 'DONE',
        text: 'Turn 1 summary',
      ),
      const ChatStep(
        index: 5,
        kind: ChatStepKind.userInput,
        rawType: 'USER_INPUT',
        status: 'DONE',
        text: 'Turn 2',
      ),
      const ChatStep(
        index: 6,
        kind: ChatStepKind.updateSteps,
        rawType: 'UPDATE_STEPS',
        status: 'DONE',
        checklistItems: [
          AgentChecklistItem(title: 'T2 step', status: 'pending'),
        ],
      ),
    ]);

    expect(
      entries.where((e) => e.step?.kind == ChatStepKind.updateSteps).length,
      2,
    );
    expect(entries.any((e) => e.step?.waitingForInteraction == true), isTrue);
    expect(entries.any((e) => e.step?.text == 'Turn 1 summary'), isTrue);
    expect(entries.last.step?.checklistItems.first.title, 'T2 step');
  });

  testWidgets(
    'WorkStepsGroupCard hides chevron for live focus-only row and shows chevron for expandable tools',
    (tester) async {
      final focusOnly = [
        const ChatStep(
          index: 1,
          kind: ChatStepKind.updateFocus,
          rawType: 'UPDATE_FOCUS',
          status: 'DONE',
          text: 'Analyzing code',
        ),
      ];
      await tester.pumpWidget(
        _wrap(
          WorkStepsGroupCard(
            steps: focusOnly,
            focusTitle: 'Analyzing code',
            isActiveTurn: true,
            showThinking: false,
            codeFontSize: 13,
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('Analyzing code'), findsOneWidget);
      expect(find.byIcon(Symbols.keyboard_arrow_right_rounded), findsNothing);

      final withTool = [
        ...focusOnly,
        const ChatStep(
          index: 2,
          kind: ChatStepKind.runCommand,
          rawType: 'RUN_COMMAND',
          status: 'DONE',
          title: 'Run tests',
        ),
      ];
      await tester.pumpWidget(
        _wrap(
          WorkStepsGroupCard(
            steps: withTool,
            focusTitle: 'Analyzing code',
            isActiveTurn: true,
            showThinking: false,
            codeFontSize: 13,
          ),
        ),
      );
      await tester.pump();
      expect(find.byIcon(Symbols.keyboard_arrow_right_rounded), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('TimelineIndex search matches checklist item titles', () {
    const steps = [
      ChatStep(
        index: 0,
        kind: ChatStepKind.updateSteps,
        rawType: 'UPDATE_STEPS',
        status: 'DONE',
        checklistItems: [
          AgentChecklistItem(
            title: 'Configure PipeWire backend',
            status: 'done',
          ),
          AgentChecklistItem(title: 'Verify SHA-256 digest', status: 'pending'),
        ],
      ),
      ChatStep(
        index: 1,
        kind: ChatStepKind.plannerResponse,
        rawType: 'PLANNER_RESPONSE',
        status: 'DONE',
        text: 'All set.',
      ),
    ];
    final index = TimelineIndex();
    final matched = index.entries(steps, steps, 'pipewire');
    expect(matched.length, 1);
    expect(matched.first.step?.kind, ChatStepKind.updateSteps);
    expect(index.entries(steps, steps, 'nonexistent'), isEmpty);
  });
}
