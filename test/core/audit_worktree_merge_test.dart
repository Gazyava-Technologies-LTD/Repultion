import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/agy_ffi.dart' show kLanguageServerService;
import 'package:agy_client/core/diag_reporter.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/git_process.dart';
import 'package:agy_client/ui/widgets/account_harness_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

Future<({int exitCode, String stdout, String stderr})> _runHermeticGit(
  List<String> args,
) async {
  var workDir = Directory.current.path;
  var command = args;
  if (args.length >= 2 && args[0] == '-C') {
    workDir = args[1];
    command = args.sublist(2);
  }
  final res = await runGitProcess(
    command,
    workingDirectory: workDir,
    environment: {
      ...hermeticGitEnvironment,
      'GIT_TERMINAL_PROMPT': '0',
    },
  );
  return (exitCode: res.exitCode, stdout: res.stdout, stderr: res.stderr);
}

Future<void> _gitOk(String repo, List<String> args) async {
  final res = await _runHermeticGit(['-C', repo, ...args]);
  expect(
    res.exitCode,
    0,
    reason: 'git ${args.join(' ')} failed: ${res.stderr}\n${res.stdout}',
  );
}

Future<Directory> _initTempRepo() async {
  final dir = await Directory.systemTemp.createTemp('repultion_merge_test_');
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  await _gitOk(dir.path, ['init', '-b', 'main']);
  await _gitOk(dir.path, ['config', 'user.name', 'Test User']);
  await _gitOk(dir.path, ['config', 'user.email', 'test@example.com']);
  await File(p.join(dir.path, 'a.txt')).writeAsString('base\n');
  await _gitOk(dir.path, ['add', 'a.txt']);
  await _gitOk(dir.path, ['commit', '-m', 'initial']);
  return dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<({
    _WorktreeController controller,
    AccountHarnessOrchestrator harness,
  })> setupHarness(
    String repoPath, {
    GitCommandRunner? gitRunner,
    Future<void> Function(String worktreePath)? onWorkerTurn,
    bool failFirstAttempt = false,
    bool autoTearDown = true,
  }) async {
    final controller = _WorktreeController(
      repoPath: repoPath,
      gitRunner: gitRunner ?? _runHermeticGit,
      onWorkerTurn: onWorkerTurn,
      failFirstAttempt: failFirstAttempt,
    );
    await controller.initialize();
    final harness = controller.harness;
    harness.setMode(HarnessMode.broadcast);
    harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
    harness.setAutoSleepMinutes(0);
    if (autoTearDown) {
      addTearDown(() async {
        await harness.cleanupWorktrees(force: true);
        controller.dispose();
      });
    }
    return (controller: controller, harness: harness);
  }

  test('merge conflict is aborted and the main repo stays clean', () async {
    final repo = await _initTempRepo();
    final (:harness, controller: _) = await setupHarness(
      repo.path,
      onWorkerTurn: (wtPath) async {
        await File(p.join(wtPath, 'a.txt')).writeAsString('worker\n');
        await _gitOk(wtPath, ['add', 'a.txt']);
        await _gitOk(wtPath, ['commit', '-m', 'worker edit']);
      },
    );

    await harness.startRun('edit a.txt');
    expect(harness.phase, HarnessPhase.completed);
    final wtPath = harness.slices.single.worktreePath!;
    addTearDown(() {
      final parent = Directory(wtPath).parent;
      if (p.basename(parent.path).startsWith('repultion_wt_') &&
          parent.existsSync()) {
        parent.deleteSync(recursive: true);
      }
    });

    await File(p.join(repo.path, 'a.txt')).writeAsString('user\n');
    await _gitOk(repo.path, ['add', 'a.txt']);
    await _gitOk(repo.path, ['commit', '-m', 'user edit']);

    final r = await harness.mergeWorktreeSlice('a');
    expect(r.ok, isFalse);
    expect(File(p.join(repo.path, '.git', 'MERGE_HEAD')).existsSync(), isFalse);
    expect(File(p.join(repo.path, 'a.txt')).readAsStringSync(), 'user\n');
    expect(r.message.toLowerCase(), contains('abort'));
    final st = await _runHermeticGit(['-C', repo.path, 'status', '--porcelain']);
    expect(st.stdout.trim(), isEmpty);
  });

  test('merge refuses on dirty main tree and existing MERGE_HEAD', () async {
    final repo = await _initTempRepo();
    final (:harness, controller: _) = await setupHarness(
      repo.path,
      onWorkerTurn: (wtPath) async {
        await File(p.join(wtPath, 'b.txt')).writeAsString('worker\n');
        await _gitOk(wtPath, ['add', 'b.txt']);
        await _gitOk(wtPath, ['commit', '-m', 'worker adds b']);
      },
    );

    await harness.startRun('add b.txt');
    expect(harness.phase, HarnessPhase.completed);

    // Dirty main tree.
    final aFile = File(p.join(repo.path, 'a.txt'));
    await aFile.writeAsString('uncommitted user change\n');
    final dirtyRes = await harness.mergeWorktreeSlice('a');
    expect(dirtyRes.ok, isFalse);
    expect(dirtyRes.message.toLowerCase(), contains('uncommitted'));
    expect(File(p.join(repo.path, 'b.txt')).existsSync(), isFalse);
    await _gitOk(repo.path, ['checkout', '--', 'a.txt']);

    // Existing MERGE_HEAD.
    final headRes = await _runHermeticGit(['-C', repo.path, 'rev-parse', 'HEAD']);
    final mergeHeadFile = File(p.join(repo.path, '.git', 'MERGE_HEAD'));
    await mergeHeadFile.writeAsString('${headRes.stdout.trim()}\n');
    try {
      final inProgressRes = await harness.mergeWorktreeSlice('a');
      expect(inProgressRes.ok, isFalse);
      expect(inProgressRes.message, contains('MERGE_HEAD'));
      expect(File(p.join(repo.path, 'b.txt')).existsSync(), isFalse);
    } finally {
      if (mergeHeadFile.existsSync()) mergeHeadFile.deleteSync();
    }
  });

  test('merge falls back to git reset --merge when merge --abort fails', () async {
    final repo = await _initTempRepo();
    final gitCalls = <List<String>>[];
    Future<({int exitCode, String stdout, String stderr})> runner(
      List<String> args,
    ) async {
      gitCalls.add(List.of(args));
      if (args.contains('merge') && args.contains('--abort')) {
        return (
          exitCode: 128,
          stdout: '',
          stderr: 'simulated abort failure',
        );
      }
      return _runHermeticGit(args);
    }

    final (:harness, controller: _) = await setupHarness(
      repo.path,
      gitRunner: runner,
      onWorkerTurn: (wtPath) async {
        await File(p.join(wtPath, 'a.txt')).writeAsString('worker\n');
        await _gitOk(wtPath, ['add', 'a.txt']);
        await _gitOk(wtPath, ['commit', '-m', 'worker edit']);
      },
    );

    await harness.startRun('edit a.txt');
    expect(harness.phase, HarnessPhase.completed);

    await File(p.join(repo.path, 'a.txt')).writeAsString('user\n');
    await _gitOk(repo.path, ['add', 'a.txt']);
    await _gitOk(repo.path, ['commit', '-m', 'user edit']);

    final r = await harness.mergeWorktreeSlice('a');
    expect(r.ok, isFalse);
    expect(
      gitCalls.any((c) => c.contains('merge') && c.contains('--abort')),
      isTrue,
    );
    expect(
      gitCalls.any((c) => c.contains('reset') && c.contains('--merge')),
      isTrue,
    );
    expect(File(p.join(repo.path, '.git', 'MERGE_HEAD')).existsSync(), isFalse);
    expect(File(p.join(repo.path, 'a.txt')).readAsStringSync(), 'user\n');
  });

  testWidgets('worker commits keep the merge button available', (tester) async {
    final result = (await tester.runAsync(() async {
      final repo = await _initTempRepo();
      final base = (await _runHermeticGit(['-C', repo.path, 'rev-parse', 'HEAD']))
          .stdout
          .trim();
      final setup = await setupHarness(
        repo.path,
        autoTearDown: false,
        onWorkerTurn: (wtPath) async {
          await File(p.join(wtPath, 'worker.txt')).writeAsString('done\n');
          await _gitOk(wtPath, ['add', 'worker.txt']);
          await _gitOk(wtPath, ['commit', '-m', 'worker commit']);
        },
      );
      await setup.harness.startRun('create worker.txt and commit');
      final wtPath = setup.harness.slices.single.worktreePath!;
      final directStat = await collectWorktreeDiffStat(
        wtPath,
        base,
        _runHermeticGit,
      );
      return (
        controller: setup.controller,
        harness: setup.harness,
        directStat: directStat,
      );
    }))!;
    final controller = result.controller;
    final harness = result.harness;
    try {
      expect(harness.phase, HarnessPhase.completed);
      final slice = harness.slices.single;
      expect(slice.worktreeDiffStat, isNotNull);
      expect(slice.worktreeDiffStat!.trim(), isNotEmpty);
      expect(result.directStat, isNotNull);
      expect(result.directStat, contains('worker.txt'));
      expect(result.directStat, contains('worker commit'));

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

      await tester.scrollUntilVisible(
        find.text('Merge'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('Merge'), findsOneWidget);
    } finally {
      await tester.runAsync(() async {
        await harness.cleanupWorktrees(force: true);
        controller.dispose();
      });
    }
  });

  testWidgets('dirty main tree blocks worktree run with a warning', (
    tester,
  ) async {
    final gitCalls = <List<String>>[];
    final result = (await tester.runAsync(() async {
      final ioZone = Zone.current;
      final repo = await _initTempRepo();
      final setup = await setupHarness(
        repo.path,
        autoTearDown: false,
        gitRunner: (args) {
          gitCalls.add(List.of(args));
          return ioZone.run(() => _runHermeticGit(args));
        },
      );
      await File(p.join(repo.path, 'a.txt')).writeAsString('dirty local edit\n');
      return setup;
    }))!;
    final controller = result.controller;
    final harness = result.harness;
    try {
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

      await tester.enterText(
        find.byType(TextField).first,
        'Run with dirty tree',
      );
      final runBtn = find.text('Run on 1 Account');
      await tester.ensureVisible(runBtn);
      await tester.pumpAndSettle();
      await tester.tap(runBtn);
      final warnDeadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(warnDeadline) &&
          harness.dirtyWorktreeWarning == null &&
          harness.phase == HarnessPhase.idle &&
          !harness.hasActiveWorktrees) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      await tester.pumpAndSettle();

      expect(
        harness.dirtyWorktreeWarning,
        isNotNull,
        reason:
            'phase=${harness.phase} err=${harness.runError} gitCalls=$gitCalls',
      );
      expect(harness.dirtyWorktreeWarning, contains('\n M a.txt'));
      expect(harness.phase, HarnessPhase.idle, reason: harness.runError);
      expect(harness.hasActiveWorktrees, isFalse);
      expect(controller.workerStarts, 0);
      expect(find.text('Run anyway'), findsOneWidget);

      await tester.ensureVisible(find.text('Run anyway'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Run anyway'));
      final runDeadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(runDeadline) &&
          harness.phase != HarnessPhase.completed) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }

      expect(
        harness.phase,
        HarnessPhase.completed,
        reason: 'err=${harness.runError} gitCalls=$gitCalls',
      );
      await tester.pumpAndSettle();
      expect(harness.hasActiveWorktrees, isTrue);
      expect(controller.workerStarts, greaterThan(0));
    } finally {
      await tester.runAsync(() async {
        await harness.cleanupWorktrees(force: true);
        controller.dispose();
      });
    }
  });

  test('merge refuses when main repo switched branch', () async {
    final repo = await _initTempRepo();
    final (:harness, controller: _) = await setupHarness(
      repo.path,
      onWorkerTurn: (wtPath) async {
        await File(p.join(wtPath, 'b.txt')).writeAsString('worker\n');
        await _gitOk(wtPath, ['add', 'b.txt']);
        await _gitOk(wtPath, ['commit', '-m', 'worker adds b']);
      },
    );

    await harness.startRun('add b.txt');
    expect(harness.phase, HarnessPhase.completed);

    await _gitOk(repo.path, ['checkout', '-b', 'other']);
    final wrongBranch = await harness.mergeWorktreeSlice('a');
    expect(wrongBranch.ok, isFalse);
    expect(wrongBranch.message, contains('main'));
    expect(wrongBranch.message, contains('other'));
    expect(File(p.join(repo.path, 'b.txt')).existsSync(), isFalse);

    await _gitOk(repo.path, ['checkout', 'main']);
    final okBranch = await harness.mergeWorktreeSlice('a');
    expect(okBranch.ok, isTrue);
    expect(File(p.join(repo.path, 'b.txt')).readAsStringSync(), 'worker\n');
  });

  test(
    'worktree root is a private temp directory',
    () async {
      final repo = await _initTempRepo();
      final (:harness, controller: _) = await setupHarness(repo.path);

      await harness.startRun('check worktree root');
      expect(harness.phase, HarnessPhase.completed);
      final wtPath = harness.slices.single.worktreePath!;
      final root = Directory(wtPath).parent;
      expect(p.basename(root.path), isNot('repultion_worktrees'));
      expect(p.basename(root.path), startsWith('repultion_wt_'));
      expect(root.statSync().modeString(), 'rwx------');
    },
    testOn: '!windows',
  );

  testWidgets('retryNode preserves baseCommit so worker commits keep Merge available', (
    tester,
  ) async {
    final result = (await tester.runAsync(() async {
      final repo = await _initTempRepo();
      final setup = await setupHarness(
        repo.path,
        autoTearDown: false,
        failFirstAttempt: true,
        onWorkerTurn: (wtPath) async {
          await File(p.join(wtPath, 'retried.txt')).writeAsString('retry ok\n');
          await _gitOk(wtPath, ['add', 'retried.txt']);
          await _gitOk(wtPath, ['commit', '-m', 'retry worker commit']);
        },
      );
      await setup.harness.startRun('retry and commit');
      expect(setup.harness.phase, HarnessPhase.error);
      expect(setup.harness.slices.single.status, HarnessNodeRunStatus.failed);

      await setup.harness.retryNode('a');
      return (repo: repo, controller: setup.controller, harness: setup.harness);
    }))!;
    final controller = result.controller;
    final harness = result.harness;
    try {
      expect(harness.phase, HarnessPhase.completed);
      final slice = harness.slices.single;
      expect(slice.status, HarnessNodeRunStatus.completed);
      expect(slice.worktreeDiffStat, isNotNull);
      expect(slice.worktreeDiffStat, contains('retried.txt'));
      expect(slice.worktreeDiffStat, contains('retry worker commit'));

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
      await tester.scrollUntilVisible(
        find.text('Merge'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('Merge'), findsOneWidget);

      final mergeRes = await tester.runAsync(() => harness.mergeWorktreeSlice('a'));
      expect(mergeRes!.ok, isTrue);
      expect(
        File(p.join(result.repo.path, 'retried.txt')).readAsStringSync(),
        'retry ok\n',
      );
    } finally {
      await tester.runAsync(() async {
        await harness.cleanupWorktrees(force: true);
        controller.dispose();
      });
    }
  });

  test('dirty check warns and logs when git status fails or throws', () async {
    final repo = await _initTempRepo();
    final recorded = <(String, String, String)>[];
    void sink(String level, String tag, String msg) {
      recorded.add((level, tag, msg));
    }

    addTearDown(() => unregisterDiagLogSink(sink));

    // Case 1: non-zero exit code from git status --porcelain.
    final failStatus = await setupHarness(
      repo.path,
      gitRunner: (args) async {
        if (args.contains('status') && args.contains('--porcelain')) {
          return (exitCode: 128, stdout: '', stderr: 'corrupt index');
        }
        return _runHermeticGit(args);
      },
    );
    registerDiagLogSink(sink);
    await failStatus.harness.startRun('should warn on status failure');
    expect(failStatus.harness.phase, HarnessPhase.idle);
    expect(failStatus.harness.hasActiveWorktrees, isFalse);
    expect(failStatus.harness.dirtyWorktreeWarning, contains('corrupt index'));
    expect(
      recorded.any(
        (e) =>
            e.$1 == 'WARN' &&
            e.$2 == 'HARNESS_WORKTREE_DIRTY_CHECK' &&
            e.$3.contains('corrupt index'),
      ),
      isTrue,
    );

    // Case 2: exception thrown by git status --porcelain.
    recorded.clear();
    final throwStatus = await setupHarness(
      repo.path,
      gitRunner: (args) async {
        if (args.contains('status') && args.contains('--porcelain')) {
          throw const ProcessException('git', ['status'], 'exec failed');
        }
        return _runHermeticGit(args);
      },
    );
    registerDiagLogSink(sink);
    await throwStatus.harness.startRun('should warn on status exception');
    expect(throwStatus.harness.phase, HarnessPhase.idle);
    expect(throwStatus.harness.hasActiveWorktrees, isFalse);
    expect(throwStatus.harness.dirtyWorktreeWarning, contains('exec failed'));
    expect(
      recorded.any(
        (e) =>
            e.$1 == 'WARN' &&
            e.$2 == 'HARNESS_WORKTREE_DIRTY_CHECK' &&
            e.$3.contains('exec failed'),
      ),
      isTrue,
    );
  });

  test('merge refuses when detached HEAD moved', () async {
    final repo = await _initTempRepo();
    await _gitOk(repo.path, ['checkout', '--detach', 'HEAD']);
    final (:harness, controller: _) = await setupHarness(
      repo.path,
      onWorkerTurn: (wtPath) async {
        await File(p.join(wtPath, 'b.txt')).writeAsString('worker\n');
        await _gitOk(wtPath, ['add', 'b.txt']);
        await _gitOk(wtPath, ['commit', '-m', 'worker adds b']);
      },
    );

    await harness.startRun('detached worktree');
    expect(harness.phase, HarnessPhase.completed);

    await File(p.join(repo.path, 'c.txt')).writeAsString('moved\n');
    await _gitOk(repo.path, ['add', 'c.txt']);
    await _gitOk(repo.path, ['commit', '-m', 'move detached HEAD']);

    final res = await harness.mergeWorktreeSlice('a');
    expect(res.ok, isFalse);
    expect(res.message, contains('detached HEAD moved'));
    expect(File(p.join(repo.path, 'b.txt')).existsSync(), isFalse);
  });

  test('switching mode during dirty check does not set warning or start run', () async {
    final repo = await _initTempRepo();
    final statusEntered = Completer<void>();
    final releaseStatus = Completer<void>();
    final (:controller, :harness) = await setupHarness(
      repo.path,
      gitRunner: (args) async {
        if (args.contains('status') && args.contains('--porcelain')) {
          if (!statusEntered.isCompleted) statusEntered.complete();
          await releaseStatus.future;
          return (exitCode: 0, stdout: ' M a.txt\n', stderr: '');
        }
        return _runHermeticGit(args);
      },
    );

    final runFuture = harness.startRun('mode switch race');
    await statusEntered.future;
    harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);
    releaseStatus.complete();
    await runFuture;

    expect(harness.dirtyWorktreeWarning, isNull);
    expect(harness.phase, HarnessPhase.idle);
    expect(harness.hasActiveWorktrees, isFalse);
    expect(controller.workerStarts, 0);
  });

  test('merge failure before MERGE_HEAD does not claim merge abort', () async {
    final repo = await _initTempRepo();
    final gitCalls = <List<String>>[];
    final (:harness, controller: _) = await setupHarness(
      repo.path,
      gitRunner: (args) async {
        gitCalls.add(List.of(args));
        return _runHermeticGit(args);
      },
      onWorkerTurn: (wtPath) async {
        await File(p.join(wtPath, 'b.txt')).writeAsString('worker\n');
        await _gitOk(wtPath, ['add', 'b.txt']);
        await _gitOk(wtPath, ['commit', '-m', 'worker adds b']);
      },
    );

    await harness.startRun('missing branch merge');
    expect(harness.phase, HarnessPhase.completed);
    final branch = harness.slices.single.worktreeBranch!;
    final wtPath = harness.slices.single.worktreePath!;
    await _gitOk(wtPath, ['checkout', '--detach', 'HEAD']);
    await _gitOk(repo.path, ['branch', '-D', branch]);

    gitCalls.clear();
    final res = await harness.mergeWorktreeSlice('a');
    expect(res.ok, isFalse);
    expect(res.message, contains('Merge did not start'));
    expect(res.message, isNot(contains('aborted')));
    expect(
      gitCalls.any((c) => c.contains('merge') && c.contains('--abort')),
      isFalse,
    );
    expect(
      gitCalls.any((c) => c.contains('reset') && c.contains('--merge')),
      isFalse,
    );
  });
}

class _WorktreeController extends HermeticTestController {
  _WorktreeController({
    required this.repoPath,
    required this.gitRunner,
    this.onWorkerTurn,
    this.failFirstAttempt = false,
  }) : super(backend: FakeNativeBackend());

  final String repoPath;
  final GitCommandRunner gitRunner;
  final Future<void> Function(String worktreePath)? onWorkerTurn;
  final bool failFirstAttempt;
  int workerStarts = 0;

  late final AccountHarnessOrchestrator _harness = AccountHarnessOrchestrator(
    this,
    gitRunner: gitRunner,
  );

  @override
  AccountHarnessOrchestrator get harness => _harness;

  @override
  List<AccountProfile> get accounts => const [
    AccountProfile(
      id: 'a',
      appDataDir: 'a',
      label: 'Worker A',
      email: 'a@example.com',
    ),
  ];

  @override
  AccountProfile get activeAccount => accounts.single;

  @override
  ClientSettings get settings => ClientSettings(
    activeAccountId: 'a',
    activeWorkspaceUri: pathToFileUri(repoPath),
    accounts: accounts,
  );

  @override
  ServerStatus poolWorkerStatusFor(String profileId) =>
      const ServerStatus(state: 'running', port: 7671);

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
      workerStarts++;
      return {'cascadeId': 'worker_$workerStarts'};
    }
    if (method == 'SendUserCascadeMessage') {
      return {};
    }
    return {};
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
    final attempt = workerStarts;
    final wtPath = harness.slices.firstOrNull?.worktreePath;
    Future<void>(() async {
      if (failFirstAttempt && attempt == 1) {
        onMessage({
          'mainTrajectoryUpdate': {
            'status': 'CASCADE_RUN_STATUS_ERROR',
          },
        });
        return;
      }
      if (wtPath != null && onWorkerTurn != null) {
        await onWorkerTurn!(wtPath);
      }
      onMessage({
        'mainTrajectoryUpdate': {
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'stepsUpdate': {
            'indices': [0],
            'steps': [
              {
                'plannerResponse': {'response': 'Worker done'},
              },
            ],
          },
        },
      });
    });
  }
}
