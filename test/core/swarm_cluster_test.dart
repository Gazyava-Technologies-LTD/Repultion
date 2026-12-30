import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/account_harness_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

typedef _SwarmReplyBuilder =
    FutureOr<String> Function(
      String profileId,
      String cascadeId,
      String prompt,
      int callIndex,
    );

class _SwarmTestBackend extends FakeNativeBackend {
  _SwarmTestBackend({
    required ClientSettings settings,
    required this.onPrompt,
    this.replayStaleSnapshotAfterReuseSend = false,
  }) : super(
         nativeLoaded: false,
         serverState: 'running',
         initialSettings: settings,
       );

  final _SwarmReplyBuilder onPrompt;
  final bool replayStaleSnapshotAfterReuseSend;
  final Map<String, ServerStatus> workers = {};
  final Map<String, String> streamByCascade = {};
  final Map<String, int> stepIndexByCascade = {};
  final Map<String, List<Map<String, dynamic>>> stepsByCascade = {};
  final List<({String profileId, String method, Map<String, dynamic> body})>
  rpcLog = [];
  final List<CoreEvent> _events = [];
  int _cascadeSeq = 0;
  int _sendSeq = 0;

  @override
  Map<String, ServerStatus> poolStatuses() => {
    for (final e in workers.entries) e.key: e.value,
  };

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    final st = ServerStatus(state: 'running', port: 9300, pid: 5500);
    workers[profileId] = st;
    return st;
  }

  @override
  ServerStatus poolStopWorker(String profileId) {
    workers.remove(profileId);
    return const ServerStatus();
  }

  @override
  void poolStopAll() => workers.clear();

  void _emitReply(String streamId, String cid, String text) {
    final stepIdx = stepIndexByCascade[cid] ?? 0;
    stepIndexByCascade[cid] = stepIdx + 1;
    final stepJson = {
      'status': 'CORTEX_STEP_STATUS_DONE',
      'plannerResponse': {'response': text},
    };
    stepsByCascade.putIfAbsent(cid, () => []).add(stepJson);
    _events.add(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'type': 'streamMessage',
          'streamId': streamId,
          'payload': {
            'update': {
              'conversationId': cid,
              'mainTrajectoryUpdate': {
                'status': 'CASCADE_RUN_STATUS_IDLE',
                'stepsUpdate': {
                  'indices': [stepIdx],
                  'steps': [stepJson],
                },
              },
            },
          },
        },
      ),
    );
  }

  void _emitStaleReplay(String streamId, String cid) {
    final history = stepsByCascade[cid];
    if (history == null || history.isEmpty) return;
    _events.add(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'type': 'streamMessage',
          'streamId': streamId,
          'payload': {
            'update': {
              'conversationId': cid,
              'mainTrajectoryUpdate': {
                'status': 'CASCADE_RUN_STATUS_IDLE',
                'stepsUpdate': {
                  'indices': [for (var i = 0; i < history.length; i++) i],
                  'steps': List<Map<String, dynamic>>.of(history),
                },
              },
            },
          },
        },
      ),
    );
  }

  void _handleRpc(
    String requestId,
    String profileId,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcLog.add((profileId: profileId, method: method, body: body));
    Map<String, dynamic> data = const {};
    if (method == 'GetAuthStatus') {
      data = {
        'authResult': {'hasValidAuth': true},
      };
    } else if (method == 'RetrieveUserQuotaSummary') {
      data = {
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {'window': '5h', 'remainingFraction': 0.9},
            ],
          },
        ],
      };
    } else if (method == 'GetCascadeTrajectorySteps') {
      final cid = body['cascadeId']?.toString() ?? '';
      data = {'steps': List<Map<String, dynamic>>.of(stepsByCascade[cid] ?? const [])};
    } else if (method == 'StartCascade') {
      final cid = 'cid_${profileId}_${++_cascadeSeq}';
      data = {'cascadeId': cid, 'trajectoryId': 'traj_$cid'};
    } else if (method == 'SendUserCascadeMessage') {
      final cid = body['cascadeId']?.toString() ?? '';
      final items = body['items'] as List<dynamic>? ?? const [];
      final prompt = items.isNotEmpty && items.first is Map
          ? (items.first as Map)['text']?.toString() ?? ''
          : '';
      final streamId = streamByCascade[cid];
      final callIndex = ++_sendSeq;
      final hadHistory = (stepsByCascade[cid]?.isNotEmpty ?? false);
      Future<void>(() async {
        try {
          if (replayStaleSnapshotAfterReuseSend &&
              hadHistory &&
              streamId != null) {
            // Simulate a delayed initial stream snapshot arriving AFTER sendDispatched.
            _emitStaleReplay(streamId, cid);
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          final reply = await onPrompt(profileId, cid, prompt, callIndex);
          if (streamId != null) {
            _emitReply(streamId, cid, reply);
          }
        } catch (e) {
          if (streamId != null) {
            _events.add(
              CoreEvent(
                type: 'streamMessage',
                raw: {
                  'type': 'streamMessage',
                  'streamId': streamId,
                  'payload': {
                    'update': {
                      'conversationId': cid,
                      'mainTrajectoryUpdate': {
                        'status': 'CASCADE_RUN_STATUS_ERROR',
                      },
                    },
                  },
                },
              ),
            );
          }
        }
      });
    }
    _events.add(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': data,
        },
      ),
    );
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) => _handleRpc(requestId, 'default', method, body);

  @override
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) => _handleRpc(requestId, profileId, method, body);

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final cid = body['conversationId']?.toString();
    if (cid != null) streamByCascade[cid] = streamId;
  }

  @override
  void poolStartStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final cid = body['conversationId']?.toString();
    if (cid != null) streamByCascade[cid] = streamId;
  }

  @override
  List<CoreEvent> pollEvents() {
    final out = List<CoreEvent>.of(_events);
    _events.clear();
    return out;
  }
}

ClientSettings _twoSwarmAccounts({String? workspaceUri}) => ClientSettings(
  activeAccountId: 'default',
  activeWorkspaceUri: workspaceUri,
  accounts: const [
    AccountProfile(
      id: 'default',
      appDataDir: 'antigravity',
      label: 'Lead',
      email: 'lead@example.com',
      planName: 'Google AI Pro',
      isPro: true,
    ),
    AccountProfile(
      id: 'acc_2',
      appDataDir: 'antigravity',
      label: 'Peer 2',
      email: 'peer2@example.com',
      planName: 'Google AI Pro',
      isPro: true,
      isolated: true,
    ),
  ],
);

Future<({int exitCode, String stdout, String stderr})> _runRealGit(
  List<String> args,
) async {
  final res = await Process.run(
    'git',
    args,
    environment: const {
      'GIT_AUTHOR_NAME': 'Swarm Test',
      'GIT_AUTHOR_EMAIL': 'swarm@test.local',
      'GIT_COMMITTER_NAME': 'Swarm Test',
      'GIT_COMMITTER_EMAIL': 'swarm@test.local',
    },
  );
  return (
    exitCode: res.exitCode,
    stdout: res.stdout.toString(),
    stderr: res.stderr.toString(),
  );
}

Future<Directory> _initTempGitRepo() async {
  final dir = await Directory.systemTemp.createTemp('agy_swarm_git_');
  addTearDown(() async {
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });
  expect((await _runRealGit(['init', '-b', 'main', dir.path])).exitCode, 0);
  expect(
    (await _runRealGit(['-C', dir.path, 'config', 'core.autocrlf', 'false']))
        .exitCode,
    0,
  );
  await File(p.join(dir.path, 'README.md')).writeAsString('initial\n');
  expect((await _runRealGit(['-C', dir.path, 'add', '-A'])).exitCode, 0);
  expect(
    (await _runRealGit(['-C', dir.path, 'commit', '-m', 'init'])).exitCode,
    0,
  );
  return dir;
}

void main() {
  test(
    'extractSwarmMentions ignores emails, self-mentions, and markdown code spans',
    () {
      const roster = ['node-1', 'node-2', 'node-3'];
      final mentions = extractSwarmMentions(
        'Contact user@node-2.com or see `@all` and ```\n@node-3\n```.\n'
        '@node-1 checking in; @node-2 please verify this!',
        validRosterNames: roster,
        excludeSelf: 'node-1',
      );
      expect(mentions, ['node-2']);

      final allTargets = resolveSwarmMentionTargets(
        ['all'],
        rosterOrder: roster,
        excludeSelf: 'node-1',
      );
      expect(allTargets, ['node-2', 'node-3']);
    },
  );

  test(
    'Swarm routes @mentions across peers in existing cascades and supports user board follow-ups',
    () async {
      var node2Turns = 0;
      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(),
        onPrompt: (profileId, cid, prompt, _) {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'Backend', 'prompt': 'Inspect backend'},
              {'title': 'UI', 'prompt': 'Inspect UI'},
            ]);
          }
          if (prompt.contains('Synthesize them into one clear')) {
            return 'Swarm synthesis complete.';
          }
          if (profileId == 'default') {
            return 'Found root cause in backend. @node-2 please check UI binding.';
          }
          node2Turns++;
          if (node2Turns == 1) {
            return 'UI initial audit done.';
          }
          if (prompt.contains('User]:')) {
            return 'Verified follow-up from user!';
          }
          return 'Checked UI binding per @node-1 — all aligned.';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      try {
        expect(ctrl.harness.mode, HarnessMode.swarm);
        await ctrl.harness.startRun('Fix sync crash');

        expect(ctrl.harness.phase, HarnessPhase.completed);
        expect(ctrl.harness.activeRosterNames, ['node-1', 'node-2']);

        // @node-2 ran initial turn + 1 follow-up woken by @node-1 in the SAME cascadeId!
        expect(node2Turns, 2);
        final node2Starts = backend.rpcLog
            .where((r) => r.profileId == 'acc_2' && r.method == 'StartCascade')
            .toList();
        expect(node2Starts, hasLength(1));

        final node2Sends = backend.rpcLog
            .where(
              (r) =>
                  r.profileId == 'acc_2' &&
                  r.method == 'SendUserCascadeMessage',
            )
            .toList();
        expect(node2Sends, hasLength(2));
        expect(
          node2Sends[0].body['cascadeId'],
          node2Sends[1].body['cascadeId'],
        );

        // User posts a targeted message directly to @node-2 on the live board.
        expect(ctrl.harness.canPostBoardMessage, isTrue);
        await ctrl.harness.postBoardMessage('@node-2 double check retries');
        expect(node2Turns, 3);
        expect(
          backend.rpcLog
              .where(
                (r) => r.profileId == 'acc_2' && r.method == 'StartCascade',
              )
              .length,
          1,
        );
        expect(
          ctrl.harness.boardMessages.any(
            (m) => m.author == 'node-2' && m.body.contains('Verified follow-up'),
          ),
          isTrue,
        );
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'Silent auto-copy auto-cleans untouched copies and auto-merges clean edits',
    () async {
      final repo = await _initTempGitRepo();
      final wsUri = pathToFileUri(repo.path);
      final worktreesSeen = <String, String>{};

      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(workspaceUri: wsUri),
        onPrompt: (profileId, cid, prompt, _) async {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'Edit file', 'prompt': 'Write feature.txt'},
              {'title': 'Read only', 'prompt': 'Inspect README'},
            ]);
          }
          if (prompt.contains('Synthesize them into one clear')) {
            return 'All done.';
          }
          // Only @node-1 (default) writes a file in its silent auto-copy;
          // @node-2 (acc_2) leaves its copy untouched.
          final wtPath = worktreesSeen[profileId];
          if (profileId == 'default' && wtPath != null) {
            await File(
              p.join(wtPath, 'feature.txt'),
            ).writeAsString('from node-1\n');
            return 'Created feature.txt cleanly.';
          }
          return 'Inspected README, no edits needed.';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      final harness = AccountHarnessOrchestrator(
        ctrl,
        gitRunner: _runRealGit,
      );
      try {
        harness.setAutoSleepMinutes(0);
        // Capture worktree paths as slices receive them.
        harness.addListener(() {
          for (final s in harness.slices) {
            if (s.worktreePath != null && s.worktreePath!.isNotEmpty) {
              worktreesSeen[s.profileId] = s.worktreePath!;
            }
          }
        });

        await harness.startRun('Add feature.txt and inspect README');

        expect(harness.phase, HarnessPhase.completed);
        expect(worktreesSeen.keys, containsAll(['default', 'acc_2']));

        // File written by @node-1 in its silent worktree was auto-merged into repo!
        final mergedFile = File(p.join(repo.path, 'feature.txt'));
        expect(await mergedFile.exists(), isTrue);
        expect(await mergedFile.readAsString(), 'from node-1\n');

        // Both the empty worktree (@node-2) and the auto-merged worktree (@node-1)
        // were silently removed so no stale copies remain.
        expect(harness.knownWorktrees, isEmpty);
        expect(harness.unmergedWorktrees, isEmpty);
        expect(
          harness.boardMessages.any(
            (m) => m.isSystem && m.body.contains('Auto-merged changes'),
          ),
          isTrue,
        );
      } finally {
        await harness.cleanupWorktrees(force: true);
        harness.dispose();
        ctrl.dispose();
      }
    },
  );

  test(
    'Silent auto-copy warns on dirty main tree and preserves edits once explicitly allowed',
    () async {
      final repo = await _initTempGitRepo();
      await File(p.join(repo.path, 'README.md')).writeAsString('user WIP\n');
      final wsUri = pathToFileUri(repo.path);
      String? node1Worktree;

      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(workspaceUri: wsUri),
        onPrompt: (profileId, cid, prompt, _) async {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'Edit file', 'prompt': 'Write draft.txt'},
              {'title': 'Inspect', 'prompt': 'Check'},
            ]);
          }
          if (prompt.contains('Synthesize them into one clear')) {
            return 'Done with pending edits.';
          }
          if (profileId == 'default' && node1Worktree != null) {
            await File(
              p.join(node1Worktree!, 'draft.txt'),
            ).writeAsString('preserved\n');
          }
          return 'Finished.';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      final harness = AccountHarnessOrchestrator(ctrl, gitRunner: _runRealGit);
      try {
        harness.setAutoSleepMinutes(0);
        harness.addListener(() {
          for (final s in harness.slices) {
            if (s.profileId == 'default' && s.worktreePath != null) {
              node1Worktree = s.worktreePath;
            }
          }
        });

        // First call stops at dirty-tree preflight without running workers.
        await harness.startRun('Draft changes');
        expect(harness.dirtyWorktreeWarning, isNotNull);
        expect(harness.phase, HarnessPhase.idle);

        // Explicit confirmation proceeds using isolated HEAD copies and keeps WIP safe.
        await harness.startRun('Draft changes', allowDirtyWorktree: true);
        expect(harness.dirtyWorktreeWarning, isNull);
        expect(harness.phase, HarnessPhase.completed);
        // Untouched @node-2 copy was cleaned, while @node-1's unmerged edits stay safe.
        expect(harness.unmergedWorktrees, hasLength(1));
        expect(harness.unmergedWorktrees.single.profileId, 'default');
        // User's uncommitted edit in main tree was not touched.
        expect(
          await File(p.join(repo.path, 'README.md')).readAsString(),
          'user WIP\n',
        );
      } finally {
        await harness.cleanupWorktrees(force: true);
        harness.dispose();
        ctrl.dispose();
      }
    },
  );

  test(
    'Swarm fails closed without write RPCs when worktree creation fails (non-git workspace)',
    () async {
      final nonGitDir = await Directory.systemTemp.createTemp('swarm_nongit_');
      addTearDown(() async {
        if (await nonGitDir.exists()) {
          await nonGitDir.delete(recursive: true);
        }
      });
      final wsUri = pathToFileUri(nonGitDir.path);
      final workerPrompts = <String>[];

      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(workspaceUri: wsUri),
        onPrompt: (profileId, cid, prompt, _) async {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'Edit A', 'prompt': 'Modify a.txt'},
              {'title': 'Edit B', 'prompt': 'Modify b.txt'},
            ]);
          }
          workerPrompts.add(prompt);
          return 'Should never run';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      final harness = AccountHarnessOrchestrator(ctrl, gitRunner: _runRealGit);
      try {
        harness.setAutoSleepMinutes(0);
        await harness.startRun('Edit non-git directory');

        expect(workerPrompts, isEmpty);
        expect(
          harness.slices.every((s) => s.status == HarnessNodeRunStatus.failed),
          isTrue,
        );
        expect(harness.outcome, HarnessRunOutcome.failed);
      } finally {
        await harness.cleanupWorktrees(force: true);
        harness.dispose();
        ctrl.dispose();
      }
    },
  );

  test(
    'Swarm never auto-merges partial edits from a failed worker and preserves them',
    () async {
      final repo = await _initTempGitRepo();
      final wsUri = pathToFileUri(repo.path);
      String? node1Worktree;

      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(workspaceUri: wsUri),
        onPrompt: (profileId, cid, prompt, _) async {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'Risky edit', 'prompt': 'Edit half.txt'},
              {'title': 'Check', 'prompt': 'Inspect'},
            ]);
          }
          if (prompt.contains('Synthesize them into one clear')) {
            return 'Partial summary.';
          }
          if (profileId == 'default' && node1Worktree != null) {
            await File(
              p.join(node1Worktree!, 'half.txt'),
            ).writeAsString('incomplete work\n');
            throw StateError('worker crashed mid-edit');
          }
          return 'Inspection ok.';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      final harness = AccountHarnessOrchestrator(ctrl, gitRunner: _runRealGit);
      try {
        harness.setAutoSleepMinutes(0);
        harness.setAutoFailover(false);
        harness.addListener(() {
          for (final s in harness.slices) {
            if (s.profileId == 'default' && s.worktreePath != null) {
              node1Worktree = s.worktreePath;
            }
          }
        });

        await harness.startRun('Run risky edit');

        // Incomplete edit from failed worker must NOT land in main repo.
        expect(await File(p.join(repo.path, 'half.txt')).exists(), isFalse);
        // Its worktree must be preserved for inspection, not auto-deleted.
        expect(harness.unmergedWorktrees, hasLength(1));
        expect(harness.unmergedWorktrees.single.profileId, 'default');
      } finally {
        await harness.cleanupWorktrees(force: true);
        harness.dispose();
        ctrl.dispose();
      }
    },
  );

  test(
    'Reused cascade ignores delayed stale stream snapshot arriving after SendUserCascadeMessage',
    () async {
      var node2Turns = 0;
      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(),
        replayStaleSnapshotAfterReuseSend: true,
        onPrompt: (profileId, cid, prompt, _) {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'Backend', 'prompt': 'Inspect backend'},
              {'title': 'UI', 'prompt': 'Inspect UI'},
            ]);
          }
          if (prompt.contains('Synthesize them into one clear')) {
            return 'Synthesis done.';
          }
          if (profileId == 'default') {
            return 'Backend found issue. @node-2 verify fresh reply.';
          }
          node2Turns++;
          if (node2Turns == 1) {
            return 'STALE_INITIAL_UI_REPLY';
          }
          return 'FRESH_SECOND_TURN_REPLY';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      try {
        await ctrl.harness.startRun('Verify reused cascade snapshot guard');
        expect(ctrl.harness.phase, HarnessPhase.completed);
        expect(node2Turns, 2);
        final node2BoardBodies = ctrl.harness.boardMessages
            .where((m) => m.author == 'node-2')
            .map((m) => m.body)
            .toList();
        expect(node2BoardBodies, [
          'STALE_INITIAL_UI_REPLY',
          'FRESH_SECOND_TURN_REPLY',
        ]);
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'Board follow-up after clean auto-merge recreates isolated worktree and disables posting in history view',
    () async {
      final repo = await _initTempGitRepo();
      final wsUri = pathToFileUri(repo.path);
      final worktreesSeen = <String, String>{};
      var node1Round = 0;

      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(workspaceUri: wsUri),
        onPrompt: (profileId, cid, prompt, _) async {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'Edit 1', 'prompt': 'Write first.txt'},
              {'title': 'Read', 'prompt': 'Inspect'},
            ]);
          }
          if (prompt.contains('Synthesize them into one clear')) {
            return 'Done.';
          }
          if (profileId == 'default') {
            node1Round++;
            final wt = worktreesSeen['default'];
            expect(wt, isNotNull);
            expect(await Directory(wt!).exists(), isTrue);
            if (node1Round == 1) {
              await File(p.join(wt, 'first.txt')).writeAsString('v1\n');
              return 'Wrote first.txt';
            }
            await File(p.join(wt, 'second.txt')).writeAsString('v2\n');
            return 'Wrote second.txt in recreated worktree';
          }
          return 'Inspected.';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      final harness = AccountHarnessOrchestrator(ctrl, gitRunner: _runRealGit);
      try {
        harness.setAutoSleepMinutes(0);
        harness.addListener(() {
          for (final s in harness.slices) {
            if (s.worktreePath != null && s.worktreePath!.isNotEmpty) {
              worktreesSeen[s.profileId] = s.worktreePath!;
            }
          }
        });

        await harness.startRun('Create first.txt');
        expect(harness.phase, HarnessPhase.completed);
        expect(await File(p.join(repo.path, 'first.txt')).exists(), isTrue);
        final firstWorktree = worktreesSeen['default']!;
        expect(await Directory(firstWorktree).exists(), isFalse);

        // Follow-up must recreate an isolated worktree and start a fresh cascade.
        final startsBefore = backend.rpcLog
            .where((r) => r.profileId == 'default' && r.method == 'StartCascade')
            .length;
        await harness.postBoardMessage('@node-1 now create second.txt');
        expect(harness.phase, HarnessPhase.completed);
        expect(await File(p.join(repo.path, 'second.txt')).exists(), isTrue);
        final startsAfter = backend.rpcLog
            .where((r) => r.profileId == 'default' && r.method == 'StartCascade')
            .length;
        expect(startsAfter, greaterThan(startsBefore));

        // Viewing history disables board posting.
        expect(harness.runHistory, isNotEmpty);
        harness.loadHistoryRun(harness.runHistory.first);
        expect(harness.isViewingHistory, isTrue);
        expect(harness.canPostBoardMessage, isFalse);
      } finally {
        await harness.cleanupWorktrees(force: true);
        harness.dispose();
        ctrl.dispose();
      }
    },
  );

  test(
    'Cancelling during auto-integrate aborts merge before touching main repo',
    () async {
      final repo = await _initTempGitRepo();
      final wsUri = pathToFileUri(repo.path);
      String? node1Worktree;
      late AccountHarnessOrchestrator harness;
      var cancelledDuringIntegrate = false;
      Future<void>? cancelFuture;

      Future<({int exitCode, String stdout, String stderr})> cancellingGit(
        List<String> args,
      ) async {
        // Trigger cancel right when auto-integrate begins committing/merging.
        if (!cancelledDuringIntegrate && args.contains('commit')) {
          cancelledDuringIntegrate = true;
          cancelFuture = harness.cancelRun();
        }
        return _runRealGit(args);
      }

      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(workspaceUri: wsUri),
        onPrompt: (profileId, cid, prompt, _) async {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'Edit', 'prompt': 'Write cancel.txt'},
              {'title': 'Inspect', 'prompt': 'Check'},
            ]);
          }
          if (prompt.contains('Synthesize them into one clear')) {
            return 'Done.';
          }
          if (profileId == 'default' && node1Worktree != null) {
            await File(
              p.join(node1Worktree!, 'cancel.txt'),
            ).writeAsString('should not merge\n');
            return 'Wrote cancel.txt';
          }
          return 'Inspected.';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      harness = AccountHarnessOrchestrator(ctrl, gitRunner: cancellingGit);
      try {
        harness.setAutoSleepMinutes(0);
        harness.addListener(() {
          for (final s in harness.slices) {
            if (s.profileId == 'default' && s.worktreePath != null) {
              node1Worktree = s.worktreePath;
            }
          }
        });

        await harness.startRun('Write cancel.txt');
        await cancelFuture;
        expect(cancelledDuringIntegrate, isTrue);
        expect(harness.phase, HarnessPhase.cancelled);
        expect(await File(p.join(repo.path, 'cancel.txt')).exists(), isFalse);
      } finally {
        await harness.cleanupWorktrees(force: true);
        harness.dispose();
        ctrl.dispose();
      }
    },
  );

  test(
    'Indirect @mention in board follow-up recreates cleaned worktree and propagates peer failure to outcome',
    () async {
      final repo = await _initTempGitRepo();
      final wsUri = pathToFileUri(repo.path);
      final worktreesSeen = <String, String>{};
      var node2FollowupCount = 0;

      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(workspaceUri: wsUri),
        onPrompt: (profileId, cid, prompt, _) async {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'A', 'prompt': 'Initial A'},
              {'title': 'B', 'prompt': 'Initial B'},
            ]);
          }
          if (prompt.contains('Synthesize them into one clear')) {
            return 'Initial done.';
          }
          if (profileId == 'default') {
            if (prompt.contains('ask B to fail')) {
              return 'Delegating to @node-2: trigger failure now';
            }
            if (prompt.contains('ask B to write indirect')) {
              return 'Delegating to @node-2: please create indirect.txt';
            }
            return 'Initial A ok.';
          }
          // acc_2 (@node-2)
          if (prompt.contains('trigger failure now')) {
            throw StateError('indirect peer failed');
          }
          if (prompt.contains('create indirect.txt')) {
            node2FollowupCount++;
            final wt = worktreesSeen['acc_2'];
            expect(wt, isNotNull);
            expect(await Directory(wt!).exists(), isTrue);
            await File(p.join(wt, 'indirect.txt')).writeAsString('from B\n');
            return 'Created indirect.txt cleanly.';
          }
          return 'Initial B ok.';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      final harness = AccountHarnessOrchestrator(ctrl, gitRunner: _runRealGit);
      try {
        harness.setAutoSleepMinutes(0);
        harness.setAutoFailover(false);
        harness.addListener(() {
          for (final s in harness.slices) {
            if (s.worktreePath != null && s.worktreePath!.isNotEmpty) {
              worktreesSeen[s.profileId] = s.worktreePath!;
            }
          }
        });

        await harness.startRun('Initial swarm');
        expect(harness.phase, HarnessPhase.completed);
        expect(harness.knownWorktrees, isEmpty);

        // User addresses @node-1 only; @node-1 indirectly mentions @node-2 whose worktree was cleaned.
        await harness.postBoardMessage('@node-1 ask B to write indirect');
        expect(harness.phase, HarnessPhase.completed);
        expect(harness.outcome, HarnessRunOutcome.success);
        expect(node2FollowupCount, 1);
        expect(await File(p.join(repo.path, 'indirect.txt')).exists(), isTrue);
        expect(harness.knownWorktrees, isEmpty);

        // User addresses @node-1 only; @node-1 mentions @node-2 which fails -> outcome must be partial, not success.
        await harness.postBoardMessage('@node-1 ask B to fail');
        expect(harness.phase, HarnessPhase.completed);
        expect(harness.outcome, HarnessRunOutcome.partial);
      } finally {
        await harness.cleanupWorktrees(force: true);
        harness.dispose();
        ctrl.dispose();
      }
    },
  );

  test(
    'cancelRun waits for in-flight git merge and skips subsequent worktree remove',
    () async {
      final repo = await _initTempGitRepo();
      final wsUri = pathToFileUri(repo.path);
      String? node1Worktree;
      final mergeStarted = Completer<void>();
      final releaseMerge = Completer<void>();
      var removeAfterCancel = false;
      var cancelIssued = false;

      Future<({int exitCode, String stdout, String stderr})> delayedMergeGit(
        List<String> args,
      ) async {
        if (args.contains('merge') && !mergeStarted.isCompleted) {
          mergeStarted.complete();
          await releaseMerge.future;
        }
        if (cancelIssued && args.contains('worktree') && args.contains('remove')) {
          removeAfterCancel = true;
        }
        return _runRealGit(args);
      }

      final backend = _SwarmTestBackend(
        settings: _twoSwarmAccounts(workspaceUri: wsUri),
        onPrompt: (profileId, cid, prompt, _) async {
          if (prompt.contains('Split the following user request')) {
            return jsonEncode([
              {'title': 'Edit', 'prompt': 'Write inflight.txt'},
              {'title': 'Read', 'prompt': 'Check'},
            ]);
          }
          if (prompt.contains('Synthesize them into one clear')) {
            return 'Done.';
          }
          if (profileId == 'default' && node1Worktree != null) {
            await File(
              p.join(node1Worktree!, 'inflight.txt'),
            ).writeAsString('in flight\n');
            return 'Wrote inflight.txt';
          }
          return 'Checked.';
        },
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      final harness = AccountHarnessOrchestrator(
        ctrl,
        gitRunner: delayedMergeGit,
      );
      try {
        harness.setAutoSleepMinutes(0);
        harness.addListener(() {
          for (final s in harness.slices) {
            if (s.profileId == 'default' && s.worktreePath != null) {
              node1Worktree = s.worktreePath;
            }
          }
        });

        final runFuture = harness.startRun('Write inflight.txt');
        await mergeStarted.future;

        // Cancel while git merge is actively in flight.
        cancelIssued = true;
        var cancelCompleted = false;
        final cancelFuture = harness.cancelRun().then((_) {
          cancelCompleted = true;
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        // cancelRun must wait for the in-flight integration before finalizing.
        expect(cancelCompleted, isFalse);

        releaseMerge.complete();
        await Future.wait([runFuture, cancelFuture]);

        expect(harness.phase, HarnessPhase.cancelled);
        expect(removeAfterCancel, isFalse);
      } finally {
        await harness.cleanupWorktrees(force: true);
        harness.dispose();
        ctrl.dispose();
      }
    },
  );

  testWidgets('AccountHarnessPanel renders live Swarm Board and mention chips', (
    tester,
  ) async {
    final backend = _SwarmTestBackend(
      settings: _twoSwarmAccounts(),
      onPrompt: (_, _, prompt, _) => prompt.contains('Split')
          ? jsonEncode([
              {'title': 'Backend', 'prompt': 'A'},
              {'title': 'Frontend', 'prompt': 'B'},
            ])
          : 'Done cleanly.',
    );
    final ctrl = createHermeticController(backend: backend);
    await tester.runAsync(() async {
      await ctrl.initialize();
      ctrl.harness.setAutoSleepMinutes(0);
      await ctrl.harness.startRun('Build swarm UI');
    });
    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: SizedBox(
              width: 440,
              height: 900,
              child: AccountHarnessPanel(controller: ctrl),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Repultion Swarm'), findsOneWidget);
      expect(find.text('Swarm Board'), findsOneWidget);
      expect(find.text('@all'), findsWidgets);
      expect(find.text('Build swarm UI'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      ctrl.dispose();
    }
  });
}
