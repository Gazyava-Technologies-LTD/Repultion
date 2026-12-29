import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/settings/categories.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Round2Controller extends HermeticTestController {
  _Round2Controller({
    required super.backend,
    super.managedBackendsDir,
    this.rpcHandler,
    this.noOpRefreshTerminals = false,
  });

  Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )?
  rpcHandler;
  final bool noOpRefreshTerminals;

  final List<({String method, Map<String, dynamic> body})> calls = [];
  String? activeBinaryOverride;

  @override
  String? get activeBackendBinaryPath =>
      activeBinaryOverride ?? super.activeBackendBinaryPath;

  void setLocalBackends(
    String currentVersion,
    List<InstalledBackendVersion> installed,
  ) => backendUpdates.applyLocalBackends(currentVersion, installed);

  void setDeleteManagedBackendHook(
    Future<int> Function(Directory root, String version)? hook,
  ) => backendUpdates.debugDeleteManagedBackend = hook;

  void setBestOfNModelsFor(String? cid, List<ModelOption> models) {
    conversationState.setBestOfNEnabled(cid, true, activeModels);
    for (final existing in List<ModelOption>.from(
      conversationState.bestOfNModelsFor(cid),
    )) {
      if (!models.any((m) => m.id == existing.id)) {
        conversationState.toggleBestOfNModel(cid, existing);
      }
    }
    for (final target in models) {
      if (!conversationState
          .bestOfNModelsFor(cid)
          .any((m) => m.id == target.id)) {
        conversationState.toggleBestOfNModel(cid, target);
      }
    }
    notifyListeners();
  }

  void setServerModels(List<ModelOption> models) {
    accountController.models = models;
    notifyListeners();
  }

  void setActiveChatId(String? cascadeId) {
    conversationState.activeCascadeId = cascadeId;
    notifyListeners();
  }

  void pickModelFor(String cid, ModelOption model) =>
      conversationState.pickModelForConversation(cid, model);

  void loadPrefs(String dir) =>
      settingsController.loadUiPreferences(dir, homeDir: dir);

  Future<void> flushUiPrefs() => settingsController.flushUiPreferences();

  List<ModelOption> get remoteModelList => accountController.remoteModels;

  void pushTerminalOutput(String id, String text) {
    final slices = <ChangeSlice>{};
    terminalController.applyTerminalEvent(
      'term_$id',
      {'output': base64Encode(utf8.encode(text))},
      slices,
    );
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    final copy = Map<String, dynamic>.from(body);
    calls.add((method: method, body: copy));
    if (rpcHandler != null) return rpcHandler!(method, copy);
    return const {};
  }

  @override
  Future<void> refreshTerminals() async {
    if (noOpRefreshTerminals) return;
    return super.refreshTerminals();
  }

  @override
  Future<void> refreshConversations() async {}
  @override
  Future<void> refreshServerSettings() async {}
  @override
  Future<void> refreshWorkspaces() async {}
  @override
  Future<void> refreshMcpServers() async {}
  @override
  Future<void> refreshCustomizations() async {}
  @override
  Future<void> refreshPlugins() async {}
  @override
  Future<void> refreshTriggersAndSidecars() async {}
  @override
  Future<void> refreshRemotes() async {}
  @override
  Future<void> refreshPluginUpdates() async {}
  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
  @override
  Future<void> refreshActiveDiffs() async {}
}

class _DelayedBootClusterBackend extends FakeNativeBackend {
  _DelayedBootClusterBackend({
    required ClientSettings settings,
    required this.bootCompleter,
  }) : super(
         nativeLoaded: false,
         serverState: 'running',
         initialSettings: settings,
       );

  final Completer<void> bootCompleter;
  final Map<String, ServerStatus> workers = {};
  final Map<String, String> streamByCascade = {};
  final List<({String profileId, String method, Map<String, dynamic> body})>
  poolRpcCalls = [];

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
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    final starting = ServerStatus(state: 'starting', port: 0, pid: 5001);
    workers[profileId] = starting;
    bootCompleter.future.then((_) {
      final running = ServerStatus(
        state: 'running',
        port: 9101,
        pid: 5001,
      );
      workers[profileId] = running;
      enqueueEvent(
        CoreEvent(
          type: 'poolWorkerStatus',
          raw: {
            'type': 'poolWorkerStatus',
            'profileId': profileId,
            'status': {'state': 'running', 'port': 9101, 'pid': 5001},
          },
        ),
      );
    });
    return starting;
  }

  @override
  Map<String, ServerStatus> poolStatuses() => Map.unmodifiable(workers);

  @override
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    poolRpcCalls.add((
      profileId: profileId,
      method: method,
      body: Map<String, dynamic>.from(body),
    ));
    if (method == 'GetAuthStatus') {
      _replyRpc(requestId, {'authStatus': {'hasValidAuth': true}});
      return;
    }
    if (method == 'RetrieveUserQuotaSummary') {
      _replyRpc(requestId, {
        'groups': [
          {
            'displayName': 'All Models',
            'buckets': [
              {'window': '5h', 'label': '5h limit', 'remainingFraction': 0.9},
            ],
          },
        ],
      });
      return;
    }
    if (method == 'GetCascadeModelConfigData') {
      _replyRpc(requestId, {
        'clientModelConfigs': [
          {
            'label': 'Model Alpha',
            'modelOrAlias': {'model': 'MODEL_ALPHA'},
            'isRecommended': true,
          },
          {
            'label': 'Model Beta',
            'modelOrAlias': {'model': 'MODEL_BETA'},
          },
        ],
      });
      return;
    }
    if (method == 'StartCascade') {
      _replyRpc(requestId, {
        'cascadeId': 'cid-$profileId',
        'trajectoryId': 'tid-$profileId',
      });
      return;
    }
    if (method == 'SendUserCascadeMessage') {
      _replyRpc(requestId, const {});
      final cid = body['cascadeId']?.toString() ?? 'cid-$profileId';
      final streamId = streamByCascade[cid] ?? 'pool_${profileId}_agent_state';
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
                  'fullyIdle': true,
                  'stepsUpdate': {
                    'indices': [0],
                    'steps': [
                      {
                        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                        'status': 'CORTEX_STEP_STATUS_DONE',
                        'plannerResponse': {'response': 'Worker done'},
                      },
                    ],
                  },
                },
              },
            },
          },
        ),
      );
      return;
    }
    _replyRpc(requestId, const {});
  }

  void _replyRpc(String requestId, Map<String, dynamic> data) {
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

Widget _wrap(Widget child, {double width = 760, double height = 560}) =>
    MaterialApp(
      theme: buildAgyTheme(
        seedColor: const Color(0xFF1A73E8),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: SizedBox(width: width, height: height, child: child),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PR #23 round-2 review fixes', () {
    testWidgets(
      'Blocker 1: composer preserves draft text & attachments when sending with an invalid custom model (normal and Best of N)',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _Round2Controller(
          backend: backend,
          noOpRefreshTerminals: true,
        );
        addTearDown(ctrl.dispose);
        await tester.runAsync(ctrl.initialize);

        const validModel = ModelOption(
          id: 'MODEL_VALID',
          label: 'Valid Model',
          modelEnum: 'MODEL_VALID',
        );
        ctrl.setServerModels(const [validModel]);
        await tester.runAsync(() async {
          ctrl.saveCustomModel(
            const CustomModelConfig(
              label: 'Broken Custom',
              modelName: 'broken-ft',
              baseModelId: 'MODEL_NON_EXISTENT',
            ),
          );
          await ctrl.flushUiPrefs();
        });
        final broken = ctrl.activeModels.firstWhere(
          (m) => m.id == 'custom:Broken Custom',
        );
        ctrl.selectModel(broken);

        final attachment = PendingAttachment(
          name: 'note.txt',
          mimeType: 'text/plain',
          base64Data: base64Encode(utf8.encode('payload')),
        );
        ctrl.setDraftText(null, 'Do not lose this draft');
        ctrl.setDraftAttachments(null, [attachment]);

        await tester.pumpWidget(
          _wrap(
            Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposer(
                controller: ctrl,
                isEmptyDraft: false,
                onOpenPlugins: () {},
                onSend: (text, attachments) =>
                    ctrl.sendMessage(text, attachments: attachments),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Tap Send in normal mode with invalid custom model.
        await tester.tap(find.byKey(const ValueKey('btn_send')));
        await tester.pumpAndSettle();

        expect(
          ctrl.calls.where((c) => c.method == 'SendUserCascadeMessage'),
          isEmpty,
        );
        expect(ctrl.lastError, contains('Broken Custom'));
        expect(ctrl.getDraftText(null), 'Do not lose this draft');
        expect(ctrl.getDraftAttachments(null).map((a) => a.name), ['note.txt']);

        // Switch primary model to valid, enable Best of N with [valid, broken] and tap Send.
        ctrl.selectModel(validModel);
        ctrl.setBestOfNModelsFor(null, [validModel, broken]);
        ctrl.calls.clear();

        await tester.tap(find.byKey(const ValueKey('btn_send')));
        await tester.pumpAndSettle();

        expect(
          ctrl.calls.where((c) => c.method == 'StartBattleMode'),
          isEmpty,
        );
        expect(ctrl.lastError, contains('unknown or unavailable base model'));
        expect(ctrl.getDraftText(null), 'Do not lose this draft');
        expect(ctrl.getDraftAttachments(null).map((a) => a.name), ['note.txt']);
      },
    );

    test(
      'Blocker 2: two independent controllers share cross-window managed backend leases and block deleting or switching into in-use/deleting versions',
      () async {
        final managedRoot = Directory.systemTemp.createTempSync(
          'agy_shared_backends_',
        );
        addTearDown(() {
          if (managedRoot.existsSync()) {
            try {
              managedRoot.deleteSync(recursive: true);
            } catch (_) {}
          }
        });

        final bin240 = File(
          managedBackendBinaryPath(managedRoot, '2.40.0')!,
        )..createSync(recursive: true);
        bin240.writeAsStringSync('bin-240');
        final bin242 = File(
          managedBackendBinaryPath(managedRoot, '2.42.0')!,
        )..createSync(recursive: true);
        bin242.writeAsStringSync('bin-242');

        final installed = [
          InstalledBackendVersion(
            version: '2.42.0',
            binaryPath: bin242.path,
            source: 'managed',
          ),
          InstalledBackendVersion(
            version: '2.40.0',
            binaryPath: bin240.path,
            source: 'managed',
          ),
        ];

        final winA = _Round2Controller(
          backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
          managedBackendsDir: managedRoot.path,
          noOpRefreshTerminals: true,
        );
        final winB = _Round2Controller(
          backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
          managedBackendsDir: managedRoot.path,
          noOpRefreshTerminals: true,
        );
        addTearDown(() {
          winA.dispose();
          winB.dispose();
        });

        winA.activeBinaryOverride = bin242.path;
        winB.activeBinaryOverride = bin240.path;
        winA.setLocalBackends('2.42.0', installed);
        winB.setLocalBackends('2.40.0', installed);

        // Window A (on 2.42.0) MUST NOT delete 2.40.0 while Window B uses it.
        expect(winA.canDeleteBackendVersion(installed[1]), isFalse);
        expect(winA.deletableManagedBackends, isEmpty);
        expect(await winA.deleteManagedBackendVersion('2.40.0'), isFalse);
        expect(await winA.deleteUnusedManagedBackends(), 0);
        expect(bin240.existsSync(), isTrue);

        // Once Window B closes, its lease is released and Window A can delete 2.40.0.
        winB.dispose();
        expect(winA.canDeleteBackendVersion(installed[1]), isTrue);

        // While Window A is actively deleting 2.40.0, a new Window C must be blocked from switching to 2.40.0.
        final deleteGate = Completer<int>();
        winA.setDeleteManagedBackendHook((root, ver) => deleteGate.future);
        final winC = _Round2Controller(
          backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
          managedBackendsDir: managedRoot.path,
          noOpRefreshTerminals: true,
        );
        addTearDown(winC.dispose);
        winC.activeBinaryOverride = bin242.path;
        winC.setLocalBackends('2.42.0', installed);

        final deleteFuture = winA.deleteManagedBackendVersion('2.40.0');
        await Future<void>.delayed(Duration.zero);
        await winC.switchBackendBinary(bin240.path);
        expect(winC.lastError, contains('deleting'));

        deleteGate.complete(1024);
        expect(await deleteFuture, isTrue);
      },
    );

    test(
      'Blocker 3: switching chat A -> B with delayed ListTerminals hides stale tabs and blocks CloseTerminal RPC for chat A',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        Completer<Map<String, dynamic>>? pendingListB;
        final ctrl = _Round2Controller(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'ListTerminals') {
              final cid = body['conversationId'] as String?;
              if (cid == 'chat-A') {
                return {
                  'terminals': [
                    {'terminalId': 'term-A', 'title': 'A shell'},
                  ],
                };
              }
              if (cid == 'chat-B' && pendingListB != null) {
                return pendingListB.future;
              }
              return {
                'terminals': [
                  {'terminalId': 'term-B', 'title': 'B shell'},
                ],
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        ctrl.setActiveChatId('chat-A');
        await ctrl.refreshTerminals();
        expect(ctrl.terminals.map((t) => t.terminalId), ['term-A']);

        // Switch to chat-B while ListTerminals for chat-B is still delayed.
        pendingListB = Completer<Map<String, dynamic>>();
        ctrl.setActiveChatId('chat-B');
        final refreshB = ctrl.refreshTerminals();
        await Future<void>.delayed(Duration.zero);

        // Stale terminal from chat-A must already be hidden and closeTerminal('term-A') must NOT call CloseTerminal RPC.
        expect(ctrl.terminals, isEmpty);
        expect(ctrl.activeTerminal, isNull);
        ctrl.calls.clear();
        await ctrl.closeTerminal('term-A');
        expect(
          ctrl.calls.where((c) => c.method == 'CloseTerminal'),
          isEmpty,
        );

        // Completing ListTerminals for chat-B exposes term-B and allows closing term-B.
        pendingListB.complete({
          'terminals': [
            {'terminalId': 'term-B', 'title': 'B shell'},
          ],
        });
        await refreshB;
        expect(ctrl.terminals.map((t) => t.terminalId), ['term-B']);
        await ctrl.closeTerminal('term-B');
        expect(
          ctrl.calls
              .where((c) => c.method == 'CloseTerminal')
              .map((c) => c.body['terminalId']),
          ['term-B'],
        );
      },
    );

    test(
      'Item 4: failed Best of N queued for retry preserves full StartBattleMode payload instead of falling back to SendUserCascadeMessage',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final failFirstBattle = Completer<void>();
        var battleAttempt = 0;

        final ctrl = _Round2Controller(
          backend: backend,
          noOpRefreshTerminals: true,
          rpcHandler: (method, body) async {
            if (method == 'StartBattleMode') {
              battleAttempt++;
              if (battleAttempt == 1) {
                await failFirstBattle.future;
                throw StateError('temporary battle failure');
              }
              return const {};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        const m1 = ModelOption(
          id: 'MODEL_A',
          label: 'Model A',
          modelEnum: 'MODEL_A',
        );
        const m2 = ModelOption(
          id: 'MODEL_B',
          label: 'Model B',
          modelEnum: 'MODEL_B',
        );
        ctrl.setServerModels(const [m1, m2]);
        ctrl.setActiveChatId('conv-battle');
        ctrl.setBestOfNModelsFor('conv-battle', const [m1, m2]);

        final sendFuture = ctrl.sendMessage('compare me');
        await Future<void>.delayed(Duration.zero);

        // User starts typing a new draft while StartBattleMode is in flight.
        ctrl.setDraftText('conv-battle', 'next message');
        failFirstBattle.complete();
        await sendFuture;

        // Draft untouched; failed Best of N message queued with battle mode preserved.
        expect(ctrl.getDraftText('conv-battle'), 'next message');
        final queued = ctrl.queuedMessages;
        expect(queued, hasLength(1));
        expect(queued.single.isBattleMode, isTrue);
        expect(queued.single.error, contains('Best of N failed'));

        // Retrying queued message must invoke StartBattleMode (NOT SendUserCascadeMessage) with both models!
        ctrl.calls.clear();
        ctrl.retryQueuedMessage(queued.single);
        await pumpUntil(() => battleAttempt == 2);
        await Future<void>.delayed(Duration.zero);

        expect(
          ctrl.calls.where((c) => c.method == 'SendUserCascadeMessage'),
          isEmpty,
        );
        final battleCalls = ctrl.calls
            .where((c) => c.method == 'StartBattleMode')
            .toList();
        expect(battleCalls, hasLength(1));
        expect(battleCalls.single.body['numForks'], 2);
        expect((battleCalls.single.body['requests'] as List).length, 2);
      },
    );

    test(
      'Item 5: Cluster snapshots chosen model before worker booting awaits even if active chat switches during boot',
      () async {
        final bootCompleter = Completer<void>();
        final settings = ClientSettings(
          selectedModel: 'MODEL_ALPHA',
          accounts: const [
            AccountProfile(
              id: 'acc-1',
              appDataDir: 'acc-1',
              email: 'a@example.com',
              userName: 'Acc 1',
            ),
            AccountProfile(
              id: 'acc-2',
              appDataDir: 'acc-2',
              email: 'b@example.com',
              userName: 'Acc 2',
              isolated: true,
            ),
          ],
          activeAccountId: 'acc-1',
        );
        final backend = _DelayedBootClusterBackend(
          settings: settings,
          bootCompleter: bootCompleter,
        );
        final ctrl = _Round2Controller(
          backend: backend,
          noOpRefreshTerminals: true,
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        const alpha = ModelOption(
          id: 'MODEL_ALPHA',
          label: 'Model Alpha',
          modelEnum: 'MODEL_ALPHA',
        );
        const beta = ModelOption(
          id: 'MODEL_BETA',
          label: 'Model Beta',
          modelEnum: 'MODEL_BETA',
        );
        ctrl.setServerModels(const [alpha, beta]);
        ctrl.pickModelFor('chat-1', alpha);
        ctrl.pickModelFor('chat-2', beta);
        ctrl.setActiveChatId('chat-1');
        expect(ctrl.selectedModelOption?.id, 'MODEL_ALPHA');

        final orch = AccountHarnessOrchestrator(ctrl);
        addTearDown(orch.dispose);
        orch.setMode(HarnessMode.broadcast);
        orch.setIncludeWorkspaceContext(false);
        orch.toggleProfileSelected('acc-1');

        final runFuture = orch.startRun('Audit module');
        await Future<void>.delayed(Duration.zero);
        expect(orch.phase, HarnessPhase.booting);

        // Switch active chat to chat-2 (Model Beta) while worker is still booting!
        ctrl.setActiveChatId('chat-2');
        expect(ctrl.selectedModelOption?.id, 'MODEL_BETA');

        // Release worker boot and let run finish.
        bootCompleter.complete();
        await runFuture;

        final sentModels = backend.poolRpcCalls
            .where((c) => c.method == 'SendUserCascadeMessage')
            .map(
              (c) =>
                  ((c.body['cascadeConfig'] as Map)['plannerConfig']
                      as Map)['requestedModel']['model'],
            )
            .toList();
        expect(sentModels, isNotEmpty);
        expect(sentModels.every((m) => m == 'MODEL_ALPHA'), isTrue);
      },
    );

    test(
      'Item 6: out-of-order GetUserStatus responses never restore a removed remoteCascadeModelConfigOverride',
      () async {
        for (final reverseOrder in [true, false]) {
          final r1 = Completer<Map<String, dynamic>>();
          final r2 = Completer<Map<String, dynamic>>();
          var captureStatus = false;
          var statusCall = 0;

          final backend = FakeNativeBackend(
            nativeLoaded: false,
            serverState: 'running',
            initialSettings: const ClientSettings(
              accounts: [
                AccountProfile(
                  id: 'p1',
                  appDataDir: 'p1',
                  email: 'u@example.com',
                  userName: 'U',
                ),
              ],
              activeAccountId: 'p1',
            ),
          );
          final ctrl = _Round2Controller(
            backend: backend,
            noOpRefreshTerminals: true,
            rpcHandler: (method, body) async {
              if (method == 'GetAuthStatus') {
                return {'authStatus': {'hasValidAuth': true}};
              }
              if (method == 'GetUserStatus') {
                if (!captureStatus) {
                  return {'userStatus': {'email': 'u@example.com'}};
                }
                statusCall++;
                return statusCall == 1 ? r1.future : r2.future;
              }
              return const {};
            },
          );
          addTearDown(ctrl.dispose);
          await ctrl.initialize();
          await Future<void>.delayed(Duration.zero);
          captureStatus = true;

          final f1 = ctrl.refreshAuthAndProfile();
          await Future<void>.delayed(Duration.zero);
          final f2 = ctrl.refreshAuthAndProfile();
          await Future<void>.delayed(Duration.zero);
          expect(statusCall, 2);

          final withOverride = {
            'userStatus': {
              'email': 'u@example.com',
              'remoteCascadeModelConfigOverride': {
                'clientModelConfigs': [
                  {
                    'label': 'Cloud Stale',
                    'modelOrAlias': {'model': 'MODEL_CLOUD_STALE'},
                  },
                ],
              },
            },
          };
          final withoutOverride = {
            'userStatus': {'email': 'u@example.com'},
          };

          if (reverseOrder) {
            r2.complete(withoutOverride);
            await f2;
            expect(ctrl.remoteModelList, isEmpty);
            r1.complete(withOverride);
            await f1;
          } else {
            r1.complete(withOverride);
            await f1;
            r2.complete(withoutOverride);
            await f2;
          }
          expect(
            ctrl.remoteModelList,
            isEmpty,
            reason: 'reverseOrder=$reverseOrder must end with cleared remoteModels',
          );
        }
      },
    );

    testWidgets(
      'Item 7: corrupted ui_preferences.json blocks saveCustomModel with error, keeps dialog open, preserves original file, and supports recovery reset with backup',
      (tester) async {
        final tmp = Directory.systemTemp.createTempSync('agy_corrupt_prefs_');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        final prefsFile = File(p.join(tmp.path, 'ui_preferences.json'))
          ..writeAsStringSync('{corrupted json');

        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'stopped',
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _Round2Controller(
          backend: backend,
          noOpRefreshTerminals: true,
        );
        addTearDown(ctrl.dispose);

        ctrl.loadPrefs(tmp.path);
        expect(ctrl.uiPreferencesReadFailed, isTrue);
        expect(
          ctrl.saveCustomModel(
            const CustomModelConfig(label: 'Ghost', modelName: 'ghost-ft'),
          ),
          isFalse,
        );
        expect(ctrl.customModels, isEmpty);
        expect(prefsFile.readAsStringSync(), '{corrupted json');

        await tester.pumpWidget(
          _wrap(
            ListenableBuilder(
              listenable: ctrl.settingsChanges,
              builder: (context, _) => buildModelsPage(context, ctrl),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('ui_prefs_corrupted_banner')),
          findsOneWidget,
        );

        // Open Add custom model dialog, fill valid fields, tap Save -> dialog stays open with error!
        await tester.tap(find.byKey(const ValueKey('add_custom_model_button')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('custom_model_label_field')),
          'New Custom',
        );
        await tester.enterText(
          find.byKey(const ValueKey('custom_model_name_field')),
          'new-custom-ft',
        );
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(find.byType(AlertDialog), findsOneWidget);
        expect(ctrl.customModels, isEmpty);
        expect(prefsFile.readAsStringSync(), '{corrupted json');

        // Close dialog, tap Reset preferences -> creates .bak copy and re-enables saving!
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        await tester.runAsync(() => ctrl.resetCorruptedUiPreferences());
        await tester.pumpAndSettle();

        expect(ctrl.uiPreferencesReadFailed, isFalse);
        final backupFile = File('${prefsFile.path}.bak');
        expect(backupFile.existsSync(), isTrue);
        expect(backupFile.readAsStringSync(), '{corrupted json');
        final saved = await tester.runAsync(() async {
          final ok = ctrl.saveCustomModel(
            const CustomModelConfig(label: 'Restored', modelName: 'restored-ft'),
          );
          await ctrl.flushUiPrefs();
          return ok;
        });
        expect(saved, isTrue);
        expect(ctrl.customModels.map((c) => c.label), ['Restored']);
      },
    );

    testWidgets(
      'Item 8: Clear + real mocked ListTerminals + tab switch preserves live PTY modes (?1h and ?2004h)',
      (tester) async {
        final sent = <({String tid, String input})>[];
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _Round2Controller(
          backend: backend,
          noOpRefreshTerminals: false,
          rpcHandler: (method, body) async {
            if (method == 'ListTerminals') {
              return {
                'terminals': [
                  {'terminalId': 't1', 'title': 'vim'},
                  {'terminalId': 't2', 'title': 'shell'},
                ],
              };
            }
            if (method == 'SendTerminalInput') {
              final raw = base64Decode(body['input'] as String);
              sent.add((
                tid: body['terminalId'] as String,
                input: utf8.decode(raw),
              ));
              return {'ackedOffset': (body['inputOffset'] as int) + raw.length};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await tester.runAsync(ctrl.initialize);

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.getData') {
                return {'text': 'row1\nrow2'};
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        // Populate terminals via REAL ListTerminals RPC.
        await ctrl.refreshTerminals();
        ctrl.selectTerminal('t1');
        ctrl.pushTerminalOutput('t1', '\x1b[?1h\x1b[?2004hhello');
        ctrl.pushTerminalOutput('t2', 'plain');

        await tester.pumpWidget(
          _wrap(
            InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.terminal,
              onTabChanged: (_) {},
              onClose: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Clear t1, then run REAL ListTerminals reconcile AND switch tabs t1 -> t2 -> t1.
        ctrl.clearTerminalOutput('t1');
        await ctrl.refreshTerminals();
        ctrl.selectTerminal('t2');
        await tester.pumpAndSettle();
        ctrl.selectTerminal('t1');
        await tester.pumpAndSettle();

        await tester.tap(find.byType(AnsiTerminalView));
        await tester.pump();
        sent.clear();

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        expect(sent.last.input, '\x1bOA');

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(sent.last.input, '\x1b[200~row1\rrow2\x1b[201~');
      },
    );
  });
}
