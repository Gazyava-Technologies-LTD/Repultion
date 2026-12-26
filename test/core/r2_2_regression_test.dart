import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/chat/state.dart';
import 'package:agy_client/core/chat/trajectory.dart';
import 'package:agy_client/core/cluster/models.dart';
import 'package:agy_client/core/cluster/run_worktrees.dart';
import 'package:agy_client/core/controllers/workspace.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/stream.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/pages/settings/account.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _FakeConversationState extends Fake implements ConversationState {}

class _FakeTrajectoryController extends Fake implements TrajectoryController {}

class _R22Backend extends FakeNativeBackend {
  _R22Backend({ClientSettings? initialSettings})
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings:
            initialSettings ??
            const ClientSettings(
              autoStartServer: false,
              activeAccountId: 'acc_a',
              accounts: [
                AccountProfile(
                  id: 'default',
                  appDataDir: 'antigravity',
                  email: 'main@example.com',
                  isolated: false,
                ),
                AccountProfile(
                  id: 'acc_a',
                  appDataDir: 'antigravity',
                  email: 'a@example.com',
                  isolated: true,
                ),
                AccountProfile(
                  id: 'acc_b',
                  appDataDir: 'antigravity',
                  email: 'b@example.com',
                  isolated: true,
                ),
              ],
            ),
      );

  final Map<String, List<Completer<Map<String, dynamic>>>> heldByMethod = {};
  final List<String> removedProfileDirs = [];
  final List<({String method, Map<String, dynamic> body})> rpcCalls = [];
  final Map<String, String> streamByCascade = {};
  int _cascadeSeq = 0;
  bool signedIn = true;
  String primaryProfile = 'acc_a';

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final cid = body['cascadeId']?.toString() ?? body['conversationId']?.toString();
    if (cid != null && cid.isNotEmpty) streamByCascade[cid] = streamId;
  }

  @override
  void poolStartStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) => startStream(streamId, service, method, body);

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) => ServerStatus(state: 'running', port: 7777, pid: 9999);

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
  }

  @override
  bool removeProfileDir(String profileId) {
    removedProfileDirs.add(profileId);
    return true;
  }

  @override
  ServerStatus getServerStatus() {
    final status = super.getServerStatus();
    if (!status.isRunning) return status;
    return ServerStatus(
      state: status.state,
      port: status.port,
      pid: 9000 + startServerCalls,
    );
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((method: method, body: body));
    final queue = heldByMethod[method];
    if (queue != null && queue.isNotEmpty) {
      final completer = queue.removeAt(0);
      completer.future.then(
        (data) {
          if (method == 'AuthLogout') signedIn = false;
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
        },
        onError: (Object error) => enqueueEvent(
          CoreEvent(
            type: 'rpcResult',
            raw: {
              'type': 'rpcResult',
              'requestId': requestId,
              'ok': false,
              'error': error.toString(),
            },
          ),
        ),
      );
      return;
    }
    if (method == 'AuthLogout') signedIn = false;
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
                            'response': '[{"title":"Part A","prompt":"Inspect"}]',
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
      'StartCascade' => {'cascadeId': 'cid_${++_cascadeSeq}'},
      'GetAuthStatus' => {
        'authResult': {'hasValidAuth': signedIn},
      },
      'GetUserStatus' => {
        'userStatus': {
          'email': primaryProfile == 'acc_b'
              ? 'b@example.com'
              : 'a@example.com',
          'name': 'User',
        },
      },
      'GetCascadeModelConfigData' => {'clientModelConfigs': <Map>[]},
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

class _R22Controller extends HermeticTestController {
  _R22Controller(_R22Backend backend) : super(backend: backend);

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  WorkspaceController get ws => workspaceController;
  ConversationState get chatState => conversationState;

  void setDebugGitRootRunner(
    Future<ProcessResult> Function(String workspace)? runner,
  ) {
    gitService.debugGitRootRunner = runner;
  }

  Future<({bool ok, String output})> pullResult() => gitPull();

  Future<({List<int>? original, List<int>? modified})?> diffChange(
    VcsState snapshot,
    VcsChangeItem change,
  ) => gitService.gitChangeDiff(snapshot, change);

  Future<({bool ok, String output})> discardFile(String relPath) =>
      gitService.gitDiscardFile(relPath);
}

class _MockedRpcController extends HermeticTestController {
  _MockedRpcController(this.handler) : super(backend: _R22Backend());

  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )
  handler;

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic>? body,
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 30),
  ]) => handler(method, body ?? const {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('R2-2-1: removeAccount aborts after AuthLogout if context switched', (
    tester,
  ) async {
    final backend = _R22Backend();
    final logoutCompleter = Completer<Map<String, dynamic>>();
    backend.heldByMethod['AuthLogout'] = [logoutCompleter];
    final ctrl = _R22Controller(backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await tester.pump();
    await tester.pump();
    expect(ctrl.activeAccount.id, 'acc_a');

    final removeFuture = ctrl.removeAccount('acc_a');
    await tester.pump();

    // Switch to acc_b while acc_a's AuthLogout is still in flight.
    await ctrl.switchAccount('acc_b');
    await tester.pump();
    expect(ctrl.activeAccount.id, 'acc_b');

    logoutCompleter.complete(const {});
    await tester.pump();
    await removeFuture;

    expect(ctrl.settings.accounts.any((a) => a.id == 'acc_a'), isTrue);
    expect(ctrl.settings.activeAccountId, 'acc_b');
    expect(backend.removedProfileDirs, isEmpty);
    ctrl.dispose();
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'R2-5-6: logout and submitAuthCode guard in-flight state and disable UI buttons',
    (tester) async {
      final backend = _R22Backend();
      final logoutFirst = Completer<Map<String, dynamic>>();
      final submitFirst = Completer<Map<String, dynamic>>();
      backend.heldByMethod['AuthLogout'] = [logoutFirst];
      backend.heldByMethod['SubmitLoginAuthCode'] = [submitFirst];
      final ctrl = _R22Controller(backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pump();
      await tester.pump();
      expect(ctrl.authStatus.hasValidAuth, isTrue);

      final authCodeCtrl = TextEditingController(text: 'code-123');
      addTearDown(authCodeCtrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: Colors.blue,
          ),
          home: Scaffold(
            body: AccountSettings(ctrl, authCodeCtrl),
          ),
        ),
      );
      await tester.pump();

      final logoutFuture = ctrl.logout();
      final duplicateLogout = ctrl.logout();
      await tester.pump();
      expect(ctrl.isLoggingOut, isTrue);
      expect(
        backend.rpcCalls.where((c) => c.method == 'AuthLogout').length,
        1,
      );
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Signing out…'),
            )
            .onPressed,
        isNull,
      );

      logoutFirst.complete(const {});
      await tester.pump();
      await Future.wait([logoutFuture, duplicateLogout]);
      expect(ctrl.isLoggingOut, isFalse);

      // Wait for post-logout auth refresh to settle, then trigger manual login UI.
      await tester.pump();
      final loginHold = Completer<Map<String, dynamic>>();
      backend.heldByMethod['Login'] = [loginHold];
      final startLoginFuture = ctrl.startLogin();
      await tester.pump();
      backend.enqueueEvent(
        const CoreEvent(
          type: 'openExternalUrl',
          raw: {'url': 'https://example.com/oauth'},
        ),
      );
      await tester.pump();

      final submitFuture = ctrl.submitAuthCode('code-123');
      final duplicateSubmit = ctrl.submitAuthCode('code-456');
      await tester.pump();
      expect(ctrl.isSubmittingAuthCode, isTrue);
      expect(
        backend.rpcCalls
            .where((c) => c.method == 'SubmitLoginAuthCode')
            .length,
        1,
      );
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Submitting…'),
            )
            .onPressed,
        isNull,
      );
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);

      // Advance server context via startServer while old submit is pending.
      ctrl.startServer();
      expect(ctrl.isSubmittingAuthCode, isFalse);

      submitFirst.complete(const {});
      loginHold.complete(const {});
      await tester.pump(const Duration(seconds: 1));
      await Future.wait([submitFuture, duplicateSubmit, startLoginFuture]);
      expect(ctrl.isSubmittingAuthCode, isFalse);
      ctrl.dispose();
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'R2-5-1: late finally from old context does not clear new context locks',
    (tester) async {
      final authFirst = Completer<Map<String, dynamic>>();
      final authSecond = Completer<Map<String, dynamic>>();
      final secretFirst = Completer<Map<String, dynamic>>();
      final secretSecond = Completer<Map<String, dynamic>>();
      final acctFirst = Completer<Map<String, dynamic>>();
      final acctSecond = Completer<Map<String, dynamic>>();
      final grantFirst = Completer<Map<String, dynamic>>();
      final grantSecond = Completer<Map<String, dynamic>>();
      final reloadFirst = Completer<Map<String, dynamic>>();
      final reloadSecond = Completer<Map<String, dynamic>>();
      final mcpSignInFirst = Completer<Map<String, dynamic>>();
      final mcpSignInSecond = Completer<Map<String, dynamic>>();
      final mcpToggleFirst = Completer<Map<String, dynamic>>();
      final mcpToggleSecond = Completer<Map<String, dynamic>>();
      final uninstallFirst = Completer<Map<String, dynamic>>();
      final uninstallSecond = Completer<Map<String, dynamic>>();
      final sidecarFirst = Completer<Map<String, dynamic>>();
      final sidecarSecond = Completer<Map<String, dynamic>>();

      final queues = <String, List<Completer<Map<String, dynamic>>>>{
        'StartPluginAuthSignIn': [authFirst, authSecond],
        'SignInPluginAuthProvider': [secretFirst, secretSecond],
        'SignOutPluginAuthProvider': [acctFirst, acctSecond],
        'RevokePluginPermissionGrant': [grantFirst, grantSecond],
        'RefreshMcpServers': [reloadFirst, reloadSecond],
        'StartMcpOAuthSignIn': [mcpSignInFirst, mcpSignInSecond],
        'ToggleMcpServer': [mcpToggleFirst, mcpToggleSecond],
        'DeletePlugin': [uninstallFirst, uninstallSecond],
        'ManageSidecar': [sidecarFirst, sidecarSecond],
      };

      final ctrl = _MockedRpcController((method, body) {
        final q = queues[method];
        if (q != null && q.isNotEmpty) return q.removeAt(0).future;
        return Future.value(const <String, dynamic>{});
      });
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await tester.pump();

      const plugin = PluginItem(
        id: 'plug',
        name: 'plug',
        displayName: 'Plug',
      );
      const grant = PluginPermissionGrantInfo(
        grant: 'read',
        scope: 'user',
        plugin: 'plug',
        pluginId: 'plug',
      );
      const mcp = McpServerItem(name: 'srv', status: 'running');

      // Context A starts all locks.
      final fAuthA = ctrl.startPluginAuthSignIn(plugin: 'plug', provider: 'p1');
      final fSecretA = ctrl.signInPluginAuthWithSecret(
        plugin: 'plug',
        provider: 'p2',
        secret: 's',
      );
      final fAcctA = ctrl.signOutPluginAuthProvider(
        plugin: 'plug',
        provider: 'p1',
        accountId: 'a1',
      );
      final fGrantA = ctrl.revokePluginPermissionGrant(grant);
      final fReloadA = ctrl.reloadMcpServers(serverName: 'srv');
      final fMcpSignInA = ctrl.startMcpOAuthSignIn(mcp);
      final fMcpToggleA = ctrl.toggleMcpServer('srv', false);
      final fUninstallA = ctrl.uninstallPlugin(plugin);
      final fSidecarA = ctrl.manageSidecar('sc1', 'enable');
      await tester.pump();

      // Context switch clears locks, then Context B acquires the same locks.
      ctrl.startServer();
      await tester.pump();

      final fAuthB = ctrl.startPluginAuthSignIn(plugin: 'plug', provider: 'p1');
      final fSecretB = ctrl.signInPluginAuthWithSecret(
        plugin: 'plug',
        provider: 'p2',
        secret: 's',
      );
      final fAcctB = ctrl.signOutPluginAuthProvider(
        plugin: 'plug',
        provider: 'p1',
        accountId: 'a1',
      );
      final fGrantB = ctrl.revokePluginPermissionGrant(grant);
      final fReloadB = ctrl.reloadMcpServers(serverName: 'srv');
      final fMcpSignInB = ctrl.startMcpOAuthSignIn(mcp);
      final fMcpToggleB = ctrl.toggleMcpServer('srv', false);
      final fUninstallB = ctrl.uninstallPlugin(plugin);
      final fSidecarB = ctrl.manageSidecar('sc1', 'enable');
      await tester.pump();

      // Complete all context A requests; context B locks must remain held.
      authFirst.complete(const {});
      secretFirst.complete(const {});
      acctFirst.complete(const {});
      grantFirst.complete(const {});
      reloadFirst.complete(const {});
      mcpSignInFirst.complete(const {});
      mcpToggleFirst.complete(const {});
      uninstallFirst.complete(const {});
      sidecarFirst.complete(const {});
      await Future.wait([
        fAuthA,
        fSecretA,
        fAcctA,
        fGrantA,
        fReloadA,
        fMcpSignInA,
        fMcpToggleA,
        fUninstallA,
        fSidecarA,
      ]);

      expect(ctrl.isPluginAuthSigningIn('plug', 'p1'), isTrue);
      expect(ctrl.isPluginAuthSigningIn('plug', 'p2'), isTrue);
      expect(ctrl.isPluginAuthAccountBusy('plug', 'p1', 'a1'), isTrue);
      expect(ctrl.isPluginPermissionGrantRevoking(grant), isTrue);
      expect(ctrl.isMcpServerReloading('srv'), isTrue);
      expect(ctrl.isMcpServerSigningIn('srv'), isTrue);
      expect(ctrl.isMcpServerToggling('srv'), isTrue);
      expect(ctrl.isPluginUninstalling(plugin), isTrue);
      expect(ctrl.isSidecarBusy('sc1'), isTrue);

      // Complete context B requests; locks now clear cleanly.
      authSecond.complete(const {});
      secretSecond.complete(const {});
      acctSecond.complete(const {});
      grantSecond.complete(const {});
      reloadSecond.complete(const {});
      mcpSignInSecond.complete(const {});
      mcpToggleSecond.complete(const {});
      uninstallSecond.complete(const {});
      sidecarSecond.complete(const {});
      await Future.wait([
        fAuthB,
        fSecretB,
        fAcctB,
        fGrantB,
        fReloadB,
        fMcpSignInB,
        fMcpToggleB,
        fUninstallB,
        fSidecarB,
      ]);

      expect(ctrl.isPluginAuthSigningIn('plug', 'p1'), isFalse);
      expect(ctrl.isPluginAuthSigningIn('plug', 'p2'), isFalse);
      expect(ctrl.isPluginAuthAccountBusy('plug', 'p1', 'a1'), isFalse);
      expect(ctrl.isPluginPermissionGrantRevoking(grant), isFalse);
      expect(ctrl.isMcpServerReloading('srv'), isFalse);
      expect(ctrl.isMcpServerSigningIn('srv'), isFalse);
      expect(ctrl.isMcpServerToggling('srv'), isFalse);
      expect(ctrl.isPluginUninstalling(plugin), isFalse);
      expect(ctrl.isSidecarBusy('sc1'), isFalse);
    },
  );

  testWidgets(
    'R2-2-2: approvePlanAndExecute and retryNode refuse while switchingProfile is true',
    (tester) async {
      final backend = _R22Backend();
      final saveB = Completer<ClientSettings>();
      final ctrl = _R22Controller(backend)
        ..debugPersistClientSettings = (before, next) =>
            next.activeAccountId == 'acc_b' ? saveB.future : Future.value(next);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pump();
      await tester.pump();

      ctrl.startPoolWorker('acc_b');
      ctrl.harness.setMode(HarnessMode.autoSplit);
      ctrl.harness.setReviewPlanBeforeRun(true);
      ctrl.harness.setAutoSleepMinutes(0);
      await ctrl.harness.startRun('Plan to block');
      await tester.pump();
      expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);

      final switchFuture = ctrl.switchAccount('acc_b');
      await tester.pump();
      // While switch is blocked by active cluster guard, switchAccount won't enter switchingProfile;
      // verify directly via switchAccount returning without changing account, then cancel plan and test retryNode during real switchingProfile.
      expect(ctrl.activeAccount.id, 'acc_a');
      await switchFuture;

      await ctrl.harness.cancelRun();
      await tester.pump();

      final realSwitch = ctrl.switchAccount('acc_b');
      await tester.pump();

      await ctrl.harness.retryNode('acc_a');
      expect(ctrl.harness.isRunning, isFalse);
      expect(ctrl.harness.runError, contains('switching accounts'));

      ctrl.harness.debugSetPhase(HarnessPhase.awaitingPlanApproval);
      await ctrl.harness.approvePlanAndExecute();
      expect(ctrl.harness.phase, HarnessPhase.awaitingPlanApproval);
      expect(ctrl.harness.runError, contains('switching accounts'));
      ctrl.harness.debugSetPhase(HarnessPhase.idle);

      saveB.complete(ctrl.settings.copyWith(activeAccountId: 'acc_b'));
      await tester.pump();
      await realSwitch;
      ctrl.dispose();
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  test(
    'R2-3-4: git repoBusy checks activeWorkingTreeAliases, resolvedWorkspaceKeys, and \\\\?\\ prefix',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('r2-2-git-busy-');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final realRepo = Directory(p.join(tempDir.path, 'real'))..createSync();
      final aliasLink = Link(p.join(tempDir.path, 'alias'))
        ..createSync(realRepo.path);

      final backend = _R22Backend(
        initialSettings: ClientSettings(
          autoStartServer: false,
          activeWorkspaceUri: realRepo.uri.toString(),
        ),
      );
      final ctrl = _R22Controller(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final canonicalRealRepo = realRepo.resolveSymbolicLinksSync();
      final realKey = WorkspaceController.fileKey(canonicalRealRepo);
      final aliasKey = WorkspaceController.fileKey(aliasLink.path);
      ctrl.ws.gitRoots[canonicalRealRepo] = canonicalRealRepo;
      ctrl.setDebugGitRootRunner(
        (ws) async => ProcessResult(0, 0, '$canonicalRealRepo\n', ''),
      );

      // Case 1: busy via activeWorkingTreeAliases.
      ctrl.ws.activeWorkingTreeOps[10] = (
        workspaceKey: '/unrelated/unresolved',
        repoKey: null,
      );
      ctrl.ws.activeWorkingTreeAliases[10] = realKey;
      var result = await ctrl.pullResult();
      expect(result.ok, isFalse);
      expect(result.output, contains('Wait for the current'));

      // Case 2: busy via resolvedWorkspaceKeys.
      ctrl.ws.activeWorkingTreeAliases.clear();
      ctrl.ws.activeWorkingTreeOps[10] = (
        workspaceKey: aliasKey,
        repoKey: null,
      );
      ctrl.ws.resolvedWorkspaceKeys[aliasKey] = realKey;
      result = await ctrl.pullResult();
      expect(result.ok, isFalse);
      expect(result.output, contains('Wait for the current'));

      // Case 3: busy via Windows extended-length \\?\ prefix on repoKey.
      ctrl.ws.resolvedWorkspaceKeys.clear();
      ctrl.ws.activeWorkingTreeOps[10] = (
        workspaceKey: '/other',
        repoKey: '${r'\\?\'}$realKey',
      );
      result = await ctrl.pullResult();
      expect(result.ok, isFalse);
      expect(result.output, contains('Wait for the current'));

      ctrl.ws.activeWorkingTreeOps.clear();
    },
  );

  test(
    'R2-3-11: gitDiscardFile and gitChangeDiff reject trailing-dot/space .git segments',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('r2-2-git-dot-');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final repo = Directory(p.join(tempDir.path, 'repo'))..createSync();
      final backend = _R22Backend(
        initialSettings: ClientSettings(
          autoStartServer: false,
          activeWorkspaceUri: repo.uri.toString(),
        ),
      );
      final ctrl = _R22Controller(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final snapshot = VcsState(repoPath: repo.path);
      ctrl.ws.gitRoots[repo.path] = repo.path;
      ctrl.setDebugGitRootRunner(
        (ws) async => ProcessResult(0, 0, '${repo.path}\n', ''),
      );

      for (final badPath in ['.git./config', '.GIT /HEAD', 'sub/.git . /x']) {
        final diff = await ctrl.diffChange(
          snapshot,
          VcsChangeItem(path: badPath, status: 'M'),
        );
        expect(diff, isNull, reason: 'gitChangeDiff should reject $badPath');

        final discard = await ctrl.discardFile(badPath);
        expect(
          discard.ok,
          isFalse,
          reason: 'gitDiscardFile should reject $badPath',
        );
        expect(
          discard.output,
          contains('Expected a file inside the active workspace'),
          reason: 'gitDiscardFile should reject $badPath via workspace guard',
        );
      }
    },
  );

  test('R2-3-12: _canonicalPath lowercases whole Windows path on fallback', () {
    final result = RunWorktrees.canonicalizePathForTest(
      r'C:\Users\Dev\Repo\SubDir',
      simulateResolveFailure: true,
    );
    expect(result, r'c:\users\dev\repo\subdir');
  });

  testWidgets(
    'R2-2-7: disconnectRemote and sendFeedback respect serverContext changes',
    (tester) async {
      final backend = _R22Backend();
      final disconnectCompleter = Completer<Map<String, dynamic>>();
      final feedbackCompleter = Completer<Map<String, dynamic>>();
      backend.heldByMethod['DisconnectRemote'] = [disconnectCompleter];
      backend.heldByMethod['RecordChatFeedback'] = [feedbackCompleter];
      final ctrl = _R22Controller(backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pump();
      await tester.pump();

      ctrl.chatState.setMessageFeedback('msg-1', false);
      final feedbackFuture = ctrl.sendFeedback('msg-1', positive: true);
      await tester.pump();
      expect(ctrl.chatState.messageFeedback['msg-1'], isTrue);

      final disconnectFuture = ctrl.disconnectRemote('rem-1');
      await tester.pump();

      // Context advances before RPCs complete (resets old state).
      ctrl.startServer();
      ctrl.chatState.setMessageFeedback('msg-1', true);

      disconnectCompleter.complete(const {});
      feedbackCompleter.completeError(StateError('boom'));
      await tester.pump();
      final disconnected = await disconnectFuture;
      await feedbackFuture;

      expect(disconnected, isFalse);
      // Feedback must NOT roll back on the new server context.
      expect(ctrl.chatState.messageFeedback['msg-1'], isTrue);
      ctrl.dispose();
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  test('R2-2-10: isPoolStream stays true after primary profile switches', () {
    final session = ServerSession();
    var primary = 'acc_a';
    final streams = StreamSubscriptions(
      session: session,
      readPrimaryProfileId: () => primary,
      backend: _R22Backend(),
      reportCaught: (tag, error, [stack, level = 'ERROR']) {},
      appendLog: (_) {},
      state: _FakeConversationState(),
      trajectory: _FakeTrajectoryController(),
    );
    streams.startPoolStream(
      'pool_b_1',
      'acc_b',
      kLanguageServerService,
      'StreamCascadeReactiveUpdates',
      const {},
      (_) {},
    );
    streams.startPoolStream(
      'primary_1',
      'acc_a',
      kLanguageServerService,
      'StreamCascadeReactiveUpdates',
      const {},
      (_) {},
    );
    expect(streams.isPoolStream('pool_b_1'), isTrue);
    expect(streams.isPoolStream('primary_1'), isFalse);

    primary = 'acc_b';
    expect(streams.isPoolStream('pool_b_1'), isTrue);
    expect(streams.isPoolStream('primary_1'), isFalse);
  });

  testWidgets(
    'R2-2-10: poolWorkerStatus sends Server stopped vs Server restarted',
    (tester) async {
      final backend = _R22Backend();
      final ctrl = _R22Controller(backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pump();
      await tester.pump();

      final closedReasons = <String?>[];
      ctrl.startPoolStream(
        'pool_b_1',
        'acc_b',
        kLanguageServerService,
        'StreamCascadeReactiveUpdates',
        const {},
        (_) {},
        onClose: closedReasons.add,
      );

      backend.enqueueEvents([
        const CoreEvent(
          type: 'poolWorkerStatus',
          raw: {
            'profileId': 'acc_b',
            'status': {'state': 'stopped', 'port': 0},
          },
        ),
      ]);
      await tester.pump();
      expect(closedReasons, ['Server stopped']);

      final restartedReasons = <String?>[];
      backend.enqueueEvents([
        const CoreEvent(
          type: 'poolWorkerStatus',
          raw: {
            'profileId': 'acc_b',
            'status': {'state': 'running', 'port': 1111, 'pid': 101},
          },
        ),
      ]);
      await tester.pump();
      ctrl.startPoolStream(
        'pool_b_2',
        'acc_b',
        kLanguageServerService,
        'StreamCascadeReactiveUpdates',
        const {},
        (_) {},
        onClose: restartedReasons.add,
      );
      backend.enqueueEvents([
        const CoreEvent(
          type: 'poolWorkerStatus',
          raw: {
            'profileId': 'acc_b',
            'status': {'state': 'running', 'port': 2222, 'pid': 202},
          },
        ),
      ]);
      await tester.pump();
      expect(restartedReasons, ['Server restarted']);
    },
  );
}
