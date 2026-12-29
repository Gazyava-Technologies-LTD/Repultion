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
  }) : super(
         nativeLoaded: false,
         serverState: 'running',
         initialSettings: settings,
       );

  final _SwarmReplyBuilder onPrompt;
  final Map<String, ServerStatus> workers = {};
  final Map<String, String> streamByCascade = {};
  final Map<String, int> stepIndexByCascade = {};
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
                  'steps': [
                    {
                      'status': 'CORTEX_STEP_STATUS_DONE',
                      'plannerResponse': {'response': text},
                    },
                  ],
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
      Future<void>(() async {
        final reply = await onPrompt(profileId, cid, prompt, callIndex);
        if (streamId != null) {
          _emitReply(streamId, cid, reply);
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
    'Silent auto-copy preserves edits when main tree is dirty without blocking startup',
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

        await harness.startRun('Draft changes');

        // Startup was not blocked by a dirty-tree warning.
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
