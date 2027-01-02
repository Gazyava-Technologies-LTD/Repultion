import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _firstRemoteService = 'remote/rem-1/$kLanguageServerService';
const _secondRemoteService = 'remote/rem-2/$kLanguageServerService';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'auth, login and model RPCs route to the active SSH remote host while quota and remote-control stay local',
    () {
      final session = ServerSession()..activeRemoteId = 'rem-1';
      for (final method in [
        'GetAuthStatus',
        'GetUserStatus',
        'Login',
        'AuthLogout',
        'CancelLogin',
        'GetLoginSession',
        'SubmitLoginAuthCode',
        'GetCascadeModelConfigData',
        'GetCascadeModelConfigs',
        'ListTerminals',
      ]) {
        expect(
          session.resolveServiceForRpc(kLanguageServerService, method),
          startsWith('remote/rem-1/'),
          reason: method,
        );
      }
      for (final method in [
        'RetrieveUserQuotaSummary',
        'GetRemoteControlInfo',
        'MintRemoteControlPairingSecret',
        'SubscribeRemoteControlSessions',
        'UnpairRemoteControlDevice',
      ]) {
        expect(
          session.resolveServiceForRpc(kLanguageServerService, method),
          kLanguageServerService,
          reason: method,
        );
      }
    },
  );

  test(
    'selecting an SSH remote host syncs active Turbo preset to remote language_server and sends EAGER autoExecutionPolicy',
    () async {
      final backend = _RoutingBackend();
      final controller = await _initializeController(backend);

      // User has Turbo enabled locally before switching to SSH remote.
      await controller.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: true,
      );
      backend.rpcCalls.clear();
      backend.rpcBodies.clear();

      await controller.selectRemoteHost('rem-1');

      expect(
        backend.rpcCalls,
        contains(('GetPermissionSettings', _firstRemoteService)),
      );
      expect(
        backend.rpcCalls,
        contains(('UpdatePermissionSettings', _firstRemoteService)),
      );
      expect(
        backend.rpcBodies['UpdatePermissionSettings:$_firstRemoteService'],
        {'preset': 'AGENT_PERMISSION_PRESET_TURBO'},
      );
      expect(
        controller.effectivePermissionPreset,
        'AGENT_PERMISSION_PRESET_TURBO',
      );

      await controller.sendMessage('run fastfetch');
      final sendBody =
          backend.rpcBodies['SendUserCascadeMessage:$_firstRemoteService']!;
      final toolCfg =
          ((sendBody['cascadeConfig'] as Map)['plannerConfig']
                  as Map)['toolConfig']
              as Map;
      expect(
        (toolCfg['permissionConfig'] as Map)['effectivePermissionPreset'],
        'AGENT_PERMISSION_PRESET_TURBO',
      );
      expect(
        ((toolCfg['runCommand'] as Map)['autoCommandConfig']
            as Map)['autoExecutionPolicy'],
        'CASCADE_COMMANDS_AUTO_EXECUTION_EAGER',
      );
    },
  );

  test(
    'chat-specific Turbo override does not leak into global SSH permission settings',
    () async {
      final backend = _RoutingBackend();
      final controller = await _initializeController(backend);

      // Local global preset stays AUTO; only the current local chat overrides Turbo.
      await controller.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_AUTO',
        saveAsGlobal: true,
      );
      await controller.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: false,
      );
      expect(
        controller.globalPermissionPreset,
        'AGENT_PERMISSION_PRESET_AUTO',
      );
      expect(
        controller.effectivePermissionPreset,
        'AGENT_PERMISSION_PRESET_TURBO',
      );

      backend.rpcCalls.clear();
      backend.rpcBodies.clear();

      await controller.selectRemoteHost('rem-1');

      expect(
        backend.rpcCalls,
        contains(('GetPermissionSettings', _firstRemoteService)),
      );
      expect(
        backend.rpcCalls,
        isNot(contains(('UpdatePermissionSettings', _firstRemoteService))),
      );
      expect(
        controller.globalPermissionPreset,
        'AGENT_PERMISSION_PRESET_AUTO',
      );
      expect(
        controller.effectivePermissionPreset,
        'AGENT_PERMISSION_PRESET_AUTO',
      );

      // The first message sent on the SSH host must not inherit the old chat's Turbo override.
      await controller.sendMessage('check perms');
      final sendBody =
          backend.rpcBodies['SendUserCascadeMessage:$_firstRemoteService']!;
      final toolCfg =
          ((sendBody['cascadeConfig'] as Map)['plannerConfig']
                  as Map)['toolConfig']
              as Map;
      expect(
        (toolCfg['permissionConfig'] as Map)['effectivePermissionPreset'],
        'AGENT_PERMISSION_PRESET_AUTO',
      );
      expect(
        ((toolCfg['runCommand'] as Map)['autoCommandConfig']
            as Map)['autoExecutionPolicy'],
        'CASCADE_COMMANDS_AUTO_EXECUTION_AUTO',
      );
    },
  );

  test('permission and environment RPCs keep their remote routing', () async {
    final backend = _RoutingBackend();
    final controller = await _initializeController(backend);
    await controller.selectRemoteHost('rem-1');

    backend.rpcCalls.clear();
    // Saving a global preset also fetches the permission settings again.
    await controller.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_AUTO',
      saveAsGlobal: true,
    );
    await controller.refreshCloudEnvironments();

    for (final method in [
      'GetPermissionSettings',
      'UpdatePermissionSettings',
      'ListEnvironments',
    ]) {
      expect(backend.rpcCalls, contains((method, _firstRemoteService)));
      expect(
        backend.rpcCalls.where((call) => call.$1 == method),
        everyElement((method, _firstRemoteService)),
        reason: method,
      );
    }
  });

  test('terminal output stream follows the active remote host', () async {
    final backend = _RoutingBackend();
    final controller = await _initializeController(backend);
    await controller.selectRemoteHost('rem-1');

    expect(backend.rpcCalls, contains(('ListTerminals', _firstRemoteService)));
    expect(backend.streams.single.service, startsWith('remote/rem-1/'));
    expect(backend.streams.single.terminalId, 'tr');
  });

  test(
    'switching remote hosts replaces the stream for the same terminal ID',
    () async {
      final backend = _RoutingBackend();
      final controller = await _initializeController(backend);
      await controller.selectRemoteHost('rem-1');
      expect(controller.activeTerminalId, 'tr');
      controller.setTerminalDraft('tr', 'first host draft');

      final outputReceived = Completer<void>();
      void onOutput() {
        if (controller.activeTerminal?.output == 'first host output') {
          outputReceived.complete();
        }
      }

      controller.terminalChanges.addListener(onOutput);
      backend.emitTerminalOutput(
        backend.streams.single.streamId,
        'first host output',
      );
      await outputReceived.future;
      controller.terminalChanges.removeListener(onOutput);
      backend.terminalActivity.clear();

      await controller.selectRemoteHost('rem-2');

      expect(backend.terminalActivity, [
        ('stop', backend.streams.first.streamId),
        ('list', _secondRemoteService),
        ('start', _secondRemoteService),
      ]);
      expect(backend.streams.last.terminalId, 'tr');
      expect(controller.activeTerminalId, 'tr');
      expect(controller.activeTerminal?.output, isEmpty);
      expect(controller.terminalDraft('tr'), isEmpty);
    },
  );

  test(
    'standalone local/SSH unimplemented PermissionSettings falls back to config.json and JetboxWriteState',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('agy_perm_jetbox_');
      addTearDown(() => deleteTempDirWithRetry(tempDir));
      final configFile = File('${tempDir.path}/config.json')
        ..writeAsStringSync(
          jsonEncode({
            'userSettings': {
              'permissionPreset': 'AGENT_PERMISSION_PRESET_TURBO',
              'autoExecutionPolicy': 'CASCADE_COMMANDS_AUTO_EXECUTION_EAGER',
              'nonWorkspaceFileAccessPolicy': 'AGENT_SETTING_POLICY_ALLOW',
              'enableTerminalSandbox': false,
            },
          }),
        );

      final backend = _RoutingBackend()..unimplementedPermissionRpcs = true;
      final controller = await _initializeController(
        backend,
        geminiConfigFile: configFile,
      );
      await controller.loadGeminiUserSettings();
      await controller.refreshServerSettings();

      // Local startup reads Turbo from config.json when GetPermissionSettings is unimplemented.
      expect(
        controller.globalPermissionPreset,
        'AGENT_PERMISSION_PRESET_TURBO',
      );
      expect(
        controller.effectivePermissionPreset,
        'AGENT_PERMISSION_PRESET_TURBO',
      );

      // Global preset change falls back to JetboxWriteState with the full Antigravity 2.0 patch.
      backend.rpcCalls.clear();
      backend.rpcBodies.clear();
      await controller.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        saveAsGlobal: true,
      );
      expect(
        controller.globalPermissionPreset,
        'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
      );
      expect(
        backend.rpcBodies['JetboxWriteState:$kLanguageServerService'],
        {
          'userConfig': {
            'userSettings': {
              'permissionPreset': 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
              'autoExecutionPolicy': 'CASCADE_COMMANDS_AUTO_EXECUTION_OFF',
              'nonWorkspaceFileAccessPolicy': 'AGENT_SETTING_POLICY_ASK',
              'enableTerminalSandbox': false,
            },
          },
        },
      );

      // Switch back to Turbo globally, then connect to SSH remote host:
      // remote language_server returns Unimplemented for PermissionSettings, so
      // syncPermissionsForRemoteHost must write Turbo via JetboxWriteState on remote.
      await controller.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: true,
      );
      backend.rpcCalls.clear();
      backend.rpcBodies.clear();

      await controller.selectRemoteHost('rem-1');
      expect(
        backend.rpcCalls,
        contains(('JetboxWriteState', _firstRemoteService)),
      );
      expect(
        backend.rpcBodies['JetboxWriteState:$_firstRemoteService'],
        {
          'userConfig': {
            'userSettings': {
              'permissionPreset': 'AGENT_PERMISSION_PRESET_TURBO',
              'autoExecutionPolicy': 'CASCADE_COMMANDS_AUTO_EXECUTION_EAGER',
              'nonWorkspaceFileAccessPolicy': 'AGENT_SETTING_POLICY_ALLOW',
              'enableTerminalSandbox': false,
            },
          },
        },
      );
    },
  );

  test(
    'composer Turbo on a new draft syncs UpdateConversationAnnotations before SendUserCascadeMessage without widening to JetboxWriteState',
    () async {
      final backend = _RoutingBackend();
      final controller = await _initializeController(backend);
      await controller.selectRemoteHost('rem-1');

      // New draft (activeCascadeId == null): pick Turbo in composer pill.
      controller.startNewDraft();
      await controller.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: false,
      );
      backend.rpcCalls.clear();
      backend.rpcBodies.clear();

      await controller.sendMessage('audit server');

      final methods = [
        for (final (m, s) in backend.rpcCalls)
          if (s == _firstRemoteService) m,
      ];
      final startIdx = methods.indexOf('StartCascade');
      final annIdx = methods.indexOf('UpdateConversationAnnotations');
      final sendIdx = methods.indexOf('SendUserCascadeMessage');
      expect(startIdx, greaterThanOrEqualTo(0));
      expect(annIdx, greaterThan(startIdx));
      expect(sendIdx, greaterThan(annIdx));
      expect(methods, isNot(contains('JetboxWriteState')));
      expect(
        backend.rpcBodies['UpdateConversationAnnotations:$_firstRemoteService'],
        {
          'cascadeId': 'ssh-c1',
          'cascadeIds': ['ssh-c1'],
          'annotations': {'permissionPreset': 'AGENT_PERMISSION_PRESET_TURBO'},
          'mergeAnnotations': true,
        },
      );

      // When the backend rejects conversation-scoped permissions, fail closed:
      // never widen a per-chat override to global JetboxWriteState.
      final rejectingBackend = _RoutingBackend()
        ..rejectConversationScopedPermissions = true;
      final rejectingCtrl = await _initializeController(rejectingBackend);
      await rejectingCtrl.selectRemoteHost('rem-1');
      rejectingCtrl.startNewDraft();
      await rejectingCtrl.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: false,
      );
      rejectingBackend.rpcCalls.clear();
      rejectingBackend.rpcBodies.clear();

      await rejectingCtrl.sendMessage('must not widen');
      final rejectedMethods = [
        for (final (m, s) in rejectingBackend.rpcCalls)
          if (s == _firstRemoteService) m,
      ];
      expect(rejectedMethods, contains('UpdateConversationAnnotations'));
      expect(rejectedMethods, isNot(contains('JetboxWriteState')));
      expect(rejectedMethods, isNot(contains('SendUserCascadeMessage')));
      expect(
        rejectingCtrl.lastError,
        contains('conversation-scoped permissions'),
      );
    },
  );
  test(
    'SSH connect still writes Turbo via JetboxWriteState even when cloudproxy GetPermissionSettings already returns TURBO',
    () async {
      final backend = _RoutingBackend()
        ..firstRemoteGlobalPreset = 'AGENT_PERMISSION_PRESET_TURBO';
      final controller = await _initializeController(backend);

      await controller.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: true,
      );
      expect(
        backend.rpcBodies['JetboxWriteState:$kLanguageServerService'],
        {
          'userConfig': {
            'userSettings': {
              'permissionPreset': 'AGENT_PERMISSION_PRESET_TURBO',
              'autoExecutionPolicy': 'CASCADE_COMMANDS_AUTO_EXECUTION_EAGER',
              'nonWorkspaceFileAccessPolicy': 'AGENT_SETTING_POLICY_ALLOW',
              'enableTerminalSandbox': false,
            },
          },
        },
      );

      backend.rpcCalls.clear();
      backend.rpcBodies.clear();

      // Remote GetPermissionSettings returns TURBO (from cloudproxy), so
      // remotePreset == desiredPreset — SSH host's own jetbox_state_store
      // must STILL receive JetboxWriteState with the full Turbo patch.
      await controller.selectRemoteHost('rem-1');
      expect(
        backend.rpcCalls,
        contains(('JetboxWriteState', _firstRemoteService)),
      );
      expect(
        backend.rpcBodies['JetboxWriteState:$_firstRemoteService'],
        {
          'userConfig': {
            'userSettings': {
              'permissionPreset': 'AGENT_PERMISSION_PRESET_TURBO',
              'autoExecutionPolicy': 'CASCADE_COMMANDS_AUTO_EXECUTION_EAGER',
              'nonWorkspaceFileAccessPolicy': 'AGENT_SETTING_POLICY_ALLOW',
              'enableTerminalSandbox': false,
            },
          },
        },
      );
    },
  );

  test(
    'selecting an SSH remote refreshes remote auth and model catalog without overwriting local account profile',
    () async {
      final backend = _RoutingBackend()
        ..localModels = [
          {
            'label': 'Local Model',
            'modelOrAlias': {'model': 'MODEL_PLACEHOLDER_M556'},
          },
        ]
        ..firstRemoteModels = [
          {
            'label': 'Remote SSH Model',
            'modelOrAlias': {'model': 'MODEL_PLACEHOLDER_M101'},
          },
        ];
      final controller = await _initializeController(backend);
      await controller.refreshAuthAndProfile();
      await controller.refreshModels();
      expect(controller.models.map((m) => m.id), ['MODEL_PLACEHOLDER_M556']);
      expect(controller.activeAccount.email, 'local@example.com');

      backend.rpcCalls.clear();
      await controller.selectRemoteHost('rem-1');

      expect(
        backend.rpcCalls,
        containsAll([
          ('GetAuthStatus', _firstRemoteService),
          ('GetUserStatus', _firstRemoteService),
          ('GetCascadeModelConfigData', _firstRemoteService),
        ]),
      );
      expect(controller.models.map((m) => m.id), ['MODEL_PLACEHOLDER_M101']);
      expect(controller.authStatus.userEmail, 'remote@example.com');
      // Local account profile in settings must remain intact.
      expect(controller.activeAccount.email, 'local@example.com');

      backend.rpcCalls.clear();
      await controller.selectRemoteHost(null);

      expect(
        backend.rpcCalls,
        containsAll([
          ('GetAuthStatus', kLanguageServerService),
          ('GetUserStatus', kLanguageServerService),
          ('GetCascadeModelConfigData', kLanguageServerService),
        ]),
      );
      expect(controller.models.map((m) => m.id), ['MODEL_PLACEHOLDER_M556']);
      expect(controller.authStatus.userEmail, 'local@example.com');
    },
  );
}

Future<_RoutingController> _initializeController(
  _RoutingBackend backend, {
  File? geminiConfigFile,
}) async {
  final controller = _RoutingController(
    backend,
    geminiConfigFile: geminiConfigFile,
  );
  addTearDown(controller.dispose);
  await controller.initialize();
  return controller;
}

class _RoutingController extends HermeticTestController {
  _RoutingController(_RoutingBackend backend, {super.geminiConfigFile})
    : super(backend: backend);

  // Host selection uses synthetic IDs and does not need ~/.ssh/config.
  @override
  Future<void> refreshRemotes() async {}

  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
}

class _RoutingBackend extends FakeNativeBackend {
  _RoutingBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
      );

  bool unimplementedPermissionRpcs = false;
  bool rejectConversationScopedPermissions = false;
  String firstRemoteGlobalPreset = 'AGENT_PERMISSION_PRESET_AUTO';
  List<Map<String, dynamic>>? localModels;
  List<Map<String, dynamic>>? firstRemoteModels;
  final rpcCalls = <(String method, String service)>[];
  final rpcBodies = <String, Map<String, dynamic>>{};
  final streams = <({String streamId, String service, String terminalId})>[];
  final terminalActivity = <(String action, String target)>[];

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((method, service));
    rpcBodies['$method:$service'] = Map<String, dynamic>.from(body);
    if (method == 'ListTerminals') terminalActivity.add(('list', service));
    if (unimplementedPermissionRpcs &&
        (method == 'GetPermissionSettings' ||
            method == 'UpdatePermissionSettings')) {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'type': 'rpcResult',
            'requestId': requestId,
            'ok': false,
            'error': 'unimplemented: permission settings are cloud-only',
          },
        ),
      );
      return;
    }
    if (rejectConversationScopedPermissions &&
        method == 'UpdateConversationAnnotations') {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'type': 'rpcResult',
            'requestId': requestId,
            'ok': false,
            'error': 'failed_precondition: conversation-scoped permissions disabled',
          },
        ),
      );
      return;
    }
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': <String, dynamic>{
            if (method == 'StartCascade') 'cascadeId': 'ssh-c1',
            if (method == 'GetAuthStatus' &&
                (localModels != null || firstRemoteModels != null))
              'authResult': {'hasValidAuth': true},
            if (method == 'GetUserStatus' &&
                (localModels != null || firstRemoteModels != null))
              'userStatus': {
                'email': service == _firstRemoteService
                    ? 'remote@example.com'
                    : 'local@example.com',
              },
            if (method == 'GetCascadeModelConfigData' &&
                service == _firstRemoteService &&
                firstRemoteModels != null)
              'clientModelConfigs': firstRemoteModels,
            if (method == 'GetCascadeModelConfigData' &&
                service == kLanguageServerService &&
                localModels != null)
              'clientModelConfigs': localModels,
            if (method == 'GetPermissionSettings' &&
                service == _firstRemoteService)
              'globalPreset': firstRemoteGlobalPreset,
            if (method == 'ListTerminals')
              'terminals': [
                if (service == _firstRemoteService ||
                    service == _secondRemoteService)
                  {'terminalId': 'tr'},
              ],
          },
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
    if (method != 'StreamTerminalOutput') return;
    streams.add((
      streamId: streamId,
      service: service,
      terminalId: body['terminalId'] as String,
    ));
    terminalActivity.add(('start', service));
  }

  @override
  void stopStream(String streamId) {
    if (streamId.startsWith('term_')) terminalActivity.add(('stop', streamId));
  }

  void emitTerminalOutput(String streamId, String text) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': streamId,
          'payload': {'output': base64Encode(utf8.encode(text))},
        },
      ),
    );
  }
}
