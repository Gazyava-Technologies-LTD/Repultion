import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/agy_ffi.dart' show kLanguageServerService;
import 'package:agy_client/core/cluster/history.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/git_process.dart';
import 'package:agy_client/ui/widgets/account_harness_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _repo = '/cluster-repo';
const _baseCommit = '1111111111111111111111111111111111111111';

class _FakeGitProcess extends Fake implements Process {
  final _stdoutCtrl = StreamController<List<int>>();
  final _stderrCtrl = StreamController<List<int>>();
  final _exit = Completer<int>();
  bool killed = false;
  ProcessSignal? killSignal;

  @override
  Stream<List<int>> get stdout => _stdoutCtrl.stream;

  @override
  Stream<List<int>> get stderr => _stderrCtrl.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    killSignal = signal;
    if (!_exit.isCompleted) {
      _exit.complete(-9);
    }
    if (!_stdoutCtrl.isClosed) unawaited(_stdoutCtrl.close());
    if (!_stderrCtrl.isClosed) unawaited(_stderrCtrl.close());
    return true;
  }
}

class _ClusterWorktreeController extends HermeticTestController {
  _ClusterWorktreeController({
    required this.gitRunner,
    this.logPath,
    this.historyFile,
    this.workerAccounts = const [
      AccountProfile(
        id: 'a',
        appDataDir: 'a',
        label: 'Worker A',
        email: 'a@example.com',
      ),
    ],
  }) : super(backend: FakeNativeBackend());

  final GitCommandRunner gitRunner;
  final String? logPath;
  final File? historyFile;
  final List<AccountProfile> workerAccounts;
  final List<String> stoppedWorkers = [];
  final Map<String, ServerStatus> _statuses = {};
  int _cascadeSeq = 0;

  late final AccountHarnessOrchestrator _harness = AccountHarnessOrchestrator(
    this,
    historyFileOverride: historyFile,
    gitRunner: gitRunner,
    cleanupRetryDelays: const [
      Duration(milliseconds: 10),
      Duration(milliseconds: 20),
    ],
  );

  @override
  AccountHarnessOrchestrator get harness => _harness;

  @override
  String? get logFilePath => logPath;

  @override
  List<AccountProfile> get accounts => workerAccounts;

  @override
  AccountProfile get activeAccount => workerAccounts.first;

  @override
  ClientSettings get settings => ClientSettings(
    activeAccountId: workerAccounts.first.id,
    activeWorkspaceUri: pathToFileUri(_repo),
    accounts: workerAccounts,
  );

  @override
  ServerStatus poolWorkerStatusFor(String profileId) {
    final override = _statuses[profileId];
    if (override != null) return override;
    return const ServerStatus(state: 'running', port: 7671, pid: 4242);
  }

  @override
  Map<String, ServerStatus> get poolWorkerStatuses => {
    for (final acc in workerAccounts) acc.id: poolWorkerStatusFor(acc.id),
  };

  @override
  void stopPoolWorker(String profileId) {
    stoppedWorkers.add(profileId);
    _statuses[profileId] = const ServerStatus(state: 'stopped');
  }

  @override
  Future<Map<String, dynamic>> poolRpc(
    String profileId,
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'GetAuthStatus') {
      return {
        'authStatus': {'hasValidAuth': true},
      };
    }
    if (method == 'RetrieveUserQuotaSummary') {
      return {'groups': const []};
    }
    if (method == 'StartCascade') {
      return {'cascadeId': 'cid_${profileId}_${++_cascadeSeq}'};
    }
    return const {};
  }

  @override
  void startPoolStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
    void Function(Map<String, dynamic>) onMessage, {
    void Function(String? error)? onClose,
  }) {
    Future<void>.microtask(() {
      onMessage({
        'mainTrajectoryUpdate': {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'stepsUpdate': {
            'indices': [0],
            'steps': [
              {
                'plannerResponse': {'response': 'Output from $profileId'},
              },
            ],
          },
        },
      });
    });
  }
}

Future<({int exitCode, String stdout, String stderr})> _basicGitHandler(
  List<String> args, {
  Map<String, String> dirtyPaths = const {},
  List<({String path, String? branch, bool detached})> porcelain = const [],
}) async {
  if (args.contains('--show-toplevel')) {
    return (exitCode: 0, stdout: '$_repo\n', stderr: '');
  }
  if (args.contains('MERGE_HEAD')) {
    return (exitCode: 1, stdout: '', stderr: '');
  }
  if (args.contains('rev-parse') && args.contains('HEAD')) {
    return (exitCode: 0, stdout: '$_baseCommit\n', stderr: '');
  }
  if (args.contains('symbolic-ref')) {
    return (exitCode: 0, stdout: 'main\n', stderr: '');
  }
  if (args.contains('worktree') && args.contains('list')) {
    final buf = StringBuffer()
      ..writeln('worktree $_repo')
      ..writeln('HEAD $_baseCommit')
      ..writeln('branch refs/heads/main')
      ..writeln();
    for (final entry in porcelain) {
      buf.writeln('worktree ${entry.path}');
      buf.writeln('HEAD $_baseCommit');
      if (entry.detached) {
        buf.writeln('detached');
      } else if (entry.branch != null) {
        buf.writeln('branch refs/heads/${entry.branch}');
      }
      buf.writeln();
    }
    return (exitCode: 0, stdout: buf.toString(), stderr: '');
  }
  if (args.contains('status') && args.contains('--porcelain')) {
    final dir = args.length >= 2 && args[0] == '-C' ? args[1] : '';
    final dirty = dirtyPaths[dir];
    return (exitCode: 0, stdout: dirty ?? '', stderr: '');
  }
  if (args.contains('status') && args.contains('--short')) {
    final dir = args.length >= 2 && args[0] == '-C' ? args[1] : '';
    final dirty = dirtyPaths[dir];
    return (exitCode: 0, stdout: dirty ?? '', stderr: '');
  }
  if (args.contains('--stat')) {
    return (exitCode: 0, stdout: ' file.txt | 1 +\n', stderr: '');
  }
  return (exitCode: 0, stdout: '', stderr: '');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'unmerged worktrees of a previous run stay mergeable after a new run',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('repultion_wt_reg_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final logPath = p.join(tmp.path, 'logs', 'app.log');
      final dirtyPaths = <String, String>{};
      final trackedPorcelain =
          <({String path, String? branch, bool detached})>[];
      final gitCalls = <List<String>>[];

      final controller = _ClusterWorktreeController(
        logPath: logPath,
        gitRunner: (args) async {
          gitCalls.add(List.of(args));
          final res = await _basicGitHandler(
            args,
            dirtyPaths: dirtyPaths,
            porcelain: trackedPorcelain,
          );
          if (args.contains('worktree') && args.contains('add')) {
            final branchIdx = args.indexOf('-b');
            if (branchIdx >= 0 && branchIdx + 2 < args.length) {
              final branch = args[branchIdx + 1];
              final wtPath = args[branchIdx + 2];
              trackedPorcelain.add((
                path: wtPath,
                branch: branch,
                detached: false,
              ));
              dirtyPaths[wtPath] = ' M file.txt\n';
            }
          }
          return res;
        },
      );
      addTearDown(controller.dispose);
      final harness = controller.harness;
      harness.setMode(HarnessMode.broadcast);
      harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
      harness.setAutoSleepMinutes(0);

      await tester.runAsync(() => harness.startRun('First run'));
      final firstBranch = harness.slices.single.worktreeBranch!;
      await tester.runAsync(() => harness.startRun('Second run'));
      final secondBranch = harness.slices.single.worktreeBranch!;
      expect(secondBranch, isNot(firstBranch));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 440,
              height: 900,
              child: AccountHarnessPanel(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Previous run's branch must remain visible and mergeable in the panel.
      expect(find.text(firstBranch), findsOneWidget);
      final firstRow = find.ancestor(
        of: find.text(firstBranch),
        matching: find.byType(Row),
      );
      final mergeBtn = find.descendant(
        of: firstRow.first,
        matching: find.text('Merge'),
      );
      expect(mergeBtn, findsOneWidget);

      await tester.ensureVisible(mergeBtn);
      await tester.tap(mergeBtn);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();

      expect(
        gitCalls.any(
          (c) => c.contains('merge') && c.contains(firstBranch),
        ),
        isTrue,
      );
    },
  );

  test('restart restores known worktrees from the registry', () async {
    final tmp = Directory.systemTemp.createTempSync('repultion_wt_restore_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final logPath = p.join(tmp.path, 'logs', 'app.log');
    final registryFile = File(p.join(tmp.path, 'cluster_worktrees.json'));
    const restoredPath = '/tmp/repultion_wt_restored/r7_n1_a';
    const restoredBranch = 'repultion/cluster-7-1-12345';
    await registryFile.writeAsString(
      jsonEncode([
        {
          'runId': 7,
          'profileId': 'a',
          'repoRoot': _repo,
          'path': restoredPath,
          'branch': restoredBranch,
          'baseCommit': _baseCommit,
          'baseBranch': 'main',
        },
      ]),
    );

    final gitCalls = <List<String>>[];
    final controller = _ClusterWorktreeController(
      logPath: logPath,
      gitRunner: (args) async {
        gitCalls.add(List.of(args));
        return _basicGitHandler(
          args,
          porcelain: const [
            (path: restoredPath, branch: restoredBranch, detached: false),
          ],
        );
      },
    );
    addTearDown(controller.dispose);
    final harness = controller.harness;

    expect(harness.hasActiveWorktrees, isTrue);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline) &&
        !gitCalls.any((c) => c.contains('worktree') && c.contains('prune'))) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    expect(
      gitCalls.any(
        (c) => c.contains('worktree') && c.contains('list') && c.contains('--porcelain'),
      ),
      isTrue,
    );
    expect(
      gitCalls.any((c) => c.contains('worktree') && c.contains('prune')),
      isTrue,
    );
  });

  testWidgets('history entries do not show Merge button', (tester) async {
    final controller = _ClusterWorktreeController(
      gitRunner: (args) => _basicGitHandler(args),
    );
    addTearDown(controller.dispose);
    controller.harness.loadHistoryRun(
      HarnessRunRecord(
        id: 'old-hist',
        timestamp: DateTime(2026, 1, 1),
        mode: HarnessMode.broadcast,
        workspaceMode: HarnessWorkspaceMode.gitWorktree,
        prompt: 'Historic run',
        phase: HarnessPhase.completed,
        slices: const [
          HarnessSlice(
            profileId: 'a',
            accountLabel: 'Worker A',
            title: 'Old slice',
            prompt: 'Do work',
            status: HarnessNodeRunStatus.completed,
            worktreeBranch: 'repultion/cluster-99-1-1',
            worktreeDiffStat: ' a.dart | 2 +-',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 440,
            height: 820,
            child: AccountHarnessPanel(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Merge'), findsNothing);
  });

  testWidgets('force clean asks and reports the result', (tester) async {
    final controller = _ClusterWorktreeController(
      gitRunner: (args) async {
        if (args.contains('status') && args.contains('--porcelain')) {
          final dir = args.length >= 2 && args[0] == '-C' ? args[1] : '';
          if (dir.contains('repultion_wt_')) {
            return (exitCode: 0, stdout: ' M dirty.txt\n', stderr: '');
          }
        }
        return _basicGitHandler(args);
      },
    );
    addTearDown(controller.dispose);
    final harness = controller.harness;
    harness.setMode(HarnessMode.broadcast);
    harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
    harness.setAutoSleepMinutes(0);

    await tester.runAsync(() => harness.startRun('Dirty run'));
    expect(harness.hasActiveWorktrees, isTrue);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 440,
            height: 900,
            child: AccountHarnessPanel(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final forceBtn = find.text('Force clean');
    expect(forceBtn, findsOneWidget);
    await tester.ensureVisible(forceBtn);
    await tester.tap(forceBtn);
    await tester.pumpAndSettle();

    // Must ask for confirmation before force-removing dirty worktrees.
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(harness.hasActiveWorktrees, isTrue);

    await tester.tap(find.widgetWithText(FilledButton, 'Force clean'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();

    expect(harness.hasActiveWorktrees, isFalse);
    expect(find.textContaining('Cleaned 1 worktree'), findsOneWidget);
  });

  test(
    'cleanup retries locked worktree after sleeping the worker',
    () async {
      var removeAttempts = 0;
      final events = <String>[];
      late _ClusterWorktreeController controller;
      controller = _ClusterWorktreeController(
        workerAccounts: const [
          AccountProfile(
            id: 'a',
            appDataDir: 'a',
            label: 'Primary A',
            email: 'a@example.com',
          ),
          AccountProfile(
            id: 'b',
            appDataDir: 'b',
            label: 'Worker B',
            email: 'b@example.com',
            isolated: true,
          ),
        ],
        gitRunner: (args) async {
          if (args.contains('worktree') && args.contains('remove')) {
            removeAttempts++;
            events.add('remove:$removeAttempts');
            if (removeAttempts == 1) {
              return (
                exitCode: 1,
                stdout: '',
                stderr: 'Permission denied: file is being used by another process',
              );
            }
          }
          return _basicGitHandler(args);
        },
      );
      addTearDown(controller.dispose);
      final harness = controller.harness;
      harness.setMode(HarnessMode.broadcast);
      harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
      harness.setAutoSleepMinutes(0);
      harness.toggleProfileSelected('a');

      await harness.startRun('Run on worker B');
      expect(harness.slices.single.profileId, 'b');

      await harness.cleanupWorktrees(force: true);

      expect(controller.stoppedWorkers, contains('b'));
      expect(removeAttempts, 2);
      expect(harness.hasActiveWorktrees, isFalse);
    },
  );

  test(
    'git commands time out instead of hanging and startRun reports merge block',
    () async {
      final fakeProc = _FakeGitProcess();
      Map<String, String>? capturedEnv;
      final result = await withGitProcessStarter(
        () => runGitProcess(
          ['commit', '-m', 'wait for pinentry'],
          workingDirectory: Directory.systemTemp.path,
          timeout: const Duration(milliseconds: 50),
        ),
        (executable, arguments, {workingDirectory, environment}) async {
          capturedEnv = environment;
          return fakeProc;
        },
      );

      expect(capturedEnv?['GIT_TERMINAL_PROMPT'], '0');
      expect(result.exitCode, -1);
      expect(result.stderr, contains('timed out'));
      expect(fakeProc.killed, isTrue);

      final mergeStarted = Completer<void>();
      final mergeRelease = Completer<void>();
      final controller = _ClusterWorktreeController(
        gitRunner: (args) async {
          if (args.contains('merge')) {
            if (!mergeStarted.isCompleted) mergeStarted.complete();
            await mergeRelease.future;
            return (exitCode: -1, stdout: '', stderr: 'git timed out');
          }
          return _basicGitHandler(args);
        },
      );
      addTearDown(controller.dispose);
      final harness = controller.harness;
      harness.setMode(HarnessMode.broadcast);
      harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
      harness.setAutoSleepMinutes(0);

      await harness.startRun('Run before merge');
      final mergeFuture = harness.mergeWorktreeSlice('a');
      await mergeStarted.future;

      await harness.startRun('Blocked while merging');
      expect(harness.runError, isNotNull);
      expect(harness.runError!.toLowerCase(), contains('merge'));

      mergeRelease.complete();
      final mergeRes = await mergeFuture;
      expect(mergeRes.ok, isFalse);

      // After timed-out merge finishes, startRun works again.
      await harness.startRun('Unblocked after merge timeout');
      expect(harness.phase, HarnessPhase.completed);
    },
  );

  test('re-merge updates the run record instead of adding one', () async {
    final tmp = Directory.systemTemp.createTempSync('repultion_hist_remerge_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final histFile = File(p.join(tmp.path, 'cluster_history.json'));

    final controller = _ClusterWorktreeController(
      historyFile: histFile,
      workerAccounts: const [
        AccountProfile(
          id: 'a',
          appDataDir: 'a',
          label: 'Worker A',
          email: 'a@example.com',
        ),
        AccountProfile(
          id: 'b',
          appDataDir: 'b',
          label: 'Worker B',
          email: 'b@example.com',
          isolated: true,
        ),
      ],
      gitRunner: (args) => _basicGitHandler(args),
    );
    addTearDown(controller.dispose);
    final harness = controller.harness;
    harness.setMode(HarnessMode.broadcast);
    harness.setWorkspaceMode(HarnessWorkspaceMode.readOnly);
    harness.setAttachWorkspaceToWorkers(false);
    harness.setAutoSleepMinutes(0);

    await harness.startRun('do it');
    expect(harness.runHistory, hasLength(1));
    final firstId = harness.runHistory.single.id;

    await harness.synthesizeNow();
    await harness.synthesizeNow();

    expect(harness.runHistory, hasLength(1));
    expect(harness.runHistory.single.id, firstId);
  });

  test(
    'history is written atomically and a corrupt file is kept as .bak',
    () async {
      final tmp = Directory.systemTemp.createTempSync('repultion_hist_atomic_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final histFile = File(p.join(tmp.path, 'cluster_history.json'));
      await histFile.writeAsString('{corrupt json');

      final history = ClusterHistory(histFile, () => null);
      history.load();

      expect(history.records, isEmpty);
      final bakFile = File('${histFile.path}.bak');
      expect(bakFile.existsSync(), isTrue);
      expect(await bakFile.readAsString(), '{corrupt json');

      history.records = [
        HarnessRunRecord(
          id: 'run_1',
          timestamp: DateTime(2026, 1, 1),
          mode: HarnessMode.broadcast,
          workspaceMode: HarnessWorkspaceMode.readOnly,
          prompt: 'hello',
          phase: HarnessPhase.completed,
          slices: const [],
        ),
      ];
      await history.save();

      expect(histFile.existsSync(), isTrue);
      final decoded = jsonDecode(await histFile.readAsString()) as List<dynamic>;
      expect(decoded, hasLength(1));
      // Corrupt backup stays intact after subsequent saves.
      expect(await bakFile.readAsString(), '{corrupt json');
      // No leftover temporary files remain.
      final leftovers = tmp
          .listSync()
          .where((e) => p.basename(e.path).contains('.tmp'))
          .toList();
      expect(leftovers, isEmpty);
    },
  );

  test(
    'reconcile preserves detached read-only worktrees, discovers orphans, and drops missing entries',
    () async {
      final tmp = Directory.systemTemp.createTempSync('repultion_wt_rec_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final logPath = p.join(tmp.path, 'logs', 'app.log');
      final registryFile = File(p.join(tmp.path, 'cluster_worktrees.json'));
      const detachedPath = '/tmp/repultion_wt_det/r3_n1_a';
      const stalePath = '/tmp/repultion_wt_stale/r2_n1_a';
      const orphanPath = '/tmp/repultion_wt_orphan/r9_n1_b';
      const orphanBranch = 'repultion/cluster-9-1-9999';
      await registryFile.writeAsString(
        jsonEncode([
          {
            'runId': 3,
            'profileId': 'a',
            'repoRoot': _repo,
            'path': detachedPath,
            'branch': '',
            'baseCommit': _baseCommit,
            'detached': true,
          },
          {
            'runId': 2,
            'profileId': 'a',
            'repoRoot': _repo,
            'path': stalePath,
            'branch': 'repultion/cluster-2-1-2222',
            'baseCommit': _baseCommit,
            'baseBranch': 'main',
          },
        ]),
      );

      final gitCalls = <List<String>>[];
      final controller = _ClusterWorktreeController(
        logPath: logPath,
        gitRunner: (args) async {
          gitCalls.add(List.of(args));
          return _basicGitHandler(
            args,
            porcelain: const [
              (path: detachedPath, branch: null, detached: true),
              (path: orphanPath, branch: orphanBranch, detached: false),
            ],
          );
        },
      );
      addTearDown(controller.dispose);
      final harness = controller.harness;
      await harness.reconcileWorktrees();

      final known = harness.knownWorktrees;
      expect(known.any((e) => e.worktree.path == stalePath), isFalse);
      expect(
        known.any(
          (e) => e.worktree.path == detachedPath && e.worktree.detached,
        ),
        isTrue,
      );
      final orphan = known.firstWhere((e) => e.worktree.branch == orphanBranch);
      expect(orphan.worktree.path, orphanPath);
      expect(harness.unmergedWorktrees.any((e) => e.worktree.detached), isFalse);

      // Detached read-only worktrees remain non-mergeable and skip branch deletion on cleanup.
      final mergeDetached = await harness.mergeWorktreeSlice('a', runId: 3);
      expect(mergeDetached.ok, isFalse);
      expect(mergeDetached.message.toLowerCase(), contains('detached'));

      // Recovered orphan without baseBranch refuses automatic merge safely.
      final mergeOrphan = await harness.mergeWorktreeSlice(
        orphan.profileId,
        runId: orphan.runId,
      );
      expect(mergeOrphan.ok, isFalse);
      expect(mergeOrphan.message.toLowerCase(), contains('base branch'));

      gitCalls.clear();
      await harness.discardWorktree('a', runId: 3, force: true);
      expect(
        gitCalls.any((c) => c.contains('worktree') && c.contains('remove')),
        isTrue,
      );
      expect(gitCalls.any((c) => c.contains('branch')), isFalse);
    },
  );

  testWidgets(
    'UI warns before new run and Clear run when unmerged worktrees exist',
    (tester) async {
      final controller = _ClusterWorktreeController(
        gitRunner: (args) async {
          if (args.contains('status') && args.contains('--porcelain')) {
            final dir = args.length >= 2 && args[0] == '-C' ? args[1] : '';
            if (dir.contains('repultion_wt_')) {
              return (exitCode: 0, stdout: ' M file.txt\n', stderr: '');
            }
          }
          return _basicGitHandler(args);
        },
      );
      addTearDown(controller.dispose);
      final harness = controller.harness;
      harness.setMode(HarnessMode.broadcast);
      harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
      harness.setAutoSleepMinutes(0);

      await tester.runAsync(() => harness.startRun('Initial worktree run'));
      expect(harness.unmergedWorktrees, hasLength(1));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 440,
              height: 900,
              child: AccountHarnessPanel(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Clear run shows warning dialog; Cancel keeps the run intact.
      final clearBtn = find.byTooltip('Clear run');
      await tester.ensureVisible(clearBtn);
      await tester.tap(clearBtn);
      await tester.pumpAndSettle();
      expect(find.text('Unmerged worktrees in current run'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(harness.slices, hasLength(1));

      // Run on 1 Account shows warning dialog when unmerged worktrees exist.
      final runBtn = find.text('Run on 1 Account');
      await tester.ensureVisible(runBtn);
      await tester.tap(runBtn);
      await tester.pumpAndSettle();
      expect(find.text('Unmerged worktrees exist'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    },
  );
}
