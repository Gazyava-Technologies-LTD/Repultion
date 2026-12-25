import 'dart:async';
import 'dart:convert';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/settings/account.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _AccountsBackend extends FakeNativeBackend {
  _AccountsBackend({
    ClientSettings? initialSettings,
    super.supportsVoiceInput = false,
  }) : signedIn = true,
       super(
         serverState: 'running',
         nativeLoaded: false,
         supportsEventWakeup: true,
         initialSettings: initialSettings ?? _defaultTwoAccounts(),
       );

  static ClientSettings _defaultTwoAccounts() => const ClientSettings(
    autoStartServer: false,
    activeWorkspaceUri: 'file:///tmp/repultion_repo',
    accounts: [
      AccountProfile(
        id: 'default',
        appDataDir: 'antigravity',
        label: 'Primary',
        email: 'main@example.com',
        planName: 'Google AI Pro',
        isPro: true,
        isolated: false,
      ),
      AccountProfile(
        id: 'b',
        appDataDir: 'antigravity',
        label: 'Account B',
        email: 'b@example.com',
        isolated: true,
      ),
    ],
  );

  bool signedIn;
  String primaryProfile = 'default';
  final List<String> startedProfiles = [];
  final List<({String profileId, String method})> rpcLog = [];
  final List<String> stoppedWorkers = [];
  final List<String> removedProfileDirs = [];
  final Map<String, ServerStatus> workers = {};
  final Map<String, String> streamByCascade = {};
  final Map<String, Completer<Map<String, dynamic>>> heldRpcByMethod = {};
  int _cascadeSeq = 0;

  @override
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  }) {
    super.startServerAsync(
      binaryPath: binaryPath,
      appDataDir: appDataDir,
      profileId: profileId,
      isolated: isolated,
    );
    primaryProfile = profileId ?? 'default';
    startedProfiles.add(primaryProfile);
  }

  @override
  ServerStatus getServerStatus() {
    final status = super.getServerStatus();
    if (!status.isRunning) return status;
    return ServerStatus(
      state: status.state,
      port: status.port,
      pid: 4242 + startServerCalls,
    );
  }

  @override
  bool removeProfileDir(String profileId) {
    removedProfileDirs.add(profileId);
    return true;
  }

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
    stoppedWorkers.add(profileId);
    workers.remove(profileId);
    return const ServerStatus(state: 'stopped');
  }

  @override
  void poolStopAll() => workers.clear();

  @override
  Map<String, ServerStatus> poolStatuses() => Map.unmodifiable(workers);

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final cid = body['conversationId']?.toString();
    if (cid != null && cid.isNotEmpty) {
      streamByCascade[cid] = streamId;
    }
  }

  @override
  void poolStartStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    startStream(streamId, service, method, body);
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
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    _handleRpc(requestId, primaryProfile, method, body);
  }

  void _handleRpc(
    String requestId,
    String profileId,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcLog.add((profileId: profileId, method: method));
    final held = heldRpcByMethod.remove(method);
    if (held != null) {
      held.future.then(
        (data) => enqueueEvent(
          CoreEvent(
            type: 'rpcResult',
            raw: {
              'type': 'rpcResult',
              'requestId': requestId,
              'ok': true,
              'data': data,
            },
          ),
        ),
      );
      return;
    }
    if (method == 'AuthLogout') {
      signedIn = false;
    }
    if (method == 'SendUserCascadeMessage') {
      final cid = body['cascadeId']?.toString() ?? '';
      final streamId = streamByCascade[cid];
      if (streamId != null) {
        enqueueEvent(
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
                          'plannerResponse': {
                            'response': jsonEncode([
                              {'title': 'Part A', 'prompt': 'Inspect'},
                            ]),
                          },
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
    }
    final data = switch (method) {
      'GetAuthStatus' => {
        'authResult': {'hasValidAuth': signedIn},
      },
      'GetUserStatus' => {
        'userStatus': signedIn
            ? {
                'email': primaryProfile == 'b'
                    ? 'b@example.com'
                    : 'main@example.com',
                'name': 'User',
                'userTier': {'name': 'Google AI Pro', 'id': 'pro'},
              }
            : <String, dynamic>{},
      },
      'GetCascadeModelConfigData' => {
        'clientModelConfigs': [
          {'model': 'MODEL_TEST', 'label': 'Test Model', 'isRecommended': true},
        ],
        'modelModes': [
          {'id': 'fast', 'label': 'Fast'},
        ],
      },
      'StartCascade' => {'cascadeId': 'cid_${++_cascadeSeq}'},
      'ListProjects' => {'projectIds': <String>[]},
      'ReadProjects' => {'projects': <Map<String, dynamic>>[]},
      'RetrieveUserQuotaSummary' => <String, dynamic>{},
      _ => <String, dynamic>{},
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
}

class _AccountsController extends HermeticTestController {
  _AccountsController(_AccountsBackend backend) : super(backend: backend);

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('switch A to B to A does not restart running A', (tester) async {
    final backend = _AccountsBackend();
    final saveB = Completer<ClientSettings>();
    final saveA = Completer<ClientSettings>();
    final ctrl = _AccountsController(backend)
      ..debugPersistClientSettings = (before, next) =>
          next.activeAccountId == 'b' ? saveB.future : saveA.future;
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await tester.pump();
    await tester.pump();
    expect(ctrl.activeAccount.id, 'default');
    final initialStarts = backend.startServerCalls;
    backend.rpcLog.clear();

    final heldBeforeSwitch = Completer<Map<String, dynamic>>();
    backend.heldRpcByMethod['GetUserStatus'] = heldBeforeSwitch;
    final inFlightOnA = ctrl.rpc('GetUserStatus');

    final switchB = ctrl.switchAccount('b');
    await tester.pump();
    final switchA = ctrl.switchAccount('default');
    await tester.pump();

    saveB.complete(ctrl.settings.copyWith(activeAccountId: 'b'));
    saveA.complete(ctrl.settings.copyWith(activeAccountId: 'default'));
    await tester.pump();
    await Future.wait([switchB, switchA]);

    heldBeforeSwitch.complete({
      'userStatus': {'email': 'main@example.com'},
    });
    await tester.pump();
    expect((await inFlightOnA)['userStatus']['email'], 'main@example.com');
    expect(backend.startServerCalls, initialStarts);
    expect(ctrl.activeAccount.id, 'default');
    expect(
      backend.rpcLog.map((entry) => entry.method),
      containsAll(['GetAuthStatus', 'GetCascadeModelConfigData']),
    );
  });

  testWidgets('failed settings save during switch keeps bootstrap data', (
    tester,
  ) async {
    final backend = _AccountsBackend();
    final ctrl = _AccountsController(backend)
      ..debugPersistClientSettings = (_, _) =>
          Future<ClientSettings>.error(StateError('disk full'));
    addTearDown(ctrl.dispose);

    final holdModels = Completer<Map<String, dynamic>>();
    final holdAuth = Completer<Map<String, dynamic>>();
    backend.heldRpcByMethod['GetCascadeModelConfigData'] = holdModels;
    backend.heldRpcByMethod['GetAuthStatus'] = holdAuth;

    await ctrl.initialize();
    await tester.pump();
    final initialStarts = backend.startServerCalls;
    backend.rpcLog.clear();

    await ctrl.switchAccount('b');
    await tester.pump();

    // Release original held calls after rollback and allow re-requested bootstrap to settle.
    holdModels.complete({
      'clientModelConfigs': [
        {'model': 'MODEL_TEST', 'label': 'Test Model', 'isRecommended': true},
      ],
    });
    holdAuth.complete({
      'authResult': {'hasValidAuth': true},
    });
    for (var i = 0; i < 5; i++) {
      await tester.pump(Duration.zero);
    }

    expect(ctrl.activeAccount.id, 'default');
    expect(backend.startServerCalls, initialStarts);
    expect(
      backend.rpcLog.map((entry) => entry.method),
      containsAll(['GetAuthStatus', 'GetCascadeModelConfigData']),
    );
    expect(ctrl.models, isNotEmpty);
    expect(ctrl.authStatus.hasValidAuth, isTrue);
  });

  testWidgets('remove account logs out and deletes the profile directory', (
    tester,
  ) async {
    final backend = _AccountsBackend(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        activeAccountId: 'acc_2',
        accounts: [
          AccountProfile(
            id: 'default',
            appDataDir: 'antigravity',
            email: 'main@example.com',
            isolated: false,
          ),
          AccountProfile(
            id: 'acc_2',
            appDataDir: 'antigravity',
            email: 'acc2@example.com',
            isolated: true,
          ),
        ],
      ),
    )..primaryProfile = 'acc_2';
    final ctrl = _AccountsController(backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await tester.pump();
    expect(ctrl.activeAccount.id, 'acc_2');
    backend.rpcLog.clear();

    await ctrl.removeAccount('acc_2');
    await tester.pump();
    await tester.pump(Duration.zero);
    await tester.pump(Duration.zero);

    expect(
      backend.rpcLog.any(
        (entry) => entry.profileId == 'acc_2' && entry.method == 'AuthLogout',
      ),
      isTrue,
    );
    expect(backend.removedProfileDirs, ['acc_2']);
    expect(ctrl.activeAccount.id, 'default');
    expect(ctrl.settings.accounts.any((a) => a.id == 'acc_2'), isFalse);
  });

  testWidgets('abandoned empty isolated profiles are listed for removal', (
    tester,
  ) async {
    final backend = _AccountsBackend(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        activeAccountId: 'default',
        accounts: [
          AccountProfile(
            id: 'default',
            appDataDir: 'antigravity',
            email: 'main@example.com',
            isolated: false,
          ),
          AccountProfile(
            id: 'empty_iso',
            appDataDir: 'antigravity',
            label: 'Unfinished Login',
            isolated: true,
          ),
          AccountProfile(
            id: 'dup_iso',
            appDataDir: 'antigravity',
            email: 'MAIN@example.com',
            label: 'Duplicate Main',
            isolated: true,
          ),
        ],
      ),
    );
    final ctrl = _AccountsController(backend);
    final authCodeCtrl = TextEditingController();
    addTearDown(ctrl.dispose);
    addTearDown(authCodeCtrl.dispose);

    await ctrl.initialize();
    await tester.pump();

    expect(ctrl.accounts.map((a) => a.id).toList(), ['default']);
    expect(
      ctrl.abandonedProfiles.map((a) => a.id).toList(),
      containsAll(['empty_iso', 'dup_iso']),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(0xFF1A73E8),
        ),
        home: Scaffold(body: AccountSettings(ctrl, authCodeCtrl)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Unfinished Login'), findsOneWidget);
    final row = find.ancestor(
      of: find.text('Unfinished Login'),
      matching: find.byType(Row),
    );
    final removeButton = find.descendant(
      of: row.last,
      matching: find.byTooltip('Remove profile'),
    );
    await tester.ensureVisible(removeButton);
    await tester.tap(removeButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();

    expect(ctrl.settings.accounts.any((a) => a.id == 'empty_iso'), isFalse);
    expect(backend.removedProfileDirs, ['empty_iso']);
  });

  testWidgets('logout clears models, plan and pro badge', (tester) async {
    final backend = _AccountsBackend();
    final ctrl = _AccountsController(backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await tester.pump();
    await tester.pump();
    expect(ctrl.authStatus.isPro, isTrue);
    expect(ctrl.activeAccount.isPro, isTrue);
    expect(ctrl.activeAccount.planBadge, 'PRO');
    expect(ctrl.models, isNotEmpty);
    expect(ctrl.modelModes, isNotEmpty);
    backend.rpcLog.clear();

    await ctrl.logout();
    await tester.pump();
    await tester.pump();

    expect(ctrl.models, isEmpty);
    expect(ctrl.modelModes, isEmpty);
    expect(ctrl.activeAccount.planName, isEmpty);
    expect(ctrl.activeAccount.isPro, isFalse);
    expect(ctrl.activeAccount.planBadge, isEmpty);
    expect(ctrl.authStatus.hasValidAuth, isFalse);
    expect(ctrl.authStatus.isPro, isFalse);
    expect(
      backend.rpcLog.map((entry) => entry.method),
      contains('GetAuthStatus'),
    );
  });

  testWidgets('switchAccount re-checks active cluster guard after save', (
    tester,
  ) async {
    final backend = _AccountsBackend();
    final saveB = Completer<ClientSettings>();
    final ctrl = _AccountsController(backend)
      ..debugPersistClientSettings = (before, next) =>
          next.activeAccountId == 'b' ? saveB.future : Future.value(next);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await tester.pump();
    await tester.pump();
    ctrl.harness.setMode(HarnessMode.autoSplit);
    ctrl.harness.setReviewPlanBeforeRun(true);
    ctrl.harness.setAutoSleepMinutes(0);
    // Seed a slice before switching so retryNode can exercise account.dart's post-save guard.
    final seedRun = ctrl.harness.startRun('Seed slice');
    await tester.pump();
    final cancelSeed = ctrl.harness.cancelRun();
    await tester.pump(const Duration(seconds: 1));
    await cancelSeed;
    await seedRun;
    final initialStarts = backend.startServerCalls;

    final switchB = ctrl.switchAccount('b');
    await tester.pump();

    await ctrl.harness.startRun('Blocked during profile switch');
    expect(ctrl.harness.isRunning, isFalse);

    final holdStart = Completer<Map<String, dynamic>>();
    backend.heldRpcByMethod['StartCascade'] = holdStart;
    final startCluster = ctrl.harness.retryNode('b');
    await tester.pump();
    expect(ctrl.harness.isRunning, isTrue);

    saveB.complete(ctrl.settings.copyWith(activeAccountId: 'b'));
    await tester.pump(Duration.zero);
    await switchB;
    final cancel = ctrl.harness.cancelRun();
    holdStart.complete(const {'cascadeId': 'cid_cancelled'});
    await tester.pump(const Duration(seconds: 1));
    await cancel;
    await startCluster;
    ctrl.harness.resetRun();

    expect(backend.startServerCalls, initialStarts);
    expect(ctrl.activeAccount.id, 'default');
    expect(ctrl.lastError, contains('cluster'));
    final authCheck = ctrl.rpc('GetAuthStatus');
    for (var i = 0; i < 5; i++) {
      await tester.pump(Duration.zero);
    }
    expect((await authCheck)['authResult'], isA<Map>());
  });

  testWidgets(
    'removeAccount checks active cluster guard before stopping pool worker',
    (tester) async {
      final backend = _AccountsBackend();
      final ctrl = _AccountsController(backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pump();
      await tester.pump();
      ctrl.startPoolWorker('b');
      expect(ctrl.poolWorkerStatusFor('b').isRunning, isTrue);

      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setReviewPlanBeforeRun(true);
      ctrl.harness.setAutoSleepMinutes(0);
      await ctrl.harness.startRun('Plan review blocks removal');
      await tester.pump();
      expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);

      await ctrl.removeAccount('b');
      await tester.pump();

      expect(backend.stoppedWorkers, isEmpty);
      expect(ctrl.poolWorkerStatusFor('b').isRunning, isTrue);
      expect(backend.removedProfileDirs, isEmpty);
      expect(ctrl.settings.accounts.any((a) => a.id == 'b'), isTrue);
      expect(ctrl.lastError, contains('cluster'));
    },
  );

  testWidgets('switching profile cancels active voice recording', (
    tester,
  ) async {
    final backend = _AccountsBackend(
      supportsVoiceInput: true,
      initialSettings: const ClientSettings(
        autoStartServer: false,
        voiceEngine: 'openai_compatible',
        accounts: [
          AccountProfile(
            id: 'default',
            appDataDir: 'antigravity',
            email: 'main@example.com',
            isolated: false,
          ),
          AccountProfile(
            id: 'b',
            appDataDir: 'antigravity',
            email: 'b@example.com',
            isolated: true,
          ),
        ],
      ),
    );
    final ctrl = _AccountsController(backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await tester.pump();
    await ctrl.toggleVoiceInput();
    expect(ctrl.voiceState.isRecording, isTrue);

    await ctrl.switchAccount('b');
    await tester.pump();
    await tester.pump(Duration.zero);
    await tester.pump(Duration.zero);

    expect(backend.cancelVoiceCalls, 1);
    expect(ctrl.voiceState.isRecording, isFalse);
  });

  testWidgets(
    'removeAccount keeps active account and directory when cluster starts during save',
    (tester) async {
      final backend = _AccountsBackend(
        initialSettings: const ClientSettings(
          autoStartServer: false,
          activeAccountId: 'acc_2',
          accounts: [
            AccountProfile(
              id: 'default',
              appDataDir: 'antigravity',
              email: 'main@example.com',
              isolated: false,
            ),
            AccountProfile(
              id: 'acc_2',
              appDataDir: 'antigravity',
              email: 'acc2@example.com',
              isolated: true,
            ),
          ],
        ),
      )..primaryProfile = 'acc_2';
      final saveDefault = Completer<ClientSettings>();
      final ctrl = _AccountsController(backend)
        ..debugPersistClientSettings = (before, next) =>
            next.activeAccountId == 'default'
            ? saveDefault.future
            : Future.value(next);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pump();
      expect(ctrl.activeAccount.id, 'acc_2');
      ctrl.setDraftText('chat-1', 'keep draft');
      backend.removedProfileDirs.clear();

      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setReviewPlanBeforeRun(true);
      ctrl.harness.setAutoSleepMinutes(0);
      final seedRun = ctrl.harness.startRun('Seed slice');
      await tester.pump();
      final cancelSeed = ctrl.harness.cancelRun();
      await tester.pump(const Duration(seconds: 1));
      await cancelSeed;
      await seedRun;

      final removeFuture = ctrl.removeAccount('acc_2');
      await tester.pump();

      await ctrl.harness.startRun('Blocked during active remove');
      expect(ctrl.harness.isRunning, isFalse);

      final holdStart = Completer<Map<String, dynamic>>();
      backend.heldRpcByMethod['StartCascade'] = holdStart;
      final startCluster = ctrl.harness.retryNode('default');
      await tester.pump();
      expect(ctrl.harness.isRunning, isTrue);

      saveDefault.complete(
        ctrl.settings.copyWith(
          activeAccountId: 'default',
          accounts: ctrl.settings.accounts
              .where((a) => a.id != 'acc_2')
              .toList(),
        ),
      );
      await tester.pump(Duration.zero);
      await removeFuture;

      final cancel = ctrl.harness.cancelRun();
      holdStart.complete(const {'cascadeId': 'cid_cancelled'});
      await tester.pump(const Duration(seconds: 1));
      await cancel;
      await startCluster;
      ctrl.harness.resetRun();

      expect(ctrl.settings.accounts.any((a) => a.id == 'acc_2'), isTrue);
      expect(ctrl.settings.activeAccountId, 'acc_2');
      expect(ctrl.activeAccount.id, 'acc_2');
      expect(backend.removedProfileDirs, isEmpty);
      expect(ctrl.getDraftText('chat-1'), 'keep draft');
      expect(ctrl.lastError, contains('cluster'));
    },
  );

  testWidgets(
    'abandoned profile dialog reports false when removal is blocked by active cluster',
    (tester) async {
      final backend = _AccountsBackend(
        initialSettings: const ClientSettings(
          autoStartServer: false,
          activeAccountId: 'default',
          accounts: [
            AccountProfile(
              id: 'default',
              appDataDir: 'antigravity',
              email: 'main@example.com',
              isolated: false,
            ),
            AccountProfile(
              id: 'b',
              appDataDir: 'antigravity',
              email: 'b@example.com',
              isolated: true,
            ),
            AccountProfile(
              id: 'empty_iso',
              appDataDir: 'antigravity',
              label: 'Blocked Profile',
              isolated: true,
            ),
          ],
        ),
      );
      final ctrl = _AccountsController(backend);
      final authCodeCtrl = TextEditingController();
      addTearDown(ctrl.dispose);
      addTearDown(authCodeCtrl.dispose);

      await ctrl.initialize();
      await tester.pump();
      await tester.pump();
      ctrl.startPoolWorker('b');

      bool? dialogResult;
      final observer = _PopResultObserver((result) => dialogResult = result);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.light,
            seedColor: const Color(0xFF1A73E8),
          ),
          navigatorObservers: [observer],
          home: Scaffold(body: AccountSettings(ctrl, authCodeCtrl)),
        ),
      );
      await tester.pumpAndSettle();

      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setReviewPlanBeforeRun(true);
      ctrl.harness.setAutoSleepMinutes(0);
      await ctrl.harness.startRun('Block dialog removal');
      await tester.pump();
      expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);

      final row = find.ancestor(
        of: find.text('Blocked Profile'),
        matching: find.byType(Row),
      );
      final removeButton = find.descendant(
        of: row.last,
        matching: find.byTooltip('Remove profile'),
      );
      await tester.ensureVisible(removeButton);
      await tester.tap(removeButton);
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('empty_iso'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Remove'));
      await tester.pumpAndSettle();

      ctrl.harness.resetRun();

      expect(dialogResult, isFalse);
      expect(ctrl.settings.accounts.any((a) => a.id == 'empty_iso'), isTrue);
      expect(backend.removedProfileDirs, isEmpty);
      expect(ctrl.lastError, contains('cluster'));
    },
  );
}

class _PopResultObserver extends NavigatorObserver {
  _PopResultObserver(this.onPopBool);

  final void Function(bool?) onPopBool;

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is DialogRoute<bool>) {
      route.popped.then(onPopBool);
    }
  }
}
