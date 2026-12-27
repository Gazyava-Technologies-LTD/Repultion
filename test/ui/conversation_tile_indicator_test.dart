import 'dart:ui' show PointerDeviceKind;

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/shell/sidebar/conversation_tile.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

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
      expect(find.byIcon(Icons.terminal_rounded), findsNothing);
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

      expect(find.byIcon(Icons.terminal_rounded), findsOneWidget);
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
      expect(find.byIcon(Icons.drive_file_rename_outline_outlined), findsNothing);

      // Typing draft text shows pencil icon and triggers a single presence notify.
      ctrl.setDraftText('draft-1', 'hello');
      await tester.pump();
      expect(presenceNotifies, 1);
      expect(
        find.byIcon(Icons.drive_file_rename_outline_outlined),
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
      expect(find.byIcon(Icons.drive_file_rename_outline_outlined), findsNothing);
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
      expect(find.byIcon(Icons.more_vert_rounded), findsNothing);

      // Hovering replaces the indicator with the more_vert menu button.
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      await gesture.moveTo(tester.getCenter(find.text('Waiting chat')));
      await tester.pump();

      expect(find.byIcon(Icons.more_vert_rounded), findsOneWidget);
      expect(find.byTooltip('Waiting for input'), findsNothing);
    });
  });
}
