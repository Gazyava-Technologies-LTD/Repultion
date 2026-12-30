import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

String _findDartExecutable() {
  final exe = File(Platform.resolvedExecutable);
  final name = Platform.isWindows ? 'dart.exe' : 'dart';
  var dir = exe.parent;
  for (var i = 0; i < 8; i++) {
    final candidate = File(p.join(dir.path, 'dart-sdk', 'bin', name));
    if (candidate.existsSync()) return candidate.path;
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  return name;
}

class _Round3Controller extends HermeticTestController {
  _Round3Controller({
    required super.backend,
    super.managedBackendsDir,
    this.rpcHandler,
  });

  Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )?
  rpcHandler;
  final List<({String method, Map<String, dynamic> body})> calls = [];
  String? activeBinaryOverride;

  @override
  String? get activeBackendBinaryPath =>
      activeBinaryOverride ?? super.activeBackendBinaryPath;

  void setLocalBackends(
    String currentVersion,
    List<InstalledBackendVersion> installed,
  ) => backendUpdates.applyLocalBackends(currentVersion, installed);

  void setServerModels(List<ModelOption> models) {
    accountController.models = models;
    notifyListeners();
  }

  void setActiveChatId(String? cascadeId) {
    conversationState.activeCascadeId = cascadeId;
    notifyListeners();
  }

  void setSplitChatId(String? cascadeId) {
    conversationState.splitCascadeId = cascadeId;
    notifyListeners();
  }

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

  void loadPrefs(String dir) =>
      settingsController.loadUiPreferences(dir, homeDir: dir);

  Future<void> flushUiPrefs() => settingsController.flushUiPreferences();

  set debugWriteUiPrefs(
    Future<void> Function(
      String,
      double?,
      int,
      List<Map<String, dynamic>>,
      String?,
    )?
    fn,
  ) => settingsController.debugWriteUiPreferences = fn;

  set debugBackupUiPrefs(void Function(File source, String backupPath)? fn) =>
      settingsController.debugBackupUiPreferences = fn;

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
  Future<void> refreshTerminals() async {}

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

class _ShutdownObservingBackend extends FakeNativeBackend {
  _ShutdownObservingBackend({
    required this.onShutdown,
    super.initialSettings,
  }) : super(nativeLoaded: false, serverState: 'running');

  final void Function() onShutdown;
  int poolStartCalls = 0;

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    poolStartCalls++;
    return const ServerStatus(state: 'running', port: 9901, pid: 7771);
  }

  @override
  void shutdown() {
    onShutdown();
    super.shutdown();
  }
}

class _PreflightQuotaClusterBackend extends FakeNativeBackend {
  _PreflightQuotaClusterBackend({
    required ClientSettings settings,
    required this.geminiRemaining,
    required this.claudeRemaining,
  }) : super(
         nativeLoaded: false,
         serverState: 'running',
         initialSettings: settings,
       );

  final double geminiRemaining;
  final double claudeRemaining;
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
    final running = const ServerStatus(state: 'running', port: 9201, pid: 6001);
    workers[profileId] = running;
    enqueueEvent(
      CoreEvent(
        type: 'poolWorkerStatus',
        raw: {
          'type': 'poolWorkerStatus',
          'profileId': profileId,
          'status': {'state': 'running', 'port': 9201, 'pid': 6001},
        },
      ),
    );
    return running;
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
      _reply(requestId, {'authStatus': {'hasValidAuth': true}});
      return;
    }
    if (method == 'RetrieveUserQuotaSummary') {
      _reply(requestId, {
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'window': '5h',
                'label': '5h limit',
                'remainingFraction': geminiRemaining,
              },
            ],
          },
          {
            'displayName': 'Claude Models',
            'buckets': [
              {
                'window': '5h',
                'label': '5h limit',
                'remainingFraction': claudeRemaining,
              },
            ],
          },
        ],
      });
      return;
    }
    if (method == 'StartCascade') {
      _reply(requestId, {
        'cascadeId': 'cid-$profileId',
        'trajectoryId': 'tid-$profileId',
      });
      return;
    }
    if (method == 'SendUserCascadeMessage') {
      _reply(requestId, const {});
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
                        'plannerResponse': {'response': 'Completed'},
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
    _reply(requestId, const {});
  }

  void _reply(String requestId, Map<String, dynamic> data) {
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

Widget _wrap(Widget child, {double width = 520, double height = 640}) =>
    MaterialApp(
      theme: buildAgyTheme(
        seedColor: const Color(0xFF1A73E8),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: SizedBox(width: width, height: height, child: child),
      ),
    );

/// Persistent child Dart OS process that holds/probes OS file locks on
/// demand via line-based stdin/stdout commands (`HOLD <mode> <path>`,
/// `PROBE <mode> <path>`, `RELEASE <path>`, `QUIT`), avoiding repeated cold
/// Dart VM startups on loaded CI runners while still exercising real cross-OS-
/// process file locking.
class _OsLockPeer {
  _OsLockPeer._(this._proc, this._lines, this._stderrBuf);

  final Process _proc;
  final StreamIterator<String> _lines;
  final StringBuffer _stderrBuf;
  bool _closed = false;

  static Future<_OsLockPeer> start(Directory tmpDir) async {
    final script = File(p.join(tmpDir.path, 'os_lock_peer.dart'))
      ..writeAsStringSync('''
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  final held = <String, RandomAccessFile>{};
  void releasePath(String path) {
    final raf = held.remove(path);
    if (raf == null) return;
    try {
      raf.unlockSync();
    } catch (_) {}
    try {
      raf.closeSync();
    } catch (_) {}
  }

  await for (final raw in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final parts = line.split('\t');
    final cmd = parts[0];
    if (cmd == 'QUIT') {
      for (final key in held.keys.toList()) {
        releasePath(key);
      }
      stdout.writeln('BYE');
      await stdout.flush();
      break;
    }
    if (cmd == 'RELEASE' && parts.length >= 2) {
      releasePath(parts[1]);
      stdout.writeln('RELEASED');
      await stdout.flush();
      continue;
    }
    if ((cmd == 'HOLD' || cmd == 'PROBE') && parts.length >= 3) {
      final mode = parts[1] == 'exclusive' ? FileLock.exclusive : FileLock.shared;
      final path = parts[2];
      final file = File(path);
      file.parent.createSync(recursive: true);
      RandomAccessFile? raf;
      try {
        raf = file.openSync(mode: FileMode.append);
        raf.lockSync(mode);
      } on FileSystemException {
        try {
          raf?.closeSync();
        } catch (_) {}
        stdout.writeln('BUSY');
        await stdout.flush();
        continue;
      }
      if (cmd == 'PROBE') {
        try {
          raf.unlockSync();
        } catch (_) {}
        try {
          raf.closeSync();
        } catch (_) {}
      } else {
        releasePath(path);
        held[path] = raf;
      }
      stdout.writeln('LOCKED');
      await stdout.flush();
      continue;
    }
    stdout.writeln('ERR');
    await stdout.flush();
  }
}
''');
    final proc = await Process.start(_findDartExecutable(), [script.path]);
    final stderrBuf = StringBuffer();
    proc.stderr.transform(utf8.decoder).listen(stderrBuf.write);
    final lines = StreamIterator<String>(
      proc.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    return _OsLockPeer._(proc, lines, stderrBuf);
  }

  Future<String> _send(String command) async {
    _proc.stdin.writeln(command);
    await _proc.stdin.flush();
    final hasNext = await _lines.moveNext().timeout(
      const Duration(seconds: 20),
      onTimeout: () => throw TimeoutException(
        'OS lock peer timed out on "$command" (stderr: $_stderrBuf)',
      ),
    );
    if (!hasNext) {
      throw StateError('OS lock peer closed unexpectedly (stderr: $_stderrBuf)');
    }
    return _lines.current.trim();
  }

  Future<String> hold(String lockFilePath, String mode) =>
      _send('HOLD\t$mode\t$lockFilePath');

  Future<String> probe(String lockFilePath, String mode) =>
      _send('PROBE\t$mode\t$lockFilePath');

  Future<void> release(String lockFilePath) async {
    if (_closed) return;
    await _send('RELEASE\t$lockFilePath');
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      _proc.stdin.writeln('QUIT');
      await _proc.stdin.flush();
      await _proc.stdin.close();
    } catch (_) {}
    await _proc.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        _proc.kill();
        return -1;
      },
    );
    await _lines.cancel();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PR #23 round-3 review fixes', () {
    testWidgets(
      '1. SplitChatPane preserves split draft text when sending with an invalid custom model',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _Round3Controller(backend: backend);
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
              label: 'Broken Split Custom',
              modelName: 'broken-split-ft',
              baseModelId: 'MODEL_MISSING',
            ),
          );
          await ctrl.flushUiPrefs();
        });
        final broken = ctrl.activeModels.firstWhere(
          (m) => m.id == 'custom:Broken Split Custom',
        );
        ctrl.setSplitChatId('split-conv-1');
        ctrl.selectSplitModel(broken);

        await tester.pumpWidget(
          _wrap(
            SplitChatPane(
              controller: ctrl,
              onOpenFile: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        final fieldFinder = find.byType(TextField);
        expect(fieldFinder, findsOneWidget);
        await tester.enterText(fieldFinder, 'Keep my split draft');
        await tester.pumpAndSettle();

        expect(ctrl.getDraftText('split-conv-1', split: true), 'Keep my split draft');

        ctrl.calls.clear();
        await tester.tap(find.byIcon(Symbols.arrow_forward_rounded));
        await tester.pumpAndSettle();

        expect(
          ctrl.calls.where((c) => c.method == 'SendUserCascadeMessage'),
          isEmpty,
        );
        expect(ctrl.lastError, contains('Broken Split Custom'));
        expect(
          ctrl.getDraftText('split-conv-1', split: true),
          'Keep my split draft',
        );
        final textField = tester.widget<TextField>(fieldFinder);
        expect(textField.controller?.text, 'Keep my split draft');
      },
    );

    test(
      '2a. Real 2-OS-process backend lock coordination: shared lease, POSIX single-FD refcount, and exclusive lock blocking start/worker/install',
      timeout: const Timeout(Duration(seconds: 90)),
      () async {
        final tmp = Directory.systemTemp.createTempSync('agy_os_locks_');
        addTearDown(() {
          if (tmp.existsSync()) {
            try {
              tmp.deleteSync(recursive: true);
            } catch (_) {}
          }
        });
        final managedRoot = Directory(p.join(tmp.path, 'backends'))
          ..createSync(recursive: true);
        final bin240 = File(managedBackendBinaryPath(managedRoot, '2.40.0')!)
          ..createSync(recursive: true)
          ..writeAsStringSync('bin-240');
        final bin242 = File(managedBackendBinaryPath(managedRoot, '2.42.0')!)
          ..createSync(recursive: true)
          ..writeAsStringSync('bin-242');

        final peer = await _OsLockPeer.start(tmp);
        addTearDown(peer.close);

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

        final lock240Path = p.join(managedRoot.path, '.leases', '2.40.0.lock');
        final lock242Path = p.join(managedRoot.path, '.leases', '2.42.0.lock');

        // Case 1: Child OS process holds a shared lease on 2.40.0 -> parent cannot delete 2.40.0.
        expect(await peer.hold(lock240Path, 'shared'), 'LOCKED');

        final backendA = _ShutdownObservingBackend(
          onShutdown: () {},
          initialSettings: ClientSettings(
            languageServerPath: bin242.path,
            accounts: const [
              AccountProfile(id: 'default', appDataDir: 'antigravity'),
              AccountProfile(
                id: 'acc-2',
                appDataDir: 'acc-2',
                email: 'acc2@example.com',
                isolated: true,
              ),
            ],
            activeAccountId: 'default',
          ),
        );
        final winA = _Round3Controller(
          backend: backendA,
          managedBackendsDir: managedRoot.path,
        );
        addTearDown(winA.dispose);
        await winA.initialize();
        winA.activeBinaryOverride = bin242.path;
        winA.setLocalBackends('2.42.0', installed);

        expect(winA.canDeleteBackendVersion(installed[1]), isFalse);
        expect(await winA.deleteManagedBackendVersion('2.40.0'), isFalse);
        expect(bin240.existsSync(), isTrue);

        await peer.release(lock240Path);
        expect(winA.canDeleteBackendVersion(installed[1]), isTrue);

        // Case 2 (POSIX single-FD refcount): winA and winB both lease 2.42.0.
        // Disposing winA must NOT drop the OS lock held for winB!
        final winB = _Round3Controller(
          backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
          managedBackendsDir: managedRoot.path,
        );
        addTearDown(winB.dispose);
        winB.activeBinaryOverride = bin242.path;
        winB.setLocalBackends('2.42.0', installed);

        winA.dispose();
        expect(
          await peer.probe(lock242Path, 'exclusive'),
          'BUSY',
          reason: 'Disposing winA must keep the OS shared lock intact for winB',
        );

        winB.dispose();
        expect(await peer.probe(lock242Path, 'exclusive'), 'LOCKED');

        // Case 3: Child OS process holds an EXCLUSIVE lock on 2.40.0 (deleting/updating)
        // -> parent startServer, startPoolWorker, and install must ALL fail cleanly without starting native processes!
        expect(await peer.hold(lock240Path, 'exclusive'), 'LOCKED');

        final backendC = _ShutdownObservingBackend(
          onShutdown: () {},
          initialSettings: ClientSettings(
            autoStartServer: false,
            languageServerPath: bin240.path,
            accounts: const [
              AccountProfile(id: 'default', appDataDir: 'antigravity'),
              AccountProfile(
                id: 'acc-2',
                appDataDir: 'acc-2',
                email: 'acc2@example.com',
                isolated: true,
              ),
            ],
            activeAccountId: 'default',
          ),
        );
        final winC = _Round3Controller(
          backend: backendC,
          managedBackendsDir: managedRoot.path,
        );
        addTearDown(winC.dispose);
        await winC.initialize();

        // startServer must refuse while child holds exclusive lock on 2.40.0.
        winC.startServer(binaryPath: bin240.path);
        expect(backendC.startServerCalls, 0);
        expect(winC.lastError, contains('2.40.0'));

        // startPoolWorker must refuse while child holds exclusive lock on 2.40.0.
        final workerStatus = winC.startPoolWorker('acc-2');
        expect(backendC.poolStartCalls, 0);
        expect(workerStatus.state, 'error');
        expect(workerStatus.lastError, contains('2.40.0'));

        // installAndSwitchBackendVersion for a non-installed version held exclusively by another process must refuse.
        final lock250Path = p.join(managedRoot.path, '.leases', '2.50.0.lock');
        expect(await peer.hold(lock250Path, 'exclusive'), 'LOCKED');

        await winC.installAndSwitchBackendVersion(
          const HubReleaseInfo(
            version: '2.50.0',
            executionId: 'exec-250',
            packageSha256: '0000',
          ),
        );
        expect(winC.lastError, contains('2.50.0'));
        expect(winC.lastError, contains('locked'));

        await peer.release(lock250Path);
        await peer.release(lock240Path);
      },
    );

    test(
      '2b. Backend version leases are released strictly AFTER native backend.shutdown() finishes',
      () async {
        final managedRoot = Directory.systemTemp.createTempSync(
          'agy_shutdown_order_',
        );
        addTearDown(() {
          if (managedRoot.existsSync()) {
            try {
              managedRoot.deleteSync(recursive: true);
            } catch (_) {}
          }
        });
        final bin242 = File(managedBackendBinaryPath(managedRoot, '2.42.0')!)
          ..createSync(recursive: true)
          ..writeAsStringSync('bin-242');

        bool? exclusiveBlockedDuringShutdown;
        final probeOwner = Object();
        final backend = _ShutdownObservingBackend(
          onShutdown: () {
            final acquired =
                BackendVersionLockCoordinator.tryAcquireExclusiveLock(
                  managedRoot,
                  '2.42.0',
                  probeOwner,
                );
            exclusiveBlockedDuringShutdown = !acquired;
            if (acquired) {
              BackendVersionLockCoordinator.releaseExclusiveLock(
                managedRoot,
                '2.42.0',
                probeOwner,
              );
            }
          },
          initialSettings: ClientSettings(languageServerPath: bin242.path),
        );

        final ctrl = _Round3Controller(
          backend: backend,
          managedBackendsDir: managedRoot.path,
        );
        await ctrl.initialize();
        ctrl.activeBinaryOverride = bin242.path;
        ctrl.setLocalBackends('2.42.0', [
          InstalledBackendVersion(
            version: '2.42.0',
            binaryPath: bin242.path,
            source: 'managed',
          ),
        ]);

        ctrl.dispose();
        expect(
          exclusiveBlockedDuringShutdown,
          isTrue,
          reason: 'Lease must still be held while _backend.shutdown() runs',
        );

        // After dispose() completes, the lease MUST be released.
        final acquiredAfter =
            BackendVersionLockCoordinator.tryAcquireExclusiveLock(
              managedRoot,
              '2.42.0',
              probeOwner,
            );
        expect(acquiredAfter, isTrue);
        BackendVersionLockCoordinator.releaseExclusiveLock(
          managedRoot,
          '2.42.0',
          probeOwner,
        );
      },
    );

    test(
      '3. Editing a failed Best of N queued message sends updated text in BOTH request and every entry of requests',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final failFirst = Completer<void>();
        var attempts = 0;

        final ctrl = _Round3Controller(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'StartBattleMode') {
              attempts++;
              if (attempts == 1) {
                await failFirst.future;
                throw StateError('transient battle error');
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
        ctrl.setActiveChatId('conv-bon-edit');
        ctrl.setBestOfNModelsFor('conv-bon-edit', const [m1, m2]);

        final sendFuture = ctrl.sendMessage('Original prompt A');
        await Future<void>.delayed(Duration.zero);
        // Typing a new draft forces failed Best of N message into the queue.
        ctrl.setDraftText('conv-bon-edit', 'draft in progress');
        failFirst.complete();
        await sendFuture;

        expect(ctrl.queuedMessages, hasLength(1));
        final msg = ctrl.queuedMessages.single;
        expect(msg.isBattleMode, isTrue);
        expect(msg.text, 'Original prompt A');

        // Edit queued message A -> B and let queue dispatch retry.
        ctrl.calls.clear();
        expect(ctrl.beginQueuedMessageEdit(msg), isTrue);
        ctrl.finishQueuedMessageEdit(msg, 'Edited prompt B');
        await pumpUntil(() => attempts == 2);
        await Future<void>.delayed(Duration.zero);

        expect(
          ctrl.calls.where((c) => c.method == 'SendUserCascadeMessage'),
          isEmpty,
        );
        final battleCalls = ctrl.calls
            .where((c) => c.method == 'StartBattleMode')
            .toList();
        expect(battleCalls, hasLength(1));
        final payload = battleCalls.single.body;
        expect(payload['numForks'], 2);

        final primaryReq = payload['request'] as Map<String, dynamic>;
        final primaryItems = primaryReq['items'] as List<dynamic>;
        expect(
          (primaryItems.single as Map)['text'],
          'Edited prompt B',
        );

        final forkRequests = (payload['requests'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        expect(forkRequests, hasLength(2));
        for (final req in forkRequests) {
          final items = req['items'] as List<dynamic>;
          expect((items.single as Map)['text'], 'Edited prompt B');
        }
        final forkModels = forkRequests
            .map(
              (r) =>
                  ((r['cascadeConfig'] as Map)['plannerConfig']
                      as Map)['requestedModel']['model'],
            )
            .toList();
        expect(forkModels, ['MODEL_A', 'MODEL_B']);
      },
    );

    test(
      '4. Cluster preflight checks the user-selected model quota rather than the recommended model when per-node override is absent',
      () async {
        const recGemini = ModelOption(
          id: 'MODEL_GEMINI_REC',
          label: 'Gemini 4 Neon',
          modelEnum: 'MODEL_GEMINI_REC',
          isRecommended: true,
        );
        const selClaude = ModelOption(
          id: 'MODEL_CLAUDE_SEL',
          label: 'Claude Opus',
          modelEnum: 'MODEL_CLAUDE_SEL',
          isRecommended: false,
        );

        // Part A: Recommended Gemini is 0% (exhausted), selected Claude is 90% -> preflight MUST pass and run on Claude!
        final backendPass = _PreflightQuotaClusterBackend(
          settings: const ClientSettings(
            selectedModel: 'MODEL_CLAUDE_SEL',
            accounts: [
              AccountProfile(
                id: 'default',
                appDataDir: 'antigravity',
                email: 'a@example.com',
              ),
              AccountProfile(
                id: 'acc-2',
                appDataDir: 'acc-2',
                email: 'b@example.com',
                isolated: true,
              ),
            ],
            activeAccountId: 'default',
          ),
          geminiRemaining: 0.0,
          claudeRemaining: 0.90,
        );
        final ctrlPass = _Round3Controller(backend: backendPass);
        addTearDown(ctrlPass.dispose);
        await ctrlPass.initialize();
        ctrlPass.setServerModels(const [recGemini, selClaude]);
        ctrlPass.selectModel(selClaude);

        final orchPass = AccountHarnessOrchestrator(ctrlPass);
        addTearDown(orchPass.dispose);
        orchPass.setMode(HarnessMode.broadcast);
        orchPass.setIncludeWorkspaceContext(false);
        orchPass.toggleProfileSelected('default');

        await orchPass.startRun('Check quota routing');
        expect(orchPass.outcome, HarnessRunOutcome.success);
        final sentModels = backendPass.poolRpcCalls
            .where((c) => c.method == 'SendUserCascadeMessage')
            .map(
              (c) =>
                  ((c.body['cascadeConfig'] as Map)['plannerConfig']
                      as Map)['requestedModel']['model'],
            )
            .toList();
        expect(sentModels, ['MODEL_CLAUDE_SEL']);

        // Part B: Inverted — Recommended Gemini is 90%, selected Claude is 0% -> preflight MUST reject for exhausted quota!
        final backendReject = _PreflightQuotaClusterBackend(
          settings: const ClientSettings(
            selectedModel: 'MODEL_CLAUDE_SEL',
            accounts: [
              AccountProfile(
                id: 'default',
                appDataDir: 'antigravity',
                email: 'a@example.com',
              ),
              AccountProfile(
                id: 'acc-2',
                appDataDir: 'acc-2',
                email: 'b@example.com',
                isolated: true,
              ),
            ],
            activeAccountId: 'default',
          ),
          geminiRemaining: 0.90,
          claudeRemaining: 0.0,
        );
        final ctrlReject = _Round3Controller(backend: backendReject);
        addTearDown(ctrlReject.dispose);
        await ctrlReject.initialize();
        ctrlReject.setServerModels(const [recGemini, selClaude]);
        ctrlReject.selectModel(selClaude);

        final orchReject = AccountHarnessOrchestrator(ctrlReject);
        addTearDown(orchReject.dispose);
        orchReject.setMode(HarnessMode.broadcast);
        orchReject.setIncludeWorkspaceContext(false);
        orchReject.toggleProfileSelected('default');

        await orchReject.startRun('Should fail preflight');
        expect(orchReject.outcome, HarnessRunOutcome.failed);
        expect(
          orchReject.preflightNotes.join('\n'),
          contains('Quota exhausted'),
        );
        expect(
          backendReject.poolRpcCalls.where(
            (c) => c.method == 'SendUserCascadeMessage',
          ),
          isEmpty,
        );
      },
    );

    test(
      '5. resetCorruptedUiPreferences preserves existing backups with unique names and fails closed on copy or write failure',
      () async {
        final tmp = Directory.systemTemp.createTempSync('agy_prefs_recovery_');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        final prefsFile = File(p.join(tmp.path, 'ui_preferences.json'))
          ..writeAsStringSync('{corrupted payload');
        final existingBak = File('${prefsFile.path}.bak')
          ..writeAsStringSync('previous backup content');

        final ctrl = _Round3Controller(
          backend: FakeNativeBackend(
            nativeLoaded: false,
            serverState: 'stopped',
            initialSettings: const ClientSettings(autoStartServer: false),
          ),
        );
        addTearDown(ctrl.dispose);
        ctrl.loadPrefs(tmp.path);
        expect(ctrl.uiPreferencesReadFailed, isTrue);

        // Case A: backup copy throws -> returns false, flag stays true, original untouched.
        ctrl.debugBackupUiPrefs = (_, _) =>
            throw const FileSystemException('disk full during backup');
        expect(await ctrl.resetCorruptedUiPreferences(), isFalse);
        expect(ctrl.uiPreferencesReadFailed, isTrue);
        expect(prefsFile.readAsStringSync(), '{corrupted payload');
        expect(existingBak.readAsStringSync(), 'previous backup content');
        ctrl.debugBackupUiPrefs = null;

        // Case B: atomic write throws -> returns false, flag stays true, unique backup created, original untouched.
        ctrl.debugWriteUiPrefs = (_, _, _, _, _) async =>
            throw const FileSystemException('read-only filesystem');
        expect(await ctrl.resetCorruptedUiPreferences(), isFalse);
        expect(ctrl.uiPreferencesReadFailed, isTrue);
        expect(prefsFile.readAsStringSync(), '{corrupted payload');
        expect(existingBak.readAsStringSync(), 'previous backup content');
        final uniqueBaksAfterWriteFail = tmp
            .listSync()
            .whereType<File>()
            .where((f) => p.basename(f.path).startsWith('ui_preferences.json.bak.'))
            .toList();
        expect(uniqueBaksAfterWriteFail, hasLength(1));
        expect(uniqueBaksAfterWriteFail.single.readAsStringSync(), '{corrupted payload');
        ctrl.debugWriteUiPrefs = null;

        // Case C: normal reset with existing .bak AND timestamped .bak -> creates another unique backup,
        // writes clean prefs, clears flag, preserves older .bak!
        expect(await ctrl.resetCorruptedUiPreferences(), isTrue);
        expect(ctrl.uiPreferencesReadFailed, isFalse);
        expect(existingBak.readAsStringSync(), 'previous backup content');
        final allUniqueBaks = tmp
            .listSync()
            .whereType<File>()
            .where((f) => p.basename(f.path).startsWith('ui_preferences.json.bak.'))
            .toList();
        expect(allUniqueBaks.length, greaterThanOrEqualTo(2));
        expect(jsonDecode(prefsFile.readAsStringSync()), isA<Map<String, dynamic>>());
      },
    );

    test(
      '6. Switching primary backend version, managedBackendsDir, or requesting async Stop keeps OS leases held until full native shutdown/dispose',
      timeout: const Timeout(Duration(seconds: 90)),
      () async {
        final tmp = Directory.systemTemp.createTempSync('agy_worker_root_leases_');
        addTearDown(() {
          if (tmp.existsSync()) {
            try {
              tmp.deleteSync(recursive: true);
            } catch (_) {}
          }
        });
        final rootA = Directory(p.join(tmp.path, 'backends_a'))
          ..createSync(recursive: true);
        final rootB = Directory(p.join(tmp.path, 'backends_b'))
          ..createSync(recursive: true);
        final bin240 = File(managedBackendBinaryPath(rootA, '2.40.0')!)
          ..createSync(recursive: true)
          ..writeAsStringSync('bin-240');
        final bin242 = File(managedBackendBinaryPath(rootA, '2.42.0')!)
          ..createSync(recursive: true)
          ..writeAsStringSync('bin-242');

        final peer = await _OsLockPeer.start(tmp);
        addTearDown(peer.close);

        final installedA = [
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

        var shutdownCalled = false;
        final backend = _ShutdownObservingBackend(
          onShutdown: () => shutdownCalled = true,
          initialSettings: ClientSettings(
            languageServerPath: bin240.path,
            managedBackendsDir: rootA.path,
            accounts: const [
              AccountProfile(id: 'default', appDataDir: 'antigravity'),
              AccountProfile(
                id: 'acc-2',
                appDataDir: 'acc-2',
                email: 'acc2@example.com',
                isolated: true,
              ),
            ],
            activeAccountId: 'default',
          ),
        );
        final ctrl = _Round3Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        ctrl.activeBinaryOverride = bin240.path;
        ctrl.setLocalBackends('2.40.0', installedA);

        // Start pool worker acc-2 while configured binary is rootA/2.40.0.
        final workerStatus = ctrl.startPoolWorker('acc-2');
        expect(workerStatus.isRunning, isTrue);

        // Switch primary to rootA/2.42.0 and refresh local backends while worker acc-2 still runs 2.40.0.
        ctrl.updateClientSettings(
          ctrl.settings.copyWith(languageServerPath: bin242.path),
        );
        ctrl.activeBinaryOverride = bin242.path;
        ctrl.setLocalBackends('2.42.0', installedA);

        expect(
          ctrl.canDeleteBackendVersion(installedA[1]),
          isFalse,
          reason: '2.40.0 was launched in this session and may still be running',
        );

        final lockA240 = p.join(rootA.path, '.leases', '2.40.0.lock');
        final lockA242 = p.join(rootA.path, '.leases', '2.42.0.lock');
        expect(
          await peer.probe(lockA240, 'exclusive'),
          'BUSY',
          reason: 'External OS process must NOT acquire exclusive lock on 2.40.0 while worker acc-2 runs',
        );

        // Switch managedBackendsDir from rootA -> rootB while processes under rootA are still live.
        ctrl.updateClientSettings(
          ctrl.settings.copyWith(managedBackendsDir: rootB.path),
        );
        ctrl.setLocalBackends('2.42.0', const []);

        expect(
          await peer.probe(lockA240, 'exclusive'),
          'BUSY',
          reason: 'Switching managedBackendsDir must NOT drop lease for launched worker under old rootA',
        );
        expect(
          await peer.probe(lockA242, 'exclusive'),
          'BUSY',
          reason: 'Switching managedBackendsDir must NOT drop lease for launched primary under old rootA',
        );

        // Requesting async stop on worker AND primary returns `stopped` before native terminate()
        // joins the OS processes -> leases MUST remain BUSY until full native shutdown completes!
        ctrl.stopPoolWorker('acc-2');
        ctrl.stopServer();
        expect(shutdownCalled, isFalse);
        expect(
          await peer.probe(lockA240, 'exclusive'),
          'BUSY',
          reason: 'Async poolStopWorker must NOT prematurely release 2.40.0 lease before full shutdown',
        );
        expect(
          await peer.probe(lockA242, 'exclusive'),
          'BUSY',
          reason: 'Async stopServer must NOT prematurely release 2.42.0 lease before full shutdown',
        );

        // Only after dispose() synchronously runs native shutdown() are BOTH leases released!
        ctrl.dispose();
        expect(shutdownCalled, isTrue);
        expect(await peer.probe(lockA240, 'exclusive'), 'LOCKED');
        expect(await peer.probe(lockA242, 'exclusive'), 'LOCKED');
      },
    );

    test(
      '7. Windows shared <-> exclusive transition is sealed by gate.lock and never leaves a phantom lease on forced external conflict',
      timeout: const Timeout(Duration(seconds: 90)),
      () async {
        final tmp = Directory.systemTemp.createTempSync('agy_win_gate_');
        addTearDown(() {
          BackendVersionLockCoordinator.debugOnLockTransitionGap = null;
          if (tmp.existsSync()) {
            try {
              tmp.deleteSync(recursive: true);
            } catch (_) {}
          }
        });
        final managedRoot = Directory(p.join(tmp.path, 'backends'))
          ..createSync(recursive: true);
        final dartExe = _findDartExecutable();

        final gateProbeScript = File(p.join(tmp.path, 'gate_probe.dart'))
          ..writeAsStringSync('''
import 'dart:io';

void main(List<String> args) {
  final file = File(args[0]);
  file.parent.createSync(recursive: true);
  final raf = file.openSync(mode: FileMode.append);
  try {
    raf.lockSync(FileLock.exclusive);
  } on FileSystemException {
    raf.closeSync();
    stdout.writeln('BUSY');
    exit(0);
  }
  raf.unlockSync();
  raf.closeSync();
  stdout.writeln('LOCKED');
}
''');

        final rogueSnatchScript = File(p.join(tmp.path, 'rogue_snatch.dart'))
          ..writeAsStringSync('''
import 'dart:io';

void main(List<String> args) {
  final lockFile = File(args[0]);
  final triggerFile = File(args[1]);
  final readyFile = File(args[2]);
  final releaseFile = File(args[3]);
  final startedFile = File(args[4]);
  startedFile.writeAsStringSync('STARTED');
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (!triggerFile.existsSync() && DateTime.now().isBefore(deadline)) {
    sleep(const Duration(milliseconds: 5));
  }
  lockFile.parent.createSync(recursive: true);
  final raf = lockFile.openSync(mode: FileMode.append);
  try {
    raf.lockSync(FileLock.exclusive);
  } on FileSystemException {
    raf.closeSync();
    readyFile.writeAsStringSync('BUSY');
    exit(0);
  }
  readyFile.writeAsStringSync('LOCKED');
  while (!releaseFile.existsSync() && DateTime.now().isBefore(deadline)) {
    sleep(const Duration(milliseconds: 10));
  }
  try {
    raf.unlockSync();
  } catch (_) {}
  try {
    raf.closeSync();
  } catch (_) {}
}
''');

        final owner = Object();
        final gatePath = p.join(managedRoot.path, '.leases', '2.40.0.gate.lock');
        final lockPath = p.join(managedRoot.path, '.leases', '2.40.0.lock');

        Future<
          ({
            Process proc,
            File trigger,
            File ready,
            File release,
            Future<void> Function() stop,
          })
        >
        startRogue(String tag) async {
          final trigger = File(p.join(tmp.path, 'trigger_$tag'));
          final ready = File(p.join(tmp.path, 'ready_$tag'));
          final release = File(p.join(tmp.path, 'release_$tag'));
          final started = File(p.join(tmp.path, 'started_$tag'));
          final proc = await Process.start(dartExe, [
            rogueSnatchScript.path,
            lockPath,
            trigger.path,
            ready.path,
            release.path,
            started.path,
          ]);
          await pumpUntil(() => started.existsSync());
          Future<void> stop() async {
            if (!trigger.existsSync()) trigger.writeAsStringSync('go');
            if (!release.existsSync()) release.writeAsStringSync('go');
            await proc.exitCode.timeout(
              const Duration(seconds: 5),
              onTimeout: () {
                proc.kill();
                return -1;
              },
            );
          }

          return (
            proc: proc,
            trigger: trigger,
            ready: ready,
            release: release,
            stop: stop,
          );
        }

        // Part A: Normal gated upgrade & downgrade — another OS process trying gate.lock
        // during the exact Windows unlock/lock transition gap MUST see BUSY!
        expect(
          BackendVersionLockCoordinator.tryAcquireSharedLease(
            managedRoot,
            '2.40.0',
            owner,
          ),
          isTrue,
        );
        final gateStatusesDuringGap = <String>[];
        BackendVersionLockCoordinator.debugOnLockTransitionGap = () {
          final res = Process.runSync(dartExe, [gateProbeScript.path, gatePath]);
          gateStatusesDuringGap.add(res.stdout.toString().trim());
        };
        expect(
          BackendVersionLockCoordinator.tryAcquireExclusiveLock(
            managedRoot,
            '2.40.0',
            owner,
            allowUpgradeFromOwnShared: true,
          ),
          isTrue,
        );
        BackendVersionLockCoordinator.releaseExclusiveLock(
          managedRoot,
          '2.40.0',
          owner,
        );
        BackendVersionLockCoordinator.debugOnLockTransitionGap = null;
        expect(
          BackendVersionLockCoordinator.hasInProcessSharedLease(
            managedRoot,
            '2.40.0',
            owner,
          ),
          isTrue,
        );
        expect(
          gateStatusesDuringGap,
          ['BUSY', 'BUSY'],
          reason: 'gate.lock must block external processes during BOTH upgrade and downgrade gaps',
        );

        // Part B: Forced rogue conflict during upgrade (external OS process bypasses gate.lock
        // and grabs 2.40.0.lock directly in the transition gap) -> coordinator MUST NOT retain
        // a phantom shared lease in memory!
        final rogue1 = await startRogue('upgrade');
        addTearDown(rogue1.stop);
        BackendVersionLockCoordinator.debugOnLockTransitionGap = () {
          rogue1.trigger.writeAsStringSync('go');
          final deadline = DateTime.now().add(const Duration(seconds: 10));
          while (!rogue1.ready.existsSync() &&
              DateTime.now().isBefore(deadline)) {
            sleep(const Duration(milliseconds: 5));
          }
        };
        final upgradeWithRogue =
            BackendVersionLockCoordinator.tryAcquireExclusiveLock(
              managedRoot,
              '2.40.0',
              owner,
              allowUpgradeFromOwnShared: true,
            );
        BackendVersionLockCoordinator.debugOnLockTransitionGap = null;
        expect(rogue1.ready.readAsStringSync().trim(), 'LOCKED');
        expect(upgradeWithRogue, isFalse);
        expect(
          BackendVersionLockCoordinator.hasInProcessSharedLease(
            managedRoot,
            '2.40.0',
            owner,
          ),
          isFalse,
          reason: 'Failed shared-lock restoration must drop in-memory lease instead of keeping a phantom lock',
        );
        await rogue1.stop();

        // Part C: Forced rogue conflict during downgrade -> coordinator MUST drop phantom lease too!
        expect(
          BackendVersionLockCoordinator.tryAcquireSharedLease(
            managedRoot,
            '2.40.0',
            owner,
          ),
          isTrue,
        );
        expect(
          BackendVersionLockCoordinator.tryAcquireExclusiveLock(
            managedRoot,
            '2.40.0',
            owner,
            allowUpgradeFromOwnShared: true,
          ),
          isTrue,
        );
        final rogue2 = await startRogue('downgrade');
        addTearDown(rogue2.stop);
        BackendVersionLockCoordinator.debugOnLockTransitionGap = () {
          rogue2.trigger.writeAsStringSync('go');
          final deadline = DateTime.now().add(const Duration(seconds: 10));
          while (!rogue2.ready.existsSync() &&
              DateTime.now().isBefore(deadline)) {
            sleep(const Duration(milliseconds: 5));
          }
        };
        BackendVersionLockCoordinator.releaseExclusiveLock(
          managedRoot,
          '2.40.0',
          owner,
        );
        BackendVersionLockCoordinator.debugOnLockTransitionGap = null;
        expect(rogue2.ready.readAsStringSync().trim(), 'LOCKED');
        expect(
          BackendVersionLockCoordinator.hasInProcessSharedLease(
            managedRoot,
            '2.40.0',
            owner,
          ),
          isFalse,
          reason: 'Failed downgrade to shared must clear in-memory lease immediately',
        );
        await rogue2.stop();
      },
      skip: !Platform.isWindows
          ? 'Windows-specific unlock/re-lock transition test'
          : false,
    );
  });
}
