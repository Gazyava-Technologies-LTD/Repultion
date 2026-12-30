import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/account_harness_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ClusterBackend extends FakeNativeBackend {
  _ClusterBackend({
    required ClientSettings settings,
    this.unauthenticatedProfiles = const {},
    this.exhaustedQuotaProfiles = const {},
    this.rateLimitedProfiles = const {},
    this.waitingProfiles = const {},
    this.omitStartCascadeTrajectoryId = false,
  }) : super(
          nativeLoaded: false,
          serverState: 'running',
          initialSettings: settings,
        );

  final Set<String> unauthenticatedProfiles;
  final Set<String> exhaustedQuotaProfiles;
  final Set<String> rateLimitedProfiles;
  final Set<String> waitingProfiles;
  final bool omitStartCascadeTrajectoryId;

  final Map<String, ServerStatus> workers = {};
  final List<({String profileId, String method, Map<String, dynamic> body})>
      rpcLog = [];
  final Map<String, String> cascadeToProfile = {};
  final Map<String, String> streamByCascade = {};
  final Map<String, String> waitingPromptByCascade = {};
  final List<CoreEvent> _events = [];
  int _cascadeSeq = 0;

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    final st = ServerStatus(
      state: 'running',
      port: 9000 + workers.length + 1,
      pid: 5000 + workers.length + 1,
    );
    workers[profileId] = st;
    _events.add(CoreEvent(
      type: 'poolWorkerStatus',
      raw: {
        'type': 'poolWorkerStatus',
        'profileId': profileId,
        'status': {
          'state': st.state,
          'port': st.port,
          'pid': st.pid,
        },
      },
    ));
    return st;
  }

  @override
  ServerStatus poolStopWorker(String profileId) {
    workers.remove(profileId);
    return const ServerStatus(state: 'stopped');
  }

  @override
  void poolStopAll() {
    workers.clear();
  }

  @override
  Map<String, ServerStatus> poolStatuses() => Map.unmodifiable(workers);

  void _emitCompletion(String streamId, String cid, String reply) {
    _events.add(CoreEvent(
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
                'indices': [0, 1],
                'steps': [
                  {
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'runCommand': {'commandLine': 'flutter analyze'},
                  },
                  {
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'plannerResponse': {'response': reply},
                  },
                ],
              },
            },
          },
        },
      },
    ));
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
      if (unauthenticatedProfiles.contains(profileId)) {
        data = {
          'authStatus': {
            'hasValidAuth': false,
            'needsLogin': true,
            'uiMessage': 'Token expired',
          },
        };
      } else {
        data = {
          'authStatus': {'hasValidAuth': true},
        };
      }
    } else if (method == 'RetrieveUserQuotaSummary') {
      if (exhaustedQuotaProfiles.contains(profileId)) {
        data = {
          'groups': [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {'label': '5h limit', 'remainingFraction': 0.0},
              ],
            },
          ],
        };
      } else {
        data = {
          'groups': [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {'window': '5h', 'label': '5h limit', 'remainingFraction': 0.85},
              ],
            },
          ],
        };
      }
    } else if (method == 'StartCascade') {
      final cid = 'cid_${profileId}_${++_cascadeSeq}';
      cascadeToProfile[cid] = profileId;
      data = omitStartCascadeTrajectoryId
          ? {'cascadeId': cid}
          : {'cascadeId': cid, 'trajectoryId': 'traj_$cid'};
    } else if (method == 'GetCascadeTrajectory') {
      data = {
        'trajectory': {
          'trajectoryId': 'lookup_traj_${body['cascadeId'] ?? ''}',
        },
      };
    } else if (method == 'SendUserCascadeMessage') {
      final cid = body['cascadeId']?.toString() ?? '';
      final items = body['items'] as List<dynamic>? ?? const [];
      final text = items.isNotEmpty && items.first is Map
          ? (items.first as Map)['text']?.toString() ?? ''
          : '';
      if (rateLimitedProfiles.contains(profileId) &&
          !text.contains('Split the following') &&
          !text.contains('Synthesize them')) {
        _events.add(CoreEvent(
          type: 'rpcResult',
          raw: {
            'type': 'rpcResult',
            'requestId': requestId,
            'ok': false,
            'error': '429 RESOURCE_EXHAUSTED: rate limit exceeded',
          },
        ));
        return;
      }

      final streamId = streamByCascade[cid];
      if (streamId != null) {
        if (waitingProfiles.contains(profileId) &&
            !text.contains('Split the following') &&
            !text.contains('Synthesize them')) {
          waitingPromptByCascade[cid] = text;
          _events.add(CoreEvent(
            type: 'streamMessage',
            raw: {
              'type': 'streamMessage',
              'streamId': streamId,
              'payload': {
                'update': {
                  'conversationId': cid,
                  'mainTrajectoryUpdate': {
                    'status': 'CASCADE_RUN_STATUS_WAITING',
                    'stepsUpdate': {
                      'indices': [0],
                      'steps': [
                        {
                          'status': 'CORTEX_STEP_STATUS_WAITING',
                          'runCommand': {'commandLine': 'git status'},
                          'requestedInteraction': {
                            'runCommand': <String, dynamic>{},
                          },
                        },
                      ],
                    },
                  },
                },
              },
            },
          ));
        } else {
          String reply;
          if (text.contains('Split the following user request')) {
            reply = jsonEncode([
              {'title': 'Security Audit', 'prompt': 'Check security issues'},
              {'title': 'Perf Audit', 'prompt': 'Check performance hotspots'},
              {'title': 'UI Audit', 'prompt': 'Check UI layout issues'},
            ]);
          } else if (text.contains('Synthesize them into one clear')) {
            reply = 'Unified Cluster Report: Security + Perf + UI verified.';
          } else {
            reply = 'Output from $profileId for "$text"';
          }
          _emitCompletion(streamId, cid, reply);
        }
      }
    } else if (method == 'HandleCascadeUserInteraction') {
      final cid = body['cascadeId']?.toString() ?? '';
      final streamId = streamByCascade[cid];
      final origPrompt = waitingPromptByCascade.remove(cid) ?? 'approved task';
      if (streamId != null) {
        _emitCompletion(streamId, cid, 'Approved output from $profileId ($origPrompt)');
      }
    }

    _events.add(CoreEvent(
      type: 'rpcResult',
      raw: {
        'type': 'rpcResult',
        'requestId': requestId,
        'ok': true,
        'data': data,
      },
    ));
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    _handleRpc(requestId, 'default', method, body);
  }

  @override
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    _handleRpc(requestId, profileId, method, body);
  }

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

ClientSettings _threeAccountSettings() => const ClientSettings(
      activeAccountId: 'default',
      activeWorkspaceUri: 'file:///d:/Repo/Repultion',
      accounts: [
        AccountProfile(
          id: 'default',
          appDataDir: 'antigravity',
          label: 'Ultra Lead',
          email: 'lead@example.com',
          planName: 'Google AI Ultra',
          isPro: true,
        ),
        AccountProfile(
          id: 'acc_2',
          appDataDir: 'antigravity',
          label: 'Worker 2',
          email: 'w2@example.com',
          planName: 'Google AI Pro',
          isPro: true,
          isolated: true,
        ),
        AccountProfile(
          id: 'acc_3',
          appDataDir: 'antigravity',
          label: 'Worker 3',
          email: 'w3@example.com',
          planName: 'Google AI Pro',
          isPro: true,
          isolated: true,
        ),
      ],
    );

void main() {
  test('parseDecomposedSlices handles fenced JSON, numbered lists, and fallback padding', () {
    final fenced = parseDecomposedSlices(
      '```json\n[{"title":"A","prompt":"Do A"},{"title":"B","prompt":"Do B"}]\n```',
      2,
      'Original',
    );
    expect(fenced.map((e) => e.title), ['A', 'B']);
    expect(fenced.map((e) => e.prompt), ['Do A', 'Do B']);

    final numbered = parseDecomposedSlices(
      '1. **Backend**: Inspect Rust FFI\n2. **Frontend**: Inspect Flutter widgets',
      2,
      'Original',
    );
    expect(numbered[0].title, 'Backend');
    expect(numbered[1].title, 'Frontend');

    final padded = parseDecomposedSlices('unstructured text', 3, 'Audit repo');
    expect(padded, hasLength(3));
    expect(padded.every((s) => s.prompt.contains('Audit repo')), isTrue);
  });

  test('AccountHarnessOrchestrator decomposes with workspace context, runs 3 accounts in parallel, and synthesizes', () async {
    final backend = _ClusterBackend(settings: _threeAccountSettings());
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      expect(ctrl.harness.selectedAccounts, hasLength(3));
      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.readOnly);
      expect(ctrl.harness.workspaceMode, HarnessWorkspaceMode.readOnly);

      await ctrl.harness.startRun('Audit the whole codebase');

      expect(ctrl.harness.phase, HarnessPhase.completed);
      expect(ctrl.harness.slices, hasLength(3));
      expect(
        ctrl.harness.slices.every((s) => s.status == HarnessNodeRunStatus.completed),
        isTrue,
      );
      expect(
        ctrl.harness.slices.map((s) => s.title).toList(),
        ['Security Audit', 'Perf Audit', 'UI Audit'],
      );
      // Verify tool activity was captured on each worker slice.
      expect(ctrl.harness.slices.first.recentTools, isNotEmpty);
      expect(
        ctrl.harness.synthesizedOutput,
        'Unified Cluster Report: Security + Perf + UI verified.',
      );

      // Verify effectivePermissionPreset was forwarded to read-only workers.
      final sendCalls = backend.rpcLog
          .where((e) => e.method == 'SendUserCascadeMessage')
          .toList();
      expect(sendCalls, isNotEmpty);
      final workerSend = sendCalls.firstWhere((e) {
        final text = (((e.body['items'] as List).first) as Map)['text']
            .toString();
        return !text.contains('Split the following user request') &&
            !text.contains('Synthesize them into one clear');
      });
      final plannerCfg =
          (workerSend.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
      final permCfg = (plannerCfg['toolConfig'] as Map)['permissionConfig'] as Map;
      expect(
        permCfg['effectivePermissionPreset'],
        'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
      );

      // Verify decomposition prompt included workspace context.
      final decompText = (((sendCalls.first.body['items'] as List).first) as Map)['text']
          .toString();
      expect(decompText, contains('Repository / Workspace Context'));
      expect(decompText, contains('Repultion'));
    } finally {
      ctrl.dispose();
    }
  });

  test('Pre-flight excludes unauthenticated and quota-exhausted profiles before Auto-Split', () async {
    final backend = _ClusterBackend(
      settings: _threeAccountSettings(),
      unauthenticatedProfiles: {'acc_2'},
      exhaustedQuotaProfiles: {'acc_3'},
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      ctrl.harness.setMode(HarnessMode.autoSplit);
      await ctrl.harness.startRun('Inspect architecture');

      expect(ctrl.harness.phase, HarnessPhase.completed);
      expect(ctrl.harness.preflightNotes, hasLength(2));
      expect(
        ctrl.harness.slices.firstWhere((s) => s.profileId == 'acc_2').status,
        HarnessNodeRunStatus.failed,
      );
      expect(
        ctrl.harness.slices.firstWhere((s) => s.profileId == 'acc_3').status,
        HarnessNodeRunStatus.failed,
      );
      expect(
        ctrl.harness.slices.firstWhere((s) => s.profileId == 'default').status,
        HarnessNodeRunStatus.completed,
      );
    } finally {
      ctrl.dispose();
    }
  });

  test('WAITING status exposes pendingInteractionStep and Allow resumes node via HandleCascadeUserInteraction', () async {
    final backend = _ClusterBackend(
      settings: _threeAccountSettings(),
      waitingProfiles: {'acc_2'},
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);
      final runFuture = ctrl.harness.startRun('Run checks across modules');

      // Wait for acc_2 to enter WAITING state.
      await pumpUntil(
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );

      final waitingSlice = ctrl.harness.slices.firstWhere((s) => s.profileId == 'acc_2');
      expect(waitingSlice.status, HarnessNodeRunStatus.waiting);
      expect(waitingSlice.pendingInteractionStep, isNotNull);

      await ctrl.harness.respondToNodeInteraction('acc_2', allow: true);
      await runFuture;

      expect(ctrl.harness.phase, HarnessPhase.completed);
      final doneSlice = ctrl.harness.slices.firstWhere((s) => s.profileId == 'acc_2');
      expect(doneSlice.status, HarnessNodeRunStatus.completed);
      expect(doneSlice.outputText, contains('Approved output from acc_2'));
      expect(
        backend.rpcLog.any(
          (e) =>
              e.profileId == 'acc_2' &&
              e.method == 'HandleCascadeUserInteraction' &&
              (e.body['interaction'] as Map)['trajectoryId'] ==
                  'traj_${waitingSlice.cascadeId}' &&
              ((e.body['interaction'] as Map)['runCommand'] as Map)['confirm'] ==
                  true,
        ),
        isTrue,
      );
    } finally {
      ctrl.dispose();
    }
  });

  test('respondToNodeInteraction resolves trajectoryId via GetCascadeTrajectory and deduplicates in-flight clicks', () async {
    final backend = _ClusterBackend(
      settings: _threeAccountSettings(),
      waitingProfiles: {'acc_2'},
      omitStartCascadeTrajectoryId: true,
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);
      final runFuture = ctrl.harness.startRun('Verify cluster trajectory lookup');

      await pumpUntil(
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );

      final waitingSlice = ctrl.harness.slices.firstWhere(
        (s) => s.profileId == 'acc_2',
      );
      // Send two concurrent responses for the waiting node.
      final first = ctrl.harness.respondToNodeInteraction('acc_2', allow: true);
      final second = ctrl.harness.respondToNodeInteraction('acc_2', allow: false);
      expect(ctrl.harness.isNodeInteractionPending('acc_2'), isTrue);
      await Future.wait([first, second]);
      await runFuture;

      expect(ctrl.harness.isNodeInteractionPending('acc_2'), isFalse);
      expect(
        backend.rpcLog.any(
          (e) =>
              e.profileId == 'acc_2' &&
              e.method == 'GetCascadeTrajectory' &&
              e.body['cascadeId'] == waitingSlice.cascadeId,
        ),
        isTrue,
      );
      final interactionCalls = backend.rpcLog
          .where(
            (e) =>
                e.profileId == 'acc_2' &&
                e.method == 'HandleCascadeUserInteraction',
          )
          .toList();
      expect(interactionCalls, hasLength(1));
      expect(
        (interactionCalls.single.body['interaction'] as Map)['trajectoryId'],
        'lookup_traj_${waitingSlice.cascadeId}',
      );
    } finally {
      ctrl.dispose();
    }
  });

  test('Auto-failover reassigns 429 rate-limited slice to a healthy account automatically', () async {
    final backend = _ClusterBackend(
      settings: _threeAccountSettings(),
      rateLimitedProfiles: {'acc_2'},
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      ctrl.harness.setMode(HarnessMode.autoSplit);
      await ctrl.harness.startRun('Parallel audit with failover');

      expect(ctrl.harness.phase, HarnessPhase.completed);
      final reassigned = ctrl.harness.slices.firstWhere((s) => s.profileId == 'acc_2');
      expect(reassigned.status, HarnessNodeRunStatus.completed);
      expect(reassigned.reassignedFrom, 'w2@example.com');
      expect(reassigned.executedByProfileId, isNot('acc_2'));
      expect(reassigned.outputText, isNotEmpty);
    } finally {
      ctrl.dispose();
    }
  });

  test('Git worktree mode isolates per-node workspaces, merges branch, and cleans up', () async {
    final gitCalls = <List<String>>[];
    final backend = _ClusterBackend(settings: _threeAccountSettings());
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    final harness = AccountHarnessOrchestrator(
      ctrl,
      gitRunner: (args) async {
        gitCalls.add(args);
        if (args.contains('--show-toplevel')) {
          return (exitCode: 0, stdout: 'D:/Repo/Repultion\n', stderr: '');
        }
        if (args.contains('MERGE_HEAD')) {
          return (exitCode: 1, stdout: '', stderr: '');
        }
        if (args.contains('symbolic-ref')) {
          return (exitCode: 0, stdout: 'main\n', stderr: '');
        }
        if (args.contains('status') && args.contains('D:/Repo/Repultion')) {
          return (exitCode: 0, stdout: '', stderr: '');
        }
        if (args.contains('--short') || args.contains('--porcelain')) {
          return (exitCode: 0, stdout: ' M lib/main.dart\n', stderr: '');
        }
        if (args.contains('--stat')) {
          return (exitCode: 0, stdout: ' lib/main.dart | 2 +-\n', stderr: '');
        }
        return (exitCode: 0, stdout: 'ok\n', stderr: '');
      },
    );
    try {
      harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
      await harness.startRun('Refactor 3 modules in parallel');

      expect(harness.phase, HarnessPhase.completed);
      expect(harness.hasActiveWorktrees, isTrue);
      expect(
        gitCalls.where((c) => c.contains('worktree') && c.contains('add')).length,
        3,
      );
      expect(harness.slices.every((s) => s.worktreeBranch != null), isTrue);

      final mergeRes = await harness.mergeWorktreeSlice('acc_2');
      expect(mergeRes.ok, isTrue);
      expect(
        harness.slices.firstWhere((s) => s.profileId == 'acc_2').worktreeMerged,
        isTrue,
      );

      await harness.cleanupWorktrees();
      expect(harness.hasActiveWorktrees, isTrue);
      expect(
        gitCalls.where((c) => c.contains('worktree') && c.contains('remove')),
        isEmpty,
      );

      await harness.cleanupWorktrees(force: true);
      expect(harness.hasActiveWorktrees, isFalse);
      expect(
        gitCalls.where((c) => c.contains('worktree') && c.contains('remove')).length,
        3,
      );
    } finally {
      harness.dispose();
      ctrl.dispose();
    }
  });

  test('Auto-sleep immediately stops pool workers after run and history persists to disk', () async {
    final tmpDir = Directory.systemTemp.createTempSync('repultion-harness-hist-');
    addTearDown(() => tmpDir.deleteSync(recursive: true));
    final histFile = File('${tmpDir.path}${Platform.pathSeparator}cluster_history.json');

    final backend = _ClusterBackend(settings: _threeAccountSettings());
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    final harness1 = AccountHarnessOrchestrator(ctrl, historyFileOverride: histFile);
    try {
      harness1.setMode(HarnessMode.autoSplit);
      harness1.setAutoSleepMinutes(-1); // Immediately after run
      await harness1.startRun('Persist and auto-sleep');

      expect(harness1.phase, HarnessPhase.completed);
      // Pool workers were automatically powered off after completion.
      expect(backend.workers, isEmpty);
      final worker = ctrl.accounts.firstWhere((a) => a.id == 'acc_2');
      final bucket = ctrl.quotaForAccount(worker)!.groups.single.buckets.single;
      expect(bucket.window, '5h');
      expect(bucket.remainingFraction, 0.85);
      expect(backend.rpcLog.where((rpc) => rpc.profileId == worker.id &&
          rpc.method == 'RetrieveUserQuotaSummary'), hasLength(1));
      expect(histFile.existsSync(), isTrue);
      expect(harness1.runHistory, hasLength(1));

      // Reload history in a fresh orchestrator instance.
      final harness2 = AccountHarnessOrchestrator(ctrl, historyFileOverride: histFile);
      try {
        expect(harness2.runHistory, hasLength(1));
        expect(harness2.runHistory.first.prompt, 'Persist and auto-sleep');
        harness2.loadHistoryRun(harness2.runHistory.first);
        expect(harness2.synthesizedOutput, contains('Unified Cluster Report'));
      } finally {
        harness2.dispose();
      }
    } finally {
      harness1.dispose();
      ctrl.dispose();
    }
  });

  testWidgets('AccountHarnessPanel renders isolation modes, auto-sleep, and chat controls cleanly', (tester) async {
    final backend = _ClusterBackend(settings: _threeAccountSettings());
    final ctrl = createHermeticController(backend: backend);
    ctrl.updateClientSettings(_threeAccountSettings());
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
              height: 820,
              child: AccountHarnessPanel(controller: ctrl),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Repultion Swarm'), findsOneWidget);
      expect(find.text('Sleep: 5m'), findsOneWidget);
      expect(find.text('Read-Only'), findsNothing);
      expect(find.text('Worktrees'), findsNothing);
      expect(find.text('Shared'), findsNothing);
      expect(find.text('Custom'), findsNothing);
      expect(find.text('Broadcast'), findsNothing);
      expect(find.text('Auto-failover'), findsOneWidget);
      expect(find.text('@node-1'), findsOneWidget);
      expect(find.text('@node-2'), findsOneWidget);
      expect(find.text('@node-3'), findsOneWidget);
      expect(find.text('lead@example.com'), findsOneWidget);
      expect(find.text('w2@example.com'), findsOneWidget);
      expect(find.text('w3@example.com'), findsOneWidget);
      expect(find.text('Run Swarm (3x)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      ctrl.dispose();
    }
  });

  test('AccountHarness._ensureNodeRunning replaces an active quota probe worker with a full worker', () async {
    final backend = _ProbeAwareClusterBackend(settings: _threeAccountSettings());
    final ctrl = _ProbeTestClusterController(backend: backend);
    await ctrl.initialize();
    final harness = AccountHarnessOrchestrator(ctrl);
    try {
      backend.holdNextQuotaFor = 'acc_2';
      final probeRefresh = ctrl.refreshAccountQuotas(
        force: true,
        probeSleeping: true,
      );
      // Wait for probe worker to start and reach held RetrieveUserQuotaSummary.
      await pumpUntil(() => backend.heldQuota != null);
      expect(backend.heldQuota, isNotNull);
      expect(ctrl.isQuotaProbeWorker('acc_2'), isTrue);
      expect(ctrl.poolWorkerStatusFor('acc_2').isRunning, isTrue);
      final probePid = ctrl.poolWorkerStatusFor('acc_2').pid;

      // Powering on via AccountHarness must not reuse the sidecar-less probe;
      // it stops the probe and starts a full sidecar-enabled worker.
      await harness.powerOnNode('acc_2');
      expect(ctrl.isQuotaProbeWorker('acc_2'), isFalse);
      expect(ctrl.poolWorkerStatusFor('acc_2').isRunning, isTrue);
      expect(ctrl.poolWorkerStatusFor('acc_2').pid, isNot(probePid));
      expect(backend.fullWorkerStarts, contains('acc_2'));
      final fullPid = ctrl.poolWorkerStatusFor('acc_2').pid;

      backend.deliverHeldQuota();
      await probeRefresh;

      // Probe completion must leave the Cluster's full worker running.
      expect(ctrl.poolWorkerStatusFor('acc_2').isRunning, isTrue);
      expect(ctrl.poolWorkerStatusFor('acc_2').pid, fullPid);
    } finally {
      harness.dispose();
      ctrl.dispose();
    }
  });

  test('Cluster StartCascade sends enum requestedModel and SendUserCascadeMessage sends ModelOrAlias', () async {
    final settings = _threeAccountSettings().copyWith(
      selectedModel: 'MODEL_PLACEHOLDER_M37',
    );
    final backend = _ClusterBackend(settings: settings);
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      ctrl.harness.setMode(HarnessMode.broadcast);
      ctrl.harness.setIncludeWorkspaceContext(false);
      ctrl.harness.setAttachWorkspaceToWorkers(false);
      ctrl.harness.setNodeModelOverride('acc_2', 'MODEL_ALIAS_FAST');
      ctrl.harness.toggleProfileSelected('acc_3');

      await ctrl.harness.startRun('Check requestedModel wire format');
      expect(ctrl.harness.phase, HarnessPhase.completed);

      final startCalls = backend.rpcLog
          .where((e) => e.method == 'StartCascade')
          .toList();
      // 2 worker turns + 1 synthesis turn on the lead account.
      expect(startCalls, hasLength(3));
      for (final call in startCalls) {
        expect(call.body['requestedModel'], isNot(isA<Map>()));
      }

      final enumStarts = startCalls
          .where((e) => e.profileId == 'default')
          .toList();
      expect(enumStarts, hasLength(2));
      for (final enumStart in enumStarts) {
        expect(
          enumStart.body['source'],
          'CORTEX_TRAJECTORY_SOURCE_CASCADE_CLIENT',
        );
        expect(
          enumStart.body['trajectoryType'],
          'CORTEX_TRAJECTORY_TYPE_CASCADE',
        );
        expect(enumStart.body['requestedModel'], 'MODEL_PLACEHOLDER_M37');
      }

      // Alias-only models must not be sent in StartCascade's enum requestedModel.
      final aliasStart = startCalls.firstWhere((e) => e.profileId == 'acc_2');
      expect(aliasStart.body.containsKey('requestedModel'), isFalse);

      final sendCalls = backend.rpcLog
          .where((e) => e.method == 'SendUserCascadeMessage')
          .toList();
      final enumSend = sendCalls.firstWhere((e) => e.profileId == 'default');
      final enumPlanner =
          (enumSend.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
      expect(enumPlanner['planModel'], 'MODEL_PLACEHOLDER_M37');
      expect(enumPlanner['requestedModel'], {'model': 'MODEL_PLACEHOLDER_M37'});

      final aliasSend = sendCalls.firstWhere((e) => e.profileId == 'acc_2');
      final aliasPlanner =
          (aliasSend.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
      expect(aliasPlanner.containsKey('planModel'), isFalse);
      expect(aliasPlanner['requestedModel'], {'alias': 'MODEL_ALIAS_FAST'});
    } finally {
      ctrl.dispose();
    }
  });
}

class _ProbeAwareClusterBackend extends _ClusterBackend {
  _ProbeAwareClusterBackend({required super.settings});

  @override
  bool get isNativeLoaded => true;

  final List<String> fullWorkerStarts = [];
  String? holdNextQuotaFor;
  CoreEvent? heldQuota;
  int _pidCounter = 7000;

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    fullWorkerStarts.add(profileId);
    final st = ServerStatus(
      state: 'running',
      port: 9500 + fullWorkerStarts.length,
      pid: _pidCounter++,
    );
    workers[profileId] = st;
    return st;
  }

  @override
  ServerStatus poolStartProbeWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    final st = ServerStatus(
      state: 'running',
      port: 9600,
      pid: _pidCounter++,
    );
    workers[profileId] = st;
    return st;
  }

  @override
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'GetAuthStatus') {
      enqueueEvent(CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': {
            'authResult': {'hasValidAuth': true},
          },
        },
      ));
      return;
    }
    if (method == 'GetUserStatus') {
      final email = getClientSettings()
          .accounts
          .where((a) => a.id == profileId)
          .firstOrNull
          ?.email;
      enqueueEvent(CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': {
            'userStatus': {'email': email ?? ''},
          },
        },
      ));
      return;
    }
    if (method == 'RetrieveUserQuotaSummary' && holdNextQuotaFor == profileId) {
      holdNextQuotaFor = null;
      heldQuota = CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': {
            'groups': [
              {
                'displayName': 'Gemini',
                'buckets': [
                  {'window': '5h', 'remainingFraction': 0.85},
                ],
              },
            ],
          },
        },
      );
      return;
    }
    super.poolRpcAsync(requestId, profileId, service, method, body);
  }

  void deliverHeldQuota() {
    final held = heldQuota;
    if (held != null) {
      heldQuota = null;
      enqueueEvent(held);
    }
  }

  @override
  List<CoreEvent> pollEvents() => [...super.pollEvents(), ..._drainExtra()];

  final List<CoreEvent> _extra = [];

  @override
  void enqueueEvent(CoreEvent event) => _extra.add(event);

  List<CoreEvent> _drainExtra() {
    final copy = List<CoreEvent>.of(_extra);
    _extra.clear();
    return copy;
  }
}

class _ProbeTestClusterController extends HermeticTestController {
  _ProbeTestClusterController({required super.backend}) {
    debugSettingsWatcher = (_) => const Stream.empty();
  }

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> loadGeminiUserSettings() async {}

  @override
  Future<void> refreshWslDistros() async {}
}
