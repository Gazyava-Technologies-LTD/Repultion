import 'dart:async';
import 'dart:convert';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/cluster/turns.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/account_harness_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

ClientSettings _twoAccountSettings({
  String workspaceUri = 'file:///tmp/repultion_repo',
}) => ClientSettings(
  activeAccountId: 'default',
  activeWorkspaceUri: workspaceUri,
  accounts: const [
    AccountProfile(
      id: 'default',
      appDataDir: 'antigravity',
      label: 'Primary',
      email: 'lead@example.com',
      isolated: false,
    ),
    AccountProfile(
      id: 'acc_2',
      appDataDir: 'antigravity',
      label: 'Worker 2',
      email: 'w2@example.com',
      isolated: true,
    ),
  ],
);

class _FlowBackend extends FakeNativeBackend {
  _FlowBackend({
    required ClientSettings settings,
    this.decomposeReply,
    this.failDecompose = false,
    this.holdSendForProfiles = const {},
    this.failFirstSendWith429ForProfile,
    this.waitingStepByProfile = const {},
  }) : super(
         nativeLoaded: false,
         serverState: 'running',
         initialSettings: settings,
       );

  String? decomposeReply;
  bool failDecompose;
  Set<String> holdSendForProfiles;
  String? failFirstSendWith429ForProfile;
  Map<String, Map<String, dynamic>> waitingStepByProfile;

  final Map<String, ServerStatus> workers = {};
  final List<({String profileId, String method, Map<String, dynamic> body})>
  rpcLog = [];
  final List<({String channel, String profileId, String method, Map<String, dynamic> body})>
  routedRpcLog = [];
  final Map<String, String> streamByCascade = {};
  final List<CoreEvent> _events = [];
  final Map<String, int> _sendAttempts = {};
  int _cascadeSeq = 0;

  Completer<void>? heldSendGate;
  final Completer<void> sendStarted = Completer<void>();
  bool holdRpcMode = false;
  final List<({String requestId, String channel, String profileId, String method})>
  heldRpcs = [];

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    final st = ServerStatus(
      state: 'running',
      port: 9100 + workers.length + 1,
      pid: 6100 + workers.length + 1,
    );
    workers[profileId] = st;
    return st;
  }

  @override
  ServerStatus poolStopWorker(String profileId) {
    workers.remove(profileId);
    return const ServerStatus(state: 'stopped');
  }

  @override
  void poolStopAll() => workers.clear();

  @override
  Map<String, ServerStatus> poolStatuses() => Map.unmodifiable(workers);

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final profileId = getServerStatus().isRunning ? 'primary' : 'default';
    routedRpcLog.add((
      channel: 'primary',
      profileId: profileId,
      method: method,
      body: body,
    ));
    if (holdRpcMode && method == 'HeldProbe') {
      heldRpcs.add((
        requestId: requestId,
        channel: 'primary',
        profileId: profileId,
        method: method,
      ));
      return;
    }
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
    routedRpcLog.add((
      channel: 'pool',
      profileId: profileId,
      method: method,
      body: body,
    ));
    if (holdRpcMode && method == 'HeldProbe') {
      heldRpcs.add((
        requestId: requestId,
        channel: 'pool',
        profileId: profileId,
        method: method,
      ));
      return;
    }
    _handleRpc(requestId, profileId, method, body);
  }

  void _emitCompletion(String streamId, String cid, String reply) {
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
                  'indices': [0],
                  'steps': [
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
      ),
    );
  }

  void _emitWaiting(
    String streamId,
    String cid,
    Map<String, dynamic> step,
  ) {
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
                'status': 'CASCADE_RUN_STATUS_WAITING',
                'stepsUpdate': {
                  'indices': [step['index'] ?? 0],
                  'steps': [step],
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
        'authStatus': {'hasValidAuth': true},
      };
    } else if (method == 'RetrieveUserQuotaSummary') {
      data = {
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {'window': '5h', 'label': '5h limit', 'remainingFraction': 0.9},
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
      final text = items.isNotEmpty && items.first is Map
          ? (items.first as Map)['text']?.toString() ?? ''
          : '';
      final isDecompose = text.contains('Split the following user request');
      final isSynthesize = text.contains('Synthesize them into one clear');

      if (!isDecompose && !isSynthesize) {
        final attempt = (_sendAttempts[profileId] ?? 0) + 1;
        _sendAttempts[profileId] = attempt;
        if (attempt == 1 && failFirstSendWith429ForProfile == profileId) {
          _events.add(
            CoreEvent(
              type: 'rpcResult',
              raw: {
                'type': 'rpcResult',
                'requestId': requestId,
                'ok': false,
                'error': '429 RESOURCE_EXHAUSTED: quota exceeded',
              },
            ),
          );
          return;
        }
        if (holdSendForProfiles.contains(profileId)) {
          heldSendGate ??= Completer<void>();
          if (!sendStarted.isCompleted) sendStarted.complete();
          heldSendGate!.future.then((_) {
            _events.add(
              CoreEvent(
                type: 'rpcResult',
                raw: {
                  'type': 'rpcResult',
                  'requestId': requestId,
                  'ok': true,
                  'data': const <String, dynamic>{},
                },
              ),
            );
          });
          return;
        }
      }

      if (isDecompose && failDecompose) {
        _events.add(
          CoreEvent(
            type: 'rpcResult',
            raw: {
              'type': 'rpcResult',
              'requestId': requestId,
              'ok': false,
              'error': '500 coordinator crashed',
            },
          ),
        );
        return;
      }

      final streamId = streamByCascade[cid];
      if (streamId != null) {
        final waitingStep = waitingStepByProfile[profileId];
        if (!isDecompose && !isSynthesize && waitingStep != null) {
          _emitWaiting(streamId, cid, waitingStep);
        } else if (isDecompose) {
          _emitCompletion(
            streamId,
            cid,
            decomposeReply ??
                jsonEncode([
                  {'title': 'Part A', 'prompt': 'Inspect lib/a.dart'},
                  {'title': 'Part B', 'prompt': 'Inspect lib/b.dart'},
                ]),
          );
        } else if (isSynthesize) {
          _emitCompletion(streamId, cid, 'Synthesized output.');
        } else {
          _emitCompletion(streamId, cid, 'Done by $profileId');
        }
      }
    } else if (method == 'HandleCascadeUserInteraction') {
      final cid = body['cascadeId']?.toString() ?? '';
      final streamId = streamByCascade[cid];
      if (streamId != null) {
        _emitCompletion(streamId, cid, 'After interaction');
      }
    } else if (method == 'CancelCascadeInvocation') {
      data = const {};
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

void main() {
  test('cancel during send cancels the cascade after it starts', () async {
    final backend = _FlowBackend(
      settings: _twoAccountSettings(),
      holdSendForProfiles: {'default'},
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      ctrl.harness.setMode(HarnessMode.broadcast);
      ctrl.harness.setAutoSleepMinutes(0);
      ctrl.harness.toggleProfileSelected('acc_2');

      final runFuture = ctrl.harness.startRun('Run and cancel during send');
      await backend.sendStarted.future;

      final cancelFuture = ctrl.harness.cancelRun();
      final cancelsBeforeSendReturns = backend.rpcLog
          .where((e) => e.method == 'CancelCascadeInvocation')
          .length;

      backend.heldSendGate!.complete();
      await cancelFuture;
      await runFuture;

      final cancelsAfterSendReturns = backend.rpcLog
          .where((e) => e.method == 'CancelCascadeInvocation')
          .length;
      expect(
        cancelsAfterSendReturns,
        greaterThan(cancelsBeforeSendReturns),
        reason:
            'CancelCascadeInvocation must be sent again after SendUserCascadeMessage returns while cancelled',
      );
    } finally {
      ctrl.dispose();
    }
  });

  test('coordinator runs without tools', () async {
    final backend = _FlowBackend(settings: _twoAccountSettings());
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.readOnly);
      ctrl.harness.setAutoSleepMinutes(0);

      await ctrl.harness.startRun('Decompose and synthesize');
      expect(ctrl.harness.phase, HarnessPhase.completed);

      final sendCalls = backend.rpcLog
          .where((e) => e.method == 'SendUserCascadeMessage')
          .toList();
      final coordCalls = sendCalls.where((e) {
        final text = ((e.body['items'] as List).first as Map)['text'].toString();
        return text.contains('Split the following user request') ||
            text.contains('Synthesize them into one clear');
      }).toList();
      expect(coordCalls, hasLength(2));

      for (final call in coordCalls) {
        final cascadeCfg = call.body['cascadeConfig'] as Map;
        final plannerCfg = cascadeCfg['plannerConfig'] as Map;
        final permCfg =
            (plannerCfg['toolConfig'] as Map)['permissionConfig'] as Map;
        final defaultAgent =
            ((call.body['customAgentSpec'] as Map)['builtinAgent']
                as Map)['defaultAgent'] as Map;
        expect(plannerCfg.containsKey('conversational'), isFalse);
        expect(cascadeCfg['conversationHistoryConfig'], isA<Map>());
        expect(defaultAgent['isGoogle'], isFalse);
        expect(defaultAgent['isInteractive'], isFalse);
        expect(defaultAgent['surface'], 'AGENT_SURFACE_HUB');
        expect(
          permCfg['effectivePermissionPreset'],
          isNot('AGENT_PERMISSION_PRESET_REQUEST_REVIEW'),
        );
      }
    } finally {
      ctrl.dispose();
    }
  });

  test('account switch is blocked while a run is active', () async {
    final backend = _FlowBackend(
      settings: _twoAccountSettings(),
      holdSendForProfiles: {'default'},
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      ctrl.harness.setMode(HarnessMode.broadcast);
      ctrl.harness.setAutoSleepMinutes(0);
      ctrl.harness.toggleProfileSelected('acc_2');

      final runFuture = ctrl.harness.startRun('Active run blocks switch');
      await backend.sendStarted.future;
      expect(ctrl.harness.isRunning, isTrue);

      await ctrl.switchAccount('acc_2');
      expect(ctrl.activeAccount.id, 'default');
      expect(ctrl.lastError, isNotNull);
      expect(ctrl.lastError, contains('cluster'));

      backend.heldSendGate!.complete();
      await ctrl.harness.cancelRun();
      await runFuture;
    } finally {
      ctrl.dispose();
    }
  });

  test(
    'decomposition failure in shared or worktree mode asks for plan approval',
    () async {
      for (final mode in [
        HarnessWorkspaceMode.sharedWorkspace,
        HarnessWorkspaceMode.gitWorktree,
      ]) {
        final backend = _FlowBackend(
          settings: _twoAccountSettings(),
          failDecompose: true,
        );
        final ctrl = createHermeticController(backend: backend);
        await ctrl.initialize();
        try {
          ctrl.harness.setMode(HarnessMode.autoSplit);
          ctrl.harness.setWorkspaceMode(mode);
          ctrl.harness.setReviewPlanBeforeRun(false);
          ctrl.harness.setAutoSleepMinutes(0);

          await ctrl.harness.startRun('Refactor files safely');
          expect(
            ctrl.harness.phase,
            HarnessPhase.awaitingPlanApproval,
            reason: 'Expected awaitingPlanApproval on decompose failure in $mode',
          );
          ctrl.harness.resetRun();
        } finally {
          ctrl.dispose();
        }
      }

      // Empty JSON array (padding fallback) in shared mode also asks for approval.
      final paddedBackend = _FlowBackend(
        settings: _twoAccountSettings(),
        decomposeReply: '[]',
      );
      final ctrl = createHermeticController(backend: paddedBackend);
      await ctrl.initialize();
      try {
        ctrl.harness.setMode(HarnessMode.autoSplit);
        ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);
        ctrl.harness.setReviewPlanBeforeRun(false);
        ctrl.harness.setAutoSleepMinutes(0);

        await ctrl.harness.startRun('Edit project');
        expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);
        ctrl.harness.resetRun();
      } finally {
        ctrl.dispose();
      }
    },
  );

  test('nested numbering does not become extra slices', () {
    const raw =
        '1. Backend: refactor API\n'
        'Steps:\n'
        '1. update routes\n'
        '2. add tests\n'
        '2. Frontend\n'
        '3. Docs';
    final parts = parseDecomposedSlices(raw, 3, 'Fallback');
    expect(parts, hasLength(3));
    expect(parts[0].title, contains('Backend'));
    expect(parts[0].prompt, contains('update routes'));
    expect(parts[0].prompt, contains('add tests'));
    expect(parts[1].title, 'Frontend');
    expect(parts[2].title, 'Docs');
  });

  test('read-only mode runs on a detached worktree copy', () async {
    final gitCalls = <List<String>>[];
    final backend = _FlowBackend(
      settings: _twoAccountSettings(workspaceUri: 'file:///tmp/my_repo'),
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    final harness = AccountHarnessOrchestrator(
      ctrl,
      gitRunner: (args) async {
        gitCalls.add(args);
        if (args.contains('--show-toplevel')) {
          return (exitCode: 0, stdout: '/tmp/my_repo\n', stderr: '');
        }
        if (args.contains('HEAD') && args.contains('rev-parse')) {
          return (exitCode: 0, stdout: 'deadbeef\n', stderr: '');
        }
        if (args.contains('worktree') && args.contains('add')) {
          return (exitCode: 0, stdout: '', stderr: '');
        }
        return (exitCode: 0, stdout: '', stderr: '');
      },
    );
    try {
      harness.setMode(HarnessMode.broadcast);
      harness.setWorkspaceMode(HarnessWorkspaceMode.readOnly);
      harness.setAutoSleepMinutes(0);
      harness.toggleProfileSelected('acc_2');

      await harness.startRun('Audit repository');
      expect(harness.phase, HarnessPhase.completed);

      final detachAdd = gitCalls
          .where((c) => c.contains('worktree') && c.contains('--detach'))
          .toList();
      expect(detachAdd, hasLength(1));

      final startCall = backend.rpcLog.firstWhere(
        (e) => e.method == 'StartCascade',
      );
      final uris = startCall.body['workspaceUris'] as List<dynamic>?;
      expect(uris, isNotNull);
      expect(uris, hasLength(1));
      expect(uris!.single.toString(), contains('repultion_wt_'));
      expect(uris.single.toString(), isNot('file:///tmp/my_repo'));
    } finally {
      await harness.cleanupWorktrees(force: true);
      harness.dispose();
      ctrl.dispose();
    }
  });

  test(
    'workspace context toggle does not unbind shared workers and flags are captured at start',
    () async {
      final backend = _FlowBackend(
        settings: _twoAccountSettings(workspaceUri: 'file:///tmp/shared_repo'),
        failFirstSendWith429ForProfile: 'acc_2',
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      try {
        ctrl.harness.setMode(HarnessMode.autoSplit);
        ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);
        ctrl.harness.setIncludeWorkspaceContext(false);
        ctrl.harness.setAttachWorkspaceToWorkers(false);
        ctrl.harness.setReviewPlanBeforeRun(true);
        ctrl.harness.setAutoFailover(true);
        ctrl.harness.setAutoSleepMinutes(0);

        await ctrl.harness.startRun('Shared task');
        expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);

        // Decomposition prompt omitted workspace context.
        final decompText =
            ((backend.rpcLog
                        .firstWhere((e) => e.method == 'SendUserCascadeMessage')
                        .body['items'] as List)
                    .first as Map)['text']
                .toString();
        expect(decompText, isNot(contains('Repository / Workspace Context')));

        // Flip flags while awaiting plan approval — captured start flags must win.
        ctrl.harness.setAutoFailover(false);
        ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.readOnly);

        await ctrl.harness.approvePlanAndExecute();
        expect(ctrl.harness.phase, HarnessPhase.completed);

        // Shared workers still got workspaceUris despite both toggles false.
        final workerStarts = backend.rpcLog
            .where((e) => e.method == 'StartCascade')
            .skip(1)
            .take(2)
            .toList();
        expect(workerStarts, hasLength(2));
        for (final call in workerStarts) {
          expect(call.body['workspaceUris'], ['file:///tmp/shared_repo']);
        }

        // Captured autoFailover=true reassigned acc_2 even after toggle flipped to false.
        final slice2 = ctrl.harness.slices.firstWhere(
          (s) => s.profileId == 'acc_2',
        );
        expect(slice2.status, HarnessNodeRunStatus.completed);
        expect(slice2.reassignedFrom, isNotNull);
      } finally {
        ctrl.dispose();
      }
    },
  );

  testWidgets(
    'read-only mode hides Allow for runCommand and codeAction and refuses Allow RPC',
    (tester) async {
      for (final step in [
        {
          'index': 2,
          'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
          'status': 'CORTEX_STEP_STATUS_WAITING',
          'runCommand': {'commandLine': 'rm -rf src'},
          'requestedInteraction': {'runCommand': <String, dynamic>{}},
        },
        {
          'index': 3,
          'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
          'status': 'CORTEX_STEP_STATUS_WAITING',
          'codeAction': {'actionSpec': <String, dynamic>{}},
          'requestedInteraction': {'permission': <String, dynamic>{}},
        },
      ]) {
        final backend = _FlowBackend(
          settings: _twoAccountSettings(),
          waitingStepByProfile: {'acc_2': step},
        );
        final ctrl = createHermeticController(backend: backend);
        await ctrl.initialize();
        try {
          ctrl.harness.setMode(HarnessMode.broadcast);
          ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.readOnly);
          ctrl.harness.setAutoSleepMinutes(0);
          ctrl.harness.toggleProfileSelected('default');

          final runFuture = ctrl.harness.startRun('Inspect');
          for (var i = 0; i < 40; i++) {
            await tester.pump(const Duration(milliseconds: 20));
            final slice = ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull;
            if (slice?.status == HarnessNodeRunStatus.waiting) break;
          }

          await tester.pumpWidget(
            MaterialApp(
              theme: buildAgyTheme(
                brightness: Brightness.dark,
                seedColor: const Color(kAgyDefaultSeedArgb),
              ),
              home: Scaffold(
                body: SizedBox(
                  width: 420,
                  height: 820,
                  child: AccountHarnessPanel(controller: ctrl),
                ),
              ),
            ),
          );
          await tester.pump();

          await tester.scrollUntilVisible(
            find.widgetWithText(TextButton, 'Deny'),
            300,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pump();
          expect(find.widgetWithText(FilledButton, 'Allow'), findsNothing);
          expect(find.widgetWithText(TextButton, 'Deny'), findsOneWidget);
          expect(find.textContaining('Blocked in Read-Only mode'), findsOneWidget);
          await ctrl.harness.respondToNodeInteraction('acc_2', allow: true);
          expect(
            backend.rpcLog.where((e) => e.method == 'HandleCascadeUserInteraction'),
            isEmpty,
          );

          Future<void> awaitWithPump(Future<void> future) async {
            var done = false;
            unawaited(future.whenComplete(() => done = true));
            for (var i = 0; i < 100 && !done; i++) {
              await tester.pump(const Duration(milliseconds: 20));
            }
            expect(done, isTrue);
          }

          await awaitWithPump(ctrl.harness.cancelRun());
          await awaitWithPump(runFuture);
        } finally {
          ctrl.dispose();
        }
      }
    },
  );

  test('stopAll returning empty output cancels the cascade', () async {
    final backend = _FlowBackend(
      settings: _twoAccountSettings(),
      waitingStepByProfile: {
        'default': {
          'index': 0,
          'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
          'status': 'CORTEX_STEP_STATUS_WAITING',
          'requestedInteraction': {'runCommand': <String, dynamic>{}},
        },
      },
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      final turns = ClusterTurns(ctrl);
      final runFuture = turns.run(
        workspaceMode: HarnessWorkspaceMode.sharedWorkspace,
        workspaceUri: 'file:///tmp/repultion_repo',
        runId: 7,
        streamTag: 'stop_all_test',
        profileId: 'default',
        prompt: 'Wait forever',
        modelId: null,
        workspaceUriOverride: null,
        includeWorkspace: false,
        onCascadeStarted: (_) {},
        onProgress: (_, _, _, _, _) {},
        onWaitingChanged: (_, _) {},
        isCancelled: () => false,
      );
      for (var i = 0; i < 40; i++) {
        if (backend.rpcLog.any((e) => e.method == 'SendUserCascadeMessage')) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      turns.stopAll();
      expect(await runFuture, isEmpty);
      expect(
        backend.rpcLog.any((e) => e.method == 'CancelCascadeInvocation'),
        isTrue,
      );
    } finally {
      ctrl.dispose();
    }
  });

  testWidgets('coordinator turn times out when stuck in WAITING', (tester) async {
    final backend = _FlowBackend(
      settings: _twoAccountSettings(),
      waitingStepByProfile: {
        'default': {
          'index': 0,
          'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
          'status': 'CORTEX_STEP_STATUS_WAITING',
          'requestedInteraction': {'runCommand': <String, dynamic>{}},
        },
      },
    );
    final ctrl = createHermeticController(backend: backend);
    await ctrl.initialize();
    try {
      final turns = ClusterTurns(ctrl);
      final runFuture = turns.run(
        workspaceMode: HarnessWorkspaceMode.readOnly,
        workspaceUri: null,
        runId: 8,
        streamTag: 'coord_wait',
        profileId: 'default',
        prompt: 'Stuck coordinator',
        modelId: null,
        workspaceUriOverride: null,
        includeWorkspace: false,
        isCoordinator: true,
        waitingTimeout: const Duration(seconds: 2),
        onCascadeStarted: (_) {},
        onProgress: (_, _, _, _, _) {},
        onWaitingChanged: (_, _) {},
        isCancelled: () => false,
      );
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (backend.rpcLog.any((e) => e.method == 'SendUserCascadeMessage')) {
          break;
        }
      }

      Object? caught;
      var done = false;
      unawaited(
        runFuture.then<void>(
          (_) => done = true,
          onError: (Object e) {
            caught = e;
            done = true;
          },
        ),
      );
      await tester.pump(const Duration(seconds: 3));
      for (var i = 0; i < 40 && !done; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(done, isTrue);
      expect(caught, isA<TimeoutException>());
      expect(
        backend.rpcLog.any((e) => e.method == 'CancelCascadeInvocation'),
        isTrue,
      );
    } finally {
      ctrl.dispose();
    }
  });

  test(
    'switchAccount is blocked during awaitingPlanApproval and pinPoolRoute fixes routing',
    () async {
      final backend = _FlowBackend(settings: _twoAccountSettings());
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      try {
        ctrl.harness.setMode(HarnessMode.autoSplit);
        ctrl.harness.setReviewPlanBeforeRun(true);
        ctrl.harness.setAutoSleepMinutes(0);
        await ctrl.harness.startRun('Plan review blocks switch');
        expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);

        await ctrl.switchAccount('acc_2');
        expect(ctrl.activeAccount.id, 'default');
        expect(ctrl.lastError, contains('cluster'));

        ctrl.harness.resetRun();
        ctrl.clearError();

        // Pin routes before primary switches from default -> acc_2.
        final releasePrimary = ctrl.pinPoolRoute('default');
        final releasePool = ctrl.pinPoolRoute('acc_2');
        await ctrl.switchAccount('acc_2');
        expect(ctrl.activeAccount.id, 'acc_2');

        backend.routedRpcLog.clear();
        await ctrl.poolRpc('acc_2', 'PingPool');
        final pingPool = backend.routedRpcLog.singleWhere(
          (e) => e.method == 'PingPool',
        );
        expect(
          pingPool.channel,
          'pool',
          reason:
              'Pinned pool worker must stay on pool channel after primary change',
        );
        expect(pingPool.profileId, 'acc_2');

        await expectLater(
          ctrl.poolRpc('default', 'PingOldPrimary'),
          throwsStateError,
        );

        releasePrimary();
        releasePool();
        backend.routedRpcLog.clear();
        await ctrl.poolRpc('acc_2', 'PingAfterRelease');
        final pingAfter = backend.routedRpcLog.singleWhere(
          (e) => e.method == 'PingAfterRelease',
        );
        expect(pingAfter.channel, 'primary');
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'parseDecomposedSlicesDetailed deduplicates prompts, warns on mismatch, and ignores nested lists',
    () {
      final duped = parseDecomposedSlicesDetailed(
        jsonEncode([
          {'title': 'A', 'prompt': 'Edit  lib/a.dart'},
          {'title': 'B', 'prompt': 'edit lib/a.dart'},
        ]),
        2,
        'Fallback task',
      );
      expect(duped.parsedCount, 1);
      expect(duped.wasPadded, isTrue);
      expect(duped.warnings, isNotEmpty);
      expect(duped.slices[0].prompt, isNot(duped.slices[1].prompt));

      final truncated = parseDecomposedSlicesDetailed(
        jsonEncode([
          {'title': 'A', 'prompt': 'Do A'},
          {'title': 'B', 'prompt': 'Do B'},
          {'title': 'C', 'prompt': 'Do C'},
        ]),
        2,
        'Fallback',
      );
      expect(truncated.wasTruncated, isTrue);
      expect(truncated.slices, hasLength(2));
      expect(truncated.warnings.join(' '), contains('truncated'));

      const indented =
          '1. Backend\n'
          '  1. update routes\n'
          '  2. add tests\n'
          '2. Frontend\n'
          '  1. polish css\n'
          '3. Docs';
      final indentedParts = parseDecomposedSlicesDetailed(
        indented,
        3,
        'Fallback',
      );
      expect(indentedParts.wasPadded, isFalse);
      expect(
        indentedParts.slices.map((s) => s.title).toList(),
        ['Backend', 'Frontend', 'Docs'],
      );
    },
  );

  test(
    'read-only mode omits workspaceUris when git worktree fails or attachWorkspaceToWorkers is false',
    () async {
      final backend = _FlowBackend(
        settings: _twoAccountSettings(workspaceUri: 'file:///tmp/not_git'),
      );
      final ctrl = createHermeticController(backend: backend);
      await ctrl.initialize();
      final harness = AccountHarnessOrchestrator(
        ctrl,
        gitRunner: (_) async =>
            (exitCode: 128, stdout: '', stderr: 'not a git repository'),
      );
      try {
        harness.setMode(HarnessMode.broadcast);
        harness.setWorkspaceMode(HarnessWorkspaceMode.readOnly);
        harness.setAutoSleepMinutes(0);
        harness.toggleProfileSelected('acc_2');

        await harness.startRun('Audit non-git');
        expect(harness.phase, HarnessPhase.completed);
        final startCall = backend.rpcLog.firstWhere(
          (e) => e.method == 'StartCascade',
        );
        expect(startCall.body['workspaceUris'], isNull);

        // With attachWorkspaceToWorkers=false, git is not even needed.
        backend.rpcLog.clear();
        var gitInvoked = false;
        final detachedOff = AccountHarnessOrchestrator(
          ctrl,
          gitRunner: (_) async {
            gitInvoked = true;
            return (exitCode: 0, stdout: '', stderr: '');
          },
        );
        try {
          detachedOff.setMode(HarnessMode.broadcast);
          detachedOff.setWorkspaceMode(HarnessWorkspaceMode.readOnly);
          detachedOff.setAttachWorkspaceToWorkers(false);
          detachedOff.setAutoSleepMinutes(0);
          detachedOff.toggleProfileSelected('acc_2');
          await detachedOff.startRun('No workspace');
          expect(gitInvoked, isFalse);
          expect(
            backend.rpcLog
                .firstWhere((e) => e.method == 'StartCascade')
                .body['workspaceUris'],
            isNull,
          );
        } finally {
          detachedOff.dispose();
        }
      } finally {
        harness.dispose();
        ctrl.dispose();
      }
    },
  );
}
