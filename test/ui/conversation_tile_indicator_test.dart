import 'dart:ui' show PointerDeviceKind;

import 'package:agy_client/core/chat/queue.dart';
import 'package:agy_client/core/chat/state.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/shell/sidebar/conversation_tile.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _IndicatorTestController extends HermeticTestController {
  _IndicatorTestController({required super.backend});

  ConversationState get state => conversationState;
  MessageQueue get queue => messageQueue;
}

Widget _wrap(Widget child, {bool disableAnimations = false}) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  builder: (context, inner) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: disableAnimations),
    child: inner!,
  ),
  home: Scaffold(
    body: SizedBox(width: 260, child: child),
  ),
);

SidebarConversationTile _tile(
  HermeticTestController ctrl,
  ConversationSummary item, {
  bool selected = false,
}) => SidebarConversationTile(
  controller: ctrl,
  item: item,
  selected: selected,
  onTap: () {},
  onTogglePin: () {},
  onRename: () {},
  onFork: () {},
  onCopyMarkdown: () {},
  onDelete: (_) {},
);

void main() {
  group('ConversationIndicator priority and state resolution', () {
    test('enforces waitingForUser > generating > backgroundTask > draft > none', () async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      const id = 'conv-priority';
      ctrl.setDraftText(id, 'unsent draft');

      // 1. waitingForUser beats everything (generating + backgroundTask + draft).
      const waitingItem = ConversationSummary(
        cascadeId: id,
        trajectoryId: id,
        title: 'Task',
        status: 'CASCADE_RUN_STATUS_RUNNING',
        notFullyIdle: true,
        waitingStepCount: 1,
        backgroundTaskCount: 2,
        hasRunningSubagents: true,
      );
      expect(ctrl.indicatorFor(waitingItem), ConversationIndicator.waitingForUser);

      // 2. generating beats backgroundTask + draft.
      const generatingItem = ConversationSummary(
        cascadeId: id,
        trajectoryId: id,
        title: 'Task',
        status: 'CASCADE_RUN_STATUS_RUNNING',
        notFullyIdle: true,
        backgroundTaskCount: 2,
      );
      expect(ctrl.indicatorFor(generatingItem), ConversationIndicator.generating);

      // 3. backgroundTask beats draft when agent is idle (not generating).
      const bgTaskItem = ConversationSummary(
        cascadeId: id,
        trajectoryId: id,
        title: 'Task',
        status: 'CASCADE_RUN_STATUS_IDLE',
        notFullyIdle: true,
        backgroundTaskCount: 1,
      );
      expect(ctrl.indicatorFor(bgTaskItem), ConversationIndicator.backgroundTask);
      // Filter compatibility: background task conversation is still considered active.
      expect(bgTaskItem.isRunning, isTrue);

      // 4. draft when idle with no background tasks.
      const idleItem = ConversationSummary(
        cascadeId: id,
        trajectoryId: id,
        title: 'Task',
        status: 'CASCADE_RUN_STATUS_IDLE',
        notFullyIdle: false,
        backgroundTaskCount: 0,
      );
      expect(ctrl.indicatorFor(idleItem), ConversationIndicator.draft);

      // 5. none after draft is cleared.
      ctrl.clearDraft(id);
      expect(ctrl.indicatorFor(idleItem), ConversationIndicator.none);

      // Attachments alone also count as a draft.
      ctrl.setDraftAttachments(id, const [
        PendingAttachment(
          name: 'shot.png',
          mimeType: 'image/png',
          base64Data: 'AAAA',
        ),
      ]);
      expect(ctrl.indicatorFor(idleItem), ConversationIndicator.draft);
      ctrl.setDraftAttachments(id, const []);
      expect(ctrl.indicatorFor(idleItem), ConversationIndicator.none);

      // Cloud conversation generating resolves properly.
      const cloudGenerating = ConversationSummary(
        cascadeId: 'cloud-1',
        trajectoryId: 'cloud-1',
        title: 'Cloud Task',
        status: 'CASCADE_RUN_STATUS_RUNNING',
        isCloud: true,
      );
      expect(
        ctrl.indicatorFor(cloudGenerating),
        ConversationIndicator.generating,
      );
    });

    test('resets active indicators when server stops', () async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'stopped',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      const runningItem = ConversationSummary(
        cascadeId: 'c1',
        trajectoryId: 'c1',
        title: 'Task',
        status: 'CASCADE_RUN_STATUS_RUNNING',
        notFullyIdle: true,
        waitingStepCount: 1,
        backgroundTaskCount: 1,
      );
      expect(ctrl.indicatorFor(runningItem), ConversationIndicator.none);
    });
  });

  group('SidebarConversationTile indicator widgets', () {
    testWidgets('renders 4-dot spinner for generating and supports reduced motion', (
      tester,
    ) async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      const item = ConversationSummary(
        cascadeId: 'gen-1',
        trajectoryId: 'gen-1',
        title: 'Generating chat',
        status: 'CASCADE_RUN_STATUS_RUNNING',
      );

      await tester.pumpWidget(_wrap(_tile(ctrl, item), disableAnimations: true));
      await tester.pump();

      expect(find.byType(AgyFourDotSpinner), findsOneWidget);
      expect(find.byTooltip('Generating response'), findsOneWidget);
      expect(find.byIcon(Symbols.terminal_rounded), findsNothing);
    });

    testWidgets('renders terminal icon for backgroundTask when idle', (
      tester,
    ) async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      const item = ConversationSummary(
        cascadeId: 'bg-1',
        trajectoryId: 'bg-1',
        title: 'CLI background chat',
        status: 'CASCADE_RUN_STATUS_IDLE',
        notFullyIdle: true,
        backgroundTaskCount: 1,
      );

      await tester.pumpWidget(_wrap(_tile(ctrl, item)));
      await tester.pump();

      expect(find.byIcon(Symbols.terminal_rounded), findsOneWidget);
      expect(find.byTooltip('Background task running'), findsOneWidget);
      expect(find.byType(AgyFourDotSpinner), findsNothing);
    });

    testWidgets('renders pencil icon for draft and updates on edit/clear', (
      tester,
    ) async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final item = ConversationSummary(
        cascadeId: 'draft-1',
        trajectoryId: 'draft-1',
        title: 'Draft chat',
        status: 'CASCADE_RUN_STATUS_IDLE',
        lastModifiedTime: DateTime.now().subtract(const Duration(minutes: 5)),
      );

      var presenceNotifies = 0;
      ctrl.draftPresenceChanges.addListener(() => presenceNotifies++);

      await tester.pumpWidget(_wrap(_tile(ctrl, item)));
      await tester.pump();

      // Idle without draft shows shortAgeLabel.
      expect(find.text('5m'), findsOneWidget);
      expect(find.byIcon(Symbols.drive_file_rename_outline_rounded), findsNothing);

      // Typing draft text shows pencil icon and triggers a single presence notify.
      ctrl.setDraftText('draft-1', 'hello');
      await tester.pump();
      expect(presenceNotifies, 1);
      expect(
        find.byIcon(Symbols.drive_file_rename_outline_rounded),
        findsOneWidget,
      );
      expect(find.byTooltip('Has unsent draft'), findsOneWidget);
      expect(find.text('5m'), findsNothing);

      // Additional typing does not spam presence notifications.
      ctrl.setDraftText('draft-1', 'hello world');
      await tester.pump();
      expect(presenceNotifies, 1);

      // Clearing draft restores shortAgeLabel.
      ctrl.clearDraft('draft-1');
      await tester.pump();
      expect(presenceNotifies, 2);
      expect(find.byIcon(Symbols.drive_file_rename_outline_rounded), findsNothing);
      expect(find.text('5m'), findsOneWidget);
    });

    testWidgets('renders warning indicator for waitingForUser and replaces with hover menu on hover', (
      tester,
    ) async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      const item = ConversationSummary(
        cascadeId: 'wait-1',
        trajectoryId: 'wait-1',
        title: 'Waiting chat',
        status: 'CASCADE_RUN_STATUS_WAITING',
        waitingStepCount: 1,
      );

      await tester.pumpWidget(_wrap(_tile(ctrl, item)));
      await tester.pump();

      expect(find.byTooltip('Waiting for input'), findsOneWidget);
      expect(find.byIcon(Symbols.more_vert_rounded), findsNothing);

      // Hovering replaces the indicator with the more_vert menu button.
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      await gesture.moveTo(tester.getCenter(find.text('Waiting chat')));
      await tester.pump();

      expect(find.byIcon(Symbols.more_vert_rounded), findsOneWidget);
      expect(find.byTooltip('Waiting for input'), findsNothing);
    });

    test(
      'status freshness, explicit RUNNING over stale IDLE+bgTask, and Active filter alignment',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _IndicatorTestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        // 1. Stale streamedSummaries WAITING must NOT override fresh IDLE item.
        ctrl.state.streamedSummaries['c-fresh'] =
            const ConversationSummary(
              cascadeId: 'c-fresh',
              trajectoryId: 'c-fresh',
              title: 'Fresh',
              status: 'CASCADE_RUN_STATUS_WAITING',
              waitingStepCount: 1,
            );
        const freshIdle = ConversationSummary(
          cascadeId: 'c-fresh',
          trajectoryId: 'c-fresh',
          title: 'Fresh',
          status: 'CASCADE_RUN_STATUS_IDLE',
        );
        expect(
          ctrl.indicatorFor(freshIdle),
          ConversationIndicator.none,
        );
        expect(ctrl.isConversationActiveForFilter(freshIdle), isFalse);

        // 2. Stale IDLE + backgroundTaskCount=1 with explicit RUNNING liveRun shows generating (4-dot spinner).
        const staleBg = ConversationSummary(
          cascadeId: 'c-bg-run',
          trajectoryId: 'c-bg-run',
          title: 'BG then running',
          status: 'CASCADE_RUN_STATUS_IDLE',
          backgroundTaskCount: 1,
        );
        ctrl.state.setRunState(
          'c-bg-run',
          (status: 'CASCADE_RUN_STATUS_RUNNING', idle: false),
          inferredFromNotFullyIdle: false,
        );
        expect(
          ctrl.indicatorFor(staleBg),
          ConversationIndicator.generating,
        );
        expect(ctrl.isConversationActiveForFilter(staleBg), isTrue);

        // 3. Same IDLE + backgroundTaskCount=1 with only inferred fullyIdle=false shows backgroundTask (terminal).
        ctrl.state.setRunState(
          'c-bg-run',
          (status: 'CASCADE_RUN_STATUS_RUNNING', idle: false),
          inferredFromNotFullyIdle: true,
        );
        expect(
          ctrl.indicatorFor(staleBg),
          ConversationIndicator.backgroundTask,
        );
        expect(ctrl.isConversationActiveForFilter(staleBg), isTrue);

        // 4. Active filter includes STARTING / PENDING / waiting / bgTask, excludes draft-only.
        const starting = ConversationSummary(
          cascadeId: 'c-start',
          trajectoryId: 'c-start',
          title: 'Starting',
          status: 'CASCADE_RUN_STATUS_STARTING',
        );
        const pendingStatus = ConversationSummary(
          cascadeId: 'c-pend',
          trajectoryId: 'c-pend',
          title: 'Pending',
          status: 'CASCADE_RUN_STATUS_PENDING',
        );
        const draftOnly = ConversationSummary(
          cascadeId: 'c-draft',
          trajectoryId: 'c-draft',
          title: 'Draft only',
          status: 'CASCADE_RUN_STATUS_IDLE',
        );
        ctrl.setDraftText('c-draft', 'unsent text');
        expect(ctrl.isConversationActiveForFilter(starting), isTrue);
        expect(ctrl.isConversationActiveForFilter(pendingStatus), isTrue);
        expect(
          ctrl.indicatorFor(draftOnly),
          ConversationIndicator.draft,
        );
        expect(ctrl.isConversationActiveForFilter(draftOnly), isFalse);
      },
    );

    test(
      'clearing last pendingTurn in split RPC error notifies sidebarChanges',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          supportsEventWakeup: true,
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _IndicatorTestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        await ctrl.openSplitConversation('split-err');
        var sidebarNotifies = 0;
        ctrl.sidebarChanges.addListener(() => sidebarNotifies++);

        // Queue a split message and simulate RPC rejection.
        final q = ctrl.queue.messageQueues['split-err'] =
            ConversationMessageQueue()..ready = false;
        q.pendingTurns.add(
          PendingTurn(
            text: 'hello',
            attachments: const [],
            baselineMatchingUserInputs: 0,
            baselineSummaryStepCount: 0,
            createdAgentStateEpoch: 0,
          ),
        );

        // Delivering matching USER_INPUT without status on agent_state_split must clear pending & notify sidebar.
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state_split',
              'payload': {
                'update': {
                  'conversationId': 'split-err',
                  'mainTrajectoryUpdate': {
                    'stepsUpdate': {
                      'indices': [0],
                      'steps': [
                        {
                          'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                          'status': 'CORTEX_STEP_STATUS_DONE',
                          'userInput': {
                            'items': [
                              {'text': 'hello'},
                            ],
                          },
                        },
                      ],
                    },
                  },
                },
              },
            },
          ),
        );
        await pumpUntil(() => q.pendingTurns.isEmpty);
        expect(sidebarNotifies, greaterThan(0));
      },
    );
  });
}
