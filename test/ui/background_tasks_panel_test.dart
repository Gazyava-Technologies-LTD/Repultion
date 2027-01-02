import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector/background_tasks.dart';
import 'package:agy_client/ui/pages/inspector/overview.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/test_controller.dart';

class _BgTaskController extends HermeticTestController {
  _BgTaskController() : super(backend: MockAgyCoreBackend());

  final Map<String, String> mockOutputs = {};
  final List<String> stoppedTaskIds = [];

  @override
  Future<bool> stopBackgroundTask(BackgroundTaskItem task) async {
    stoppedTaskIds.add(task.id);
    return true;
  }

  void setActiveChatState({
    required String cascadeId,
    required List<ChatStep> steps,
    List<BackgroundTaskItem> runningTasks = const [],
    List<BackgroundTaskItem> accumulatedTasks = const [],
    bool hasLiveBgUpdate = true,
    String runStatus = 'CASCADE_RUN_STATUS_IDLE',
    bool idle = true,
  }) {
    conversationState.activeCascadeId = cascadeId;
    conversationState.activeStepsByIndex
      ..clear()
      ..addEntries([for (final s in steps) MapEntry(s.index, s)]);
    conversationState.invalidateSteps(split: false);
    conversationState.activeBackgroundTasksRaw = runningTasks;
    conversationState.activeAccumulatedBackgroundTasks = accumulatedTasks;
    conversationState.activeHasLiveBackgroundTasksUpdate = hasLiveBgUpdate;
    conversationState.setRunState(cascadeId, (status: runStatus, idle: idle));
    notifyListeners();
  }

  @override
  Future<String> readBackgroundTaskOutput(BackgroundTaskItem task) async {
    final override = mockOutputs[task.id];
    if (override != null) return override;
    return super.readBackgroundTaskOutput(task);
  }

  @override
  Future<void> refreshConversations() async {}
  @override
  Future<void> refreshServerSettings() async {}
  @override
  Future<void> refreshAuthAndProfile() async {}
  @override
  Future<void> refreshModels() async {}
  @override
  Future<void> refreshWorkspaces() async {}
  @override
  Future<void> refreshMcpServers() async {}
  @override
  Future<void> refreshCustomizations() async {}
  @override
  Future<void> refreshPlugins() async {}
  @override
  Future<void> refreshTerminals() async {}
  @override
  Future<void> refreshTriggersAndSidecars() async {}
  @override
  Future<void> refreshRemotes() async {}
  @override
  Future<void> refreshPluginUpdates() async {}
  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
  @override
  Future<void> refreshActiveDiffs() async {}
}

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    seedColor: const Color(0xFF1A73E8),
    brightness: Brightness.dark,
  ),
  home: Scaffold(body: child),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('BackgroundTaskItem parsing & sparse updates', () {
    test('fromRunningProto parses taskSnapshot fields', () {
      final item = BackgroundTaskItem.fromRunningProto({
        'taskSnapshot': {
          'taskId': 'task-1',
          'stepIndex': 7,
          'toolSummary': 'Watch build CI',
          'description': 'gh run watch 1234',
          'toolName': 'run_command',
          'logUri': 'file:///tmp/task-1.log',
        },
        'status': 'RUNNING',
      });
      expect(item.id, 'task-1');
      expect(item.stepIndex, 7);
      expect(item.displayTitle, 'Watch build CI');
      expect(item.displayCommand, 'gh run watch 1234');
      expect(item.logUri, 'file:///tmp/task-1.log');
      expect(item.isRunning, isTrue);
      expect(item.isFailed, isFalse);
    });

    test('fromAccumulatedItem parses renderInfo taskView fields', () {
      final item = BackgroundTaskItem.fromAccumulatedItem({
        'id': 'task-2',
        'renderInfo': {
          'label': '3m timer',
          'icon': 'timer',
          'content': {
            'taskView': {
              'header': 'sleep 180',
              'logUri': 'file:///tmp/task-2.log',
            },
          },
        },
      });
      expect(item.id, 'task-2');
      expect(item.displayTitle, '3m timer');
      expect(item.displayCommand, 'sleep 180');
      expect(item.isTimer, isTrue);
      expect(item.isRunning, isFalse);
    });

    test('INACTIVE does not match ACTIVE (issue #29)', () {
      for (final status in [
        'INACTIVE',
        'BACKGROUND_TASK_STATUS_INACTIVE',
        'DONE',
        'FAILED',
      ]) {
        final raw = {'id': 't1', 'status': status};
        expect(
          BackgroundTaskItem.fromAccumulatedItem(raw).isRunning,
          isFalse,
          reason: status,
        );
        expect(
          BackgroundTaskItem.fromRunningProto(raw).isRunning,
          isFalse,
          reason: status,
        );
      }
      for (final status in [
        'ACTIVE',
        'RUNNING',
        'BACKGROUND_TASK_STATUS_ACTIVE',
        'BACKGROUND_TASK_STATUS_RUNNING',
      ]) {
        expect(
          BackgroundTaskItem.fromAccumulatedItem({'id': 't1', 'status': status})
              .isRunning,
          isTrue,
          reason: status,
        );
      }
      expect(
        BackgroundTaskItem.fromAccumulatedItem({
          'id': 't1',
          'status': 'INACTIVE',
          'renderInfo': {'icon': 'spinner'},
        }).isRunning,
        isFalse,
      );
    });

    test('snake_case task IDs and errors stay distinct (issue #32)', () {
      final ctrl = _BgTaskController();
      addTearDown(ctrl.dispose);
      final tasks = [
        for (final i in [1, 2])
          BackgroundTaskItem.fromAccumulatedItem({
            'task_id': 'task-$i',
            'render_info': {
              'label': 'Build',
              'content': {
                'task_view': {
                  'command_line': 'build $i',
                  'step_index': i,
                  'exit_code': 1,
                  'inline_output': 'error $i',
                  'log_uri': 'file:///tmp/task-$i.log',
                },
              },
            },
          }),
      ];
      ctrl.setActiveChatState(
        cascadeId: 'c1',
        steps: const [],
        accumulatedTasks: tasks,
      );
      final actual = ctrl.activeBackgroundTasks;
      expect(actual, hasLength(2));
      for (final i in [1, 2]) {
        final task = actual.singleWhere((t) => t.id == 'task-$i');
        expect(task.label, 'Build');
        expect(task.command, 'build $i');
        expect(task.stepIndex, i);
        expect(task.inlineOutput, 'error $i');
        expect(task.logUri, 'file:///tmp/task-$i.log');
        expect(task.exitCode, 1);
        expect(task.isFailed, isTrue);
        expect(task.isRunning, isFalse);
      }
    });

    test('applySparseIndexedList merges sparse indices cleanly', () {
      final initial = [
        const BackgroundTaskItem(id: 'a', label: 'A', isRunning: true),
        const BackgroundTaskItem(id: 'b', label: 'B', isRunning: true),
      ];
      final updated = applySparseIndexedList<BackgroundTaskItem>(
        current: initial,
        incoming: [
          {'taskId': 'c', 'toolSummary': 'C', 'status': 'RUNNING'},
        ],
        indices: [2],
        totalLength: 3,
        parse: (raw) => raw is Map<String, dynamic>
            ? BackgroundTaskItem.fromRunningProto(raw)
            : null,
      );
      expect(updated.map((e) => e.id).toList(), ['a', 'b', 'c']);
    });
  });

  group('Background task UI & side panel', () {
    testWidgets(
      'inline "1 task running" link appears without giant spinner and opens side panel',
      (tester) async {
        final ctrl = _BgTaskController();
        addTearDown(ctrl.dispose);
        ctrl.setActiveChatState(
          cascadeId: 'c1',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'USER_INPUT',
              status: 'DONE',
              title: 'User',
              text: 'Watch CI',
            ),
            ChatStep(
              index: 1,
              kind: ChatStepKind.plannerResponse,
              rawType: 'PLANNER_RESPONSE',
              status: 'DONE',
              title: 'Assistant',
              text: 'Monitoring the workflow run now.',
            ),
          ],
          runningTasks: const [
            BackgroundTaskItem(
              id: 'task-ci',
              label: 'Watch CI run',
              command: 'gh run watch 123',
              isRunning: true,
            ),
          ],
        );

        String? openedTaskId;
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrap(
            ChatPage(
              controller: ctrl,
              sidebarCollapsed: false,
              onToggleSidebar: () {},
              inspectorOpen: false,
              inspectorTab: InspectorTab.files,
              onOpenInspectorTab: (_) {},
              onOpenBackgroundTask: (id) => openedTaskId = id,
            ),
          ),
        );
        await tester.pump();

        expect(find.text('1 task running'), findsOneWidget);
        expect(find.text('Watch CI run'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('inline_running_tasks_spinner')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('composer_working_indicator')),
          findsNothing,
        );

        await tester.tap(find.byKey(const ValueKey('inline_running_tasks_link')));
        await tester.pump();
        expect(openedTaskId, 'task-ci');
      },
    );

    testWidgets(
      'InspectorBackgroundTasksTab renders temp log file output and switches tasks',
      (tester) async {
        final tmp = Directory.systemTemp.createTempSync('agy_bg_test_');
        addTearDown(() => tmp.deleteSync(recursive: true));
        final logFile = File(p.join(tmp.path, 'build.log'))
          ..writeAsStringSync('line one\nline two');

        final ctrl = _BgTaskController();
        addTearDown(ctrl.dispose);
        ctrl.mockOutputs['t-done'] = 'done output line';
        ctrl.setActiveChatState(
          cascadeId: 'c1',
          steps: const [],
          runningTasks: [
            BackgroundTaskItem(
              id: 't-run',
              label: 'Run build',
              command: 'flutter build',
              logUri: logFile.uri.toString(),
              isRunning: false,
            ),
          ],
          accumulatedTasks: const [
            BackgroundTaskItem(
              id: 't-done',
              label: 'Verify clippy',
              command: 'cargo clippy',
              isRunning: false,
            ),
          ],
        );

        tester.view.physicalSize = const Size(900, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrap(
            InspectorBackgroundTasksTab(
              controller: ctrl,
              focusedTaskId: 't-run',
            ),
          ),
        );
        await pumpWidgetUntil(
          tester,
          () => find.text('line one').evaluate().isNotEmpty,
        );

        expect(find.text('Background Task Output'), findsOneWidget);
        expect(find.text('flutter build'), findsOneWidget);
        expect(find.text('line one'), findsOneWidget);
        expect(find.text('line two'), findsOneWidget);
        // Task list stays collapsed by default (matching Antigravity 2.0) and
        // toggles open/closed via the Toggle sidebar button.
        expect(find.text('Background Tasks'), findsNothing);
        await tester.tap(find.byTooltip('Toggle sidebar'));
        await tester.pumpAndSettle();

        expect(find.text('Background Tasks'), findsOneWidget);
        expect(find.text('Run build'), findsOneWidget);
        expect(find.text('Verify clippy'), findsOneWidget);

        await tester.tap(find.text('Verify clippy'));
        await tester.pumpAndSettle();

        expect(find.text('cargo clippy'), findsOneWidget);
        expect(find.text('done output line'), findsOneWidget);
        // Wide layout keeps split sidebar open until toggled shut.
        expect(find.text('Background Tasks'), findsOneWidget);
        await tester.tap(find.byTooltip('Toggle sidebar'));
        await tester.pumpAndSettle();
        expect(find.text('Background Tasks'), findsNothing);
      },
    );

    test('fromStep prefers runCommand commandLine over cwd subtitle', () {
      final step = ChatStep.fromJson(3, {
        'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'runCommand': {
          'commandLine': 'flutter analyze --no-pub',
          'cwd': r'D:\Media\Music\Linkin Park',
          'toolSummary': 'Run analyze',
          'exitCode': 0,
        },
      });
      final task = BackgroundTaskItem.fromStep(step);
      expect(task.displayTitle, 'Run analyze');
      expect(task.displayCommand, 'flutter analyze --no-pub');
    });

    test('resolveSelectedBackgroundTask prefers running task consistently', () {
      const doneA = BackgroundTaskItem(
        id: 't-done',
        label: 'Finished task A',
        command: 'echo a',
        isRunning: false,
      );
      const runB = BackgroundTaskItem(
        id: 't-run',
        label: 'Running task B',
        command: 'echo b',
        isRunning: true,
      );
      expect(
        resolveSelectedBackgroundTask(const [doneA, runB], null)?.id,
        't-run',
      );
      expect(
        resolveSelectedBackgroundTask(const [doneA, runB], 't-done')?.id,
        't-done',
      );
    });

    testWidgets(
      'Overview Background Tasks item tap opens side panel instead of AlertDialog',
      (tester) async {
        final ctrl = _BgTaskController();
        addTearDown(ctrl.dispose);
        ctrl.setActiveChatState(
          cascadeId: 'c1',
          steps: const [],
          accumulatedTasks: const [
            BackgroundTaskItem(
              id: 't-ov',
              label: 'Build Arch package',
              command: 'makepkg -s',
              isRunning: false,
            ),
          ],
        );

        String? openedTaskId;
        await tester.pumpWidget(
          _wrap(
            OverviewFloatingOverlay(
              controller: ctrl,
              onOpenTab: (_) {},
              onClose: () {},
              onOpenBackgroundTask: (id) => openedTaskId = id,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Background Tasks'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Build Arch package'));
        await tester.pumpAndSettle();

        expect(openedTaskId, 't-ov');
        expect(find.byType(AlertDialog), findsNothing);
      },
    );

    testWidgets(
      'InspectorBackgroundTasksTab renders ANSI colors and stops running task',
      (tester) async {
        final ctrl = _BgTaskController();
        addTearDown(ctrl.dispose);
        ctrl.mockOutputs['t-ansi'] = '\x1b[32mPASS\x1b[0m all checks\nline 2';
        ctrl.setActiveChatState(
          cascadeId: 'c1',
          steps: const [],
          runningTasks: const [
            BackgroundTaskItem(
              id: 't-ansi',
              label: 'Run ANSI job',
              command: 'pytest --color=yes',
              stepIndex: 4,
              isRunning: true,
            ),
          ],
        );

        tester.view.physicalSize = const Size(900, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrap(
            InspectorBackgroundTasksTab(
              controller: ctrl,
              focusedTaskId: 't-ansi',
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        expect(find.textContaining('PASS all checks'), findsOneWidget);
        expect(find.textContaining('\x1b['), findsNothing);
        expect(find.byTooltip('Stop task'), findsOneWidget);

        await tester.tap(find.byTooltip('Stop task'));
        await tester.pump();
        expect(ctrl.stoppedTaskIds, ['t-ansi']);

        // Unmount before timer repeats so test finishes cleanly.
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'InspectorPanel header and body stay synchronized when auto-selected running task completes',
      (tester) async {
        final ctrl = _BgTaskController();
        addTearDown(ctrl.dispose);
        ctrl.mockOutputs['t-a'] = 'output A';
        ctrl.mockOutputs['t-b'] = 'output B';
        ctrl.mockOutputs['t-c'] = 'output C';

        ctrl.setActiveChatState(
          cascadeId: 'c-sync',
          steps: const [],
          accumulatedTasks: const [
            BackgroundTaskItem(
              id: 't-a',
              label: 'Task Alpha',
              command: 'echo alpha',
              isRunning: false,
            ),
          ],
          runningTasks: const [
            BackgroundTaskItem(
              id: 't-b',
              label: 'Task Beta',
              command: 'echo beta',
              isRunning: true,
            ),
            BackgroundTaskItem(
              id: 't-c',
              label: 'Task Gamma',
              command: 'echo gamma',
              isRunning: true,
            ),
          ],
        );

        tester.view.physicalSize = const Size(960, 720);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrap(
            InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.backgroundTasks,
              onTabChanged: (_) {},
              onClose: () {},
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        // Auto-selection picks first running task (B) in BOTH header and body.
        expect(find.text('Task Beta'), findsOneWidget);
        expect(find.text('echo beta'), findsOneWidget);
        expect(find.text('output B'), findsOneWidget);

        // Task B finishes while Task C is still running -> BOTH header and body
        // must advance synchronously to Task C.
        ctrl.setActiveChatState(
          cascadeId: 'c-sync',
          steps: const [],
          accumulatedTasks: const [
            BackgroundTaskItem(
              id: 't-a',
              label: 'Task Alpha',
              command: 'echo alpha',
              isRunning: false,
            ),
            BackgroundTaskItem(
              id: 't-b',
              label: 'Task Beta',
              command: 'echo beta',
              isRunning: false,
            ),
          ],
          runningTasks: const [
            BackgroundTaskItem(
              id: 't-c',
              label: 'Task Gamma',
              command: 'echo gamma',
              isRunning: true,
            ),
          ],
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        expect(find.text('Task Gamma'), findsOneWidget);
        expect(find.text('echo gamma'), findsOneWidget);
        expect(find.text('output C'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}
