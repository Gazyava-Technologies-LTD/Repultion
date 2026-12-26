import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/agy_ffi.dart' show kLanguageServerService;
import 'package:agy_client/core/cluster/run_worktrees.dart';
import 'package:agy_client/core/cluster/turns.dart';
import 'package:agy_client/core/cluster/workers.dart';
import 'package:agy_client/core/controllers/voice.dart';
import 'package:agy_client/core/controllers/workspace.dart';
import 'package:agy_client/core/diag_reporter.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/git.dart';
import 'package:agy_client/core/services/git_process.dart';
import 'package:agy_client/core/services/quota.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _R12Backend extends FakeNativeBackend {
  _R12Backend({
    super.supportsVoiceInput = false,
    super.initialVoiceStatus,
    ClientSettings? initialSettings,
  }) : super(
         serverState: 'running',
         nativeLoaded: false,
         supportsEventWakeup: true,
         initialSettings: initialSettings ?? _threeAccounts(),
       );

  static ClientSettings _threeAccounts() => const ClientSettings(
    autoStartServer: false,
    accounts: [
      AccountProfile(
        id: 'default',
        appDataDir: 'antigravity',
        label: 'Primary',
        email: 'a@example.com',
        isolated: false,
      ),
      AccountProfile(
        id: 'b',
        appDataDir: 'antigravity',
        label: 'Worker B',
        email: 'b@example.com',
        isolated: true,
      ),
      AccountProfile(
        id: 'c',
        appDataDir: 'antigravity',
        label: 'Worker C',
        email: 'c@example.com',
        isolated: true,
      ),
    ],
  );

  final stoppedStreams = <String>[];
  final startedWatches =
      <(String id, String method, Map<String, dynamic> body)>[];
  final rpcMethods = <String>[];
  int setEventWakeupCalls = 0;
  bool throwOnSetEventWakeup = false;
  int deleteModelAsyncCalls = 0;
  Completer<List<CoreEvent>>? heldPoll;
  Completer<VoiceState>? heldStartVoice;

  @override
  void setEventWakeup(void Function()? onWakeup) {
    if (onWakeup != null) {
      setEventWakeupCalls++;
      if (throwOnSetEventWakeup) {
        throw StateError('wakeup failed');
      }
    }
    super.setEventWakeup(onWakeup);
  }

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) => ServerStatus(
    state: 'running',
    port: 9000 + profileId.hashCode % 100,
    pid: 1000 + profileId.hashCode % 100,
  );

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    startedWatches.add((streamId, method, body));
  }

  @override
  void stopStream(String streamId) {
    stoppedStreams.add(streamId);
  }

  Map<String, dynamic> quotaRpcResponse = const {};
  bool authValid = false;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcMethods.add(method);
    final data = switch (method) {
      'RetrieveUserQuotaSummary' => quotaRpcResponse,
      'GetAuthStatus' when authValid => const {
        'authResult': {'hasValidAuth': true},
      },
      _ => const <String, dynamic>{},
    };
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

  @override
  Future<List<CoreEvent>> pollEventsAsync() {
    final held = heldPoll;
    if (held != null) {
      heldPoll = null;
      return held.future;
    }
    return super.pollEventsAsync();
  }

  @override
  Future<VoiceState> startVoiceRecordingAsync({String targetKey = 'main'}) {
    final held = heldStartVoice;
    if (held != null) {
      heldStartVoice = null;
      return held.future;
    }
    return super.startVoiceRecordingAsync(targetKey: targetKey);
  }

  @override
  Future<bool> deleteLocalVoiceModelAsync(String modelId) async {
    deleteModelAsyncCalls++;
    return true;
  }
}

class _R12Controller extends HermeticTestController {
  _R12Controller(_R12Backend backend, {super.quotaCacheFile})
    : super(backend: backend);

  bool forceCurrentVcsSnapshot = false;

  WorkspaceController get ws => workspaceController;
  QuotaService get quotas => quotaService;
  GitService get git => gitService;
  VoiceController get voice => voiceController;
  WorkerPool get pool => workerPool;

  @override
  bool isCurrentVcsSnapshot(VcsState snapshot) =>
      forceCurrentVcsSnapshot || super.isCurrentVcsSnapshot(snapshot);

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> loadGeminiUserSettings() async {}
}

class _TestClusterHost implements ClusterHost {
  _TestClusterHost({
    required this.accounts,
    this.onStartStream,
    this.onPoolRpc,
  });

  @override
  final List<AccountProfile> accounts;

  final void Function(
    String streamId,
    String profileId,
    void Function(Map<String, dynamic> payload) onMessage,
    void Function(String? error)? onClose,
  )? onStartStream;

  final Future<Map<String, dynamic>> Function(
    String profileId,
    String method,
    Map<String, dynamic> body,
  )? onPoolRpc;

  @override
  AccountProfile get activeAccount => accounts.first;
  @override
  List<FileDiffItem> get activeDiffs => const [];
  @override
  List<WorkspaceEntry> get dirEntries => const [];
  @override
  String get effectivePermissionPreset =>
      'AGENT_PERMISSION_PRESET_REQUEST_REVIEW';
  @override
  bool isQuotaProbeWorker(String profileId) => false;
  @override
  void logDiag(String level, String tag, String message) {}
  @override
  String? get logFilePath => null;
  @override
  String? get openedFileUri => null;
  @override
  String get plannerMode => 'default';
  @override
  Future<Map<String, dynamic>> poolRpc(
    String profileId,
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (onPoolRpc != null) return onPoolRpc!(profileId, method, body);
    return switch (method) {
      'StartCascade' => {'cascadeId': 'cid_$profileId'},
      'GetAuthStatus' => {
        'authStatus': {'hasValidAuth': true},
      },
      'RetrieveUserQuotaSummary' => {
        'groups': [
          {
            'displayName': 'Gemini',
            'buckets': [
              {'window': '5h', 'remainingFraction': 0.9},
            ],
          },
        ],
      },
      _ => const {},
    };
  }

  @override
  void Function() pinPoolRoute(String profileId) => () {};
  @override
  ServerStatus poolWorkerStatusFor(String profileId) =>
      const ServerStatus(state: 'running', port: 9100, pid: 1000);
  @override
  Map<String, ServerStatus> get poolWorkerStatuses => {
    for (final a in accounts) a.id: poolWorkerStatusFor(a.id),
  };
  @override
  Future<Map<String, dynamic>> readPreflightQuota(String id) =>
      poolRpc(id, 'RetrieveUserQuotaSummary');
  @override
  Future<void> refreshActiveDiffs() async {}
  @override
  List<ModelOption> get models => const [];
  @override
  ModelOption? get selectedModelOption => null;
  @override
  ClientSettings get settings =>
      ClientSettings(activeAccountId: accounts.first.id, accounts: accounts);
  @override
  void startPoolStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
    void Function(Map<String, dynamic> payload) onMessage, {
    void Function(String? error)? onClose,
  }) {
    onStartStream?.call(streamId, profileId, onMessage, onClose);
  }

  @override
  ServerStatus startPoolWorker(String profileId) =>
      poolWorkerStatusFor(profileId);
  @override
  void stopAllPoolWorkers() {}
  @override
  void stopPoolStream(String streamId) {}
  @override
  void stopPoolWorker(String profileId) {}
  @override
  VcsState get vcsState => const VcsState();
}

class _HangingBlobProcess implements Process {
  final output = StreamController<List<int>>();
  final errors = StreamController<List<int>>();
  final _exit = Completer<int>();
  ProcessSignal? killedWith;

  @override
  Stream<List<int>> get stdout => output.stream;
  @override
  Stream<List<int>> get stderr => errors.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  IOSink get stdin => throw UnimplementedError();
  @override
  int get pid => 999;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killedWith = signal;
    return true;
  }
}

void main() {
  testWidgets(
    'R1-1-1 & R1-4-3: stopPoolWorker/stopAllPoolWorkers close worker custom streams',
    (tester) async {
      final backend = _R12Backend();
      final ctrl = _R12Controller(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();

      ctrl.startPoolWorker('b');
      ctrl.startPoolWorker('c');
      final closedB = <String?>[];
      final closedC = <String?>[];
      final closedPrimary = <String?>[];
      ctrl.startPoolStream(
        'sb',
        'b',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedB.add,
      );
      ctrl.startPoolStream(
        'sc',
        'c',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedC.add,
      );
      ctrl.startPoolStream(
        'sp',
        'default',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedPrimary.add,
      );

      ctrl.stopPoolWorker('b');
      expect(closedB, ['Server stopped']);
      expect(closedC, isEmpty);
      expect(closedPrimary, isEmpty);

      ctrl.stopAllPoolWorkers();
      expect(closedC, ['Server stopped']);
      expect(closedPrimary, isEmpty);
    },
  );

  testWidgets(
    'R1-1-1 & R1-4-3: promoting worker to primary closes its old pool stream and preserves other pool streams across serverContext change',
    (tester) async {
      final backend = _R12Backend();
      final ctrl = _R12Controller(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();

      ctrl.startPoolWorker('b');
      ctrl.startPoolWorker('c');
      final closedB = <String?>[];
      final closedPrimary = <String?>[];
      final closedC = <String?>[];
      final messagesC = <Map<String, dynamic>>[];

      ctrl.startPoolStream(
        'sb',
        'b',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedB.add,
      );
      ctrl.startPoolStream(
        'sp',
        'default',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedPrimary.add,
      );
      ctrl.startPoolStream(
        'sc',
        'c',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        messagesC.add,
        onClose: closedC.add,
      );

      final pollGate = Completer<List<CoreEvent>>();
      backend.heldPoll = pollGate;
      backend.enqueueEvent(
        const CoreEvent(type: 'logLine', raw: {'line': 'trigger'}),
      );
      await tester.pump();

      await ctrl.switchAccount('b');
      expect(closedB, ['Server restarted']);
      expect(closedPrimary, ['Server restarted']);
      expect(closedC, isEmpty);

      pollGate.complete([
        const CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'sc',
            'payload': {'ok': true},
          },
        ),
        const CoreEvent(
          type: 'streamClosed',
          raw: {'streamId': 'sc', 'error': 'pool ended'},
        ),
      ]);
      await tester.pump();
      await tester.pump(Duration.zero);

      expect(messagesC, [
        {'ok': true},
      ]);
      expect(closedC, ['pool ended']);
    },
  );

  testWidgets(
    'R1-1-2: quota cache uses unique sibling temp files and preserves unrelated .tmp',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('repultion_quota_r12_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final cacheFile = File(p.join(tmpDir.path, 'quota_cache.json'));
      final staticTmp = File('${cacheFile.path}.tmp')
        ..writeAsStringSync('keep-me');
      final backend = _R12Backend();
      final ctrl = _R12Controller(backend, quotaCacheFile: cacheFile);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();

      ctrl.quotas.flushPersistedQuotasSync();
      expect(staticTmp.readAsStringSync(), 'keep-me');
      final leftover = tmpDir
          .listSync()
          .where((e) => e.path.contains('.tmp.'))
          .toList();
      expect(leftover, isEmpty);
    },
  );

  test(
    'R1-4-1: RunWorktrees.reconcile clears _reconcileInFlight so subsequent calls re-run',
    () async {
      var listCalls = 0;
      final tmpDir = Directory.systemTemp.createTempSync('repultion_rec_r12_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final wt = RunWorktrees(
        (args) async {
          if (args.contains('list')) {
            listCalls++;
            return (exitCode: 0, stdout: '', stderr: '');
          }
          if (args.contains('--show-toplevel')) {
            return (exitCode: 0, stdout: '${tmpDir.path}\n', stderr: '');
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
        updateSlice: (_, fn) {},
        isDisposed: () => false,
        notify: () {},
        refreshActiveDiffs: () async {},
      );

      await wt.reconcile(workspaceUri: tmpDir.path);
      await wt.reconcile(workspaceUri: tmpDir.path);
      expect(listCalls, 2);
    },
  );

  testWidgets(
    'R1-4-2: _gitBlob kills timed-out process and releases stdout/stderr listeners',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('repultion_blob_r12_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final backend = _R12Backend();
      final ctrl = _R12Controller(backend)..forceCurrentVcsSnapshot = true;
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();

      final wsUri = pathToFileUri(tmpDir.path);
      ctrl.ws.currentDirUri = wsUri;
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(activeWorkspaceUri: wsUri),
      );
      ctrl.git.gitBlobTimeout = const Duration(seconds: 10);
      ctrl.git.debugGitRootRunner = (_) async =>
          ProcessResult(1, 0, tmpDir.path, '');
      ctrl.ws.workspaceGeneration = 1;
      final snapshot = VcsState(
        vcsType: 'git',
        currentRef: 'main',
        repoPath: tmpDir.path,
        workingChanges: const [VcsChangeItem(path: 'a.txt', status: 'M')],
      );
      final proc = _HangingBlobProcess();
      final started = Completer<void>();

      var done = false;
      ({List<int>? original, List<int>? modified})? res;
      final diffFuture = withGitProcessStarter(
        () => ctrl.git.gitChangeDiff(
          snapshot,
          const VcsChangeItem(path: 'a.txt', status: 'M'),
        ),
        (exe, args, {workingDirectory, environment}) async {
          if (!started.isCompleted) started.complete();
          return proc;
        },
      ).then((value) => res = value).whenComplete(() => done = true);
      await pumpWidgetUntil(tester, () => started.isCompleted);
      expect(proc.output.hasListener, isTrue);
      expect(proc.errors.hasListener, isTrue);

      await tester.pump(const Duration(seconds: 10));
      await pumpWidgetUntil(tester, () => done);
      await diffFuture;
      expect(res?.original, isNull);
      expect(proc.killedWith, ProcessSignal.sigkill);
      expect(proc.output.hasListener, isFalse);
      expect(proc.errors.hasListener, isFalse);
    },
  );

  testWidgets(
    'R1-4-2: _gitBlob kills process and cancels pipes immediately on oversize FileSystemException',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('repultion_blob_big_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final backend = _R12Backend();
      final ctrl = _R12Controller(backend)..forceCurrentVcsSnapshot = true;
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();

      final wsUri = pathToFileUri(tmpDir.path);
      ctrl.ws.currentDirUri = wsUri;
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(activeWorkspaceUri: wsUri),
      );
      ctrl.git.debugGitRootRunner = (_) async =>
          ProcessResult(1, 0, tmpDir.path, '');
      final snapshot = VcsState(
        vcsType: 'git',
        currentRef: 'main',
        repoPath: tmpDir.path,
        workingChanges: const [VcsChangeItem(path: 'a.txt', status: 'M')],
      );
      final proc = _HangingBlobProcess();
      final started = Completer<void>();

      Object? caught;
      var finished = false;
      final diffFuture = withGitProcessStarter(
        () => ctrl.git.gitChangeDiff(
          snapshot,
          const VcsChangeItem(path: 'a.txt', status: 'M'),
        ),
        (exe, args, {workingDirectory, environment}) async {
          if (!started.isCompleted) started.complete();
          return proc;
        },
      ).catchError((Object e) {
        caught = e;
        return null;
      }).whenComplete(() => finished = true);
      await pumpWidgetUntil(tester, () => started.isCompleted);
      proc.output.add(
        List<int>.filled(WorkspaceController.maxTextPreviewBytes + 1, 65),
      );
      await pumpWidgetUntil(tester, () => finished);
      await diffFuture;

      expect(caught, isA<FileSystemException>());
      expect(proc.killedWith, ProcessSignal.sigkill);
      expect(proc.output.hasListener, isFalse);
      expect(proc.errors.hasListener, isFalse);
    },
  );

  test(
    'R1-4-4 & R1-4-7: turns combine error text with codeOrOutput and ignore CANCELING',
    () async {
      void Function(Map<String, dynamic>)? emit;
      final host = _TestClusterHost(
        accounts: const [AccountProfile(id: 'a', appDataDir: 'a', label: 'A')],
        onStartStream: (_, _, onMessage, _) => emit = onMessage,
      );
      final turns = ClusterTurns(host);

      final turnFuture = turns.run(
        workspaceMode: HarnessWorkspaceMode.readOnly,
        workspaceUri: null,
        runId: 1,
        streamTag: 't1',
        profileId: 'a',
        prompt: 'go',
        modelId: null,
        workspaceUriOverride: null,
        includeWorkspace: false,
        onCascadeStarted: (_) {},
        onProgress: (_, _, _, _, _) {},
        onWaitingChanged: (_, _) {},
        isCancelled: () => false,
      );
      await pumpUntil(() => emit != null);

      var done = false;
      Object? turnError;
      unawaited(
        turnFuture.then(
          (_) => done = true,
          onError: (Object e) {
            done = true;
            turnError = e;
          },
        ),
      );
      emit!({
        'update': {
          'mainTrajectoryUpdate': {'status': 'CASCADE_RUN_STATUS_CANCELING'},
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse);

      emit!({
        'update': {
          'mainTrajectoryUpdate': {
            'status': 'CASCADE_RUN_STATUS_ERROR',
            'stepsUpdate': {
              'indices': [0],
              'steps': [
                {
                  'type': 'CORTEX_STEP_TYPE_ERROR_MESSAGE',
                  'status': 'CORTEX_STEP_STATUS_ERROR',
                  'errorMessage': {
                    'error': {
                      'userErrorMessage': 'Request failed',
                      'details': '429 RESOURCE_EXHAUSTED',
                    },
                  },
                },
              ],
            },
          },
        },
      });
      await pumpUntil(() => done);
      expect(turnError, isA<StateError>());
      expect(turnError.toString(), contains('Request failed'));
      expect(turnError.toString(), contains('429 RESOURCE_EXHAUSTED'));
      expect(isFailoverEligibleError(turnError!), isTrue);
    },
  );

  testWidgets(
    'R1-4-6: stale poll RUNNING does not clear newer stream WAITING; real poll exit calls onWaitingChanged(false, null)',
    (tester) async {
      void Function(Map<String, dynamic>)? emit;
      var pollCalls = 0;
      Completer<Map<String, dynamic>>? heldSummary;
      final waitingEvents = <(bool, ChatStep?)>[];

      final host = _TestClusterHost(
        accounts: const [AccountProfile(id: 'a', appDataDir: 'a', label: 'A')],
        onStartStream: (_, _, onMessage, _) => emit = onMessage,
        onPoolRpc: (profileId, method, body) async {
          if (method == 'StartCascade') return {'cascadeId': 'cid_a'};
          if (method == 'GetCascadeTrajectorySteps') {
            return {'steps': const <dynamic>[]};
          }
          if (method == 'GetAllCascadeTrajectories') {
            pollCalls++;
            if (pollCalls == 1) {
              heldSummary = Completer<Map<String, dynamic>>();
              return heldSummary!.future;
            }
            return {
              'trajectorySummaries': {
                'cid_a': {'status': 'CASCADE_RUN_STATUS_RUNNING'},
              },
            };
          }
          return const {};
        },
      );
      final turns = ClusterTurns(host);
      final runFuture = turns.run(
        workspaceMode: HarnessWorkspaceMode.readOnly,
        workspaceUri: null,
        runId: 1,
        streamTag: 't2',
        profileId: 'a',
        prompt: 'go',
        modelId: null,
        workspaceUriOverride: null,
        includeWorkspace: false,
        onCascadeStarted: (_) {},
        onProgress: (_, _, _, _, _) {},
        onWaitingChanged: (w, step) => waitingEvents.add((w, step)),
        isCancelled: () => false,
      );
      await tester.pump();
      expect(emit, isNotNull);

      await tester.pump(const Duration(seconds: 3));
      expect(heldSummary, isNotNull);

      emit!({
        'update': {
          'mainTrajectoryUpdate': {'status': 'CASCADE_RUN_STATUS_WAITING'},
        },
      });
      await tester.pump();
      expect(waitingEvents, [(true, null)]);

      heldSummary!.complete({
        'trajectorySummaries': {
          'cid_a': {'status': 'CASCADE_RUN_STATUS_RUNNING'},
        },
      });
      await tester.pump();
      expect(waitingEvents, [(true, null)]);

      await tester.pump(const Duration(seconds: 3));
      expect(waitingEvents, [(true, null), (false, null)]);

      turns.stopAll();
      await runFuture;
    },
  );

  test(
    'R1-4-9 & R1-4-10: worktree validation, moved path, MERGE_HEAD timeout, history worktreeMerged, releaseWorker log, epoch guard, planning, readOnly check, switchingProfile',
    () async {
      expect(
        HarnessWorktree.fromRegistryJson({
          'runId': 0,
          'profileId': 'a',
          'repoRoot': '/r',
          'path': '/w',
          'branch': 'repultion/cluster-0-1-1',
        }),
        isNull,
      );
      expect(
        HarnessWorktree.fromRegistryJson({
          'runId': -2,
          'profileId': 'a',
          'repoRoot': '/r',
          'path': '/w',
          'branch': 'repultion/cluster-1-1-1',
        }),
        isNull,
      );

      const slice = HarnessSlice(
        profileId: 'a',
        accountLabel: 'A',
        title: 'T',
        prompt: 'P',
        worktreeMerged: true,
        reassignedFrom: 'Old',
      );
      final restored = HarnessSlice.fromHistoryJson(slice.toHistoryJson());
      expect(restored.worktreeMerged, isTrue);
      expect(slice.copyWith(clearReassignedFrom: true).reassignedFrom, isNull);

      final tmpDir = Directory.systemTemp.createTempSync('repultion_wt_r12_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final oldPath = p.join(tmpDir.path, 'old_wt');
      final newPath = p.join(tmpDir.path, 'new_wt');
      final repoDir = p.join(tmpDir.path, 'repo');
      Directory(repoDir).createSync();
      Directory(newPath).createSync();
      final regFile = File(p.join(tmpDir.path, 'cluster_worktrees.json'));
      regFile.writeAsStringSync(
        jsonEncode([
          {
            'runId': 5,
            'profileId': 'a',
            'repoRoot': repoDir,
            'path': oldPath,
            'branch': 'repultion/cluster-5-1-abcd',
            'baseCommit': 'abc',
            'baseBranch': 'main',
          },
        ]),
      );
      final restoredIds = <int>[];
      final diagMessages = <String>[];
      void sink(String level, String tag, String msg) {
        if (tag == 'HARNESS_WORKTREE_CLEANUP') diagMessages.add('$level:$msg');
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      final pruneGate = Completer<void>();
      var blockPrune = false;
      final wt = RunWorktrees(
        (args) async {
          if (args.contains('list') && args.contains('--porcelain')) {
            return (
              exitCode: 0,
              stdout:
                  'worktree $newPath\nbranch refs/heads/repultion/cluster-5-1-abcd\n\n',
              stderr: '',
            );
          }
          if (args.contains('prune')) {
            if (blockPrune) await pruneGate.future;
            return (exitCode: 0, stdout: '', stderr: '');
          }
          if (args.contains('symbolic-ref')) {
            return (exitCode: 0, stdout: 'main\n', stderr: '');
          }
          if (args.contains('status')) {
            return (exitCode: 0, stdout: '', stderr: '');
          }
          if (args.contains('worktree') && args.contains('remove')) {
            return (exitCode: 0, stdout: '', stderr: '');
          }
          if (args.contains('branch') && args.contains('-D')) {
            return (exitCode: 0, stdout: '', stderr: '');
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
        updateSlice: (_, _) {},
        isDisposed: () => false,
        notify: () {},
        refreshActiveDiffs: () async {},
        logFilePath: () => p.join(tmpDir.path, 'logs', 'app.log'),
        releaseWorker: (_) => false,
        onRunIdRestored: restoredIds.add,
      );
      wt.loadRegistry();
      await wt.reconcile();
      expect(wt.worktreeFor('a', runId: 5)?.path, newPath);
      expect(restoredIds, contains(5));

      wt.currentRunId = 5;
      restoredIds.clear();
      blockPrune = true;
      final rec2 = wt.reconcile();
      await Future<void>.delayed(Duration.zero);
      wt.adoptRun(99);
      pruneGate.complete();
      await rec2;
      expect(restoredIds, isEmpty);

      final cleanup = await wt.discardWorktree(99, 'a', force: true);
      expect(cleanup.removed, 1);
      expect(
        diagMessages.any((m) => m.contains('releaseWorker returned false')),
        isTrue,
      );

      final ranCommands = <String>[];
      final wtMerge = RunWorktrees(
        (args) async {
          ranCommands.add(args.join(' '));
          if (args.contains('rev-parse') && args.contains('MERGE_HEAD')) {
            final isSecond =
                ranCommands.where((c) => c.contains('MERGE_HEAD')).length == 2;
            return (
              exitCode: isSecond ? -1 : 1,
              stdout: '',
              stderr: isSecond ? 'git timed out' : '',
            );
          }
          if (args.contains('symbolic-ref')) {
            return (exitCode: 0, stdout: 'main\n', stderr: '');
          }
          if (args.contains('status')) {
            return (exitCode: 0, stdout: '', stderr: '');
          }
          if (args.contains('merge') && args.contains('--no-edit')) {
            return (exitCode: 1, stdout: '', stderr: 'conflict');
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
        updateSlice: (_, _) {},
        isDisposed: () => false,
        notify: () {},
        refreshActiveDiffs: () async {},
        logFilePath: () => p.join(tmpDir.path, 'logs', 'app.log'),
      );
      regFile.writeAsStringSync(
        jsonEncode([
          {
            'runId': 5,
            'profileId': 'a',
            'repoRoot': repoDir,
            'path': newPath,
            'branch': 'repultion/cluster-5-1-abcd',
            'baseCommit': 'abc',
            'baseBranch': 'main',
          },
        ]),
      );
      wtMerge.loadRegistry();
      final mergeRes = await wtMerge.mergeWorktreeSlice(
        'a',
        slice,
        runId: 5,
        isRunning: false,
      );
      expect(mergeRes.ok, isFalse);
      expect(mergeRes.message, contains('Could not verify merge state'));
      expect(ranCommands.any((c) => c.contains('--abort')), isFalse);
      expect(ranCommands.any((c) => c.contains('reset --merge')), isFalse);

      final parsed = parseDecomposedSlicesDetailed(
        '0. Zero: do zero\n1. One: do one',
        2,
        'fallback',
      );
      expect(parsed.parsedCount, 2);
      expect(parsed.slices.first.title, 'Zero');

      const step = ChatStep(
        index: 0,
        kind: ChatStepKind.other,
        rawType: 'CORTEX_STEP_TYPE_GENERIC',
        status: 'WAITING',
        requestedInteraction: {'metadata': {}, 'runCommand': {}},
      );
      expect(isReadOnlyBlockedInteraction(step), isTrue);

      final host = _TestClusterHost(
        accounts: const [AccountProfile(id: 'a', appDataDir: 'a', label: 'A')],
      );
      final harness = AccountHarnessOrchestrator(
        host,
        isSwitchingProfile: () => true,
      );
      addTearDown(harness.dispose);
      await harness.startRun('blocked');
      expect(harness.isRunning, isFalse);
      expect(harness.runError, contains('switching accounts'));
    },
  );

  test(
    'R1-4-5: onProgress with waitingStep == null does not clear waiting status',
    () async {
      void Function(Map<String, dynamic>)? emit;
      final host = _TestClusterHost(
        accounts: const [AccountProfile(id: 'a', appDataDir: 'a', label: 'A')],
        onStartStream: (_, _, onMessage, _) => emit = onMessage,
      );
      final harness = AccountHarnessOrchestrator(host);
      addTearDown(harness.dispose);
      harness.setAutoSleepMinutes(0);
      final runFuture = harness.startRun('wait test');
      await pumpUntil(() => emit != null);

      emit!({
        'update': {
          'mainTrajectoryUpdate': {'status': 'CASCADE_RUN_STATUS_WAITING'},
        },
      });
      expect(harness.slices.single.status, HarnessNodeRunStatus.waiting);

      emit!({
        'update': {
          'mainTrajectoryUpdate': {
            'status': 'CASCADE_RUN_STATUS_WAITING',
            'stepsUpdate': {
              'indices': [0],
              'steps': [
                {
                  'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                  'status': 'CORTEX_STEP_STATUS_RUNNING',
                  'plannerResponse': {'response': 'thinking'},
                },
              ],
            },
          },
        },
      });
      expect(harness.slices.single.status, HarnessNodeRunStatus.waiting);

      await harness.cancelRun();
      await runFuture;
    },
  );

  testWidgets(
    'R1-4-8, R1-4-14 & R1-4-17: workspace nested repo check, resolvedWorkspaceKeys reset, restoreWatch stop old, ELOOP detection',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('repultion_ws_r12_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final backend = _R12Backend();
      final ctrl = _R12Controller(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();

      final parentRepo = p.join(tmpDir.path, 'parent');
      final nestedRepo = p.join(parentRepo, 'nested');
      ctrl.ws.gitRoots[parentRepo] = parentRepo;
      ctrl.ws.gitRoots[nestedRepo] = nestedRepo;
      ctrl.ws.resolvedWorkspaceKeys[WorkspaceController.fileKey(parentRepo)] =
          WorkspaceController.fileKey(parentRepo);
      ctrl.ws.activeWorkingTreeOps[1] = (
        workspaceKey: WorkspaceController.fileKey(nestedRepo),
        repoKey: WorkspaceController.fileKey(nestedRepo),
      );
      expect(ctrl.ws.isGitWorkingTreeBusyFor(parentRepo), isFalse);
      expect(ctrl.ws.isGitWorkingTreeBusyFor(nestedRepo), isTrue);

      ctrl.ws.resetWorkspaceWatch();
      expect(ctrl.ws.resolvedWorkspaceKeys, isEmpty);

      ctrl.ws.currentDirUri = 'file://${tmpDir.path}/one';
      ctrl.ws.restoreWatch();
      final firstWatch = backend.startedWatches
          .where((w) => w.$2 == 'WatchVersionControlState')
          .last
          .$1;
      ctrl.ws.currentDirUri = 'file://${tmpDir.path}/two';
      ctrl.ws.restoreWatch();
      expect(backend.stoppedStreams, contains(firstWatch));

      if (!Platform.isWindows) {
        final loopA = p.join(tmpDir.path, 'loop_a');
        final loopB = p.join(tmpDir.path, 'loop_b');
        Link(loopA).createSync(loopB);
        Link(loopB).createSync(loopA);
        backend.rpcMethods.clear();
        await tester.runAsync(() => ctrl.ws.openFile(loopA));
        expect(ctrl.lastError, isNotNull);
        expect(backend.rpcMethods, isNot(contains('ReadFile')));
      }
    },
  );

  testWidgets(
    'R1-1-4, R1-3-12, R1-3-7 & R1-1-13: voice async delete, installing guard, cancel starting recording on remote change, single wakeup attempt on error',
    (tester) async {
      final wakeupBackend = _R12Backend()..throwOnSetEventWakeup = true;
      final wakeupCtrl = _R12Controller(wakeupBackend);
      addTearDown(wakeupCtrl.dispose);
      await wakeupCtrl.initialize();
      await tester.pump();
      expect(wakeupBackend.setEventWakeupCalls, 1);

      final backend = _R12Backend(
        supportsVoiceInput: true,
        initialVoiceStatus: const VoiceStatus(
          runtimeInstalled: true,
          activeModelInstalled: true,
          state: VoiceState(phase: VoicePhase.installing, generation: 1),
        ),
      );
      final ctrl = _R12Controller(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();
      await ctrl.voice.refreshVoiceStatus();
      expect(ctrl.voice.isInstalling, isTrue);

      await ctrl.voice.installLocalVoiceEngine(modelId: 'm1');
      expect(backend.installVoiceCalls, 0);
      expect(await ctrl.voice.deleteLocalVoiceModel('m1'), isFalse);
      expect(backend.deleteModelAsyncCalls, 0);

      ctrl.voice.handleVoiceStateEvent({
        'state': const VoiceState(
          phase: VoicePhase.idle,
          generation: 2,
        ).toJson(),
      });
      expect(await ctrl.voice.deleteLocalVoiceModel('m1'), isTrue);
      expect(backend.deleteModelAsyncCalls, 1);

      final startGate = Completer<VoiceState>();
      backend.heldStartVoice = startGate;
      final toggleFuture = ctrl.toggleVoiceInput();
      await tester.pump();
      expect(ctrl.voice.isStartingRecording, isTrue);

      await ctrl.selectRemoteHost('remote-1');
      expect(backend.cancelVoiceCalls, 1);

      startGate.complete(
        const VoiceState(
          phase: VoicePhase.recording,
          targetKey: 'main',
          generation: 3,
        ),
      );
      await toggleFuture;
      expect(ctrl.voiceState.isRecording, isFalse);
    },
  );

  testWidgets(
    'R1-4-6 (cycle 2): stale GetCascadeTrajectorySteps does not mutate steps/trajectoryId/onProgress after stream waitingEpoch change',
    (tester) async {
      void Function(Map<String, dynamic>)? emit;
      Completer<Map<String, dynamic>>? heldSteps;
      final progressCalls = <String>[];
      final trajectoryIds = <String>[];
      final waitingEvents = <(bool, ChatStep?)>[];

      final host = _TestClusterHost(
        accounts: const [AccountProfile(id: 'a', appDataDir: 'a', label: 'A')],
        onStartStream: (_, _, onMessage, _) => emit = onMessage,
        onPoolRpc: (profileId, method, body) async {
          if (method == 'StartCascade') return {'cascadeId': 'cid_a'};
          if (method == 'GetCascadeTrajectorySteps') {
            heldSteps = Completer<Map<String, dynamic>>();
            return heldSteps!.future;
          }
          if (method == 'GetAllCascadeTrajectories') {
            fail('stale poll should return before GetAllCascadeTrajectories');
          }
          return const {};
        },
      );
      final turns = ClusterTurns(host);
      final runFuture = turns.run(
        workspaceMode: HarnessWorkspaceMode.readOnly,
        workspaceUri: null,
        runId: 1,
        streamTag: 't_steps_race',
        profileId: 'a',
        prompt: 'go',
        modelId: null,
        workspaceUriOverride: null,
        includeWorkspace: false,
        onCascadeStarted: (_) {},
        onTrajectoryId: trajectoryIds.add,
        onProgress: (text, _, _, _, _) => progressCalls.add(text),
        onWaitingChanged: (w, step) => waitingEvents.add((w, step)),
        isCancelled: () => false,
      );
      await tester.pump();
      expect(emit, isNotNull);

      await tester.pump(const Duration(seconds: 3));
      expect(heldSteps, isNotNull);

      emit!({
        'update': {
          'mainTrajectoryUpdate': {
            'status': 'CASCADE_RUN_STATUS_WAITING',
            'trajectoryId': 'fresh_traj',
            'stepsUpdate': {
              'indices': [0],
              'steps': [
                {
                  'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                  'status': 'CORTEX_STEP_STATUS_RUNNING',
                  'plannerResponse': {'response': 'fresh'},
                },
              ],
            },
          },
        },
      });
      await tester.pump();
      expect(waitingEvents, [(true, null)]);
      expect(trajectoryIds, ['fresh_traj']);
      expect(progressCalls, ['fresh']);

      heldSteps!.complete({
        'trajectoryId': 'stale_traj',
        'status': 'CASCADE_RUN_STATUS_RUNNING',
        'steps': [
          {
            'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            'status': 'CORTEX_STEP_STATUS_RUNNING',
            'plannerResponse': {'response': 'stale'},
          },
        ],
      });
      await tester.pump();

      expect(waitingEvents, [(true, null)]);
      expect(trajectoryIds, ['fresh_traj']);
      expect(progressCalls, ['fresh']);

      turns.stopAll();
      await runFuture;
    },
  );

  testWidgets(
    'R1-1-2 (cycle 2): quota cache removes unique tmp file in finally when both rename and fallback fail',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('repultion_quota_fn_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      // Using a directory path forces both renameSync and fallback writeAsStringSync to throw.
      final dirTarget = Directory(p.join(tmpDir.path, 'quota_cache.json'))
        ..createSync();
      final backend = _R12Backend()
        ..authValid = true
        ..quotaRpcResponse = {
          'groups': [
            {
              'displayName': 'Gemini',
              'buckets': [
                {'window': '5h', 'remainingFraction': 0.75},
              ],
            },
          ],
        };
      final ctrl = _R12Controller(
        backend,
        quotaCacheFile: File(dirTarget.path),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();
      await ctrl.refreshAuthAndProfile();

      final diagTags = <String>[];
      void sink(String level, String tag, String msg) => diagTags.add(tag);
      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      await ctrl.quotas.fetchAccountQuota(
        ctrl.activeAccount,
        forceRefresh: true,
      );
      ctrl.quotas.flushPersistedQuotasSync();

      expect(diagTags, contains('QUOTA_CACHE_SAVE'));
      final leftover = tmpDir
          .listSync()
          .where((e) => e.path.contains('.tmp.'))
          .toList();
      expect(leftover, isEmpty);
    },
  );

  testWidgets(
    'R1-4-2 (cycle 2): late startGitProcess after timeout kills process and attaches/cancels both pipes',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('repultion_blob_late_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final backend = _R12Backend();
      final ctrl = _R12Controller(backend)..forceCurrentVcsSnapshot = true;
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();

      final wsUri = pathToFileUri(tmpDir.path);
      ctrl.ws.currentDirUri = wsUri;
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(activeWorkspaceUri: wsUri),
      );
      ctrl.git.gitBlobTimeout = const Duration(seconds: 10);
      ctrl.git.debugGitRootRunner = (_) async =>
          ProcessResult(1, 0, tmpDir.path, '');
      final snapshot = VcsState(
        vcsType: 'git',
        currentRef: 'main',
        repoPath: tmpDir.path,
        workingChanges: const [VcsChangeItem(path: 'a.txt', status: 'M')],
      );
      final proc = _HangingBlobProcess();
      var outListened = false;
      var outCancelled = false;
      var errListened = false;
      var errCancelled = false;
      proc.output.onListen = () => outListened = true;
      proc.output.onCancel = () => outCancelled = true;
      proc.errors.onListen = () => errListened = true;
      proc.errors.onCancel = () => errCancelled = true;
      final startup = Completer<Process>();
      final startInvoked = Completer<void>();
      var done = false;

      final diffFuture = withGitProcessStarter(
        () => ctrl.git.gitChangeDiff(
          snapshot,
          const VcsChangeItem(path: 'a.txt', status: 'M'),
        ),
        (exe, args, {workingDirectory, environment}) {
          if (!startInvoked.isCompleted) startInvoked.complete();
          return startup.future;
        },
      ).whenComplete(() => done = true);
      await pumpWidgetUntil(tester, () => startInvoked.isCompleted);

      await tester.pump(const Duration(seconds: 10));
      await pumpWidgetUntil(tester, () => done);
      await diffFuture;

      startup.complete(proc);
      await tester.pump();
      expect(proc.killedWith, ProcessSignal.sigkill);
      expect(outListened, isTrue);
      expect(outCancelled, isTrue);
      expect(errListened, isTrue);
      expect(errCancelled, isTrue);
      expect(proc.output.hasListener, isFalse);
      expect(proc.errors.hasListener, isFalse);
    },
  );

  testWidgets(
    'R1-1-1 (cycle 2): updatePoolWorker closes custom streams when worker restarts with new pid',
    (tester) async {
      final backend = _R12Backend();
      final ctrl = _R12Controller(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();

      ctrl.pool.updatePoolWorker(
        'b',
        const ServerStatus(state: 'running', port: 9101, pid: 100),
      );
      final closedB = <String?>[];
      ctrl.startPoolStream(
        'sb',
        'b',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedB.add,
      );

      ctrl.pool.updatePoolWorker(
        'b',
        const ServerStatus(state: 'running', port: 9101, pid: 200),
      );
      expect(closedB, ['Server restarted']);

      // Verify the ClusterTurns onClose path treats the restart reason as failover-eligible.
      final host = _TestClusterHost(
        accounts: const [AccountProfile(id: 'b', appDataDir: 'b', label: 'B')],
        onStartStream: (streamId, profileId, onMessage, onClose) =>
            ctrl.startPoolStream(
              streamId,
              profileId,
              kLanguageServerService,
              'StreamAgentStateUpdates',
              const {},
              onMessage,
              onClose: onClose,
            ),
      );
      final turns = ClusterTurns(host);
      Object? turnError;
      final turnFuture = turns
          .run(
            workspaceMode: HarnessWorkspaceMode.readOnly,
            workspaceUri: null,
            runId: 1,
            streamTag: 'restart_failover',
            profileId: 'b',
            prompt: 'go',
            modelId: null,
            workspaceUriOverride: null,
            includeWorkspace: false,
            onCascadeStarted: (_) {},
            onProgress: (_, _, _, _, _) {},
            onWaitingChanged: (_, _) {},
            isCancelled: () => false,
          )
          .then<String?>(
            (_) => null,
            onError: (Object e) {
              turnError = e;
              return null;
            },
          );
      await tester.pump();

      ctrl.pool.updatePoolWorker(
        'b',
        const ServerStatus(state: 'running', port: 9101, pid: 300),
      );
      await turnFuture;
      expect(turnError, isA<StateError>());
      expect(
        (turnError! as StateError).message,
        'Worker unavailable: Server restarted',
      );
      expect(isFailoverEligibleError(turnError!), isTrue);
    },
  );
}
