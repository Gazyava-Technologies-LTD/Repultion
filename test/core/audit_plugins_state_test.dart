import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/controllers/settings.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/pages/extensions/sidecars.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/pages/plugin_detail_view.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _MutableServerBackend extends FakeNativeBackend {
  _MutableServerBackend({super.serverState = 'running'});

  int serverPort = 7671;
  int serverPid = 4242;
  bool restartReturnsStarting = false;

  @override
  ServerStatus getServerStatus() => ServerStatus(
    state: serverState,
    port: serverState == 'running' ? serverPort : 0,
    pid: serverState == 'running' ? serverPid : null,
  );

  @override
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  }) {
    startServerCalls++;
    lastStartedBinaryPath = binaryPath;
    serverPid++;
    serverPort++;
    serverState = restartReturnsStarting ? 'starting' : 'running';
  }
}

class _StateTestController extends HermeticTestController {
  _StateTestController({
    required super.backend,
    required this.handlers,
  });

  final Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>
  handlers;
  final List<(String method, Map<String, dynamic> body)> calls = [];

  void pushMcpStates(List<Map<String, dynamic>> states) {
    final slices = <ChangeSlice>{};
    pluginController.applyPluginEvent('mcp_states', {'states': states}, slices);
    notifyListeners();
  }

  void pushPlugins(List<Map<String, dynamic>> plugins) {
    final slices = <ChangeSlice>{};
    pluginController.applyPluginEvent('plugins', {'plugins': plugins}, slices);
    notifyListeners();
  }

  void pushSidecars(List<Map<String, dynamic>> sidecars) {
    final slices = <ChangeSlice>{};
    pluginController.applyPluginEvent('sidecars', {'sidecars': sidecars}, slices);
    notifyListeners();
  }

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

Future<_StateTestController> _started({
  Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
  handlers,
  _MutableServerBackend? backend,
}) async {
  final ctrl = _StateTestController(
    backend: backend ?? _MutableServerBackend(),
    handlers: handlers ?? {},
  );
  addTearDown(ctrl.dispose);
  await ctrl.initialize();
  await pumpEventQueue();
  return ctrl;
}

Map<String, dynamic> _mcpState(String name, {bool disabled = false}) => {
  'spec': {'serverName': name, 'disabled': disabled},
  'status': 'CONNECTED',
};

void main() {
  test('out of order mcp states keep the newest', () async {
    final req1 = Completer<Map<String, dynamic>>();
    final req2 = Completer<Map<String, dynamic>>();
    var callCount = 0;

    final ctrl = await _started(
      handlers: {
        'GetMcpServerStates': (_) {
          callCount++;
          if (callCount == 1) return Future.value(const {'states': []});
          if (callCount == 2) return req1.future;
          return req2.future;
        },
      },
    );

    final f1 = ctrl.refreshMcpServers();
    final f2 = ctrl.refreshMcpServers();

    req2.complete({
      'states': [_mcpState('newest')],
    });
    await f2;
    expect(ctrl.mcpServers.map((s) => s.name), ['newest']);

    req1.complete({
      'states': [_mcpState('stale')],
    });
    await f1;
    expect(ctrl.mcpServers.map((s) => s.name), ['newest']);

    // In-flight refresh must also lose to a newer stream update.
    final req3 = Completer<Map<String, dynamic>>();
    ctrl.handlers['GetMcpServerStates'] = (_) => req3.future;
    final f3 = ctrl.refreshMcpServers();
    ctrl.pushMcpStates([_mcpState('from_stream')]);
    req3.complete({
      'states': [_mcpState('old_rpc')],
    });
    await f3;
    expect(ctrl.mcpServers.map((s) => s.name), ['from_stream']);
  });

  test('same dirName in global and workspace scopes acts on the selected one', () async {
    SettingsController.geminiSettingsWrite = Future.value();
    final deleteBodies = <Map<String, dynamic>>[];
    final getPluginBodies = <Map<String, dynamic>>[];
    final serverPlugins = <Map<String, dynamic>>[
      {
        'id': 'shared',
        'name': 'shared',
        'displayName': 'Shared Global',
        'path': '/home/.gemini/plugins/shared',
        'isGlobal': true,
        'enabled': true,
        'themes': [
          {'id': 'global-theme', 'label': 'Global', 'mode': 'dark'},
        ],
      },
      {
        'id': 'shared',
        'name': 'shared',
        'displayName': 'Shared Workspace',
        'path': '/repo/.gemini/plugins/shared',
        'isGlobal': false,
        'enabled': true,
        'themes': [
          {'id': 'ws-theme', 'label': 'Workspace', 'mode': 'dark'},
        ],
      },
    ];
    final ctrl = await _started(
      handlers: {
        'GetAllPlugins': (_) async => {'plugins': List.of(serverPlugins)},
        'GetPlugin': (body) async {
          getPluginBodies.add(body);
          final isGlobal = body['scope'] == 'global';
          return {
            'plugin': {
              'id': 'shared',
              'name': 'shared',
              'displayName': isGlobal ? 'Shared Global' : 'Shared Workspace',
              'path': isGlobal
                  ? '/home/.gemini/plugins/shared'
                  : '/repo/.gemini/plugins/shared',
              'isGlobal': isGlobal,
            },
          };
        },
        'JetboxReadUserConfig': (_) async => {'userConfig': <String, dynamic>{}},
        'JetboxWriteState': (_) async => {'success': true},
        'DeletePlugin': (body) async {
          deleteBodies.add(body);
          serverPlugins.removeWhere((p) => p['path'] == body['path']);
          return {'success': true};
        },
      },
    );

    await ctrl.refreshPlugins();
    final globalPlugin = ctrl.plugins.firstWhere((p) => p.isGlobal);
    final wsPlugin = ctrl.plugins.firstWhere((p) => !p.isGlobal);

    expect(ctrl.findPluginByKey('global:shared')?.path, globalPlugin.path);
    expect(ctrl.findPluginByKey('workspace:shared')?.path, wsPlugin.path);

    await ctrl.fetchPluginDetails('workspace:shared');
    expect(getPluginBodies.last['pluginId'], 'shared');
    expect(getPluginBodies.last['scope'], 'workspace');
    expect(getPluginBodies.last['path'], wsPlugin.path);

    await ctrl.setActivePluginTheme('global-theme');
    expect(await ctrl.togglePluginEnabled(wsPlugin, false), isTrue);
    expect(ctrl.plugins.firstWhere((p) => p.isGlobal).enabled, isTrue);
    expect(ctrl.plugins.firstWhere((p) => !p.isGlobal).enabled, isFalse);
    expect(ctrl.activePluginTheme?.id, 'global-theme');

    expect(await ctrl.uninstallPlugin(wsPlugin), isTrue);
    expect(deleteBodies.single['pluginId'], 'shared');
    expect(deleteBodies.single['scope'], 'workspace');
    expect(deleteBodies.single['path'], wsPlugin.path);
    expect(ctrl.plugins, hasLength(1));
    expect(ctrl.plugins.single.isGlobal, isTrue);
    expect(ctrl.activePluginTheme?.id, 'global-theme');
  });

  test('revoking a grant refreshes only that plugin', () async {
    final refreshedPlugins = <String>[];
    final revokeBodies = <Map<String, dynamic>>[];

    final ctrl = await _started(
      handlers: {
        'ListPluginPermissionGrants': (body) async {
          final plugin = body['plugin']?.toString() ?? '';
          refreshedPlugins.add(plugin);
          if (plugin == 'alpha') {
            return {
              'grants': [
                {
                  'grant': 'net(alpha.test)',
                  'plugin': '',
                  'pluginId': 'alpha-dir',
                  'scope': 'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL',
                },
              ],
            };
          }
          return {
            'grants': [
              {
                'grant': 'net(beta.test)',
                'plugin': 'beta',
                'pluginId': 'beta-dir',
                'scope': 'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL',
              },
            ],
          };
        },
        'RevokePluginPermissionGrant': (body) async {
          revokeBodies.add(body);
          return {'success': true};
        },
      },
    );

    final alphaGrants = await ctrl.refreshPluginPermissionGrants('alpha');
    await ctrl.refreshPluginPermissionGrants('beta');
    refreshedPlugins.clear();

    expect(await ctrl.revokePluginPermissionGrant(alphaGrants.single), isTrue);
    expect(revokeBodies.single['pluginId'], 'alpha-dir');
    expect(revokeBodies.single['grant'], 'net(alpha.test)');
    expect(refreshedPlugins, ['alpha']);
  });

  test('marketplace item does not match an unrelated local plugin by folder name', () async {
    final ctrl = await _started(
      handlers: {
        'GetAllPlugins': (_) async => {
          'plugins': [
            {
              'id': 'git-kit',
              'name': 'git-kit',
              'displayName': 'Local Git Kit',
              'path': '/local/plugins/git-kit',
            },
            {
              'id': 'official-copy',
              'name': 'official-copy',
              'displayName': 'Official Kit',
              'path': '/local/plugins/official-copy',
              'installedFrom': {
                'marketplace': 'official',
                'id': 'official-kit',
                'version': '1.0.0',
              },
            },
          ],
        },
      },
    );
    await ctrl.refreshPlugins();

    expect(ctrl.installedPluginForCatalogId('git-kit'), isNull);
    expect(
      ctrl.installedPluginForCatalogId('official-kit')?.effectiveDirName,
      'official-copy',
    );
    expect(
      ctrl.installedPluginForMarketplace(
        'official-kit',
        marketplace: 'community',
      ),
      isNull,
    );
    expect(
      ctrl
          .installedPluginForMarketplace(
            'official-kit',
            marketplace: 'official',
          )
          ?.effectiveDirName,
      'official-copy',
    );
  });

  test('empty JetboxReadUserConfig is treated as empty config', () async {
    SettingsController.geminiSettingsWrite = Future.value();
    final writes = <Map<String, dynamic>>[];
    Map<String, dynamic> readResponse = const {};

    final ctrl = await _started(
      handlers: {
        'JetboxReadUserConfig': (_) async => readResponse,
        'JetboxWriteState': (body) async {
          writes.add(body);
          return {'success': true};
        },
      },
    );

    const plugin = PluginItem(id: 'demo', dirName: 'demo', name: 'demo');
    expect(await ctrl.togglePluginEnabled(plugin, false), isTrue);
    expect(
      ((writes.last['userConfig'] as Map)['plugins'] as Map)['demo']['enabled'],
      isFalse,
    );

    readResponse = const {'userConfig': null};
    expect(await ctrl.togglePluginEnabled(plugin, true), isTrue);
    expect(
      ((writes.last['userConfig'] as Map)['plugins'] as Map)['demo']['enabled'],
      isTrue,
    );

    readResponse = const {'userConfig': 'not-an-object'};
    final writeCount = writes.length;
    expect(await ctrl.togglePluginEnabled(plugin, false), isFalse);
    expect(writes, hasLength(writeCount));
    expect(ctrl.lastError, isNotNull);
  });

  test('plugin action failure sets lastError', () async {
    SettingsController.geminiSettingsWrite = Future.value();
    const plugin = PluginItem(id: 'demo', dirName: 'demo', name: 'demo');
    const grant = PluginPermissionGrantInfo(
      grant: 'net(x)',
      plugin: 'demo',
      scope: 'GLOBAL',
    );

    final ctrl = await _started(
      handlers: {
        'StartPluginAuthSignIn': (_) async => throw StateError('oauth boom'),
        'SignInPluginAuthProvider': (_) async =>
            throw StateError('secret-value-123'),
        'SignOutPluginAuthProvider': (_) async => {
          'success': false,
          'message': 'signout denied',
        },
        'RevokePluginPermissionGrant': (_) async =>
            throw StateError('revoke failed'),
        'JetboxReadUserConfig': (_) async =>
            throw StateError('config read failed'),
        'ManageSidecar': (_) async => throw StateError('sidecar restart failed'),
        'GetSidecarLogs': (_) async => throw StateError('logs unavailable'),
      },
    );

    expect(
      await ctrl.startPluginAuthSignIn(plugin: 'demo', provider: 'oauth'),
      isNull,
    );
    expect(ctrl.lastError, contains('oauth boom'));

    ctrl.clearError();
    expect(
      await ctrl.signInPluginAuthWithSecret(
        plugin: 'demo',
        provider: 'token',
        secret: 'secret-value-123',
      ),
      isFalse,
    );
    expect(ctrl.lastError, isNotNull);
    expect(ctrl.lastError, isNot(contains('secret-value-123')));

    ctrl.clearError();
    expect(
      await ctrl.signOutPluginAuthProvider(
        plugin: 'demo',
        provider: 'oauth',
        accountId: 'a1',
      ),
      isFalse,
    );
    expect(ctrl.lastError, contains('signout denied'));

    ctrl.clearError();
    expect(await ctrl.revokePluginPermissionGrant(grant), isFalse);
    expect(ctrl.lastError, contains('revoke failed'));

    ctrl.clearError();
    expect(
      await ctrl.savePluginMcpVariables(plugin, 'demo_api', {'KEY': 'val'}),
      isFalse,
    );
    expect(ctrl.lastError, contains('JetboxReadUserConfig failed'));

    ctrl.clearError();
    expect(
      await ctrl.manageSidecar('demo/panel', 'SIDECAR_ACTION_RESTART'),
      isFalse,
    );
    expect(ctrl.lastError, contains('sidecar restart failed'));

    ctrl.clearError();
    expect(await ctrl.fetchSidecarLogs('demo/panel'), isEmpty);
    expect(ctrl.lastError, contains('logs unavailable'));
    expect(ctrl.sidecarLogsErrorFor('demo/panel'), contains('logs unavailable'));

    ctrl.clearError();
    ctrl.handlers['GetSidecarLogs'] = (_) async => const {'logs': ''};
    expect(await ctrl.fetchSidecarLogs('demo/panel'), isEmpty);
    expect(ctrl.lastError, isNull);
    expect(ctrl.sidecarLogsErrorFor('demo/panel'), isNull);
  });

  testWidgets('server restart resets mcp and plugin tabs to loading and disables toggles', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final backend = _MutableServerBackend(serverState: 'running');
    final mcpRefreshGate = Completer<Map<String, dynamic>>();
    final pluginsRefreshGate = Completer<Map<String, dynamic>>();
    var initialLoaded = false;

    final ctrl = _StateTestController(
      backend: backend,
      handlers: {
        'GetMcpServerStates': (_) => initialLoaded
            ? mcpRefreshGate.future
            : Future.value({
                'states': [_mcpState('user_mcp')],
              }),
        'GetAllPlugins': (_) => initialLoaded
            ? pluginsRefreshGate.future
            : Future.value({
                'plugins': [
                  {
                    'id': 'demo',
                    'name': 'demo',
                    'displayName': 'Demo Plugin',
                    'path': '/plugins/demo',
                    'enabled': true,
                  },
                ],
              }),
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshMcpServers();
    await ctrl.refreshPlugins();
    initialLoaded = true;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: ExtensionsPage(
            controller: ctrl,
            initialTab: 0,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            onBackToChat: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('user_mcp'), findsOneWidget);

    // Restart server while refresh gates stay open -> cleared + loading state.
    backend.restartReturnsStarting = false;
    ctrl.startServer();
    await tester.pump();
    expect(ctrl.mcpServers, isEmpty);
    expect(ctrl.plugins, isEmpty);
    expect(find.text('user_mcp'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    // Switch to Plugins tab -> also loading.
    await tester.tap(find.textContaining('Plugins ('));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    mcpRefreshGate.complete({
      'states': [_mcpState('user_mcp_after')],
    });
    pluginsRefreshGate.complete({
      'plugins': [
        {
          'id': 'demo',
          'name': 'demo',
          'displayName': 'Demo Plugin',
          'path': '/plugins/demo',
          'enabled': true,
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(find.text('Demo Plugin'), findsOneWidget);

    // Disconnect server while items remain populated -> toggles disabled with tooltip.
    backend.serverState = 'stopped';
    ctrl.stopServer();
    await tester.pumpAndSettle();
    ctrl.pushMcpStates([_mcpState('offline_mcp')]);
    ctrl.pushPlugins([
      {
        'id': 'demo',
        'name': 'demo',
        'displayName': 'Demo Plugin',
        'path': '/plugins/demo',
        'enabled': true,
      },
    ]);
    await tester.pumpAndSettle();

    final pluginSwitch = tester.widget<Switch>(find.byType(Switch).first);
    expect(pluginSwitch.onChanged, isNull);
    expect(
      find.byTooltip('Connect to language_server'),
      findsWidgets,
    );

    await tester.tap(find.textContaining('MCP Servers ('));
    await tester.pumpAndSettle();
    final mcpSwitch = tester.widget<Switch>(find.byType(Switch).first);
    expect(mcpSwitch.onChanged, isNull);
    expect(
      find.byTooltip('Connect to language_server'),
      findsWidgets,
    );
  });

  testWidgets('plugin page reloads accounts and grants after server restart', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final backend = _MutableServerBackend(serverState: 'running');
    var authCalls = 0;
    var grantCalls = 0;

    final ctrl = _StateTestController(
      backend: backend,
      handlers: {
        'GetAllPlugins': (_) async => {
          'plugins': [
            {
              'id': 'acme',
              'name': 'acme',
              'displayName': 'Acme Kit',
              'path': '/plugins/acme',
              'enabled': true,
              'readme': '# Acme',
              'authRequired': true,
            },
          ],
        },
        'GetPlugin': (_) async => {
          'plugin': {
            'id': 'acme',
            'name': 'acme',
            'displayName': 'Acme Kit',
            'path': '/plugins/acme',
            'enabled': true,
            'readme': '# Acme',
            'authRequired': true,
          },
        },
        'ListPluginAuthProviders': (_) async {
          authCalls++;
          return {
            'providers': [
              {
                'plugin': 'acme',
                'provider': 'oauth',
                'connected': true,
                'accounts': [
                  {
                    'accountId': 'a$authCalls',
                    'identity': 'user$authCalls@test',
                    'isDefault': true,
                  },
                ],
              },
            ],
          };
        },
        'ListPluginPermissionGrants': (_) async {
          grantCalls++;
          return {
            'grants': [
              {
                'grant': 'net(call$grantCalls.test)',
                'plugin': 'acme',
                'actionLabel': 'Grant $grantCalls',
                'scope': 'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL',
              },
            ],
          };
        },
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: PluginDetailView(
            controller: ctrl,
            pluginKey: 'acme',
            onBack: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(authCalls, 1);
    expect(grantCalls, 1);
    expect(find.text('user1@test'), findsOneWidget);
    expect(find.text('Grant 1'), findsOneWidget);

    ctrl.startServer();
    await tester.pumpAndSettle();

    expect(authCalls, 2);
    expect(grantCalls, 2);
    expect(find.text('user2@test'), findsOneWidget);
    expect(find.text('Grant 2'), findsOneWidget);
  });

  testWidgets(
    'global and workspace plugins with same dirName and name keep independent auth and grant caches',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var workspaceAccount = 'ws-user@test';
      final rpcBodies = <(String method, Map<String, dynamic> body)>[];

      final ctrl = _StateTestController(
        backend: _MutableServerBackend(),
        handlers: {
          'GetAllPlugins': (_) async => {
            'plugins': [
              {
                'id': 'shared',
                'name': 'shared',
                'displayName': 'Shared Global',
                'path': '/home/.gemini/plugins/shared',
                'isGlobal': true,
                'enabled': true,
                'readme': '# Global',
                'authRequired': true,
              },
              {
                'id': 'shared',
                'name': 'shared',
                'displayName': 'Shared Workspace',
                'path': '/repo/.gemini/plugins/shared',
                'isGlobal': false,
                'enabled': true,
                'readme': '# Workspace',
                'authRequired': true,
              },
            ],
          },
          'ListPluginAuthProviders': (body) async {
            rpcBodies.add(('ListPluginAuthProviders', body));
            final isGlobal = body['scope'] == 'global';
            return {
              'providers': [
                {
                  'plugin': 'shared',
                  'provider': 'oauth',
                  'connected': true,
                  'accounts': [
                    {
                      'accountId': isGlobal ? 'g1' : 'w1',
                      'identity': isGlobal ? 'global-user@test' : workspaceAccount,
                      'isDefault': true,
                    },
                  ],
                },
              ],
            };
          },
          'ListPluginPermissionGrants': (body) async {
            rpcBodies.add(('ListPluginPermissionGrants', body));
            final isGlobal = body['scope'] == 'global';
            return {
              'grants': [
                {
                  'grant': isGlobal ? 'net(global.test)' : 'net(ws.test)',
                  'plugin': 'shared',
                  'actionLabel': isGlobal ? 'Global Grant' : 'Workspace Grant',
                  'scope': 'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL',
                },
              ],
            };
          },
          'StartPluginAuthSignIn': (body) async {
            rpcBodies.add(('StartPluginAuthSignIn', body));
            return const {'authUrl': ''};
          },
          'SignInPluginAuthProvider': (body) async {
            rpcBodies.add(('SignInPluginAuthProvider', body));
            workspaceAccount = 'ws-updated@test';
            return const {'connected': true};
          },
          'SetDefaultPluginAuthAccount': (body) async {
            rpcBodies.add(('SetDefaultPluginAuthAccount', body));
            return const {'success': true};
          },
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.refreshPlugins();

      Widget detail(String key) => MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: PluginDetailView(
            controller: ctrl,
            pluginKey: key,
            onBack: () {},
          ),
        ),
      );

      await tester.pumpWidget(detail('global:shared'));
      await tester.pumpAndSettle();
      expect(find.text('global-user@test'), findsOneWidget);
      expect(find.text('Global Grant'), findsOneWidget);

      await tester.pumpWidget(detail('workspace:shared'));
      await tester.pumpAndSettle();
      expect(find.text('ws-user@test'), findsOneWidget);
      expect(find.text('Workspace Grant'), findsOneWidget);
      expect(find.text('global-user@test'), findsNothing);
      expect(find.text('Global Grant'), findsNothing);

      // Auth mutations with full PluginKey parse dirName+scope for RPC and keep full key in cache.
      await ctrl.startPluginAuthSignIn(
        plugin: 'workspace:shared',
        provider: 'oauth',
      );
      expect(
        await ctrl.signInPluginAuthWithSecret(
          plugin: 'workspace:shared',
          provider: 'oauth',
          secret: 'tok',
        ),
        isTrue,
      );
      expect(
        await ctrl.setDefaultPluginAuthAccount(
          plugin: 'workspace:shared',
          provider: 'oauth',
          accountId: 'w1',
        ),
        isTrue,
      );

      for (final method in [
        'StartPluginAuthSignIn',
        'SignInPluginAuthProvider',
        'SetDefaultPluginAuthAccount',
      ]) {
        final sent = rpcBodies.lastWhere((e) => e.$1 == method).$2;
        expect(sent['plugin'], 'shared');
        expect(sent['scope'], 'workspace');
      }

      expect(
        ctrl.pluginAuthProvidersFor('global:shared').single.accounts.single.identity,
        'global-user@test',
      );
      expect(
        ctrl.pluginAuthProvidersFor('workspace:shared').single.accounts.single.identity,
        'ws-updated@test',
      );
      expect(
        ctrl.pluginPermissionGrantsFor('global:shared').single.grant,
        'net(global.test)',
      );
      expect(
        ctrl.pluginPermissionGrantsFor('workspace:shared').single.grant,
        'net(ws.test)',
      );
    },
  );

  test('signInPluginAuthWithSecret sets notice when offline and matchSidecars rejects conflicting pluginPath', () async {
    final backend = _MutableServerBackend(serverState: 'stopped');
    final ctrl = await _started(backend: backend);
    ctrl.clearInAppNotice();
    expect(
      await ctrl.signInPluginAuthWithSecret(
        plugin: 'workspace:shared',
        provider: 'token',
        secret: 's3cr3t',
      ),
      isFalse,
    );
    expect(
      ctrl.inAppNotice,
      'Connect to language_server to sign in to plugins.',
    );

    const globalPlugin = PluginItem(
      id: 'shared',
      dirName: 'shared',
      name: 'shared',
      path: '/home/.gemini/plugins/shared',
      isGlobal: true,
    );
    ctrl.pushSidecars(const [
      {
        'sidecarId': 'shared/panel',
        'pluginPath': '/repo/.gemini/plugins/shared',
        'status': 'SIDECAR_STATUS_RUNNING',
      },
      {
        'sidecarId': 'shared/legacy-panel',
        'status': 'SIDECAR_STATUS_RUNNING',
      },
    ]);
    expect(
      matchSidecars(ctrl, globalPlugin).map((s) => s.sidecarId),
      ['shared/legacy-panel'],
    );
  });
}
