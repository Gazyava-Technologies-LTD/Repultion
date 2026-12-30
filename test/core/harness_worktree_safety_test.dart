import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/agy_ffi.dart' show kLanguageServerService;
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _repo = '/cluster-repo';
const _gitOk = (exitCode: 0, stdout: '', stderr: '');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AccountHarnessOrchestrator harness;
  late List<List<String>> gitCalls;
  late GitCommandRunner cleanupGit;

  setUp(() {
    final controller = _WorktreeController();
    addTearDown(controller.dispose);
    gitCalls = [];
    cleanupGit = (_) async => _gitOk;
    harness = AccountHarnessOrchestrator(
      controller,
      gitRunner: (args) async {
        gitCalls.add(args);
        if (args.contains('rev-parse')) {
          return (exitCode: 0, stdout: _repo, stderr: '');
        }
        return cleanupGit(args);
      },
    );
    addTearDown(harness.dispose);
    harness.setMode(HarnessMode.broadcast);
    harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
    harness.setAutoSleepMinutes(0);
  });

  Future<HarnessSlice> run(String prompt) async {
    await harness.startRun(prompt);
    expect(harness.phase, HarnessPhase.completed);
    final slice = harness.slices.single;
    expect(slice.worktreePath, isNotNull);
    expect(slice.worktreeBranch, isNotNull);
    gitCalls.clear();
    return slice;
  }

  test('Clear run only cleans the current run worktree and branch', () async {
    final first = await run('First run');
    final second = await run('Second run');

    harness.resetRun();
    // Let the background cleanup finish with the in-memory Git runner.
    await Future<void>.delayed(Duration.zero);

    expect(harness.phase, HarnessPhase.idle);
    expect(harness.hasActiveWorktrees, isTrue);
    expect(
      gitCalls,
      contains(
        equals(['-C', _repo, 'worktree', 'remove', second.worktreePath]),
      ),
    );
    expect(
      gitCalls,
      contains(equals(['-C', _repo, 'branch', '-d', second.worktreeBranch])),
    );
    expect(gitCalls.any((args) => args.contains(first.worktreePath)), isFalse);
    expect(
      gitCalls.any((args) => args.contains(first.worktreeBranch)),
      isFalse,
    );

    gitCalls.clear();
    await harness.cleanupWorktrees();
    expect(
      gitCalls,
      contains(equals(['-C', _repo, 'worktree', 'remove', first.worktreePath])),
    );
    expect(harness.hasActiveWorktrees, isFalse);
  });

  test('dirty worktree and its branch stay tracked', () async {
    final slice = await run('Dirty worktree');
    cleanupGit = (_) async =>
        (exitCode: 0, stdout: ' M lib/main.dart\n', stderr: '');

    await harness.cleanupWorktrees();

    expect(gitCalls, [
      [
        '-C',
        slice.worktreePath,
        'status',
        '--porcelain',
        '--untracked-files=all',
        '--ignored=matching',
      ],
    ]);
    expect(harness.hasActiveWorktrees, isTrue);
    expect(harness.slices.single.worktreePath, slice.worktreePath);
    expect(harness.slices.single.worktreeBranch, slice.worktreeBranch);
  });

  test('clean merged worktree and branch are removed without force', () async {
    final slice = await run('Clean merged worktree');

    await harness.cleanupWorktrees();

    expect(
      gitCalls,
      containsAllInOrder([
        [
          '-C',
          slice.worktreePath,
          'status',
          '--porcelain',
          '--untracked-files=all',
          '--ignored=matching',
        ],
        ['-C', _repo, 'worktree', 'remove', slice.worktreePath],
        ['-C', _repo, 'branch', '-d', slice.worktreeBranch],
      ]),
    );
    expect(
      gitCalls.expand((args) => args),
      isNot(contains(anyOf('--force', '-D'))),
    );
    expect(harness.hasActiveWorktrees, isFalse);
    expect(harness.slices.single.worktreePath, isNull);
    expect(harness.slices.single.worktreeBranch, isNull);
  });

  test('failed git status preserves the worktree and branch', () async {
    final slice = await run('Unknown worktree status');
    cleanupGit = (_) async =>
        (exitCode: 128, stdout: '', stderr: 'index unavailable');

    await harness.cleanupWorktrees();

    expect(gitCalls, [
      [
        '-C',
        slice.worktreePath,
        'status',
        '--porcelain',
        '--untracked-files=all',
        '--ignored=matching',
      ],
    ]);
    expect(harness.hasActiveWorktrees, isTrue);
    expect(harness.slices.single.worktreePath, slice.worktreePath);
    expect(harness.slices.single.worktreeBranch, slice.worktreeBranch);
  });

  for (final detached in [false, true]) {
    test(
      'clean worktree with unmerged ${detached ? 'HEAD' : 'branch'} stays tracked',
      () async {
        final slice = await run('Unmerged worktree');
        final checkDir = detached ? slice.worktreePath : _repo;
        cleanupGit = (args) async =>
            args[1] == checkDir && args[2] == 'merge-base'
            ? (exitCode: 1, stdout: '', stderr: '')
            : _gitOk;

        await harness.cleanupWorktrees();

        expect(
          gitCalls.any((args) => args[2] == 'worktree' || args[2] == 'branch'),
          isFalse,
        );
        expect(harness.hasActiveWorktrees, isTrue);
        expect(harness.slices.single.worktreePath, slice.worktreePath);
        expect(harness.slices.single.worktreeBranch, slice.worktreeBranch);
      },
    );
  }

  test('explicit forced cleanup bypasses status and merge checks', () async {
    final slice = await run('Force cleanup');
    cleanupGit = (args) async => args[2] == 'status'
        ? (exitCode: 0, stdout: ' M lib/main.dart\n', stderr: '')
        : _gitOk;

    await harness.cleanupWorktrees(force: true);

    expect(gitCalls, [
      ['-C', _repo, 'worktree', 'remove', '--force', slice.worktreePath],
      ['-C', _repo, 'branch', '-D', slice.worktreeBranch],
    ]);
    expect(harness.hasActiveWorktrees, isFalse);
  });
}

class _WorktreeController extends HermeticTestController {
  _WorktreeController() : super(backend: FakeNativeBackend());

  @override
  ClientSettings get settings =>
      const ClientSettings(activeWorkspaceUri: 'file:///cluster-repo');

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
  ]) async => method == 'StartCascade' ? {'cascadeId': 'worker'} : {};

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
    onMessage({
      'mainTrajectoryUpdate': {
        'status': 'CASCADE_RUN_STATUS_IDLE',
        'stepsUpdate': {
          'indices': [0],
          'steps': [
            {
              'plannerResponse': {'response': 'Worker response'},
            },
          ],
        },
      },
    });
  }
}
