import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/agy_ffi.dart' show kLanguageServerService;
import 'package:agy_client/core/cluster/history.dart';
import 'package:agy_client/core/cluster/run_worktrees.dart';
import 'package:agy_client/core/diag_reporter.dart';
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

class _ClusterWorktreeHarness extends AccountHarnessOrchestrator {
  _ClusterWorktreeHarness(
    super.controller, {
    super.historyFileOverride,
    super.gitRunner,
    super.cleanupRetryDelays,
  });

  Future<({bool ok, String message})>? lastMerge;
  Future<WorktreeCleanupResult>? lastCleanup;

  @override
  Future<({bool ok, String message})> mergeWorktreeSlice(
    String profileId, {
    int? runId,
  }) => lastMerge = super.mergeWorktreeSlice(profileId, runId: runId);

  @override
  Future<WorktreeCleanupResult> cleanupWorktrees({bool force = false}) =>
      lastCleanup = super.cleanupWorktrees(force: force);
}

class _ClusterWorktreeController extends HermeticTestController {
  _ClusterWorktreeController({
    required this.gitRunner,
    this.logPath,
    this.historyFile,
    this.onStopPoolWorker,
    this.onStartPoolStream,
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
  final void Function(String profileId)? onStopPoolWorker;
  final void Function(
    void Function(Map<String, dynamic>) onMessage,
  )? onStartPoolStream;
  final List<AccountProfile> workerAccounts;
  final List<String> stoppedWorkers = [];
  final Map<String, ServerStatus> _statuses = {};
  int _cascadeSeq = 0;

  late final _harness = _ClusterWorktreeHarness(
    this,
    historyFileOverride: historyFile,
    gitRunner: gitRunner,
    cleanupRetryDelays: const [
      Duration(milliseconds: 10),
      Duration(milliseconds: 20),
    ],
  );

  @override
  _ClusterWorktreeHarness get harness => _harness;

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
    onStopPoolWorker?.call(profileId);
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
    if (onStartPoolStream != null) {
      onStartPoolStream!(onMessage);
      return;
    }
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
      final registryFile = File(p.join(tmp.path, 'cluster_worktrees.json'));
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
      final harness = (await tester.runAsync(() async {
        final harness = controller.harness;
        await harness.reconcileWorktrees();
        return harness;
      }))!;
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
      await tester.scrollUntilVisible(
        find.text(firstBranch),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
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
      await tester.pumpAndSettle();
      final merge = (await tester.runAsync(() async {
        await tester.tap(mergeBtn);
        return await harness.lastMerge!;
      }))!;
      await tester.pumpAndSettle();

      expect(
        gitCalls.any(
          (c) => c.contains('merge') && c.contains(firstBranch),
        ),
        isTrue,
      );
      expect(merge.ok, isTrue, reason: merge.message);
      expect(find.text(merge.message), findsOneWidget);
      expect(
        jsonDecode(registryFile.readAsStringSync()),
        contains(
          allOf(
            containsPair('branch', firstBranch),
            containsPair('merged', true),
          ),
        ),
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
    final pruneStarted = Completer<void>();
    final pruneRelease = Completer<void>();
    final controller = _ClusterWorktreeController(
      logPath: logPath,
      gitRunner: (args) async {
        gitCalls.add(List.of(args));
        if (args.contains('worktree') &&
            args.contains('prune') &&
            !pruneStarted.isCompleted) {
          pruneStarted.complete();
          await pruneRelease.future;
        }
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
    await pruneStarted.future.timeout(const Duration(seconds: 10));
    final reconciliation = harness.reconcileWorktrees();
    pruneRelease.complete();
    await reconciliation;

    expect(
      gitCalls.any(
        (c) => c.contains('worktree') && c.contains('list') && c.contains('--porcelain'),
      ),
      isTrue,
    );
    expect(
      gitCalls.where((c) => c.contains('worktree') && c.contains('prune')),
      hasLength(1),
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
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(forceBtn));
    await tester.pumpAndSettle();

    // Must ask for confirmation before force-removing dirty worktrees.
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(harness.hasActiveWorktrees, isTrue);

    final cleanup = (await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, 'Force clean'));
      return await harness.lastCleanup!;
    }))!;
    await tester.pumpAndSettle();

    expect(cleanup.removed, 1);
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
        onStopPoolWorker: (profileId) => events.add('stop:$profileId'),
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
      expect(events, ['stop:b', 'remove:1', 'remove:2']);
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
      await tester.pumpAndSettle();
      await tester.tap(clearBtn);
      await tester.pumpAndSettle();
      expect(find.text('Unmerged worktrees in current run'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(harness.slices, hasLength(1));

      // Run on 1 Account shows warning dialog when unmerged worktrees exist.
      final runBtn = find.text('Run on 1 Account');
      await tester.ensureVisible(runBtn);
      await tester.pumpAndSettle();
      await tester.tap(runBtn);
      await tester.pumpAndSettle();
      expect(find.text('Unmerged worktrees exist'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    },
  );

  test(
    'corrupt cluster_worktrees.json creates .bak backup and malformed items log WARN',
    () async {
      final tmp = Directory.systemTemp.createTempSync('repultion_wt_corrupt_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final logPath = p.join(tmp.path, 'logs', 'app.log');
      final registryFile = File(p.join(tmp.path, 'cluster_worktrees.json'));
      await registryFile.writeAsString('{broken json');

      final controller = _ClusterWorktreeController(
        logPath: logPath,
        gitRunner: (args) => _basicGitHandler(args),
      );
      addTearDown(controller.dispose);

      final harness = controller.harness;
      expect(harness.knownWorktrees, isEmpty);
      await harness.reconcileWorktrees();
      final bakFile = File('${registryFile.path}.bak');
      expect(bakFile.existsSync(), isTrue);
      expect(await bakFile.readAsString(), '{broken json');

      // Malformed array items and non-cluster branch prefix must be skipped with WARN.
      final logs = <(String, String, String)>[];
      void sink(String level, String tag, String msg) {
        logs.add((level, tag, msg));
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));
      logs.clear();

      await registryFile.writeAsString(
        jsonEncode([
          'not-an-object',
          {
            'runId': 4,
            'profileId': 'a',
            'repoRoot': _repo,
            'path': '/tmp/repultion_wt_bad/r4',
            'branch': 'feature/unrelated-branch',
          },
          {
            'runId': 5,
            'profileId': 'a',
            'repoRoot': _repo,
            'path': '/tmp/repultion_wt_good/r5',
            'branch': 'repultion/cluster-5-1-1234',
            'baseCommit': _baseCommit,
            'baseBranch': 'main',
          },
        ]),
      );

      final parsedForeign = HarnessWorktree.fromRegistryJson({
        'runId': 4,
        'profileId': 'a',
        'repoRoot': _repo,
        'path': '/tmp/repultion_wt_bad/r4',
        'branch': 'feature/unrelated-branch',
      });
      expect(parsedForeign, isNull);

      final rw = RunWorktrees(
        (args) => _basicGitHandler(args),
        updateSlice: (_, _) {},
        isDisposed: () => false,
        notify: () {},
        refreshActiveDiffs: () async {},
        logFilePath: () => logPath,
      );
      rw.loadRegistry();

      expect(rw.knownWorktrees, hasLength(1));
      expect(rw.knownWorktrees.single.runId, 5);
      expect(
        logs.where(
          (e) =>
              e.$1 == 'WARN' && e.$2 == 'HARNESS_WORKTREE_REGISTRY_LOAD',
        ),
        hasLength(2),
      );
    },
  );

  test(
    'reconcile racing with concurrent prepare keeps the new worktree',
    () async {
      final tmp = Directory.systemTemp.createTempSync('repultion_wt_race_p_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final logPath = p.join(tmp.path, 'logs', 'app.log');
      final listStarted = Completer<void>();
      final listRelease = Completer<void>();
      var listCalls = 0;

      final controller = _ClusterWorktreeController(
        logPath: logPath,
        gitRunner: (args) async {
          if (args.contains('worktree') && args.contains('list')) {
            listCalls++;
            if (listCalls == 1) {
              if (!listStarted.isCompleted) listStarted.complete();
              await listRelease.future;
              // Stale snapshot taken before prepare created the new worktree.
              return _basicGitHandler(args, porcelain: const []);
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

      final reconcileFuture = harness.reconcileWorktrees();
      await listStarted.future;

      // Prepare and finish a run while reconcile's listWorktrees is in flight.
      await harness.startRun('Concurrent prepare run');
      expect(harness.knownWorktrees, hasLength(1));
      final createdPath = harness.knownWorktrees.single.worktree.path;

      listRelease.complete();
      await reconcileFuture;

      expect(
        harness.knownWorktrees.any((e) => e.worktree.path == createdPath),
        isTrue,
      );
    },
  );

  test(
    'reconcile racing with concurrent discard does not re-add removed worktree',
    () async {
      final tmp = Directory.systemTemp.createTempSync('repultion_wt_race_d_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final logPath = p.join(tmp.path, 'logs', 'app.log');
      final registryFile = File(p.join(tmp.path, 'cluster_worktrees.json'));
      const wtPath = '/tmp/repultion_wt_race_discard/r5_n1_a';
      const wtBranch = 'repultion/cluster-5-1-5555';
      await registryFile.writeAsString(
        jsonEncode([
          {
            'runId': 5,
            'profileId': 'a',
            'repoRoot': _repo,
            'path': wtPath,
            'branch': wtBranch,
            'baseCommit': _baseCommit,
            'baseBranch': 'main',
          },
        ]),
      );

      final listStarted = Completer<void>();
      final listRelease = Completer<void>();
      var listCalls = 0;

      final controller = _ClusterWorktreeController(
        logPath: logPath,
        gitRunner: (args) async {
          if (args.contains('worktree') && args.contains('list')) {
            listCalls++;
            if (listCalls == 1) {
              if (!listStarted.isCompleted) listStarted.complete();
              await listRelease.future;
            }
            // Stale porcelain still lists the discarded worktree.
            return _basicGitHandler(
              args,
              porcelain: const [
                (path: wtPath, branch: wtBranch, detached: false),
              ],
            );
          }
          return _basicGitHandler(args);
        },
      );
      addTearDown(controller.dispose);
      final harness = controller.harness;

      // Wait for initial constructor reconcile to start its listWorktrees call.
      await listStarted.future;

      // Discard finishes completely while reconcile is still awaiting listWorktrees.
      final res = await harness.discardWorktree('a', runId: 5, force: true);
      expect(res.removed, 1);
      expect(harness.knownWorktrees, isEmpty);

      listRelease.complete();
      await harness.reconcileWorktrees();

      expect(harness.knownWorktrees, isEmpty);
    },
  );

  test(
    'reconcile never flips detached: true to false when porcelain reports non-detached',
    () async {
      final tmp = Directory.systemTemp.createTempSync('repultion_wt_det_flip_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final logPath = p.join(tmp.path, 'logs', 'app.log');
      final registryFile = File(p.join(tmp.path, 'cluster_worktrees.json'));
      const detachedPath = '/tmp/repultion_wt_det_flip/r3_n1_a';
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
        ]),
      );

      final controller = _ClusterWorktreeController(
        logPath: logPath,
        gitRunner: (args) => _basicGitHandler(
          args,
          porcelain: const [
            (path: detachedPath, branch: null, detached: false),
          ],
        ),
      );
      addTearDown(controller.dispose);
      final harness = controller.harness;
      await harness.reconcileWorktrees();

      final entry = harness.knownWorktrees.singleWhere((e) => e.runId == 3);
      expect(entry.worktree.detached, isTrue);
      expect(harness.unmergedWorktrees, isEmpty);
      final mergeRes = await harness.mergeWorktreeSlice('a', runId: 3);
      expect(mergeRes.ok, isFalse);
      expect(mergeRes.message.toLowerCase(), contains('detached'));
    },
  );

  test(
    'reconcile matches symlinked paths, Windows drive casing, and branch name without losing metadata',
    () async {
      final tmp = Directory.systemTemp.createTempSync('repultion_wt_canon_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final realDir = Directory(p.join(tmp.path, 'real'))..createSync();
      final linkPath = p.join(tmp.path, 'link');
      Link(linkPath).createSync(realDir.path);
      final realWt = Directory(p.join(realDir.path, 'r1_n1_a'))..createSync();
      final realDet = Directory(p.join(realDir.path, 'r2_n1_a'))..createSync();
      final linkWtPath = p.join(linkPath, 'r1_n1_a');
      final linkDetPath = p.join(linkPath, 'r2_n1_a');
      const branch1 = 'repultion/cluster-1-1-1111';
      const winBranch = 'repultion/cluster-8-1-8888';
      const winStoredPath = r'C:\work\wt\r8_n1_a';
      const winLivePath = r'c:\work\wt\r8_n1_a';

      final logPath = p.join(tmp.path, 'logs', 'app.log');
      final registryFile = File(p.join(tmp.path, 'cluster_worktrees.json'));
      await registryFile.writeAsString(
        jsonEncode([
          {
            'runId': 1,
            'profileId': 'a',
            'repoRoot': _repo,
            'path': linkWtPath,
            'branch': branch1,
            'baseCommit': _baseCommit,
            'baseBranch': 'main',
            'merged': true,
          },
          {
            'runId': 2,
            'profileId': 'a',
            'repoRoot': _repo,
            'path': linkDetPath,
            'branch': '',
            'baseCommit': _baseCommit,
            'detached': true,
          },
          {
            'runId': 8,
            'profileId': 'a',
            'repoRoot': _repo,
            'path': winStoredPath,
            'branch': winBranch,
            'baseCommit': _baseCommit,
            'baseBranch': 'release',
            'merged': true,
          },
        ]),
      );

      final controller = _ClusterWorktreeController(
        logPath: logPath,
        gitRunner: (args) => _basicGitHandler(
          args,
          porcelain: [
            (path: realWt.path, branch: branch1, detached: false),
            (path: realDet.path, branch: null, detached: true),
            (path: winLivePath, branch: winBranch, detached: false),
          ],
        ),
      );
      addTearDown(controller.dispose);
      final harness = controller.harness;
      await harness.reconcileWorktrees();

      expect(harness.knownWorktrees, hasLength(3));
      final wt1 = harness.knownWorktrees.singleWhere((e) => e.runId == 1);
      expect(wt1.worktree.baseBranch, 'main');
      expect(wt1.worktree.baseCommit, _baseCommit);
      expect(wt1.worktree.merged, isTrue);

      final wt2 = harness.knownWorktrees.singleWhere((e) => e.runId == 2);
      expect(wt2.worktree.detached, isTrue);

      final wt8 = harness.knownWorktrees.singleWhere((e) => e.runId == 8);
      expect(wt8.worktree.baseBranch, 'release');
      expect(wt8.worktree.merged, isTrue);
    },
  );

  test(
    'discardWorktree refuses while isRunning, awaitingPlanApproval, or preparing',
    () async {
      // 1. Refuse while isRunning.
      void Function(Map<String, dynamic>)? pendingOnMessage;
      final streamStarted = Completer<void>();
      final runningController = _ClusterWorktreeController(
        onStartPoolStream: (onMessage) {
          pendingOnMessage = onMessage;
          if (!streamStarted.isCompleted) streamStarted.complete();
        },
        gitRunner: (args) => _basicGitHandler(args),
      );
      addTearDown(runningController.dispose);
      final runningHarness = runningController.harness;
      runningHarness.setMode(HarnessMode.broadcast);
      runningHarness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
      runningHarness.setAutoSleepMinutes(0);

      final runFuture = runningHarness.startRun('Active run');
      await streamStarted.future;
      expect(runningHarness.isRunning, isTrue);
      expect(runningHarness.knownWorktrees, hasLength(1));

      final blockedRunning = await runningHarness.discardWorktree(
        'a',
        force: true,
      );
      expect(blockedRunning.failed, isNotEmpty);
      expect(runningHarness.knownWorktrees, hasLength(1));

      pendingOnMessage!({
        'mainTrajectoryUpdate': {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'stepsUpdate': {
            'indices': [0],
            'steps': [
              {
                'plannerResponse': {'response': 'done'},
              },
            ],
          },
        },
      });
      await runFuture;

      // 2. Refuse while awaitingPlanApproval.
      final planController = _ClusterWorktreeController(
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
      addTearDown(planController.dispose);
      final planHarness = planController.harness;
      planHarness.setMode(HarnessMode.autoSplit);
      planHarness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
      planHarness.setReviewPlanBeforeRun(true);
      planHarness.setAutoSleepMinutes(0);

      await planHarness.startRun('Plan run');
      expect(planHarness.phase, HarnessPhase.awaitingPlanApproval);
      final blockedPlan = await planHarness.discardWorktree('a', force: true);
      expect(blockedPlan.failed, isNotEmpty);

      // 3. Refuse while preparing (even with protectActiveRun: false).
      final prepStarted = Completer<void>();
      final prepRelease = Completer<void>();
      final rw = RunWorktrees(
        (args) async {
          if (args.contains('worktree') && args.contains('add')) {
            if (!prepStarted.isCompleted) prepStarted.complete();
            await prepRelease.future;
          }
          return _basicGitHandler(args);
        },
        updateSlice: (_, _) {},
        isDisposed: () => false,
        notify: () {},
        refreshActiveDiffs: () async {},
      );
      final prepFuture = rw.prepare(
        10,
        const [
          HarnessSlice(
            profileId: 'a',
            accountLabel: 'Worker A',
            title: 'Slice',
            prompt: 'Do',
            status: HarnessNodeRunStatus.queued,
          ),
        ],
        () => false,
        workspaceUri: pathToFileUri(_repo),
        reportFailure: (_) {},
      );
      await prepStarted.future;
      final blockedPrep = await rw.discardWorktree(10, 'a');
      expect(blockedPrep.failed, isNotEmpty);
      prepRelease.complete();
      await prepFuture;
    },
  );

  test(
    '_removeWorktreeWithRetry does not retry deterministic errors even after sleeping worker',
    () async {
      var removeAttempts = 0;
      final controller = _ClusterWorktreeController(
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
            return (
              exitCode: 128,
              stdout: '',
              stderr: "fatal: '/tmp/foo' is not a working tree",
            );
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
      final res = await harness.cleanupWorktrees(force: true);

      expect(controller.stoppedWorkers, contains('b'));
      expect(res.failed, isNotEmpty);
      expect(removeAttempts, 1);
    },
  );
}
