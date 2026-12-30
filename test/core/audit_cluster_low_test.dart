import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/widgets/account_harness_panel.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/swarm_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _LowAuditBackend extends FakeNativeBackend {
  _LowAuditBackend({
    required ClientSettings settings,
    this.failBootProfiles = const {},
    this.failPreflightQuotaProfiles = const {},
    this.quotaResponseByProfile = const {},
    this.onSendMessage,
    this.onHandleInteraction,
    this.onGetCascadeTrajectory,
    this.onStartCascade,
  }) : super(
         nativeLoaded: false,
         serverState: 'running',
         initialSettings: settings,
       );

  final Set<String> failBootProfiles;
  final Set<String> failPreflightQuotaProfiles;
  final Map<String, Map<String, dynamic>> quotaResponseByProfile;
  final void Function(
    String profileId,
    String cascadeId,
    String prompt,
    String streamId,
    _LowAuditBackend backend,
  )?
  onSendMessage;
  final bool Function(
    String requestId,
    String profileId,
    String method,
    Map<String, dynamic> body,
    _LowAuditBackend backend,
  )?
  onHandleInteraction;
  final bool Function(
    String requestId,
    String profileId,
    Map<String, dynamic> body,
    _LowAuditBackend backend,
  )?
  onGetCascadeTrajectory;
  final Map<String, dynamic> Function(String profileId, String cascadeId)?
  onStartCascade;

  final Map<String, ServerStatus> workers = {};
  final List<String> startedWorkers = [];
  final List<String> stoppedWorkers = [];
  int stopAllCalls = 0;
  final List<({String profileId, String method, Map<String, dynamic> body})>
  rpcLog = [];
  final Map<String, String> streamByCascade = {};
  int _cascadeSeq = 0;

  void emitStatus(
    String streamId,
    String cid,
    String status, {
    List<int>? indices,
    List<Map<String, dynamic>>? steps,
  }) {
    final mainUpdate = <String, dynamic>{'status': status};
    if (indices != null && steps != null) {
      mainUpdate['stepsUpdate'] = {'indices': indices, 'steps': steps};
    }
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'type': 'streamMessage',
          'streamId': streamId,
          'payload': {
            'update': {
              'conversationId': cid,
              'mainTrajectoryUpdate': mainUpdate,
            },
          },
        },
      ),
    );
  }

  void emitCompletion(String streamId, String cid, String reply) {
    emitStatus(
      streamId,
      cid,
      'CASCADE_RUN_STATUS_IDLE',
      indices: [0],
      steps: [
        {
          'status': 'CORTEX_STEP_STATUS_DONE',
          'plannerResponse': {'response': reply},
        },
      ],
    );
  }

  void emitRpcOk(String requestId, Map<String, dynamic> data) {
    enqueueEvent(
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

  void emitRpcError(String requestId, String error) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': false,
          'error': error,
        },
      ),
    );
  }

  void emitWorkerStatus(String profileId, ServerStatus status) {
    if (status.state == 'stopped') {
      workers.remove(profileId);
    } else {
      workers[profileId] = status;
    }
    enqueueEvent(
      CoreEvent(
        type: 'poolWorkerStatus',
        raw: {
          'type': 'poolWorkerStatus',
          'profileId': profileId,
          'status': {
            'state': status.state,
            'port': status.port,
            'pid': status.pid,
            if (status.lastError != null) 'lastError': status.lastError,
          },
        },
      ),
    );
  }

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    startedWorkers.add(profileId);
    if (failBootProfiles.contains(profileId)) {
      final st = const ServerStatus(state: 'error', lastError: 'Boot exploded');
      emitWorkerStatus(profileId, st);
      return st;
    }
    final st = ServerStatus(
      state: 'running',
      port: 9100 + workers.length,
      pid: 6000 + workers.length,
    );
    emitWorkerStatus(profileId, st);
    return st;
  }

  @override
  ServerStatus poolStopWorker(String profileId) {
    stoppedWorkers.add(profileId);
    workers.remove(profileId);
    return const ServerStatus(state: 'stopped');
  }

  @override
  void poolStopAll() {
    stopAllCalls++;
    workers.clear();
  }

  @override
  Map<String, ServerStatus> poolStatuses() => Map.unmodifiable(workers);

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
      if (quotaResponseByProfile.containsKey(profileId)) {
        data = quotaResponseByProfile[profileId]!;
      } else if (failPreflightQuotaProfiles.contains(profileId)) {
        data = {
          'groups': [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {'window': '5h', 'remainingFraction': 0.0},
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
                {'window': '5h', 'remainingFraction': 0.9},
              ],
            },
          ],
        };
      }
    } else if (method == 'StartCascade') {
      final cid = 'cid_${profileId}_${++_cascadeSeq}';
      data = onStartCascade?.call(profileId, cid) ??
          {'cascadeId': cid, 'trajectoryId': 'traj_$cid'};
    } else if (method == 'GetCascadeTrajectory') {
      if (onGetCascadeTrajectory?.call(requestId, profileId, body, this) ==
          true) {
        return;
      }
      data = {
        'trajectory': {'trajectoryId': 'traj_${body['cascadeId'] ?? ''}'},
      };
    } else if (method == 'SendUserCascadeMessage') {
      final cid = body['cascadeId']?.toString() ?? '';
      final items = body['items'] as List<dynamic>? ?? const [];
      final text = items.isNotEmpty && items.first is Map
          ? (items.first as Map)['text']?.toString() ?? ''
          : '';
      final streamId = streamByCascade[cid];
      if (streamId != null) {
        if (onSendMessage != null) {
          scheduleMicrotask(
            () => onSendMessage!(profileId, cid, text, streamId, this),
          );
        } else if (text.contains('Split the following user request')) {
          emitCompletion(
            streamId,
            cid,
            jsonEncode([
              {'title': 'Slice A', 'prompt': 'Work A'},
              {'title': 'Slice B', 'prompt': 'Work B'},
            ]),
          );
        } else if (text.contains('Synthesize them into one clear')) {
          emitCompletion(streamId, cid, 'Merged summary');
        } else {
          emitCompletion(streamId, cid, 'Done by $profileId: $text');
        }
      }
    } else if (method == 'HandleCascadeUserInteraction') {
      if (onHandleInteraction?.call(requestId, profileId, method, body, this) ==
          true) {
        return;
      }
    }
    emitRpcOk(requestId, data);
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
}

class _LowAuditController extends HermeticTestController {
  _LowAuditController({
    required _LowAuditBackend super.backend,
    this.modelsOverride,
  });

  final List<ModelOption>? modelsOverride;
  final List<String> openedSplitIds = [];

  @override
  List<ModelOption> get models => modelsOverride ?? super.models;

  @override
  Future<void> openSplitConversation(
    String cascadeId, {
    bool isSideQuestion = false,
  }) async {
    openedSplitIds.add(cascadeId);
  }

  void setActiveCascadeIdForTest(String? id) {
    conversationState.activeCascadeId = id;
  }
}

ClientSettings _twoAccounts({String? workspaceUri}) => ClientSettings(
  activeAccountId: 'default',
  activeWorkspaceUri: workspaceUri,
  accounts: const [
    AccountProfile(
      id: 'default',
      appDataDir: 'antigravity',
      label: 'Lead',
      email: 'lead@test',
    ),
    AccountProfile(
      id: 'acc_2',
      appDataDir: 'antigravity',
      label: 'Worker 2',
      email: 'w2@test',
      isolated: true,
    ),
  ],
);

void main() {
  test(
    'CL-16: after-run sleep does not stop workers on power on or during plan review',
    () async {
      final backend = _LowAuditBackend(settings: _twoAccounts());
      final ctrl = _LowAuditController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      ctrl.harness.setAutoSleepMinutes(-1);
      await ctrl.harness.powerOnNode('acc_2');
      expect(backend.stopAllCalls, 0);
      expect(ctrl.poolWorkerStatusFor('acc_2').isRunning, isTrue);

      await ctrl.harness.powerOnSelectedNodes();
      expect(backend.stopAllCalls, 0);
      expect(ctrl.poolWorkerStatusFor('acc_2').isRunning, isTrue);

      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setReviewPlanBeforeRun(true);
      await ctrl.harness.startRun('Plan me');
      expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);
      expect(backend.stopAllCalls, 0);
      expect(ctrl.poolWorkerStatusFor('acc_2').isRunning, isTrue);

      // Re-selecting after-run sleep during plan review must not kill workers.
      ctrl.harness.setAutoSleepMinutes(0);
      ctrl.harness.setAutoSleepMinutes(-1);
      expect(backend.stopAllCalls, 0);
      expect(ctrl.poolWorkerStatusFor('acc_2').isRunning, isTrue);

      await ctrl.harness.approvePlanAndExecute();
      expect(ctrl.harness.phase, HarnessPhase.completed);
      expect(backend.stopAllCalls, 1);
      expect(backend.workers, isEmpty);
    },
  );

  test('CL-19: custom mode ignores the hidden prompt', () async {
    final backend = _LowAuditBackend(settings: _twoAccounts());
    final ctrl = _LowAuditController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    ctrl.harness.setAutoSleepMinutes(0);
    ctrl.harness.setMode(HarnessMode.customSlices);
    ctrl.harness.setCustomPrompt('default', 'Audit authentication');
    ctrl.harness.setCustomPrompt('acc_2', '');

    await ctrl.harness.startRun('HIDDEN_PROMPT_SHOULD_BE_IGNORED');

    expect(ctrl.harness.phase, HarnessPhase.completed);
    expect(ctrl.harness.currentPrompt, isNot(contains('HIDDEN_PROMPT')));
    expect(ctrl.harness.currentPrompt, contains('Audit authentication'));
    expect(backend.startedWorkers, isNot(contains('acc_2')));

    final workerSends = backend.rpcLog
        .where((r) => r.method == 'SendUserCascadeMessage')
        .toList();
    expect(workerSends, hasLength(1));
    expect(workerSends.single.profileId, 'default');
    final sentText = ((workerSends.single.body['items'] as List).first as Map)['text']
        .toString();
    expect(sentText, contains('Audit authentication'));
    expect(sentText, isNot(contains('HIDDEN_PROMPT')));

    final emptySlice = ctrl.harness.slices.firstWhere(
      (s) => s.profileId == 'acc_2',
    );
    expect(emptySlice.prompt, isEmpty);
    expect(emptySlice.status.name, 'skipped');
  });

  test(
    'CL-20: launch rechecks workers and skips empty slices in plan review',
    () async {
      final backend = _LowAuditBackend(settings: _twoAccounts());
      final ctrl = _LowAuditController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      ctrl.harness.setAutoSleepMinutes(0);
      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setReviewPlanBeforeRun(true);
      await ctrl.harness.startRun('Split into two');
      expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);

      // Clear slice 0 prompt and stop worker acc_2 before launching.
      ctrl.harness.updatePlannedSlice(0, prompt: '   ');
      ctrl.harness.powerOffNode('acc_2');
      backend.startedWorkers.clear();
      expect(ctrl.poolWorkerStatusFor('acc_2').isRunning, isFalse);

      await ctrl.harness.approvePlanAndExecute();

      expect(ctrl.harness.phase, HarnessPhase.completed);
      expect(backend.startedWorkers, contains('acc_2'));
      final skipped = ctrl.harness.slices.firstWhere(
        (s) => s.profileId == 'default',
      );
      expect(skipped.status.name, 'skipped');
      expect(skipped.cascadeId, isNull);
      final ran = ctrl.harness.slices.firstWhere((s) => s.profileId == 'acc_2');
      expect(ran.status, HarnessNodeRunStatus.completed);
    },
  );

  testWidgets(
    'CL-20: plan review disables node/mode controls, hides Retry node, and counts only runnable slices',
    (tester) async {
      const threeAccounts = ClientSettings(
        activeAccountId: 'default',
        accounts: [
          AccountProfile(
            id: 'default',
            appDataDir: 'antigravity',
            label: 'Lead',
            email: 'lead@test',
          ),
          AccountProfile(
            id: 'acc_2',
            appDataDir: 'antigravity',
            label: 'Worker 2',
            email: 'w2@test',
            isolated: true,
          ),
          AccountProfile(
            id: 'acc_3',
            appDataDir: 'antigravity',
            label: 'Worker 3',
            email: 'w3@test',
            isolated: true,
          ),
        ],
      );
      final backend = _LowAuditBackend(
        settings: threeAccounts,
        failBootProfiles: {'acc_3'},
      );
      final ctrl = _LowAuditController(backend: backend);
      addTearDown(ctrl.dispose);
      await tester.runAsync(() async {
        await ctrl.initialize();
        ctrl.harness.setAutoSleepMinutes(0);
        ctrl.harness.setMode(HarnessMode.autoSplit);
        ctrl.harness.setReviewPlanBeforeRun(true);
        await ctrl.harness.startRun('Plan UI test');
      });
      expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);
      ctrl.harness.updatePlannedSlice(0, prompt: '');
      // Failed slice (index 2) must reject updatePlannedSlice.
      final failedIdx = ctrl.harness.slices.indexWhere(
        (s) => s.profileId == 'acc_3',
      );
      final failedPromptBefore = ctrl.harness.slices[failedIdx].prompt;
      ctrl.harness.updatePlannedSlice(failedIdx, prompt: 'SHOULD_NOT_APPLY');
      expect(ctrl.harness.slices[failedIdx].prompt, failedPromptBefore);

      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 1300,
              child: AccountHarnessPanel(controller: ctrl),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Launch 1 Node'), findsOneWidget);
      expect(find.text('Launch 2 Nodes'), findsNothing);
      expect(find.text('Launch 3 Nodes'), findsNothing);
      expect(find.byTooltip('Retry node'), findsNothing);

      final powerOnButton = tester.widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text('Power On All'),
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        ),
      );
      expect(powerOnButton.onPressed, isNull);

      final checkboxes = tester.widgetList<Checkbox>(find.byType(Checkbox));
      expect(checkboxes.every((c) => c.onChanged == null), isTrue);

      final failoverChip = tester.widget<FilterChip>(
        find.ancestor(
          of: find.text('Auto-failover'),
          matching: find.byType(FilterChip),
        ),
      );
      expect(failoverChip.onSelected, isNull);

      // resetRun with after-run sleep (-1) must not stop workers (afterRun: false).
      ctrl.harness.setAutoSleepMinutes(-1);
      backend.stopAllCalls = 0;
      ctrl.harness.resetRun();
      expect(ctrl.harness.phase, HarnessPhase.idle);
      expect(backend.stopAllCalls, 0);
      // Outside awaitingPlanApproval, updatePlannedSlice is a no-op.
      ctrl.harness.updatePlannedSlice(0, prompt: 'IGNORED');
      expect(ctrl.harness.slices, isEmpty);
    },
  );

  test(
    'CL-21: synthesis failure with successful workers is partial and single output skips synthesis',
    () async {
      // 1. Synthesis failure with 2 successful workers -> partial outcome + completed phase.
      final synthFailBackend = _LowAuditBackend(
        settings: _twoAccounts(),
        onSendMessage: (profileId, cid, prompt, streamId, b) {
          if (prompt.contains('Split the following user request')) {
            b.emitCompletion(
              streamId,
              cid,
              jsonEncode([
                {'title': 'A', 'prompt': 'Do A'},
                {'title': 'B', 'prompt': 'Do B'},
              ]),
            );
          } else if (prompt.contains('Synthesize them into one clear')) {
            b.emitStatus(streamId, cid, 'CASCADE_RUN_STATUS_ERROR');
          } else {
            b.emitCompletion(streamId, cid, 'Worker output $profileId');
          }
        },
      );
      final synthFailCtrl = _LowAuditController(backend: synthFailBackend);
      addTearDown(synthFailCtrl.dispose);
      await synthFailCtrl.initialize();
      synthFailCtrl.harness.setAutoSleepMinutes(0);
      await synthFailCtrl.harness.startRun('Merge fails');

      expect(synthFailCtrl.harness.phase, HarnessPhase.completed);
      expect(synthFailCtrl.harness.outcome, HarnessRunOutcome.partial);
      expect(synthFailCtrl.harness.synthesizedOutput, contains('Worker output default'));
      expect(synthFailCtrl.harness.synthesizedOutput, contains('Worker output acc_2'));

      // 2. Single completed output with 2 slices skips synthesis.
      final singleOkBackend = _LowAuditBackend(
        settings: _twoAccounts(),
        failPreflightQuotaProfiles: {'acc_2'},
      );
      final singleOkCtrl = _LowAuditController(backend: singleOkBackend);
      addTearDown(singleOkCtrl.dispose);
      await singleOkCtrl.initialize();
      singleOkCtrl.harness.setAutoSleepMinutes(0);
      await singleOkCtrl.harness.startRun('One passes');

      expect(singleOkCtrl.harness.phase, HarnessPhase.completed);
      expect(singleOkCtrl.harness.outcome, HarnessRunOutcome.partial);
      expect(
        singleOkBackend.rpcLog.where((r) {
          if (r.method != 'SendUserCascadeMessage') return false;
          final txt = ((r.body['items'] as List).first as Map)['text'].toString();
          return txt.contains('Synthesize them into one clear');
        }),
        isEmpty,
      );
      expect(singleOkCtrl.harness.synthesizedOutput, contains('Done by default'));
    },
  );

  test(
    'CL-21: synthesizeNow calls ensureNodeRunning for offline lead worker',
    () async {
      final backend = _LowAuditBackend(
        settings: const ClientSettings(
          activeAccountId: 'lead',
          accounts: [
            AccountProfile(
              id: 'lead',
              appDataDir: 'lead',
              label: 'Lead',
              email: 'lead@test',
            ),
            AccountProfile(
              id: 'acc_2',
              appDataDir: 'a2',
              label: 'Worker 2',
              email: 'w2@test',
              isolated: true,
            ),
            AccountProfile(
              id: 'acc_3',
              appDataDir: 'a3',
              label: 'Worker 3',
              email: 'w3@test',
              isolated: true,
            ),
          ],
        ),
      );
      final ctrl = _LowAuditController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.harness.setAutoSleepMinutes(0);
      ctrl.harness.loadHistoryRun(
        HarnessRunRecord(
          id: 'r1',
          timestamp: DateTime(2026, 1, 1),
          mode: HarnessMode.broadcast,
          workspaceMode: HarnessWorkspaceMode.readOnly,
          prompt: 'Task',
          phase: HarnessPhase.error,
          outcome: HarnessRunOutcome.failed,
          slices: const [
            HarnessSlice(
              profileId: 'acc_2',
              accountLabel: 'Worker 2',
              title: 'A',
              prompt: 'PA',
              status: HarnessNodeRunStatus.completed,
              outputText: 'Output A',
            ),
            HarnessSlice(
              profileId: 'acc_3',
              accountLabel: 'Worker 3',
              title: 'B',
              prompt: 'PB',
              status: HarnessNodeRunStatus.completed,
              outputText: 'Output B',
            ),
          ],
        ),
      );
      backend.startedWorkers.clear();
      await ctrl.harness.synthesizeNow();

      expect(backend.startedWorkers, contains('acc_2'));
      expect(ctrl.harness.phase, HarnessPhase.completed);
      expect(ctrl.harness.synthesizedOutput, 'Merged summary');
    },
  );

  testWidgets('CL-21: Re-merge button is visible when phase is error and >1 outputs exist', (
    tester,
  ) async {
    final backend = _LowAuditBackend(settings: _twoAccounts());
    final ctrl = _LowAuditController(backend: backend);
    addTearDown(ctrl.dispose);
    ctrl.harness.loadHistoryRun(
      HarnessRunRecord(
        id: 'err-merge',
        timestamp: DateTime(2026, 1, 1),
        mode: HarnessMode.broadcast,
        workspaceMode: HarnessWorkspaceMode.readOnly,
        prompt: 'Merge failed run',
        phase: HarnessPhase.error,
        outcome: HarnessRunOutcome.failed,
        slices: const [
          HarnessSlice(
            profileId: 'default',
            accountLabel: 'Lead',
            title: 'A',
            prompt: 'PA',
            status: HarnessNodeRunStatus.completed,
            outputText: 'Output A',
          ),
          HarnessSlice(
            profileId: 'acc_2',
            accountLabel: 'Worker 2',
            title: 'B',
            prompt: 'PB',
            status: HarnessNodeRunStatus.completed,
            outputText: 'Output B',
          ),
        ],
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 420,
            height: 900,
            child: AccountHarnessPanel(controller: ctrl),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Re-merge'), findsOneWidget);
  });

  testWidgets(
    'CL-22: completed slice clears interaction error and shows output',
    (tester) async {
      final backend = _LowAuditBackend(
        settings: _twoAccounts(),
        onSendMessage: (profileId, cid, prompt, streamId, b) {
          if (profileId == 'acc_2') {
            b.emitStatus(
              streamId,
              cid,
              'CASCADE_RUN_STATUS_WAITING',
              indices: [0],
              steps: [
                {
                  'status': 'CORTEX_STEP_STATUS_WAITING',
                  'runCommand': {'commandLine': 'echo hi'},
                  'requestedInteraction': {'runCommand': <String, dynamic>{}},
                },
              ],
            );
          } else {
            b.emitCompletion(streamId, cid, 'Lead output');
          }
        },
        onHandleInteraction: (requestId, profileId, method, body, b) {
          b.emitRpcError(requestId, 'temporary RPC blip');
          return true;
        },
      );
      final ctrl = _LowAuditController(backend: backend);
      addTearDown(ctrl.dispose);

      await tester.runAsync(() async {
        await ctrl.initialize();
        ctrl.harness.setAutoSleepMinutes(0);
        ctrl.harness.setMode(HarnessMode.broadcast);
        ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);

        final runFuture = ctrl.harness.startRun('Run with interaction blip');
        await pumpUntil(
          () => ctrl.harness.slices
              .where((s) => s.profileId == 'acc_2')
              .firstOrNull
              ?.status ==
              HarnessNodeRunStatus.waiting,
        );

        await ctrl.harness.respondToNodeInteraction('acc_2', allow: true);
        final waiting = ctrl.harness.slices.firstWhere(
          (s) => s.profileId == 'acc_2',
        );
        expect(waiting.error, isNull);
        expect(waiting.interactionError, contains('temporary RPC blip'));

        // Complete the worker slice anyway.
        final cid = waiting.cascadeId!;
        final streamId = backend.streamByCascade[cid]!;
        backend.emitCompletion(streamId, cid, 'Final worker answer');
        await runFuture;
      });

      final done = ctrl.harness.slices.firstWhere(
        (s) => s.profileId == 'acc_2',
      );
      expect(done.status, HarnessNodeRunStatus.completed);
      expect(done.error, isNull);
      expect(done.interactionError, isNull);

      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 1300,
              child: AccountHarnessPanel(controller: ctrl),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final sliceCard = find.byKey(const ValueKey('cluster_slice_acc_2'));
      final sliceHeader = find.descendant(
        of: sliceCard,
        matching: find.textContaining('w2@test'),
      );
      await tester.ensureVisible(sliceHeader.first);
      await tester.pumpAndSettle();
      await tester.tap(sliceHeader.first);
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: sliceCard,
          matching: find.byWidgetPredicate(
            (w) => w is AgyMarkdownView && w.data == 'Final worker answer',
          ),
        ),
        findsOneWidget,
      );
    },
  );

  test(
    'CL-22: interaction RPC is skipped if pendingInteractionStep.index changes during trajectoryId resolve',
    () async {
      String? pendingTrajReqId;
      final backend = _LowAuditBackend(
        settings: _twoAccounts(),
        onStartCascade: (profileId, cid) => {'cascadeId': cid},
        onSendMessage: (profileId, cid, prompt, streamId, b) {
          if (profileId == 'acc_2') {
            b.emitStatus(
              streamId,
              cid,
              'CASCADE_RUN_STATUS_WAITING',
              indices: [0],
              steps: [
                {
                  'status': 'CORTEX_STEP_STATUS_WAITING',
                  'runCommand': {'commandLine': 'step0'},
                  'requestedInteraction': {'runCommand': <String, dynamic>{}},
                },
              ],
            );
          } else {
            b.emitCompletion(streamId, cid, 'Lead done');
          }
        },
        onGetCascadeTrajectory: (requestId, profileId, body, b) {
          pendingTrajReqId = requestId;
          return true;
        },
      );
      final ctrl = _LowAuditController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.harness.setAutoSleepMinutes(0);
      ctrl.harness.setMode(HarnessMode.broadcast);
      ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);

      final runFuture = ctrl.harness.startRun('Step changes mid-resolve');
      await pumpUntil(
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );

      final respondFuture = ctrl.harness.respondToNodeInteraction(
        'acc_2',
        allow: true,
      );
      await pumpUntil(() => pendingTrajReqId != null);

      // Advance waiting step from index 0 to index 2 while trajectoryId resolves.
      final cid = ctrl.harness.slices
          .firstWhere((s) => s.profileId == 'acc_2')
          .cascadeId!;
      final streamId = backend.streamByCascade[cid]!;
      backend.emitStatus(
        streamId,
        cid,
        'CASCADE_RUN_STATUS_WAITING',
        indices: [0, 2],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_DONE',
            'runCommand': {'commandLine': 'step0'},
          },
          {
            'status': 'CORTEX_STEP_STATUS_WAITING',
            'runCommand': {'commandLine': 'step2'},
            'requestedInteraction': {'runCommand': <String, dynamic>{}},
          },
        ],
      );
      await pumpUntil(
        () =>
            ctrl.harness.slices
                .firstWhere((s) => s.profileId == 'acc_2')
                .pendingInteractionStep
                ?.index ==
            2,
      );

      backend.emitRpcOk(pendingTrajReqId!, {
        'trajectory': {'trajectoryId': 'resolved_traj'},
      });
      await respondFuture;

      expect(
        backend.rpcLog.where((r) => r.method == 'HandleCascadeUserInteraction'),
        isEmpty,
      );

      backend.emitStatus(
        streamId,
        cid,
        'CASCADE_RUN_STATUS_IDLE',
        indices: [0, 2],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_DONE',
            'plannerResponse': {'response': 'Done'},
          },
          {
            'status': 'CORTEX_STEP_STATUS_DONE',
            'runCommand': {'commandLine': 'step2'},
          },
        ],
      );
      await runFuture;
    },
  );

  testWidgets(
    'CL-23: validation error, boot/preflight titles, history finishedAt, retryNode runStartedAt, and human status labels',
    (tester) async {
      final histDir = Directory.systemTemp.createTempSync('repultion-cl23-');
      addTearDown(() => histDir.deleteSync(recursive: true));
      final histFile = File(p.join(histDir.path, 'cluster_history.json'));

      final backend = _LowAuditBackend(
        settings: _twoAccounts(),
        failBootProfiles: {'acc_2'},
      );
      final ctrl = _LowAuditController(backend: backend);
      addTearDown(ctrl.dispose);
      final harness = AccountHarnessOrchestrator(
        ctrl,
        historyFileOverride: histFile,
      );
      addTearDown(harness.dispose);

      await tester.runAsync(() async {
        await ctrl.initialize();
        harness.setAutoSleepMinutes(0);
        await harness.startRun('Run with one boot failure');
      });

      final bootFailedSlice = harness.slices.firstWhere(
        (s) => s.profileId == 'acc_2',
      );
      expect(bootFailedSlice.title, isNot('Preparing…'));
      expect(bootFailedSlice.finishedAt, isNotNull);

      // Validation error must not flip completed phase to error ("finished with errors").
      await harness.startRun('   ');
      expect(harness.phase, HarnessPhase.completed);
      expect(harness.runError, isNotNull);

      // History record preserves finishedAt across JSON round-trip.
      final started = DateTime(2026, 1, 1, 10, 0, 0);
      final finished = DateTime(2026, 1, 1, 10, 2, 15);
      final rec = HarnessRunRecord(
        id: 'hist-1',
        timestamp: started,
        mode: HarnessMode.autoSplit,
        workspaceMode: HarnessWorkspaceMode.readOnly,
        prompt: 'Timed run',
        phase: HarnessPhase.completed,
        outcome: HarnessRunOutcome.success,
        slices: const [],
      );
      final decoded = HarnessRunRecord.fromJson({
        ...rec.toJson(),
        'finishedAt': finished.toIso8601String(),
      });
      expect(decoded.toJson()['finishedAt'], finished.toIso8601String());
      harness.loadHistoryRun(decoded);
      expect(harness.runFinishedAt, finished);

      // Retry resets runStartedAt.
      final oldStart = DateTime(2026, 1, 1, 10, 0, 0);
      harness.loadHistoryRun(
        HarnessRunRecord(
          id: 'retry-old',
          timestamp: oldStart,
          mode: HarnessMode.broadcast,
          workspaceMode: HarnessWorkspaceMode.readOnly,
          prompt: 'Old run',
          phase: HarnessPhase.error,
          outcome: HarnessRunOutcome.failed,
          slices: const [
            HarnessSlice(
              profileId: 'default',
              accountLabel: 'Lead',
              title: 'Timed out task',
              prompt: 'Do it',
              status: HarnessNodeRunStatus.timedOut,
              error: 'timeout',
            ),
          ],
        ),
      );
      final beforeRetry = DateTime.now();
      await tester.runAsync(() async {
        await harness.retryNode('default');
      });
      expect(harness.runStartedAt, isNotNull);
      expect(harness.runStartedAt!.isBefore(beforeRetry), isFalse);

      // Retry failure to start worker also sets finishedAt on the slice.
      harness.loadHistoryRun(
        HarnessRunRecord(
          id: 'retry-fail-boot',
          timestamp: oldStart,
          mode: HarnessMode.broadcast,
          workspaceMode: HarnessWorkspaceMode.readOnly,
          prompt: 'Old fail',
          phase: HarnessPhase.error,
          outcome: HarnessRunOutcome.failed,
          slices: const [
            HarnessSlice(
              profileId: 'acc_2',
              accountLabel: 'Worker 2',
              title: 'Failed to start',
              prompt: 'Retry me',
              status: HarnessNodeRunStatus.failed,
              error: 'Boot exploded',
            ),
          ],
        ),
      );
      await tester.runAsync(() async {
        await harness.retryNode('acc_2');
      });
      final retriedFail = harness.slices.single;
      expect(retriedFail.status, HarnessNodeRunStatus.failed);
      expect(retriedFail.finishedAt, isNotNull);

      // History UI row does not expose raw phase.name ("completed" / "error").
      ctrl.harness.loadHistoryRun(
        HarnessRunRecord(
          id: 'ui-hist',
          timestamp: started,
          mode: HarnessMode.autoSplit,
          workspaceMode: HarnessWorkspaceMode.readOnly,
          prompt: 'First UI run',
          phase: HarnessPhase.completed,
          outcome: HarnessRunOutcome.success,
          slices: const [],
        ),
      );
      await tester.runAsync(() async {
        ctrl.harness.setAutoSleepMinutes(0);
        await ctrl.harness.startRun('UI history check');
      });
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 1300,
              child: AccountHarnessPanel(controller: ctrl),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final recentHeader = find.textContaining('Recent Runs');
      await tester.ensureVisible(recentHeader);
      await tester.pumpAndSettle();
      await tester.tap(recentHeader);
      await tester.pumpAndSettle();

      expect(ctrl.harness.runHistory.single.phase, HarnessPhase.completed);
      expect(ctrl.harness.runHistory.single.outcome, HarnessRunOutcome.partial);
      expect(find.textContaining(' · completed'), findsNothing);
      expect(find.textContaining(' · Partial'), findsOneWidget);
    },
  );

  testWidgets(
    'CL-26: split view and Open in chat are hidden for non-primary and failed-over slices',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final backend = _LowAuditBackend(settings: _twoAccounts());
      final ctrl = _LowAuditController(backend: backend);
      addTearDown(ctrl.dispose);

      // Primary slice failed over to a non-primary worker must hide Split View.
      ctrl.harness.loadHistoryRun(
        HarnessRunRecord(
          id: 'cl26-failover',
          timestamp: DateTime(2026, 1, 1),
          mode: HarnessMode.broadcast,
          workspaceMode: HarnessWorkspaceMode.readOnly,
          prompt: 'Failover check',
          phase: HarnessPhase.completed,
          slices: const [
            HarnessSlice(
              profileId: 'default',
              executedByProfileId: 'acc_2',
              accountLabel: 'Lead',
              title: 'Failed-over Slice',
              prompt: 'P1',
              status: HarnessNodeRunStatus.completed,
              cascadeId: 'cid-failover',
            ),
          ],
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 1300,
              child: AccountHarnessPanel(controller: ctrl),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('Open worker in Split View'), findsNothing);

      ctrl.harness.loadHistoryRun(
        HarnessRunRecord(
          id: 'cl26-run',
          timestamp: DateTime(2026, 1, 1),
          mode: HarnessMode.broadcast,
          workspaceMode: HarnessWorkspaceMode.sharedWorkspace,
          prompt: 'Check split visibility',
          phase: HarnessPhase.running,
          slices: const [
            HarnessSlice(
              profileId: 'default',
              accountLabel: 'Lead',
              title: 'Primary Slice',
              prompt: 'P1',
              status: HarnessNodeRunStatus.completed,
              cascadeId: 'cid-primary',
            ),
            HarnessSlice(
              profileId: 'acc_2',
              accountLabel: 'Worker 2',
              title: 'Pool Slice',
              prompt: 'P2',
              status: HarnessNodeRunStatus.waiting,
              cascadeId: 'cid-pool',
              pendingInteractionStep: ChatStep(
                index: 0,
                kind: ChatStepKind.other,
                rawType: 'askQuestion',
                status: 'WAITING',
                text: '',
                waitingForInteraction: true,
                requestedInteraction: {
                  'askQuestion': {
                    'questions': [
                      {
                        'id': 'q1',
                        'prompt': 'Proceed?',
                        'options': [
                          {'id': 'yes', 'label': 'Yes'},
                        ],
                      },
                    ],
                  },
                },
              ),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final primarySlice = find.byKey(const ValueKey('cluster_slice_default'));
      final poolSlice = find.byKey(const ValueKey('cluster_slice_acc_2'));
      expect(
        find.descendant(
          of: primarySlice,
          matching: find.byTooltip('Open worker in Split View'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: poolSlice,
          matching: find.byTooltip('Open worker in Split View'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(of: poolSlice, matching: find.text('Open in chat')),
        findsNothing,
      );

      await tester.tap(
        find.descendant(
          of: primarySlice,
          matching: find.byTooltip('Open worker in Split View'),
        ),
      );
      expect(ctrl.openedSplitIds, ['cid-primary']);
    },
  );

  testWidgets(
    'CL-28: swarm normalizes map phases, handles case-insensitive mentions, goalLine isEmpty, Board truncation, and relative screenshot dir',
    (tester) async {
      // 1. Map-form phase normalization.
      final mapSnap = SwarmSnapshot.parse(
        swarmJson: {
          'members': {
            'alpha': {'phase': 'SWARM_MEMBER_PHASE_WORKING'},
          },
        },
        boardJsonl: jsonEncode({
          'from': 'lead',
          'body': 'Ping @Alpha and mail user@example.com',
        }),
      );
      expect(mapSnap.workers.single.state, 'working');
      expect(mapSnap.messages.single.mentions, contains('alpha'));
      expect(mapSnap.messages.single.mentions, isNot(contains('example')));

      // 2. isEmpty includes goalLine.
      expect(const SwarmSnapshot(goalLine: 'Ship v2').isEmpty, isFalse);

      // 3. Relative screenshot traversal outside baseDir is dropped.
      final traversalSnap = SwarmSnapshot.parse(
        baseDir: '/tmp/swarm_root/swarm',
        boardJsonl: [
          jsonEncode({'from': 'lead', 'body': 'Screenshot: ../../secret.png | Escape'}),
          jsonEncode({'from': 'lead', 'body': 'Screenshot: ../swarm2/evil.png | Sibling'}),
          jsonEncode({'from': 'lead', 'body': 'Screenshot: sub/ok.png | Valid'}),
        ].join('\n'),
      );
      expect(traversalSnap.screenshots.map((s) => s.path).toList(), [
        p.normalize('/tmp/swarm_root/swarm/sub/ok.png'),
      ]);

      // 4. Board (500+) truncation indicator + relative screenshot path from dir.
      final tmpDir = Directory.systemTemp.createTempSync('repultion-swarm-cl28-');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final swarmDir = Directory(p.join(tmpDir.path, 'swarm'))..createSync();
      final shotFile = File(p.join(swarmDir.path, 'shot.png'))
        ..writeAsBytesSync(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==',
          ),
        );
      final lines = [
        for (var i = 0; i <= 500; i++)
          jsonEncode({
            'from': 'lead',
            'body': i == 500
                ? 'Screenshot: shot.png | Final shot'
                : 'msg $i',
          }),
      ];
      File(p.join(swarmDir.path, 'board.jsonl')).writeAsStringSync(
        lines.join('\n'),
      );

      final backend = _LowAuditBackend(settings: _twoAccounts());
      debugSwarmBrainRoot = p.dirname(tmpDir.path);
      addTearDown(() => debugSwarmBrainRoot = null);
      final ctrl = _LowAuditController(backend: backend)
        ..setActiveCascadeIdForTest(p.basename(tmpDir.path));
      addTearDown(ctrl.dispose);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 420,
                height: 580,
                child: SwarmPanel(controller: ctrl),
              ),
            ),
          ),
        );
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (find.textContaining('Board (').evaluate().isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });

      expect(find.text('Board (500+)'), findsOneWidget);

      await tester.tap(find.text('Timeline (1)'));
      await tester.runAsync(() async {
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (find.byType(Image).evaluate().isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();

      final img = tester.widget<Image>(find.byType(Image).first);
      final provider = img.image is ResizeImage
          ? (img.image as ResizeImage).imageProvider
          : img.image;
      expect(provider, isA<FileImage>());
      expect(
        p.normalize((provider as FileImage).file.path),
        p.normalize(shotFile.resolveSymbolicLinksSync()),
      );
    },
  );

  test(
    'CL-30 + N-41: quota preflight matches by model metadata and handles string, null, and integer remainingFraction',
    () async {
      const geminiWithMisleadingId = ModelOption(
        id: 'custom-claude-proxy',
        label: 'Gemini 4 Neon (High)',
        provider: 'Google',
      );
      const claudeWithOpaqueId = ModelOption(
        id: 'placeholder-123',
        label: 'Claude Sonnet (High)',
        provider: 'Anthropic',
      );

      Future<HarnessSlice> runPreflightCase({
        required ModelOption model,
        required List<Map<String, dynamic>> groups,
      }) async {
        final backend = _LowAuditBackend(
          settings: _twoAccounts(),
          quotaResponseByProfile: {
            'acc_2': {'groups': groups},
          },
        );
        final ctrl = _LowAuditController(
          backend: backend,
          modelsOverride: const [geminiWithMisleadingId, claudeWithOpaqueId],
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        ctrl.harness.setAutoSleepMinutes(0);
        ctrl.harness.setNodeModelOverride('acc_2', model.id);
        await ctrl.harness.startRun('Check metadata match');
        return ctrl.harness.slices.firstWhere((s) => s.profileId == 'acc_2');
      }

      // 1. Misleading ID with "claude", metadata says Gemini -> Gemini is 0.0 -> rejected.
      final s1 = await runPreflightCase(
        model: geminiWithMisleadingId,
        groups: [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {'window': '5h', 'remainingFraction': 0.0},
            ],
          },
          {
            'displayName': 'Claude / GPT Models',
            'buckets': [
              {'window': '5h', 'remainingFraction': 0.9},
            ],
          },
        ],
      );
      expect(s1.status, HarnessNodeRunStatus.failed);
      expect(s1.error, contains('Quota exhausted'));

      // 2. Opaque ID with Claude metadata + string remainingFraction (N-41) -> rejected without TypeError.
      final s2 = await runPreflightCase(
        model: claudeWithOpaqueId,
        groups: [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {'window': '5h', 'remainingFraction': 0.9},
            ],
          },
          {
            'displayName': 'Claude / GPT Models',
            'buckets': [
              {'window': '5h', 'remainingFraction': '0.5'},
              {'window': 'weekly', 'remainingFraction': 0.0},
            ],
          },
        ],
      );
      expect(s2.status, HarnessNodeRunStatus.failed);
      expect(s2.error, contains('Quota exhausted'));

      // 3. remainingFraction: null with future resetTime (proto3 omitted zero) -> exhausted.
      final futureReset = DateTime.now().toUtc().add(const Duration(hours: 2));
      final s3 = await runPreflightCase(
        model: geminiWithMisleadingId,
        groups: [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': null,
                'resetTime': futureReset.toIso8601String(),
              },
            ],
          },
        ],
      );
      expect(s3.status, HarnessNodeRunStatus.failed);
      expect(s3.error, contains('Quota exhausted'));

      // 4. remainingFraction: null with past resetTime -> dropped (not treated as exhausted).
      final pastReset = DateTime.now().toUtc().subtract(const Duration(hours: 2));
      final s4 = await runPreflightCase(
        model: geminiWithMisleadingId,
        groups: [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': null,
                'resetTime': pastReset.toIso8601String(),
              },
            ],
          },
        ],
      );
      expect(s4.status, HarnessNodeRunStatus.completed);

      // 5. Integer remainingFraction: 0 -> exhausted.
      final s5 = await runPreflightCase(
        model: claudeWithOpaqueId,
        groups: [
          {
            'displayName': 'Claude / GPT Models',
            'buckets': [
              {'window': '5h', 'remainingFraction': 0},
            ],
          },
        ],
      );
      expect(s5.status, HarnessNodeRunStatus.failed);
      expect(s5.error, contains('Quota exhausted'));
    },
  );
}
