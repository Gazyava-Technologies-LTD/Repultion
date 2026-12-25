import 'dart:async';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/agy_ffi.dart' show kLanguageServerService;
import 'package:agy_client/core/cluster/turns.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _TestController extends HermeticTestController {
  _TestController(_StreamCloseBackend backend) : super(backend: backend);

  @override
  String? get sshConfigHome => null;

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> loadGeminiUserSettings() async {}
}

class _StreamCloseBackend extends FakeNativeBackend {
  _StreamCloseBackend({
    super.initialSettings,
  }) : super(
         nativeLoaded: false,
         serverState: 'running',
         supportsEventWakeup: true,
       );

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': switch (method) {
            'GetAllCascadeTrajectories' => const {'trajectorySummaries': {}},
            'GetCascadeTrajectorySteps' => const {'steps': []},
            'ListRemotes' => const {'remotes': []},
            'ListConnectedRemotes' => const {'remotes': {}},
            _ => const <String, dynamic>{},
          },
        },
      ),
    );
  }
}

class _FailoverClusterHost implements ClusterHost {
  _FailoverClusterHost({required this.accounts, required this.onStreamStarted});

  @override
  final List<AccountProfile> accounts;

  final void Function(
    String profileId,
    String streamId,
    String cascadeId,
    void Function(String? error)? onClose,
  ) onStreamStarted;

  int _cascadeSeq = 0;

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
    return switch (method) {
      'StartCascade' => {'cascadeId': 'cid_${profileId}_${++_cascadeSeq}'},
      'SendUserCascadeMessage' => const {},
      'CancelCascadeInvocation' => const {},
      'GetCascadeTrajectorySteps' => const {'steps': []},
      'GetAllCascadeTrajectories' => const {
        'trajectorySummaries': <String, dynamic>{},
      },
      _ => const <String, dynamic>{},
    };
  }

  @override
  void Function() pinPoolRoute(String profileId) => () {};

  @override
  ServerStatus poolWorkerStatusFor(String profileId) =>
      const ServerStatus(state: 'running', port: 9100, pid: 1234);

  @override
  Map<String, ServerStatus> get poolWorkerStatuses => {
    for (final acc in accounts) acc.id: poolWorkerStatusFor(acc.id),
  };

  @override
  Future<Map<String, dynamic>> readPreflightQuota(String id) async => const {};

  @override
  Future<void> refreshActiveDiffs() async {}

  @override
  List<ModelOption> get models => const [];

  @override
  ModelOption? get selectedModelOption => null;

  @override
  ClientSettings get settings => ClientSettings(
    activeAccountId: accounts.first.id,
    accounts: accounts,
  );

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
    onStreamStarted(
      profileId,
      streamId,
      body['conversationId']?.toString() ?? '',
      onClose,
    );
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

const _threeAccounts = [
  AccountProfile(
    id: 'acc_1',
    appDataDir: 'a1',
    label: 'Primary',
    email: 'a@t',
    isolated: true,
  ),
  AccountProfile(
    id: 'acc_2',
    appDataDir: 'a2',
    label: 'Pool 2',
    email: 'b@t',
    isolated: true,
  ),
  AccountProfile(
    id: 'acc_3',
    appDataDir: 'a3',
    label: 'Pool 3',
    email: 'c@t',
    isolated: true,
  ),
];

void main() {
  testWidgets('pool stream gets onClose when worker generation advances', (
    tester,
  ) async {
    final backend = _StreamCloseBackend(
      initialSettings: const ClientSettings(
        activeAccountId: 'acc_1',
        accounts: _threeAccounts,
      ),
    );
    final ctrl = _TestController(backend);
    try {
      await ctrl.initialize();
      await tester.pump();

      final closedPrimary = <String?>[];
      final closedWorker2 = <String?>[];
      final closedWorker3 = <String?>[];

      ctrl.startPoolStream(
        's_primary',
        'acc_1',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedPrimary.add,
      );
      ctrl.startPoolStream(
        's_worker_2',
        'acc_2',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedWorker2.add,
      );
      ctrl.startPoolStream(
        's_worker_3',
        'acc_3',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedWorker3.add,
      );

      backend.enqueueEvents([
        const CoreEvent(
          type: 'poolWorkerStatus',
          raw: {
            'type': 'poolWorkerStatus',
            'profileId': 'acc_2',
            'status': {'state': 'stopped'},
          },
        ),
        const CoreEvent(
          type: 'streamClosed',
          raw: {'streamId': 's_worker_2', 'error': 'server stopped'},
        ),
      ]);
      await tester.pump();

      expect(closedWorker2, ['Server restarted']);
      expect(closedWorker3, isEmpty);
      expect(closedPrimary, isEmpty);

      backend.enqueueEvent(
        const CoreEvent(
          type: 'poolWorkerStatus',
          raw: {
            'type': 'poolWorkerStatus',
            'profileId': 'acc_3',
            'status': {'state': 'error', 'lastError': 'process exited'},
          },
        ),
      );
      await tester.pump();

      expect(closedWorker3, ['Server restarted']);
      expect(closedPrimary, isEmpty);
    } finally {
      ctrl.dispose();
      await tester.pump(const Duration(milliseconds: 1));
    }
  });

  testWidgets('clearWatches keeps generations of custom pool streams', (
    tester,
  ) async {
    final backend = _StreamCloseBackend(
      initialSettings: const ClientSettings(
        activeAccountId: 'acc_1',
        accounts: _threeAccounts,
      ),
    );
    final ctrl = _TestController(backend);
    try {
      await ctrl.initialize();
      await tester.pump();

      final selection = ctrl.selectConversation('chat_1');
      await tester.pump();
      await selection;

      final closedPool = <String?>[];
      ctrl.startPoolStream(
        'pool_stream',
        'acc_2',
        kLanguageServerService,
        'StreamAgentStateUpdates',
        const {},
        (_) {},
        onClose: closedPool.add,
      );

      backend.enqueueEvents([
        const CoreEvent(
          type: 'serverStatus',
          raw: {
            'status': {'state': 'running', 'port': 7672, 'pid': 9999},
          },
        ),
        const CoreEvent(
          type: 'streamClosed',
          raw: {'streamId': 'pool_stream', 'error': 'EOF'},
        ),
      ]);
      await tester.pump();

      expect(closedPool, ['EOF']);
    } finally {
      ctrl.dispose();
      await tester.pump(const Duration(milliseconds: 1));
    }
  });

  test(
    'cluster turn fails with failover-eligible error on worker stop or restart onClose',
    () async {
      for (final reason in ['server stopped', 'Server restarted']) {
        String? startedCascadeId;
        final host = _FailoverClusterHost(
          accounts: _threeAccounts,
          onStreamStarted: (profileId, streamId, cascadeId, onClose) {
            startedCascadeId = cascadeId;
            scheduleMicrotask(() => onClose?.call(reason));
          },
        );
        final turns = ClusterTurns(host);
        Object? caught;
        try {
          await turns.run(
            workspaceMode: HarnessWorkspaceMode.readOnly,
            workspaceUri: null,
            runId: 1,
            streamTag: 'node_acc_2',
            profileId: 'acc_2',
            prompt: 'hi',
            modelId: null,
            workspaceUriOverride: null,
            includeWorkspace: false,
            onCascadeStarted: (_) {},
            onProgress: (_, _, _, _, _) {},
            onWaitingChanged: (_, _) {},
            isCancelled: () => false,
          );
        } catch (e) {
          caught = e;
        }
        expect(caught, isA<StateError>(), reason: 'for $reason');
        expect(
          isFailoverEligibleError(caught!, cascadeId: startedCascadeId),
          isTrue,
          reason: 'Expected failover-eligible error for "$reason", got: $caught',
        );
      }
    },
  );

  testWidgets(
    'remote connect resets isConnectingRemote and completes on primary server context change',
    (tester) async {
      final backend = _StreamCloseBackend(
        initialSettings: const ClientSettings(
          activeAccountId: 'acc_1',
          accounts: _threeAccounts,
        ),
      );
      final ctrl = _TestController(backend);
      try {
        await ctrl.initialize();
        await tester.pump();

        final poolClosed = <String?>[];
        ctrl.startPoolStream(
          'pool_keep_alive',
          'acc_2',
          kLanguageServerService,
          'StreamAgentStateUpdates',
          const {},
          (_) {},
          onClose: poolClosed.add,
        );

        final connectFuture = ctrl.connectRemote('alice@example.com');
        await tester.pump();
        expect(ctrl.isConnectingRemote, isTrue);

        backend.enqueueEvent(
          const CoreEvent(
            type: 'serverStatus',
            raw: {
              'status': {'state': 'running', 'port': 7672, 'pid': 9999},
            },
          ),
        );
        await tester.pump();

        final result = await connectFuture.timeout(const Duration(seconds: 10));
        expect(ctrl.isConnectingRemote, isFalse);
        expect(result.ok, isFalse);
        expect(result.error, 'Server restarted');
        expect(poolClosed, isEmpty);
      } finally {
        ctrl.dispose();
        await tester.pump(const Duration(milliseconds: 1));
      }
    },
  );
}
