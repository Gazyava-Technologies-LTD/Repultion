import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/controllers/settings.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/plugins/marketplace.dart';
import 'package:agy_client/core/services/android_sidecar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _R14Backend extends FakeNativeBackend {
  _R14Backend({
    super.serverState = 'running',
    super.initialSettings = const ClientSettings(autoStartServer: false),
  });

  @override
  ServerStatus getServerStatus() => ServerStatus(
    state: serverState,
    port: serverState == 'running' ? 7671 : 0,
    pid: serverState == 'running' ? 4242 : null,
  );
}

class _R14Controller extends HermeticTestController {
  _R14Controller({
    required _R14Backend backend,
    super.geminiConfigFile,
  }) : super(backend: backend);

  final Map<
    String,
    Future<Map<String, dynamic>> Function(Map<String, dynamic> body)
  >
  handlers = {};
  final List<(String method, Map<String, dynamic> body)> calls = [];

  void startNewDraftForTest() {
    conversationState.activeSelectionRevision++;
    conversationState.activeCascadeId = null;
    conversationState.localPermissionPreset = null;
  }

  void clearPluginSessionForTest() => pluginController.clearPluginSession();
  String? get activeCascadeIdForTest => conversationState.activeCascadeId;
  String? get localPermissionPresetForTest =>
      conversationState.localPermissionPreset;
  void loadUiPreferencesForTest(String? dataDir, {String? homeDir}) =>
      settingsController.loadUiPreferences(dataDir, homeDir: homeDir);
  void setInspectorWidthForTest(double? width) =>
      settingsController.setInspectorWidth(width);
  Future<void> flushUiPreferencesForTest() =>
      settingsController.flushUiPreferences();
  double? get inspectorWidthForTest => settingsController.inspectorWidth;
  set debugReadNativeBackendsForTest(NativeBackendsReader? reader) =>
      settingsController.debugReadNativeBackends = reader;
  Future<bool> saveClientSettingsForTest(ClientSettings next) =>
      settingsController.saveClientSettings(next);

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    calls.add((method, Map<String, dynamic>.from(body)));
    final handler = handlers[method];
    if (handler != null) return handler(body);
    return const {};
  }
}

class _MockProcess implements Process {
  _MockProcess({String stdoutText = '', int exitCode = 0})
    : _stdout = Stream.value(utf8.encode(stdoutText)),
      _stderr = const Stream.empty(),
      _exit = Future.value(exitCode);

  final Stream<List<int>> _stdout;
  final Stream<List<int>> _stderr;
  final Future<int> _exit;

  @override
  Future<int> get exitCode => _exit;

  @override
  Stream<List<int>> get stdout => _stdout;

  @override
  Stream<List<int>> get stderr => _stderr;

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  int get pid => 999;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}

class _MockHttpResponse extends Fake implements HttpClientResponse {
  _MockHttpResponse({
    required this.chunks,
    this.contentLength = -1,
  });

  final List<List<int>> chunks;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  final int contentLength;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.fromIterable(chunks).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}

class _MockHttpHeaders extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
}

class _MockHttpRequest extends Fake implements HttpClientRequest {
  _MockHttpRequest(this._response);

  final HttpClientResponse _response;

  @override
  final HttpHeaders headers = _MockHttpHeaders();

  @override
  Future<HttpClientResponse> close() async => _response;
}

class _MockHttpClient extends Fake implements HttpClient {
  _MockHttpClient(this._response, {required this.onFindProxySet});

  final HttpClientResponse _response;
  final void Function(String Function(Uri url)? handler) onFindProxySet;

  @override
  Duration? connectionTimeout;

  @override
  set findProxy(String Function(Uri url)? f) {
    onFindProxySet(f);
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _MockHttpRequest(_response);

  @override
  void close({bool force = false}) {}
}

void main() {
  test('R1-3-1: clearPluginSession clears customizations, triggers, token base, and slash commands', () async {
    final ctrl = _R14Controller(backend: _R14Backend());
    addTearDown(ctrl.dispose);
    ctrl.handlers.addAll({
      'GetCascadeModelConfigData': (_) async => {
        'clientModelConfigs': [
          {'model': 'MODEL_A', 'label': 'Model A', 'isRecommended': true},
        ],
      },
      'GetAllSkills': (_) async => {
        'skills': [
          {'name': 'skill-1', 'description': 'desc'},
        ],
      },
      'GetAllRules': (_) async => {
        'memories': [
          {'name': 'rule-1', 'content': 'body'},
        ],
      },
      'GetAllWorkflows': (_) async => {
        'workflows': [
          {'name': 'wf-1', 'description': 'desc'},
        ],
      },
      'GetTokenBase': (_) async => const {
        'customizationTokenBase': {'totalTokens': 123},
      },
      'ListTriggers': (_) async => {
        'triggers': [
          {'id': 't1'},
        ],
      },
      'GetSlashCommands': (_) async => {
        'commands': [
          {'name': '/hello', 'description': 'hi'},
        ],
      },
    });
    await ctrl.initialize();
    await ctrl.refreshModels();
    await ctrl.refreshCustomizations();
    await ctrl.refreshTriggersAndSidecars();
    await ctrl.refreshSlashCommands(force: true);

    expect(ctrl.skills, isNotEmpty);
    expect(ctrl.rules, isNotEmpty);
    expect(ctrl.workflows, isNotEmpty);
    expect(ctrl.triggers, isNotEmpty);
    expect(ctrl.customizationTokenBase.totalTokens, 123);
    expect(ctrl.slashCommands, isNotEmpty);

    ctrl.clearPluginSessionForTest();

    expect(ctrl.skills, isEmpty);
    expect(ctrl.rules, isEmpty);
    expect(ctrl.workflows, isEmpty);
    expect(ctrl.triggers, isEmpty);
    expect(ctrl.customizationTokenBase.totalTokens, 0);
    expect(ctrl.slashCommands, isEmpty);

    // Cleared _lastSlashConfigKey must allow reloading the same config.
    final beforeSlash = ctrl.calls
        .where((c) => c.$1 == 'GetSlashCommands')
        .length;
    await ctrl.refreshSlashCommands();
    expect(
      ctrl.calls.where((c) => c.$1 == 'GetSlashCommands').length,
      beforeSlash + 1,
    );
  });

  test('R1-3-3: stale refreshServerSettings does not overwrite fresh permission preset save', () async {
    final ctrl = _R14Controller(backend: _R14Backend());
    addTearDown(ctrl.dispose);
    Completer<Map<String, dynamic>>? holdNextPerms;
    var staleStarted = false;
    ctrl.handlers.addAll({
      'GetPermissionSettings': (_) {
        final held = holdNextPerms;
        if (held != null) {
          holdNextPerms = null;
          staleStarted = true;
          return held.future;
        }
        return Future.value(const {
          'globalPreset': 'AGENT_PERMISSION_PRESET_TURBO',
        });
      },
      'UpdatePermissionSettings': (_) async => const {},
    });
    await ctrl.initialize();

    final stalePerms = Completer<Map<String, dynamic>>();
    holdNextPerms = stalePerms;
    final refresh = ctrl.refreshServerSettings();
    await pumpUntil(() => staleStarted);
    await ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_TURBO',
      saveAsGlobal: true,
    );
    expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_TURBO');

    stalePerms.complete(const {
      'globalPreset': 'AGENT_PERMISSION_PRESET_MANUAL',
    });
    await refresh;
    expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_TURBO');
  });

  test('R1-3-3: draft rollback state does not leak across distinct drafts (null cascadeId)', () async {
    final ctrl = _R14Controller(backend: _R14Backend());
    addTearDown(ctrl.dispose);
    final updates = <Completer<Map<String, dynamic>>>[];
    ctrl.handlers.addAll({
      'GetPermissionSettings': (_) async => const {
        'globalPreset': 'AGENT_PERMISSION_PRESET_AUTO',
      },
      'UpdatePermissionSettings': (_) {
        final c = Completer<Map<String, dynamic>>();
        updates.add(c);
        return c.future;
      },
    });
    await ctrl.initialize();
    await ctrl.refreshServerSettings();

    // Draft 1: local REVIEW, then held global TURBO save.
    ctrl.startNewDraftForTest();
    await ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_REVIEW',
      saveAsGlobal: false,
    );
    final saveDraft1 = ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_TURBO',
      saveAsGlobal: true,
    );
    await pumpUntil(() => updates.length == 1);

    // Draft 2 (still cascadeId == null, incremented activeSelectionRevision).
    ctrl.startNewDraftForTest();
    expect(ctrl.activeCascadeIdForTest, isNull);
    final saveDraft2 = ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_MANUAL',
      saveAsGlobal: true,
    );
    await pumpUntil(() => updates.length == 2);

    updates[0].completeError(StateError('draft 1 failed'));
    await saveDraft1;
    updates[1].completeError(StateError('draft 2 failed'));
    await saveDraft2;

    // Draft 2 had no local override, so it must NOT inherit Draft 1's REVIEW.
    expect(ctrl.localPermissionPresetForTest, isNull);
    expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');

    // Also verify failing Draft 1 after switching to Draft 2 leaves Draft 2's local preset intact.
    ctrl.startNewDraftForTest();
    await ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_REVIEW',
      saveAsGlobal: false,
    );
    final saveDraft3 = ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_TURBO',
      saveAsGlobal: true,
    );
    await pumpUntil(() => updates.length == 3);
    ctrl.startNewDraftForTest();
    await ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_TURBO',
      saveAsGlobal: false,
    );
    updates[2].completeError(StateError('draft 3 failed'));
    await saveDraft3;
    expect(
      ctrl.localPermissionPresetForTest,
      'AGENT_PERMISSION_PRESET_TURBO',
    );
  });

  test('R1-3-4: userMessage formats compound timeout durations and empty errors', () {
    expect(
      userMessage(TimeoutException('Wait', const Duration(seconds: 90))),
      'Wait (1m 30s)',
    );
    expect(
      userMessage(TimeoutException('Wait', const Duration(seconds: 3661))),
      'Wait (1h 1m 1s)',
    );
    expect(
      userMessage(
        TimeoutException(
          'Wait',
          const Duration(minutes: 10, milliseconds: 500),
        ),
      ),
      'Wait (10m 500ms)',
    );
    expect(
      userMessage(
        TimeoutException(
          null,
          const Duration(seconds: 1, microseconds: 500),
        ),
      ),
      'Timed out (0:00:01.000500)',
    );
    expect(
      userMessage(TimeoutException('Zero', Duration.zero)),
      'Zero (0:00:00.000000)',
    );
    expect(userMessage(const RpcError('  ', code: 'unavailable')), 'RPC error (unavailable)');
    expect(userMessage(const RpcError('')), 'Request failed');
    expect(userMessage(StateError('   ')), 'Unexpected error');
  });

  test('R1-3-5: settings guards Gemini epoch, disposed backend refresh, and normalized UI prefs path', () async {
    final dir = Directory.systemTemp.createTempSync('agy-r14-settings-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final geminiFile = File(p.join(dir.path, 'config.json'))
      ..writeAsStringSync('{"userSettings":{"useAiCredits":false}}');

    final backend = _R14Backend();
    final ctrl = _R14Controller(
      backend: backend,
      geminiConfigFile: geminiFile,
    );
    await ctrl.initialize(dataDir: dir.path);

    // 1. Concurrent loadGeminiUserSettings started before write must not clobber saved state.
    final loadFuture = ctrl.loadGeminiUserSettings();
    final writeFuture = ctrl.updateGeminiUserSettings(
      const GeminiUserSettings(useAiCredits: true),
    );
    await Future.wait([loadFuture, writeFuture]);
    expect(ctrl.geminiUserSettings.useAiCredits, isTrue);

    // 2. Normalized vs unnormalized path pointing at same UI prefs file preserves in-flight write.
    final unnormalized = p.join(dir.path, 'nested', '..');
    Directory(p.join(dir.path, 'nested')).createSync();
    ctrl.loadUiPreferencesForTest(dir.path, homeDir: dir.path);
    ctrl.setInspectorWidthForTest(420);
    ctrl.loadUiPreferencesForTest(unnormalized, homeDir: dir.path);
    await ctrl.flushUiPreferencesForTest();
    expect(ctrl.inspectorWidthForTest, 420);

    // 3. Disposing while backend refresh is in flight must not throw or notify.
    final readCompleter = Completer<NativeBackends>();
    ctrl.debugReadNativeBackendsForTest = (_, _, _, _) => readCompleter.future;
    ctrl.debugPersistClientSettings = (_, next) async => next;
    final saveFuture = ctrl.saveClientSettingsForTest(
      ctrl.settings.copyWith(languageServerPath: '/custom/ls'),
    );
    await pumpUntil(() => ctrl.settings.languageServerPath == '/custom/ls');
    await saveFuture.timeout(
      const Duration(milliseconds: 50),
      onTimeout: () => false,
    );
    var notifiedAfterDispose = false;
    ctrl.settingsChanges.addListener(() => notifiedAfterDispose = true);
    ctrl.dispose();
    readCompleter.complete((
      discovered: '/custom/ls',
      version: '1.0.0',
      installed: const <InstalledBackendVersion>[],
      alpha: const <String, dynamic>{},
    ));
    await pumpEventQueue();
    expect(notifiedAfterDispose, isFalse);
  });

  test('R1-3-6: logout clears slash commands, invalidates in-flight refreshModels, and uses targeted rollback', () async {
    const defaultAcc = AccountProfile(
      id: 'default',
      appDataDir: 'antigravity',
      email: 'main@example.com',
      planName: 'Google AI Pro',
      isPro: true,
    );
    const secondAcc = AccountProfile(
      id: 'second',
      appDataDir: 'antigravity',
      email: 'second@example.com',
      isolated: true,
    );
    final backend = _R14Backend(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        activeAccountId: 'default',
        accounts: [defaultAcc, secondAcc],
      ),
    );
    final ctrl = _R14Controller(backend: backend);
    addTearDown(ctrl.dispose);

    Completer<Map<String, dynamic>>? firstModels;
    Completer<Map<String, dynamic>>? secondModels;
    var modelsStage = 0;
    var signedIn = true;
    ctrl.handlers.addAll({
      'GetAuthStatus': (_) async => {
        'authResult': {'hasValidAuth': signedIn},
      },
      'GetUserStatus': (_) async => {
        'userStatus': signedIn
            ? {
                'email': 'main@example.com',
                'userTier': {'name': 'Google AI Pro', 'id': 'pro'},
              }
            : <String, dynamic>{},
      },
      'GetCascadeModelConfigData': (_) {
        if (modelsStage == 1 && firstModels != null) {
          modelsStage = 2;
          return firstModels.future;
        }
        if (modelsStage == 2 && secondModels != null) {
          modelsStage = 3;
          return secondModels.future;
        }
        return Future.value({
          'clientModelConfigs': [
            {'modelId': 'MODEL_INIT', 'model': 'MODEL_INIT', 'label': 'Init', 'isRecommended': true},
          ],
        });
      },
      'GetSlashCommands': (_) async => {
        'commands': [
          {'name': '/cmd', 'description': 'desc'},
        ],
      },
      'AuthLogout': (_) async {
        signedIn = false;
        return const {};
      },
    });
    await ctrl.initialize();
    await ctrl.refreshModels();
    await ctrl.refreshSlashCommands(force: true);
    expect(ctrl.slashCommands.map((c) => c.name), ['/cmd']);

    // Overlapping refreshModels keeps the newest generation.
    firstModels = Completer<Map<String, dynamic>>();
    secondModels = Completer<Map<String, dynamic>>();
    modelsStage = 1;
    final m1 = ctrl.refreshModels();
    final m2 = ctrl.refreshModels();
    secondModels.complete({
      'clientModelConfigs': [
        {'modelId': 'MODEL_NEW', 'model': 'MODEL_NEW', 'label': 'New', 'isRecommended': true},
      ],
    });
    await m2;
    firstModels.complete({
      'clientModelConfigs': [
        {'modelId': 'MODEL_OLD', 'model': 'MODEL_OLD', 'label': 'Old', 'isRecommended': true},
      ],
    });
    await m1;
    expect(ctrl.models.single.id, 'MODEL_NEW');

    // Logout clears slash commands and rejects stale in-flight refreshModels.
    final staleBeforeLogout = Completer<Map<String, dynamic>>();
    ctrl.handlers['GetCascadeModelConfigData'] = (_) => staleBeforeLogout.future;
    final pendingRefresh = ctrl.refreshModels();
    await ctrl.logout();
    expect(ctrl.slashCommands, isEmpty);
    staleBeforeLogout.complete({
      'clientModelConfigs': [
        {'model': 'MODEL_STALE', 'label': 'Stale', 'isRecommended': true},
      ],
    });
    await pendingRefresh;
    expect(ctrl.models, isEmpty);

    // Stale refreshAuthAndProfile started before logout cannot resurrect models.
    final staleUserStatus = Completer<Map<String, dynamic>>();
    Completer<Map<String, dynamic>>? holdNextUserStatus = staleUserStatus;
    ctrl.handlers['GetUserStatus'] = (_) {
      final held = holdNextUserStatus;
      if (held != null) {
        holdNextUserStatus = null;
        return held.future;
      }
      return Future.value(const {'userStatus': <String, dynamic>{}});
    };
    final staleAuth = ctrl.refreshAuthAndProfile();
    await ctrl.logout();
    staleUserStatus.complete({
      'userStatus': {
        'email': 'main@example.com',
        'cascadeModelConfigData': {
          'clientModelConfigs': [
            {'model': 'MODEL_ZOMBIE', 'label': 'Zombie', 'isRecommended': true},
          ],
        },
      },
    });
    await staleAuth;
    expect(ctrl.models, isEmpty);
  });

  testWidgets('R1-3-6: removeAccount cluster-guard rollback preserves unrelated metadata updates', (tester) async {
    const defaultAcc = AccountProfile(
      id: 'default',
      appDataDir: 'antigravity',
      email: 'main@example.com',
      planName: 'Google AI Pro',
      isPro: true,
    );
    const secondAcc = AccountProfile(
      id: 'second',
      appDataDir: 'antigravity',
      email: 'second@example.com',
      isolated: true,
    );
    final backend = _R14Backend(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        activeAccountId: 'default',
        accounts: [defaultAcc, secondAcc],
      ),
    );
    final ctrl = _R14Controller(backend: backend);
    addTearDown(ctrl.dispose);

    final saveRemove = Completer<ClientSettings>();
    ctrl.debugPersistClientSettings = (_, next) {
      if (!next.accounts.any((a) => a.id == 'second')) {
        return saveRemove.future;
      }
      return Future.value(next);
    };
    ctrl.handlers.addAll({
      'GetAuthStatus': (_) async => const {
        'authResult': {'hasValidAuth': true},
      },
      'GetUserStatus': (_) async => const {
        'userStatus': {'email': 'updated@example.com'},
      },
    });

    await ctrl.initialize();
    await tester.pump();
    final removeFuture = ctrl.removeAccount('second');
    await tester.pump();

    // Update default account email concurrently and start a cluster run.
    ctrl.saveClientSettingsForTest(
      ctrl.settings.copyWith(
        accounts: [defaultAcc.copyWith(email: 'updated@example.com')],
      ),
    );
    ctrl.harness.setMode(HarnessMode.autoSplit);
    ctrl.harness.setReviewPlanBeforeRun(true);
    ctrl.harness.setAutoSleepMinutes(0);
    final startCluster = ctrl.harness.startRun('Block removal rollback');
    await tester.pump();
    expect(ctrl.harness.isRunning, isTrue);

    saveRemove.complete(
      ctrl.settings.copyWith(
        accounts: [defaultAcc.copyWith(email: 'updated@example.com')],
      ),
    );
    await tester.pump(Duration.zero);
    await removeFuture;

    final cancel = ctrl.harness.cancelRun();
    await tester.pump(const Duration(seconds: 1));
    await cancel;
    await startCluster;
    ctrl.harness.resetRun();

    expect(ctrl.settings.accounts.map((a) => a.id), containsAll(['default', 'second']));
    expect(
      ctrl.settings.accounts.firstWhere((a) => a.id == 'default').email,
      'updated@example.com',
    );
  });

  test('R1-3-8: ProcessRunner rejects Windows root-relative env paths and trailing backslash batch args', () async {
    final winLookupCalls = <String>[];
    final rootRelEnvRunner = ProcessRunner(
      isWindows: true,
      environment: const {
        'ANDROID_HOME': r'\Android\Sdk',
        'ANDROID_SDK_ROOT': r'\Other\Sdk',
        'SystemRoot': r'\Windows',
      },
      currentDirectory: () => r'C:\repo',
      fileExists: (_) async => true,
      startProcess: (
        exe,
        args, {
        workingDirectory,
        environment,
        mode = ProcessStartMode.normal,
        runInShell = false,
      }) async {
        winLookupCalls.add(exe);
        return _MockProcess(stdoutText: r'C:\Sdk\adb.exe');
      },
    );
    expect(await rootRelEnvRunner.resolveTool('adb'), isNull);
    expect(winLookupCalls, isEmpty);

    var spawned = 0;
    final batRunner = ProcessRunner(
      isWindows: true,
      environment: const {},
      startProcess: (
        exe,
        args, {
        workingDirectory,
        environment,
        mode = ProcessStartMode.normal,
        runInShell = false,
      }) async {
        spawned++;
        return _MockProcess();
      },
    );
    final trailingArg = await batRunner.run(
      r'C:\Sdk\cmdline-tools\latest\bin\android.bat',
      const ['preview', 'render', '--file', r'C:\repo\'],
      workingDirectory: r'C:\repo',
    );
    expect(trailingArg.exitCode, -1);
    expect(trailingArg.stderr, contains('unsafe characters'));

    final trailingCwd = await batRunner.run(
      r'C:\Sdk\cmdline-tools\latest\bin\android.bat',
      const ['preview', 'render'],
      workingDirectory: r'C:\repo\',
    );
    expect(trailingCwd.exitCode, -1);
    expect(trailingCwd.stderr, contains('unsafe characters'));
    expect(spawned, 0);

    // Drive root working directory `C:\` remains allowed.
    final rootCwd = await batRunner.run(
      r'C:\Sdk\cmdline-tools\latest\bin\android.bat',
      const ['preview', 'render'],
      workingDirectory: r'C:\',
    );
    expect(rootCwd.exitCode, 0);
    expect(spawned, 1);
  });

  test('R1-3-9: marketplace HTTP client sets findProxy and enforces response size cap', () async {
    final ctrl = _R14Controller(backend: _R14Backend(serverState: 'stopped'));
    addTearDown(ctrl.dispose);

    String Function(Uri url)? capturedFindProxy;
    await HttpOverrides.runZoned(
      () async {
        await ctrl.loadMarketplace(force: true);
      },
      createHttpClient: (_) => _MockHttpClient(
        _MockHttpResponse(
          chunks: [utf8.encode('{"plugins":[]}')],
          contentLength: 14,
        ),
        onFindProxySet: (f) => capturedFindProxy = f,
      ),
    );
    expect(capturedFindProxy, isNotNull);
    expect(ctrl.marketplaceError, isNull);

    // contentLength exceeding cap fails immediately.
    await HttpOverrides.runZoned(
      () async {
        await ctrl.loadMarketplace(force: true);
      },
      createHttpClient: (_) => _MockHttpClient(
        _MockHttpResponse(
          chunks: const [],
          contentLength: PluginMarketplace.maxMarketplaceResponseBytes + 1,
        ),
        onFindProxySet: (_) {},
      ),
    );
    expect(ctrl.marketplaceError, contains('exceeds'));

    // Unknown contentLength (-1) with oversized streamed chunks fails.
    final bigChunk = List<int>.filled(
      PluginMarketplace.maxMarketplaceResponseBytes + 10,
      0x61,
    );
    await HttpOverrides.runZoned(
      () async {
        await ctrl.loadMarketplace(force: true);
      },
      createHttpClient: (_) => _MockHttpClient(
        _MockHttpResponse(chunks: [bigChunk], contentLength: -1),
        onFindProxySet: (_) {},
      ),
    );
    expect(ctrl.marketplaceError, contains('exceeds'));

    // Non-object JSON throws FormatException instead of raw cast error.
    await HttpOverrides.runZoned(
      () async {
        await ctrl.loadMarketplace(force: true);
      },
      createHttpClient: (_) => _MockHttpClient(
        _MockHttpResponse(chunks: [utf8.encode('[]')], contentLength: 2),
        onFindProxySet: (_) {},
      ),
    );
    expect(ctrl.marketplaceError, contains('JSON object'));
  });

  test('R1-3-11: ProjectItem URI parsing handles raw percent, case, NUL/blank, Windows drives, and traversal', () {
    final project = ProjectItem.fromJson({
      'id': 'p1',
      'name': 'Demo',
      'projectResources': {
        'items': [
          {'uri': 'vscode-remote://ssh-remote+host/100%done/app'},
          {'uri': 'FILE:///home/dev/upper'},
          {'uri': '   '},
          {'path': '/tmp/bad\u0000path'},
          {'path': r'C:\Users\dev\repo'},
          {'path': 'C:/Users/dev/repo2'},
          {'path': '  /home/dev/trimmed  '},
        ],
      },
    });
    expect(project.workspaceUris, [
      'vscode-remote://ssh-remote+host/100%done/app',
      'FILE:///home/dev/upper',
      pathToFileUri(r'C:\Users\dev\repo'),
      pathToFileUri('C:/Users/dev/repo2'),
      pathToFileUri('/home/dev/trimmed'),
    ]);

    for (final internalPath in const [
      '/tmp/.gemini/config/sub/../plugins/evil',
      'file:///tmp/.gemini/config/%2e%2e/config/plugins/evil',
      '/tmp/.gemini/config/plugins/',
      'file:///tmp/.gemini/config/plugins/',
      'file://localhost/tmp/.gemini/config/plugins/',
      '/tmp/.gemini/antigravity/builtin/',
      '/tmp/.gemini/antigravity/brain/',
      '/tmp/.gemini/antigravity/scratch/',
      'file:///tmp/.gemini/config/sub/../plugins/',
      'file:///tmp/.gemini/config/plugins/x/..',
      'file:///a/b/../../../../.gemini/config/plugins/x',
      'android-cli-plugin/foo/../device-hub',
    ]) {
      expect(
        isInternalAntigravityPath(internalPath),
        isTrue,
        reason: 'Expected internal path match for "$internalPath"',
      );
    }
    expect(isInternalAntigravityPath('/home/dev/my-project'), isFalse);
  });

  test('R1-3-13: AccountProfile implements == and hashCode across all fields', () {
    const base = AccountProfile(
      id: 'p1',
      appDataDir: 'dir1',
      email: 'a@example.com',
      userName: 'Alice',
      planName: 'Pro',
      isPro: true,
      label: 'Work',
      isolated: true,
    );
    const same = AccountProfile(
      id: 'p1',
      appDataDir: 'dir1',
      email: 'a@example.com',
      userName: 'Alice',
      planName: 'Pro',
      isPro: true,
      label: 'Work',
      isolated: true,
    );
    expect(base, equals(same));
    expect(base.hashCode, equals(same.hashCode));

    final variants = [
      const AccountProfile(
        id: 'p2',
        appDataDir: 'dir1',
        email: 'a@example.com',
        userName: 'Alice',
        planName: 'Pro',
        isPro: true,
        label: 'Work',
        isolated: true,
      ),
      const AccountProfile(
        id: 'p1',
        appDataDir: 'dir2',
        email: 'a@example.com',
        userName: 'Alice',
        planName: 'Pro',
        isPro: true,
        label: 'Work',
        isolated: true,
      ),
      base.copyWith(email: 'b@example.com'),
      base.copyWith(userName: 'Bob'),
      base.copyWith(planName: 'Ultra'),
      base.copyWith(isPro: false),
      base.copyWith(label: 'Personal'),
      base.copyWith(isolated: false),
    ];
    for (final v in variants) {
      expect(base == v, isFalse, reason: 'Expected inequality for $v');
    }
  });
}
