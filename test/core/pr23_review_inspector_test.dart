import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector/background_tasks.dart';
import 'package:agy_client/ui/pages/inspector/files.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _InspectorReviewTestController extends HermeticTestController {
  _InspectorReviewTestController({
    AgyCoreBackend? backend,
    this.rpcHandler,
  }) : super(
         backend:
             backend ??
             FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
       );

  Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )?
  rpcHandler;

  Future<String> Function(BackgroundTaskItem task)? outputHandler;

  final List<({String method, Map<String, dynamic> body})> rpcCalls = [];
  List<WorkspaceEntry> _dirEntriesOverride = const [];

  @override
  List<WorkspaceEntry> get dirEntries => _dirEntriesOverride;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    final copy = Map<String, dynamic>.from(body);
    rpcCalls.add((method: method, body: copy));
    if (rpcHandler != null) {
      return rpcHandler!(method, copy);
    }
    return const {};
  }

  @override
  Future<String> readBackgroundTaskOutput(BackgroundTaskItem task) {
    if (outputHandler != null) {
      return outputHandler!(task);
    }
    return super.readBackgroundTaskOutput(task);
  }

  Future<void> addAndSelectRemote(String remoteMultiHop) async {
    await remoteController.saveRemote(
      RemoteHostDescriptor(remoteMultiHop: remoteMultiHop, name: 'Remote Dev'),
    );
    await selectRemoteHost(remoteMultiHop);
  }

  void setActiveChat({
    required String cascadeId,
    List<BackgroundTaskItem> runningTasks = const [],
    List<BackgroundTaskItem> accumulatedTasks = const [],
    bool hasLiveBgUpdate = true,
  }) {
    conversationState.activeCascadeId = cascadeId;
    conversationState.activeBackgroundTasksRaw = runningTasks;
    conversationState.activeAccumulatedBackgroundTasks = accumulatedTasks;
    conversationState.activeHasLiveBackgroundTasksUpdate = hasLiveBgUpdate;
    notifyListeners();
  }

  void setDiffs(List<FileDiffItem> diffs, {String? cascadeId}) {
    if (cascadeId != null) {
      conversationState.activeCascadeId = cascadeId;
    }
    conversationState.activeDiffs = diffs;
    notifyListeners();
  }

  void setWorkspace({
    required String rootUri,
    required List<WorkspaceEntry> rootEntries,
    String? openedFileUri,
    String openedFileContent = '',
    bool bumpGeneration = false,
  }) {
    if (bumpGeneration) {
      workspaceController.workspaceGeneration++;
    }
    updateClientSettings(settings.copyWith(activeWorkspaceUri: rootUri));
    workspaceController.currentDirUri = rootUri;
    _dirEntriesOverride = rootEntries;
    workspaceController.openedFileUri = openedFileUri;
    workspaceController.openedFileContent = openedFileContent;
    workspaceController.openedFileKind = openedFileUri == null
        ? FilePreviewKind.text
        : AgyController.classifyFilePreviewKind(fileUriToPath(openedFileUri));
    notifyListeners();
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

Widget _wrap(Widget child, {double width = 720, double height = 600}) =>
    MaterialApp(
      theme: buildAgyTheme(
        seedColor: const Color(0xFF1A73E8),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: SizedBox(width: width, height: height, child: child),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PR #23 review — Background tasks & Inspector', () {
    test(
      'Item 20: applySparseIndexedSlots preserves indices across 2 -> 0 -> 1 updates and shrinks',
      () {
        BackgroundTaskItem parseItem(dynamic raw) =>
            BackgroundTaskItem.fromRunningProto(raw as Map<String, dynamic>);

        Map<String, dynamic> taskJson(String id, int step) => {
          'taskSnapshot': {
            'taskId': id,
            'stepIndex': step,
            'toolSummary': 'Task $id',
          },
          'status': 'RUNNING',
        };

        var slots = const <BackgroundTaskItem?>[];
        slots = applySparseIndexedSlots<BackgroundTaskItem>(
          current: slots,
          incoming: [taskJson('C', 3)],
          indices: [2],
          totalLength: 3,
          parse: parseItem,
        );
        expect(slots.length, 3);
        expect(slots[0], isNull);
        expect(slots[1], isNull);
        expect(slots[2]?.id, 'C');

        slots = applySparseIndexedSlots<BackgroundTaskItem>(
          current: slots,
          incoming: [taskJson('A', 1)],
          indices: [0],
          totalLength: 3,
          parse: parseItem,
        );
        expect(slots[0]?.id, 'A');
        expect(slots[1], isNull);
        expect(slots[2]?.id, 'C');

        slots = applySparseIndexedSlots<BackgroundTaskItem>(
          current: slots,
          incoming: [taskJson('B', 2)],
          indices: [1],
          totalLength: 3,
          parse: parseItem,
        );
        expect([for (final item in slots) item?.id], ['A', 'B', 'C']);

        // Shrinking totalLength removes trailing slots cleanly.
        slots = applySparseIndexedSlots<BackgroundTaskItem>(
          current: slots,
          incoming: [taskJson('A2', 1)],
          indices: [0],
          totalLength: 2,
          parse: parseItem,
        );
        expect([for (final item in slots) item?.id], ['A2', 'B']);
      },
    );

    test(
      'Item 21: SSH remote background log uses ReadFile + Base64 decode without reading local file, and local reads async tail',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'agy_bg_log_test_',
        );
        addTearDown(() => tempDir.delete(recursive: true));
        final sharedFile = File(p.join(tempDir.path, 'task.log'));
        await sharedFile.writeAsString('LOCAL_ONLY_CONTENT');

        final uri = Uri.file(sharedFile.path).toString();
        final task = BackgroundTaskItem(
          id: 'task-1',
          label: 'Build',
          isRunning: true,
          logUri: uri,
        );

        final ctrl = _InspectorReviewTestController(
          rpcHandler: (method, body) async {
            if (method == 'ReadFile') {
              return {'content': base64.encode(utf8.encode('Удалённо'))};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        // Save and select an SSH remote host so activeRemoteId != null.
        await ctrl.addAndSelectRemote('dev@dev.example.com');
        ctrl.rpcCalls.clear();

        // With active SSH remote, must ignore local file and decode Base64 content.
        final remoteOut = await ctrl.readBackgroundTaskOutput(task);
        expect(remoteOut, 'Удалённо');
        expect(ctrl.rpcCalls.map((c) => c.method), ['ReadFile']);

        // Plain `text` field stays as plain text (not Base64-decoded).
        ctrl.rpcCalls.clear();
        ctrl.rpcHandler = (method, body) async => {'text': 'plain text log'};
        expect(await ctrl.readBackgroundTaskOutput(task), 'plain text log');

        // Remote Base64 payload larger than 512 KiB is capped to trailing 512 KiB.
        final hugeBytes = Uint8List(600 * 1024);
        for (var i = 0; i < hugeBytes.length; i++) {
          hugeBytes[i] = 65; // 'A'
        }
        final tailMarker = utf8.encode('TAIL_END');
        hugeBytes.setRange(
          hugeBytes.length - tailMarker.length,
          hugeBytes.length,
          tailMarker,
        );
        ctrl.rpcHandler = (method, body) async => {
          'content': base64.encode(hugeBytes),
        };
        final capped = await ctrl.readBackgroundTaskOutput(task);
        expect(utf8.encode(capped).length, 512 * 1024);
        expect(capped.endsWith('TAIL_END'), isTrue);

        // Switch back to local mode -> reads local file asynchronously without calling ReadFile.
        await ctrl.selectRemoteHost(null);
        ctrl.rpcCalls.clear();
        final localOut = await ctrl.readBackgroundTaskOutput(task);
        expect(localOut, 'LOCAL_ONLY_CONTENT');
        expect(ctrl.rpcCalls, isEmpty);
      },
    );

    testWidgets(
      'Item 22: slow log read is not starved, DONE fetches final tail, and chat switch drops stale response with same task id',
      (tester) async {
        final completers = <Completer<String>>[];
        final startedForChat = <String?>[];
        final ctrl = _InspectorReviewTestController();
        addTearDown(ctrl.dispose);

        ctrl.outputHandler = (task) {
          startedForChat.add(ctrl.activeCascadeId);
          final c = Completer<String>();
          completers.add(c);
          return c.future;
        };

        const runningTask = BackgroundTaskItem(
          id: 'step-1',
          label: 'Run tests',
          command: 'flutter test',
          isRunning: true,
          stepIndex: 1,
        );
        ctrl.setActiveChat(cascadeId: 'chat-A', runningTasks: [runningTask]);

        await tester.pumpWidget(
          _wrap(InspectorBackgroundTasksTab(controller: ctrl)),
        );
        expect(completers.length, 1);

        // Timer ticks at 1s while first read is still in flight: must NOT start overlapping reads.
        await tester.pump(const Duration(milliseconds: 1100));
        expect(completers.length, 1);

        // Complete the 1.5s read -> output must actually be displayed!
        completers[0].complete('first chunk');
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.textContaining('first chunk'), findsOneWidget);

        // Next poll starts read #2, and while it is in flight task transitions to DONE.
        await tester.pump(const Duration(seconds: 1));
        expect(completers.length, 2);
        const doneTask = BackgroundTaskItem(
          id: 'step-1',
          label: 'Run tests',
          command: 'flutter test',
          isRunning: false,
          stepIndex: 1,
        );
        ctrl.setActiveChat(cascadeId: 'chat-A', runningTasks: [doneTask]);
        await tester.pump();

        // Completing read #2 must automatically trigger a final tail read (#3).
        completers[1].complete('almost done');
        await tester.pump();
        await tester.pump();
        expect(completers.length, 3);
        completers[2].complete('almost done\nFINAL_TAIL_LINE');
        await tester.pump();
        await tester.pump();
        expect(find.textContaining('FINAL_TAIL_LINE'), findsOneWidget);

        // Start a new running read in chat-A, then switch to chat-B with same task id 'step-1'.
        ctrl.setActiveChat(cascadeId: 'chat-A', runningTasks: [runningTask]);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        final chatAReadIdx = completers.length - 1;
        expect(startedForChat[chatAReadIdx], 'chat-A');

        ctrl.setActiveChat(cascadeId: 'chat-B', runningTasks: [runningTask]);
        await tester.pump();
        final chatBReadIdx = completers.length - 1;
        expect(startedForChat[chatBReadIdx], 'chat-B');
        // Output cleared immediately on conversation switch.
        expect(find.textContaining('FINAL_TAIL_LINE'), findsNothing);

        // Late response from chat-A must be ignored in chat-B.
        completers[chatAReadIdx].complete('STALE_FROM_CHAT_A');
        await tester.pump();
        expect(find.textContaining('STALE_FROM_CHAT_A'), findsNothing);

        // Response from chat-B is shown.
        completers[chatBReadIdx].complete('FRESH_FROM_CHAT_B');
        await tester.pump();
        await tester.pump();
        expect(find.textContaining('FRESH_FROM_CHAT_B'), findsOneWidget);
      },
    );

    testWidgets(
      'Item 23: Review recomputes collapsed large file stats and invalidates stale totals',
      (tester) async {
        final ctrl = _InspectorReviewTestController();
        addTearDown(ctrl.dispose);

        final pendingStats = Completer<ComputedDiff>();
        ctrl.setDiffs(const [
          FileDiffItem(
            uri: 'file:///workspace/big.dart',
            originalContent: 'line0\n',
            modifiedContent: 'line0\nline1\n',
          ),
        ], cascadeId: 'chat-review');

        await tester.pumpWidget(
          _wrap(
            InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.diffs,
              onTabChanged: (_) {},
              onClose: () {},
              debugComputeReviewDiff: (_, _) => pendingStats.future,
            ),
            width: 560,
          ),
        );
        await tester.pump();
        expect(find.text('+1'), findsWidgets);

        // Collapse all files so big.dart is collapsed.
        await tester.tap(find.byTooltip('Collapse all files'));
        await tester.pump();

        // Replace content with 1200 new lines (> 4096 bytes async threshold).
        final bigModified = List.generate(
          1200,
          (i) => 'final v$i = $i;',
        ).join('\n');
        ctrl.setDiffs([
          FileDiffItem(
            uri: 'file:///workspace/big.dart',
            originalContent: 'line0\n',
            modifiedContent: bigModified,
          ),
        ]);
        await tester.pump();

        // Stale '+1' with partial=false must be invalidated; partial marker '≥' shown while computing.
        expect(find.text('+1'), findsNothing);
        expect(find.text('≥+0'), findsOneWidget);

        // Complete async stats job -> Review toolbar updates to exact '+1200' without '≥'.
        pendingStats.complete(
          const ComputedDiff(rawRows: [], addedCount: 1200, removedCount: 1),
        );
        await tester.pumpAndSettle();
        expect(find.text('+1200'), findsOneWidget);
        expect(find.text('-1'), findsOneWidget);
        expect(find.textContaining('≥'), findsNothing);
      },
    );

    testWidgets(
      'Item 24: per-directory watch tracks expanded subdirectories, drops watches on workspace switch, and queues FS events during in-flight ReadDir',
      (tester) async {
        final prevForce = debugForcePerDirectoryFileWatch;
        debugForcePerDirectoryFileWatch = true;
        addTearDown(() => debugForcePerDirectoryFileWatch = prevForce);

        final tempRoot = Directory.systemTemp.createTempSync(
          'agy_tree_watch_test_',
        );
        final srcDir = Directory(p.join(tempRoot.path, 'src'))..createSync();
        final otherRoot = Directory.systemTemp.createTempSync(
          'agy_tree_watch_other_',
        );
        addTearDown(() {
          if (tempRoot.existsSync()) {
            try {
              tempRoot.deleteSync(recursive: true);
            } catch (_) {}
          }
          if (otherRoot.existsSync()) {
            try {
              otherRoot.deleteSync(recursive: true);
            } catch (_) {}
          }
        });

        final rootUri = Uri.directory(tempRoot.path).toString();
        final srcUri = Uri.directory(srcDir.path).toString();
        final otherUri = Uri.directory(otherRoot.path).toString();

        var srcReadCount = 0;
        Completer<Map<String, dynamic>>? pendingSrcRead;

        final ctrl = _InspectorReviewTestController(
          rpcHandler: (method, body) async {
            if (method == 'ReadDir' && body['uri'] == srcUri) {
              srcReadCount++;
              if (pendingSrcRead != null) {
                final c = pendingSrcRead!;
                pendingSrcRead = null;
                return c.future;
              }
              return {
                'entries': [
                  {
                    'uri': Uri.file(p.join(srcDir.path, 'app_after_event.dart')).toString(),
                    'name': 'app_after_event.dart',
                    'isDirectory': false,
                  },
                ],
              };
            }
            return const {'entries': <Map<String, dynamic>>[]};
          },
        );
        addTearDown(ctrl.dispose);
        await tester.runAsync(ctrl.initialize);

        ctrl.setWorkspace(
          rootUri: rootUri,
          rootEntries: [
            WorkspaceEntry(uri: srcUri, name: 'src', isDirectory: true),
          ],
        );

        await tester.pumpWidget(
          _wrap(
            InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.files,
              onTabChanged: (_) {},
              onClose: () {},
            ),
            width: 720,
          ),
        );
        await pumpWidgetUntil(
          tester,
          () => debugWorkspaceTreeWatchCount(ctrl) == 1,
        );
        // Root directory watch active.
        expect(debugWorkspaceTreeWatchCount(ctrl), 1);

        // Expand `src/` while holding its ReadDir in flight.
        final firstRead = Completer<Map<String, dynamic>>();
        pendingSrcRead = firstRead;
        await tester.tap(find.text('src'));
        await pumpWidgetUntil(
          tester,
          () => debugWorkspaceTreeWatchCount(ctrl) == 2 &&
              srcReadCount >= 1 &&
              find.text('Loading…').evaluate().isNotEmpty,
        );
        expect(srcReadCount, 1);
        // Per-directory watch now watches both root and expanded `src/`.
        expect(debugWorkspaceTreeWatchCount(ctrl), 2);

        // Dispatch a directory change inside `src/` WHILE `src/` is still loading!
        debugDispatchWorkspaceDirChanged(
          ctrl,
          srcDir.path,
          flushImmediately: true,
        );
        await tester.pump();
        // Still only the in-flight read; event is preserved, not dropped.
        expect(srcReadCount, 1);

        // Finish the in-flight ReadDir -> queued event must trigger a follow-up ReadDir for `src/`.
        firstRead.complete({
          'entries': [
            {
              'uri': Uri.file(p.join(srcDir.path, 'app.dart')).toString(),
              'name': 'app.dart',
              'isDirectory': false,
            },
          ],
        });
        await tester.pump();
        await pumpWidgetUntil(
          tester,
          () => srcReadCount >= 2 &&
              find.text('app_after_event.dart').evaluate().isNotEmpty,
        );
        expect(srcReadCount, 2);
        expect(find.text('app_after_event.dart'), findsOneWidget);

        // Switch project -> old watches are removed cleanly and only the new root is watched.
        ctrl.setWorkspace(
          rootUri: otherUri,
          rootEntries: const [],
          bumpGeneration: true,
        );
        await tester.pump();
        await pumpWidgetUntil(
          tester,
          () => debugWorkspaceTreeWatchCount(ctrl) == 1,
        );
        expect(debugWorkspaceTreeWatchCount(ctrl), 1);
      },
    );

    testWidgets(
      'Issue 33: reopening an unwatched collapsed directory refreshes its cached children',
      (tester) async {
        final prevForce = debugForcePerDirectoryFileWatch;
        debugForcePerDirectoryFileWatch = true;
        addTearDown(() => debugForcePerDirectoryFileWatch = prevForce);

        final root = Directory.systemTemp.createTempSync('agy_tree_reopen_');
        addTearDown(() => deleteTempDirWithRetry(root));
        final src = Directory(p.join(root.path, 'src'))..createSync();
        final rootUri = Uri.directory(root.path).toString();
        final srcUri = Uri.directory(src.path).toString();
        var reads = 0;
        final ctrl = _InspectorReviewTestController(
          rpcHandler: (method, body) async {
            if (method == 'ReadDir' && body['uri'] == srcUri) {
              reads++;
              return {
                'entries': [
                  for (final entity in src.listSync())
                    {
                      'uri': entity.uri.toString(),
                      'name': p.basename(entity.path),
                      'isDirectory': entity is Directory,
                    },
                ],
              };
            }
            return const {'entries': <Map<String, dynamic>>[]};
          },
        );
        addTearDown(ctrl.dispose);
        await tester.runAsync(ctrl.initialize);
        ctrl.setWorkspace(
          rootUri: rootUri,
          rootEntries: [
            WorkspaceEntry(uri: srcUri, name: 'src', isDirectory: true),
          ],
        );
        await tester.pumpWidget(
          _wrap(
            InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.files,
              onTabChanged: (_) {},
              onClose: () {},
            ),
          ),
        );
        await pumpWidgetUntil(
          tester,
          () => debugWorkspaceTreeWatchCount(ctrl) == 1,
        );
        await tester.tap(find.text('src'));
        await tester.pump();
        await pumpWidgetUntil(
          tester,
          () => debugWorkspaceTreeWatchCount(ctrl) == 2 &&
              reads >= 1 &&
              find.text('No files in this folder').evaluate().isNotEmpty,
        );
        expect(reads, 1);
        expect(find.text('new.dart'), findsNothing);

        await tester.tap(find.text('src'));
        await tester.pump();
        expect(debugWorkspaceTreeWatchCount(ctrl), 1);
        File(p.join(src.path, 'new.dart')).writeAsStringSync('void main() {}');
        await tester.tap(find.text('src'));
        await tester.pump();
        await pumpWidgetUntil(
          tester,
          () => debugWorkspaceTreeWatchCount(ctrl) == 2 &&
              reads >= 2 &&
              find.text('new.dart').evaluate().isNotEmpty,
        );
        expect(reads, 2);
        expect(find.text('new.dart'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Item 25: Ctrl+P expands collapsed Workspace before focusing search, and wide editor keeps Hide/Show file sidebar toggle',
      (tester) async {
        final ctrl = _InspectorReviewTestController();
        addTearDown(ctrl.dispose);
        await tester.runAsync(ctrl.initialize);

        ctrl.setWorkspace(
          rootUri: 'file:///workspace',
          rootEntries: const [
            WorkspaceEntry(
              uri: 'file:///workspace/main.dart',
              name: 'main.dart',
              isDirectory: false,
            ),
          ],
          openedFileUri: 'file:///workspace/main.dart',
          openedFileContent: 'void main() {}\n',
        );

        await tester.pumpWidget(
          _wrap(
            InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.files,
              onTabChanged: (_) {},
              onClose: () {},
            ),
            width: 720,
          ),
        );
        await tester.pumpAndSettle();

        // Wide layout with opened file & visible sidebar: Hide file sidebar toggle must be visible.
        expect(find.byTooltip('Hide file sidebar'), findsOneWidget);
        await tester.tap(find.byTooltip('Hide file sidebar'));
        await tester.pumpAndSettle();

        // Sidebar is hidden and toggle flips to Show file sidebar.
        expect(find.byTooltip('Show file sidebar'), findsOneWidget);
        expect(find.byTooltip('Hide file sidebar'), findsNothing);

        // Clicking Show file sidebar brings it back.
        await tester.tap(find.byTooltip('Show file sidebar'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Hide file sidebar'), findsOneWidget);

        // Collapse Workspace section (labelled by root basename 'workspace') so the search field is unmounted.
        await tester.tap(find.text('workspace'));
        await tester.pumpAndSettle();
        expect(find.byType(TextField), findsNothing);

        // Place focus on a focusable control inside CallbackShortcuts and trigger Ctrl+P.
        final insideFilesFocus = Focus.of(
          tester.element(find.byIcon(Symbols.format_list_bulleted_rounded)),
        );
        insideFilesFocus.requestFocus();
        await tester.pump();
        expect(insideFilesFocus.hasFocus, isTrue);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        final searchFieldFinder = find.byType(TextField);
        expect(searchFieldFinder, findsOneWidget);
        final field = tester.widget<TextField>(searchFieldFinder);
        expect(field.focusNode?.hasFocus, isTrue);
      },
    );
  });
}
