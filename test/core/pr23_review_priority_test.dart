import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _PriorityTestController extends HermeticTestController {
  _PriorityTestController({
    required super.backend,
    super.managedBackendsDir,
    this.rpcHandler,
  });

  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )?
  rpcHandler;

  final List<({String method, Map<String, dynamic> body})> calls = [];

  void setLocalBackends(
    String version,
    List<InstalledBackendVersion> installed,
  ) => backendUpdates.applyLocalBackends(version, installed);

  void setDebugVerify(Future<void> Function(String path)? fn) {
    backendUpdates.debugVerifyInstalledBackend = fn;
  }

  void setDebugDelete(Future<int> Function(Directory root, String ver)? fn) {
    backendUpdates.debugDeleteManagedBackend = fn;
  }

  Future<List<({String name, bool isCurrent})>> Function(String repo)?
  onGitListBranches;
  Future<({bool ok, String output})> Function(String name, String repo)?
  onGitCheckoutBranch;

  @override
  Future<List<({String name, bool isCurrent})>> gitListBranches() {
    final fn = onGitListBranches;
    if (fn != null) return fn(gitService.activeRepoFsPath ?? '');
    return super.gitListBranches();
  }

  @override
  Future<({bool ok, String output})> gitCheckoutBranch(String name) {
    final fn = onGitCheckoutBranch;
    if (fn != null) return fn(name, gitService.activeRepoFsPath ?? '');
    return super.gitCheckoutBranch(name);
  }

  VcsState? _overrideVcsState;

  @override
  VcsState get vcsState => _overrideVcsState ?? super.vcsState;

  void seedVcsBranch(String branch) {
    _overrideVcsState = VcsState(
      currentRef: branch,
    );
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    final copy = Map<String, dynamic>.from(body);
    calls.add((method: method, body: copy));
    if (rpcHandler != null) return rpcHandler!(method, copy);
    return const {};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PR #23 priority fixes (items 1-5)', () {
    test(
      '1. stopBackgroundTask never invokes global CancelCascadeInvocation when stepIndex missing or UNIMPLEMENTED',
      () async {
        var rejectCancelSteps = false;
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _PriorityTestController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {
                'authResult': {'hasValidAuth': true},
              };
            }
            if (method == 'CancelCascadeSteps' && rejectCancelSteps) {
              throw Exception('RPC CancelCascadeSteps: UNIMPLEMENTED');
            }
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'conv-bg': {
                    'summary': 'BG tasks',
                    'status': 'CASCADE_RUN_STATUS_RUNNING',
                  },
                },
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-bg');
        ctrl.calls.clear();

        const taskAWithoutStep = BackgroundTaskItem(
          id: 'task-a',
          label: 'npm run watch',
          command: 'npm run watch',
          stepIndex: -1,
          isRunning: true,
        );
        const taskAWithStep = BackgroundTaskItem(
          id: 'task-a',
          label: 'npm run watch',
          command: 'npm run watch',
          stepIndex: 4,
          isRunning: true,
        );

        // Case 1: task A has no stepIndex -> must refuse without global cancel.
        expect(await ctrl.stopBackgroundTask(taskAWithoutStep), isFalse);
        expect(
          ctrl.calls.where((c) => c.method == 'CancelCascadeInvocation'),
          isEmpty,
        );
        expect(ctrl.lastError, isNotNull);

        // Case 2: backend returns UNIMPLEMENTED for CancelCascadeSteps -> must NOT fall back to global cancel.
        rejectCancelSteps = true;
        ctrl.calls.clear();
        expect(await ctrl.stopBackgroundTask(taskAWithStep), isFalse);
        expect(
          ctrl.calls.where((c) => c.method == 'CancelCascadeSteps'),
          hasLength(1),
        );
        expect(
          ctrl.calls.where((c) => c.method == 'CancelCascadeInvocation'),
          isEmpty,
        );
        expect(ctrl.lastError, contains('Stop all tasks'));

        // Case 3: explicit stopAllBackgroundTasks sends CancelCascadeInvocation(killBackgroundTasks: true).
        ctrl.calls.clear();
        expect(await ctrl.stopAllBackgroundTasks(), isTrue);
        final globalCall = ctrl.calls.firstWhere(
          (c) => c.method == 'CancelCascadeInvocation',
        );
        expect(globalCall.body['cascadeId'], 'conv-bg');
        expect(globalCall.body['killBackgroundTasks'], isTrue);
      },
    );

    testWidgets(
      '2. DraftBranchPicker hides for Cloud B and drops stale branch list/checkout when switching local projects',
      (tester) async {
        final tmp = Directory.systemTemp.createTempSync('agy-branch-scope-');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        final repoA = Directory(p.join(tmp.path, 'repo_a'))..createSync();
        final repoB = Directory(p.join(tmp.path, 'repo_b'))..createSync();
        final uriA = Uri.file(repoA.path).toString();
        final uriB = Uri.file(repoB.path).toString();

        final gitCalls = <(List<String>, String)>[];
        final listACompleter =
            Completer<List<({String name, bool isCurrent})>>();

        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
          initialSettings: ClientSettings(
            autoStartServer: false,
            activeWorkspaceUri: uriA,
          ),
        );
        final ctrl = _PriorityTestController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {
                'authResult': {'hasValidAuth': true},
              };
            }
            if (method == 'GetWorkspaceInfos') {
              return {
                'workspaceInfos': [
                  {'workspaceUri': uriA},
                  {'workspaceUri': uriB},
                ],
              };
            }
            if (method == 'ListProjects') {
              return {
                'projects': [
                  {
                    'projectId': 'proj-local-a',
                    'name': 'Local A',
                    'workspaceUris': [uriA],
                    'isRemote': false,
                  },
                  {
                    'projectId': 'proj-local-b',
                    'name': 'Local B',
                    'workspaceUris': [uriB],
                    'isRemote': false,
                  },
                  {
                    'projectId': 'proj-cloud-b',
                    'name': 'Cloud B',
                    'isRemote': true,
                  },
                ],
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        ctrl.onGitListBranches = (repo) {
          gitCalls.add((['branch'], repo));
          if (p.equals(repo, repoA.path)) {
            return listACompleter.future;
          }
          return Future.value(const [
            (name: 'main', isCurrent: true),
            (name: 'b-feature', isCurrent: false),
          ]);
        };
        ctrl.onGitCheckoutBranch = (name, repo) async {
          gitCalls.add((['switch', name], repo));
          return (ok: true, output: '');
        };
        ctrl.seedVcsBranch('main');
        ctrl.setDraftProject(
          ProjectItem(
            id: 'proj-local-a',
            name: 'Local A',
            workspaceUris: [uriA],
            isCloud: false,
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildAgyTheme(
              seedColor: Colors.blue,
              brightness: Brightness.dark,
            ),
            home: Scaffold(
              body: ChatComposer(
                controller: ctrl,
                isEmptyDraft: true,
                onOpenPlugins: () {},
                onSend: (_, _) async {},
              ),
            ),
          ),
        );
        await tester.pump();

        // Visible for matching local project A.
        expect(find.byType(DraftBranchPicker), findsOneWidget);

        // Start loading branches on A (delayed), then switch to Cloud B.
        await tester.tap(find.byType(DraftBranchPicker));
        await tester.pump();

        ctrl.setDraftProject(
          const ProjectItem(
            id: 'proj-cloud-b',
            name: 'Cloud B',
            isCloud: true,
          ),
        );
        await tester.pump();

        // Cloud B must NOT show local DraftBranchPicker.
        expect(find.byType(DraftBranchPicker), findsNothing);

        // Direct checkout expecting repoB while active is repoA is rejected.
        gitCalls.clear();
        final mismatched = await ctrl.gitCheckoutBranchForRepo(
          'feat-x',
          repoB.path,
        );
        expect(mismatched.ok, isFalse);
        expect(
          gitCalls.where((c) => c.$1.contains('switch')),
          isEmpty,
        );

        // Switch to Local B before A's delayed branch list resolves.
        ctrl.updateClientSettings(
          ctrl.settings.copyWith(activeWorkspaceUri: uriB),
        );
        ctrl.setDraftProject(
          ProjectItem(
            id: 'proj-local-b',
            name: 'Local B',
            workspaceUris: [uriB],
            isCloud: false,
          ),
        );
        await tester.pump();
        expect(find.byType(DraftBranchPicker), findsOneWidget);

        // Complete A's late response with a branch that only existed on A.
        listACompleter.complete(const [
          (name: 'main', isCurrent: true),
          (name: 'only-on-a', isCurrent: false),
        ]);
        await tester.pumpAndSettle();
        expect(find.text('only-on-a'), findsNothing);
      },
    );

    test(
      '3. backend switch blocks deletion before first await, releases on failure, and blocks reverse order',
      () async {
        final root = Directory.systemTemp.createTempSync('agy-switch-del-race-');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final bin240 = File(managedBackendBinaryPath(root, '2.40.0')!)
          ..createSync(recursive: true)
          ..writeAsBytesSync(List<int>.filled(2048, 0x22));
        File(p.join(bin240.parent.path, 'version.txt')).writeAsStringSync('2.40.0');
        final bin242 = File(managedBackendBinaryPath(root, '2.42.0')!)
          ..createSync(recursive: true)
          ..writeAsBytesSync(List<int>.filled(2048, 0x33));
        File(p.join(bin242.parent.path, 'version.txt')).writeAsStringSync('2.42.0');

        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'stopped',
          initialSettings: ClientSettings(
            autoStartServer: false,
            languageServerPath: bin242.path,
            managedBackendsDir: root.path,
          ),
        );
        final ctrl = _PriorityTestController(
          backend: backend,
          managedBackendsDir: root.path,
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        ctrl.setLocalBackends(
          '2.42.0',
          scanInstalledBackends(
            activeBinaryPath: bin242.path,
            managedRootOverride: root,
          ),
        );

        // 3a: Delayed verification during switch 2.42.0 -> 2.40.0 blocks single delete and bulk cleanup.
        final verifyCompleter = Completer<void>();
        ctrl.setDebugVerify((_) => verifyCompleter.future);

        final switchFuture = ctrl.switchBackendBinary(bin240.path);
        // Immediately (before await resolves) 2.40.0 must be non-deletable.
        final item240 = ctrl.backendUpdateStatus.installedBackends.firstWhere(
          (b) => b.version == '2.40.0',
        );
        expect(ctrl.canDeleteBackendVersion(item240), isFalse);
        expect(await ctrl.deleteManagedBackendVersion('2.40.0'), isFalse);
        expect(await ctrl.deleteUnusedManagedBackends(), 0);
        expect(bin240.existsSync(), isTrue);

        // Verification failure must release the lock in finally.
        verifyCompleter.completeError(Exception('bad sig'));
        await switchFuture;
        expect(ctrl.canDeleteBackendVersion(item240), isTrue);

        // 3b: Reverse order — delayed delete of 2.40.0 blocks switch.
        ctrl.setDebugVerify((_) async {});
        final deleteCompleter = Completer<int>();
        ctrl.setDebugDelete((_, _) => deleteCompleter.future);

        final deleteFuture = ctrl.deleteManagedBackendVersion('2.40.0');
        await ctrl.switchBackendBinary(bin240.path);
        expect(ctrl.settings.languageServerPath, bin242.path);
        expect(ctrl.lastError, contains('deleted'));

        deleteCompleter.complete(2048);
        expect(await deleteFuture, isTrue);
      },
    );

    test(
      '4. late CreateTerminal from conversation A does not steal active terminal or accept input in conversation B',
      () async {
        final createACompleter = Completer<Map<String, dynamic>>();
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _PriorityTestController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {
                'authResult': {'hasValidAuth': true},
              };
            }
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'conv-a': {'summary': 'A', 'projectId': 'proj-a'},
                  'conv-b': {'summary': 'B', 'projectId': 'proj-b'},
                },
              };
            }
            if (method == 'CreateTerminal') {
              return createACompleter.future;
            }
            if (method == 'ListTerminals') {
              if (body['conversationId'] == 'conv-b') {
                return {
                  'terminals': [
                    {'terminalId': 'term-b', 'title': 'Term B'},
                  ],
                };
              }
              return {'terminals': []};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        await ctrl.selectConversation('conv-a');
        final createFuture = ctrl.createTerminal();

        // Switch to conversation B and load B's terminals before A's CreateTerminal returns.
        await ctrl.selectConversation('conv-b');
        await ctrl.refreshTerminals();
        expect(ctrl.activeTerminalId, 'term-b');

        // Late CreateTerminal response for A arrives.
        createACompleter.complete({
          'terminal': {'terminalId': 'term-a', 'title': 'Term A'},
        });
        await createFuture;

        expect(ctrl.activeTerminalId, 'term-b');
        expect(ctrl.terminals.map((t) => t.terminalId), ['term-b']);

        // Also verify sendTerminalInput rejects sending to term-b after switching back to conv-a.
        await ctrl.selectConversation('conv-a');
        ctrl.calls.clear();
        expect(ctrl.canSendTerminalInput('term-b'), isFalse);
        await ctrl.sendTerminalInput('term-b', 'ls\n');
        expect(
          ctrl.calls.where((c) => c.method == 'SendTerminalInput'),
          isEmpty,
        );
      },
    );

    test(
      '5. split pane uses its own orchestrator executor, supports Auto, and never inherits draft executor',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _PriorityTestController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {
                'authResult': {'hasValidAuth': true},
              };
            }
            if (method == 'GetCascadeModelConfigData') {
              return {
                'clientModelConfigs': [
                  {
                    'label': 'Orchestrator (Neon)',
                    'modelId': 'MODEL_ORCHESTRATOR_NEON',
                    'modelOrAlias': {'model': 'MODEL_ORCHESTRATOR_NEON'},
                  },
                  {
                    'label': 'Gemini 4 Neon',
                    'modelId': 'MODEL_NEON',
                    'modelOrAlias': {'model': 'MODEL_NEON'},
                  },
                  {
                    'label': 'Gemini 4 Helium',
                    'modelId': 'MODEL_HELIUM',
                    'modelOrAlias': {'model': 'MODEL_HELIUM'},
                  },
                ],
              };
            }
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'conv-main': {'summary': 'Main'},
                  'conv-split': {'summary': 'Split'},
                },
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.refreshModels();

        final orch = ctrl.models.firstWhere((m) => m.isOrchestrator);
        final neon = ctrl.models.firstWhere((m) => m.id == 'MODEL_NEON');
        final helium = ctrl.models.firstWhere((m) => m.id == 'MODEL_HELIUM');

        // Set a random draft executor first — existing conversations must NEVER inherit it.
        ctrl.selectOrchestratorExecutor(helium);

        await ctrl.selectConversation('conv-main');
        ctrl.selectModel(orch);
        ctrl.selectOrchestratorExecutor(neon);

        await ctrl.openSplitConversation('conv-split');
        ctrl.selectSplitModel(orch);
        // Split pane initially has Auto (null) — must NOT inherit draft's helium or main's neon.
        expect(ctrl.splitOrchestratorExecutor, isNull);

        ctrl.calls.clear();
        await ctrl.sendSplitMessage('Auto executor check');
        final autoSend = ctrl.calls.firstWhere(
          (c) => c.method == 'SendUserCascadeMessage',
        );
        final autoPlanner =
            (autoSend.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
        expect(autoPlanner.containsKey('planExecuteConfig'), isFalse);

        // Now pick Helium in split pane while main pane still has Neon.
        ctrl.selectOrchestratorExecutor(helium, split: true);
        ctrl.calls.clear();
        await ctrl.sendSplitMessage(
          'Helium executor check',
          forceImmediate: true,
        );
        final splitSend = ctrl.calls.firstWhere(
          (c) => c.method == 'SendUserCascadeMessage',
        );
        final splitPlanner =
            (splitSend.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
        expect(splitPlanner['planExecuteConfig'], {
          'executionModel': 'MODEL_HELIUM',
        });
      },
    );
  });
}
