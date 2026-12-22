import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';

class _PluginRpcController extends AgyController {
  _PluginRpcController({
    required super.backend,
    super.geminiConfigFile,
    Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
        handlers,
  }) : _handlers = handlers ?? {};

  final Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>
      _handlers;
  final List<(String method, Map<String, dynamic> body)> calls = [];

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    calls.add((method, Map<String, dynamic>.from(body)));
    final handler = _handlers[method];
    if (handler != null) return handler(body);
    return const {};
  }
}

Future<_PluginRpcController> _startedController({
  File? geminiConfigFile,
  ClientSettings? initialSettings,
  Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
      handlers,
}) async {
  final backend = FakeNativeBackend(
    serverState: 'running',
    initialSettings: initialSettings,
  );
  final ctrl = _PluginRpcController(
    backend: backend,
    geminiConfigFile: geminiConfigFile,
    handlers: handlers,
  );
  addTearDown(ctrl.dispose);
  await ctrl.initialize();
  return ctrl;
}

class _OfflineHttpClient implements HttpClient {
  @override
  set connectionTimeout(Duration? value) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    throw const SocketException('Offline in test');
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('Plugin & Marketplace Models', () {
    test('formatInstallCount and parseHexColorArgb handle edge cases', () {
      expect(formatInstallCount(0), '');
      expect(formatInstallCount(-5), '');
      expect(formatInstallCount(42), '42');
      expect(formatInstallCount(1500), '1.5k');
      expect(formatInstallCount(12000), '12k');
      expect(formatInstallCount(2400000), '2.4M');

      expect(parseHexColorArgb('#abc'), 0xFFAABBCC);
      expect(parseHexColorArgb('#1a73e8'), 0xFF1A73E8);
      expect(parseHexColorArgb('801A73E8'), 0x801A73E8);
      expect(parseHexColorArgb('not-a-color'), isNull);
      expect(parseHexColorArgb('#12'), isNull);
    });

    test('PluginItem parses full proto payload and defends resolvedLogoFilePath', () {
      final plugin = PluginItem.fromJson({
        'name': 'my-plugin',
        'displayName': 'My Plugin',
        'path': r'C:\Users\dev\.gemini\config\plugins\custom-install-dir',
        'description': 'Does useful things',
        'version': '2.1.0',
        'logo': 'assets/logo.png',
        'isGlobal': true,
        'isBuiltin': false,
        'author': {'name': 'Acme', 'url': 'https://acme.test'},
        'repository': {'type': 'git', 'url': 'https://github.com/acme/my-plugin'},
        'suggestedPrompts': ['p1', '', 'p2', 'p3', 'p4'],
        'skills': [
          {'name': 'run-check', 'displayName': 'Run Check', 'description': 'Checks repo'},
        ],
        'agents': [
          {'path': 'agents/reviewer.md', 'agent': {'name': 'reviewer', 'description': 'Reviews'}},
        ],
        'rules': [
          {'title': 'AGENTS.md', 'absolutePath': '/r/AGENTS.md', 'textMemory': {'content': 'Be brief'}},
        ],
        'mcpServers': [
          {
            'serverName': 'my-plugin_api',
            'originalServerName': 'api',
            'variables': [
              {'name': 'API_KEY', 'title': 'API Key', 'secret': true},
            ],
          },
        ],
        'hooksJson': '{"PreToolUse": []}',
        'sidecars': [
          {
            'sidecarId': 'custom-install-dir/panel',
            'config': {
              'displayName': 'Panel',
              'hasWebUi': true,
              'uiConfig': {
                'views': [
                  {
                    'entrypoint': 'SIDECAR_UI_ENTRYPOINT_AUX_PANE',
                    'path': '/panel',
                    'title': 'Panel',
                  },
                ],
              },
            },
          },
        ],
        'themes': [
          {
            'id': 'ocean',
            'label': 'Ocean',
            'mode': 'dark',
            'seeds': {'primary': '#0088cc', 'background': '#0a1014'},
          },
        ],
        'installedFrom': {
          'marketplace': 'official',
          'id': 'catalog-123',
          'version': '2.1.0',
        },
        'accounts': [
          {'account': 'alice@test', 'isAuthenticated': true, 'isDefault': true},
        ],
      });

      expect(plugin.effectiveDirName, 'custom-install-dir');
      expect(plugin.id, 'custom-install-dir');
      expect(plugin.effectiveDisplayName, 'My Plugin');
      expect(plugin.catalogId, 'catalog-123');
      expect(plugin.repository, 'https://github.com/acme/my-plugin');
      expect(plugin.suggestedPrompts, ['p1', 'p2', 'p3']);
      expect(plugin.hasHooks, isTrue);
      expect(plugin.hasMcpVariables, isTrue);
      expect(plugin.resolvedLogoFilePath, isNotNull);
      expect(plugin.resolvedLogoFilePath!.replaceAll('\\', '/'),
          endsWith('custom-install-dir/assets/logo.png'));
      expect(plugin.themes.single.primaryArgb, 0xFF0088CC);
      expect(plugin.sidecars.single.views.single.isAuxPane, isTrue);
      expect(plugin.effectiveAccountsCount, 1);
      expect(plugin.componentSummary, contains('skill'));
      expect(plugin.componentSummary, contains('MCP'));

      // Reject traversal, URLs, and absolute paths
      for (final badLogo in [
        '../../secret.png',
        'https://evil.test/logo.png',
        'file:///tmp/logo.png',
        '/etc/passwd.png',
        r'C:\Windows\logo.png',
        'assets/bad.exe',
      ]) {
        final bad = PluginItem.fromJson({
          'name': 'p',
          'path': '/tmp/plugins/p',
          'logo': badLogo,
        });
        expect(bad.resolvedLogoFilePath, isNull, reason: 'Should reject $badLogo');
      }
    });

    test('MarketplaceItem, Auth, Permissions, and SidecarStatusItem parse cleanly', () {
      final mItem = MarketplaceItem.fromJson({
        'id': 'cat-1',
        'displayName': 'Tasks App',
        'description': 'Board UI',
        'version': '1.0.0',
        'installCount': '4200',
        'plugin': {'hasHooks': true},
        'author': 'Google',
        'logo': 'https://example.test/tasks.png',
      });
      expect(mItem.kind, 'plugin');
      expect(mItem.installCount, 4200);
      expect(mItem.hasHooks, isTrue);
      expect(mItem.author.name, 'Google');
      expect(mItem.effectiveLogoUrl, 'https://example.test/tasks.png');

      final auth = PluginAuthProviderInfo.fromJson({
        'plugin': 'tasks',
        'provider': 'api_key',
        'type': 'apiKey',
        'connected': true,
        'accounts': [
          {'accountId': 'a1', 'identity': 'alice', 'label': 'work', 'isDefault': true},
        ],
      });
      expect(auth.isApiKeyOrSecret, isTrue);
      expect(auth.accounts.single.displayLabel, 'work');

      final grant = PluginPermissionGrantInfo.fromJson({
        'grant': 'command(git)',
        'plugin': 'tasks',
        'actionLabel': 'Run git',
        'scope': 'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL',
      });
      expect(grant.shortScope, 'Global');

      final sc = SidecarStatusItem.fromJson({
        'sidecarId': 'tasks/board',
        'status': 'SIDECAR_STATUS_RUNNING',
        'webPort': 8123,
        'config': {
          'displayName': 'Task Board',
          'hasWebUi': true,
          'uiConfig': {
            'views': [
              {'entrypoint': 'SIDECAR_UI_ENTRYPOINT_AUX_PANE', 'path': '/aux'},
            ],
          },
        },
      });
      expect(sc.isRunning, isTrue);
      expect(sc.shortStatus, 'Running');
      expect(sc.hasAuxPaneView, isTrue);
      expect(sc.resolvedViewUrl('/aux'), 'http://127.0.0.1:8123/aux');
    });

    test('ChatStep.fromJson parses mcpTool with McpAppView, args, and progress', () {
      final step = ChatStep.fromJson(7, {
        'type': 'CORTEX_STEP_TYPE_MCP_TOOL',
        'status': 'DONE',
        'mcpTool': {
          'serverName': 'tasks_server',
          'toolCall': {
            'serverName': 'tasks_server',
            'name': 'create_board',
            'argumentsJson': '{"title":"Sprint"}',
          },
          'progressMessage': 'Syncing',
          'progress': 1,
          'progressTotal': 2,
          'appView': {
            'resourceUri': 'ui://tasks/board.html',
            'callToolResultJson': jsonEncode({
              'content': [{'type': 'text', 'text': 'Board created'}],
              'structuredContent': {'boardId': 'b-1', 'count': 3},
            }),
            'entrypoints': [
              {'type': 'MCP_APP_ENTRYPOINT_TYPE_AUX_PANE', 'title': 'Tasks'},
            ],
          },
        },
      });
      expect(step.kind, ChatStepKind.mcpTool);
      expect(step.mcpServerName, 'tasks_server');
      expect(step.mcpToolName, 'create_board');
      expect(step.mcpToolArgsJson, '{"title":"Sprint"}');
      expect(step.mcpProgressMessage, 'Syncing');
      expect(step.mcpProgress, 1.0);
      expect(step.mcpProgressTotal, 2.0);
      expect(step.mcpAppView, isNotNull);
      expect(step.mcpAppView!.hasAuxPaneEntrypoint, isTrue);
      expect(step.mcpAppView!.auxPaneTitle, 'Tasks');
      expect(step.mcpAppView!.structuredContent?['boardId'], 'b-1');
      expect(step.mcpAppView!.textContent, 'Board created');
    });
  });

  group('AgyController Plugin RPC Engine', () {
    test('refreshPlugins sends active workspaceUris and toggles via Jetbox', () async {
      Map<String, dynamic>? writtenState;
      final ctrl = await _startedController(
        initialSettings: const ClientSettings(
          activeWorkspaceUri: 'file:///C:/repo',
        ),
        handlers: {
          'GetAllPlugins': (_) async => {
                'plugins': [
                  {
                    'name': 'alpha',
                    'displayName': 'Alpha',
                    'path': '/home/.gemini/config/plugins/alpha-dir',
                    'themes': [
                      {
                        'id': 'alpha-dark',
                        'label': 'Alpha Dark',
                        'mode': 'dark',
                        'seeds': {'primary': '#3366ff'},
                      },
                    ],
                  },
                ],
              },
          'JetboxReadUserConfig': (_) async => {
                'userConfig': {'plugins': <String, dynamic>{}},
              },
          'JetboxWriteState': (body) async {
            writtenState = body;
            return const {};
          },
        },
      );

      await ctrl.refreshPlugins();
      expect(
        ctrl.calls.where((c) => c.$1 == 'GetAllPlugins').last.$2['workspaceUris'],
        ['file:///C:/repo'],
      );
      final plugin = ctrl.plugins.single;
      expect(plugin.effectiveDirName, 'alpha-dir');

      final ok = await ctrl.togglePluginEnabled(plugin, false);
      expect(ok, isTrue);
      expect(
        ((writtenState?['userConfig'] as Map)['plugins'] as Map)['alpha-dir']['enabled'],
        isFalse,
      );
      expect(ctrl.plugins.single.enabled, isFalse);
    });

    test('togglePluginEnabled falls back atomically to config.json when Jetbox unavailable', () async {
      final tmp = await Directory.systemTemp.createTemp('repultion-cfg-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final cfg = File('${tmp.path}/config.json');
      await cfg.writeAsString(jsonEncode({
        'userSettings': {'enableTerminalSandbox': true},
        'plugins': {'other-plugin': {'enabled': true}},
      }));

      final ctrl = await _startedController(
        geminiConfigFile: cfg,
        handlers: {
          'JetboxReadUserConfig': (_) async => throw StateError('UNIMPLEMENTED'),
        },
      );
      const plugin = PluginItem(id: 'demo-dir', name: 'demo', enabled: true);
      final ok = await ctrl.togglePluginEnabled(plugin, false);
      expect(ok, isTrue);

      final saved = jsonDecode(await cfg.readAsString()) as Map<String, dynamic>;
      expect(saved['userSettings']['enableTerminalSandbox'], isTrue);
      expect(saved['plugins']['other-plugin']['enabled'], isTrue);
      expect(saved['plugins']['demo-dir']['enabled'], isFalse);
    });

    test('uninstallPlugin refuses built-ins and deletes user plugins', () async {
      final ctrl = await _startedController(
        handlers: {
          'DeletePlugin': (body) async => {'success': true},
        },
      );
      const builtin = PluginItem(id: 'swarm', name: 'swarm', isBuiltin: true);
      expect(await ctrl.uninstallPlugin(builtin), isFalse);
      expect(ctrl.calls.where((c) => c.$1 == 'DeletePlugin'), isEmpty);

      const userPlugin = PluginItem(id: 'user-dir', name: 'user', isBuiltin: false);
      expect(await ctrl.uninstallPlugin(userPlugin), isTrue);
      expect(
        ctrl.calls.where((c) => c.$1 == 'DeletePlugin').single.$2['pluginId'],
        'user-dir',
      );
    });

    test('installMarketplaceCustomization deduplicates concurrent installs and caches lookup', () async {
      final installGate = Completer<Map<String, dynamic>>();
      var installCalls = 0;
      var lookupCalls = 0;
      final ctrl = await _startedController(
        handlers: {
          'InstallCustomization': (_) {
            installCalls++;
            return installGate.future;
          },
          'GetMarketplaceCustomization': (_) async {
            lookupCalls++;
            return {
              'customization': {
                'id': 'cat-1',
                'displayName': 'Cached Plugin',
                'version': '1.0.0',
              },
            };
          },
        },
      );

      final f1 = ctrl.installMarketplaceCustomization('cat-1');
      final f2 = ctrl.installMarketplaceCustomization('cat-1');
      expect(ctrl.installingCatalogIds, contains('cat-1'));
      installGate.complete({'success': true});
      expect(await f1, isTrue);
      expect(await f2, isFalse);
      expect(installCalls, 1);
      expect(ctrl.installingCatalogIds, isEmpty);

      final r1 = await ctrl.lookupMarketplaceCustomization('cat-1');
      final r2 = await ctrl.lookupMarketplaceCustomization('cat-1');
      expect(r1.item?.displayName, 'Cached Plugin');
      expect(r2.item?.displayName, 'Cached Plugin');
      expect(lookupCalls, 1);
    });

    test('auth providers, permission grants, and active plugin theme work end-to-end', () async {
      final ctrl = await _startedController(
        handlers: {
          'GetAllPlugins': (_) async => {
                'plugins': [
                  {
                    'name': 'themed',
                    'path': '/p/themed',
                    'themes': [
                      {
                        'id': 'sunset',
                        'label': 'Sunset',
                        'mode': 'dark',
                        'seeds': {'primary': '#ff5500'},
                      },
                    ],
                  },
                ],
              },
          'ListPluginAuthProviders': (_) async => {
                'providers': [
                  {
                    'plugin': 'themed',
                    'provider': 'token',
                    'type': 'apiKey',
                    'connected': true,
                    'accounts': [
                      {'accountId': 'acc1', 'identity': 'bob', 'isDefault': false},
                    ],
                  },
                ],
              },
          'SignInPluginAuthProvider': (_) async => {'connected': true, 'accountId': 'acc1'},
          'SetDefaultPluginAuthAccount': (_) async => const {},
          'SetPluginAuthAccountLabel': (_) async => const {},
          'SignOutPluginAuthProvider': (_) async => const {},
          'ListPluginPermissionGrants': (_) async => {
                'grants': [
                  {
                    'grant': 'net(api.example.com)',
                    'plugin': 'themed',
                    'scope': 'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL',
                  },
                ],
              },
          'RevokePluginPermissionGrant': (_) async => const {},
        },
      );

      await ctrl.refreshPlugins();
      await ctrl.setActivePluginTheme('sunset');
      expect(ctrl.activePluginTheme?.id, 'sunset');
      expect(ctrl.activePluginTheme?.primaryArgb, 0xFFFF5500);
      await ctrl.setActivePluginTheme(null);
      expect(ctrl.activePluginTheme, isNull);

      final providers = await ctrl.refreshPluginAuthProviders('themed');
      expect(providers.single.provider, 'token');
      expect(
        await ctrl.signInPluginAuthWithSecret(
          plugin: 'themed',
          provider: 'token',
          secret: 's3cr3t',
        ),
        isTrue,
      );
      expect(
        await ctrl.setDefaultPluginAuthAccount(
          plugin: 'themed',
          provider: 'token',
          accountId: 'acc1',
        ),
        isTrue,
      );
      expect(
        await ctrl.setPluginAuthAccountLabel(
          plugin: 'themed',
          provider: 'token',
          accountId: 'acc1',
          label: 'prod',
        ),
        isTrue,
      );
      expect(
        await ctrl.signOutPluginAuthProvider(
          plugin: 'themed',
          provider: 'token',
          accountId: 'acc1',
        ),
        isTrue,
      );

      final grants = await ctrl.refreshPluginPermissionGrants('themed');
      expect(grants, hasLength(1));
      expect(await ctrl.revokePluginPermissionGrant(grants.single), isTrue);
    });

    test('loadMarketplace sets marketplaceError when LS and HTTP both fail', () async {
      await HttpOverrides.runZoned(() async {
        final ctrl = await _startedController(
          handlers: {
            'SearchMarketplace': (_) async => throw StateError('UNIMPLEMENTED'),
          },
        );
        await ctrl.loadMarketplace(force: true);
        expect(ctrl.marketplaceLoading, isFalse);
        expect(ctrl.marketplaceItems, isEmpty);
        expect(ctrl.marketplaceError, isNotNull);
      }, createHttpClient: (_) => _OfflineHttpClient());
    });

    test('Round 4: _writeExtensionConfig does not fall back to disk on JetboxWriteState timeout', () async {
      final tmp = Directory.systemTemp.createTempSync('repultion-cfg-');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final cfg = File('${tmp.path}/config.json')
        ..writeAsStringSync(jsonEncode({'plugins': {'demo': {'enabled': true}}}));
      final ctrl = await _startedController(
        geminiConfigFile: cfg,
        handlers: {
          'JetboxReadUserConfig': (_) async => {
                'userConfig': {'plugins': {'demo': {'enabled': true}}},
              },
          'JetboxWriteState': (_) async => throw TimeoutException('write timed out'),
        },
      );
      final saved = await ctrl.togglePluginEnabled(
        const PluginItem(name: 'demo', dirName: 'demo', enabled: true),
        false,
      );
      expect(saved, isFalse);
      final disk = jsonDecode(cfg.readAsStringSync()) as Map<String, dynamic>;
      expect((disk['plugins'] as Map)['demo']['enabled'], isTrue);
    });

    test('Round 4: FormatException from corrupt config does not leak secret into lastError', () async {
      final tmp = Directory.systemTemp.createTempSync('repultion-secret-');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      const secret = 'SUPER_SECRET_MCP_TOKEN_987654';
      final cfg = File('${tmp.path}/config.json')
        ..writeAsStringSync('{"plugins":{"demo":{"token":"$secret"');
      final ctrl = await _startedController(
        geminiConfigFile: cfg,
        handlers: {
          'JetboxReadUserConfig': (_) async => throw StateError('UNIMPLEMENTED'),
        },
      );
      final ok = await ctrl.togglePluginEnabled(
        const PluginItem(name: 'demo', dirName: 'demo', enabled: true),
        false,
      );
      expect(ok, isFalse);
      expect(ctrl.lastError ?? '', isNot(contains(secret)));
    });

    test('Round 4: savePluginMcpVariables avoids double-prefixing and honors liveServerName', () async {
      final refreshed = <String>[];
      final ctrl = await _startedController(
        handlers: {
          'JetboxReadUserConfig': (_) async => {'userConfig': <String, dynamic>{}},
          'JetboxWriteState': (_) async => {'success': true},
          'RefreshMcpServers': (body) async {
            refreshed.add(body['serverName']?.toString() ?? '');
            return const {};
          },
        },
      );
      const plugin = PluginItem(name: 'acme', dirName: 'acme-dir');
      expect(await ctrl.savePluginMcpVariables(plugin, 'acme_api', {'KEY': '1'}), isTrue);
      expect(
        await ctrl.savePluginMcpVariables(
          plugin,
          'api',
          {'KEY': '2'},
          liveServerName: 'custom_live_api',
        ),
        isTrue,
      );
      expect(refreshed, ['acme_api', 'custom_live_api']);
    });

    test('Round 4: findPluginByKey prioritizes exact effectiveDirName over another plugin name', () async {
      final ctrl = await _startedController(
        handlers: {
          'GetAllPlugins': (_) async => {
                'plugins': [
                  {'name': 'target', 'path': '/p/other-dir'},
                  {'name': 'display', 'path': '/p/target'},
                ],
              },
        },
      );
      await ctrl.refreshPlugins();
      expect(ctrl.findPluginByKey('target')?.effectiveDirName, 'target');
    });

    test('Round 4: loadMarketplace clears stale items on changed query and surfaces error', () async {
      await HttpOverrides.runZoned(() async {
        var fail = false;
        final ctrl = await _startedController(
          handlers: {
            'SearchMarketplace': (body) async {
              if (fail) throw StateError('query B failed');
              return {
                'items': [
                  {'id': 'a-item', 'displayName': 'Alpha'},
                ],
              };
            },
          },
        );
        await ctrl.loadMarketplace(query: 'alpha', force: true);
        expect(ctrl.marketplaceItems.map((i) => i.id), ['a-item']);
        fail = true;
        await ctrl.loadMarketplace(query: 'beta', force: true);
        expect(ctrl.marketplaceItems, isEmpty);
        expect(ctrl.marketplaceError, isNotNull);
      }, createHttpClient: (_) => _OfflineHttpClient());
    });

    test('Round 4: installMarketplaceCustomization deduplicates case-insensitively', () async {
      final gate = Completer<Map<String, dynamic>>();
      final installIds = <String>[];
      final ctrl = await _startedController(
        handlers: {
          'InstallCustomization': (body) async {
            installIds.add(body['id']?.toString() ?? '');
            return gate.future;
          },
        },
      );
      final first = ctrl.installMarketplaceCustomization('Acme/Tool');
      final second = await ctrl.installMarketplaceCustomization('acme/tool');
      expect(second, isFalse);
      expect(ctrl.isInstallingCatalogId('ACME/TOOL'), isTrue);
      gate.complete({'success': true});
      expect(await first, isTrue);
      expect(installIds, ['Acme/Tool']);
      expect(ctrl.isInstallingCatalogId('acme/tool'), isFalse);
    });

    test('Round 4: activePluginTheme excludes forceDisabled and clears on disable', () async {
      final ctrl = await _startedController(
        handlers: {
          'JetboxReadUserConfig': (_) async => {'userConfig': <String, dynamic>{}},
          'JetboxWriteState': (_) async => {'success': true},
          'GetAllPlugins': (_) async => {
                'plugins': [
                  {
                    'name': 'themed',
                    'path': '/p/themed',
                    'enabled': true,
                    'themes': [
                      {'id': 't1', 'label': 'T1', 'mode': 'dark'},
                    ],
                  },
                ],
              },
        },
      );
      await ctrl.refreshPlugins();
      await ctrl.setActivePluginTheme('t1');
      expect(ctrl.activePluginTheme?.id, 't1');
      expect(
        await ctrl.togglePluginEnabled(ctrl.plugins.single, false),
        isTrue,
      );
      expect(ctrl.activePluginTheme, isNull);
      expect(ctrl.settings.activePluginThemeId, isNull);
    });

    test('Round 4: SidecarStatusItem.resolvedViewUrl splits query/fragment and rejects //host', () {
      const sidecar = SidecarStatusItem(
        sidecarId: 'demo',
        baseUrl: 'http://127.0.0.1:4123/app',
        webPort: 4123,
      );
      expect(
        sidecar.resolvedViewUrl('/board?tab=2#top'),
        'http://127.0.0.1:4123/app/board?tab=2#top',
      );
      expect(sidecar.resolvedViewUrl('//evil.example/steal'), isNull);
      expect(sidecar.resolvedViewUrl('https://evil.example/steal'), isNull);
    });

    test('MCP helpers split plugin vs user servers and guard ToggleMcpServer', () async {
      final ctrl = await _startedController(
        handlers: {
          'GetAllPlugins': (_) async => {
            'plugins': [
              {
                'name': 'context7',
                'displayName': 'Context7',
                'path': '/plugins/context7',
                'enabled': true,
                'mcpServers': [
                  {
                    'serverName': 'context7_context7',
                    'originalServerName': 'context7',
                  },
                ],
              },
            ],
          },
          'GetMcpServerStates': (_) async => {
            'states': [
              {
                'spec': {'serverName': 'context7_context7', 'disabled': false},
                'status': 'CONNECTED',
              },
              {
                'spec': {'serverName': 'custom_user_mcp', 'disabled': false},
                'status': 'CONNECTED',
              },
            ],
          },
          'ToggleMcpServer': (body) async {
            if (body['serverName'] == 'missing_mcp') {
              throw StateError('server "missing_mcp" not found in config');
            }
            return const {};
          },
        },
      );
      await ctrl.refreshPlugins();
      await ctrl.refreshMcpServers();

      expect(ctrl.isPluginMcpServer('context7_context7'), isTrue);
      expect(ctrl.isPluginMcpServer('custom_user_mcp'), isFalse);
      expect(ctrl.pluginMcpServers.map((s) => s.name), ['context7_context7']);
      expect(ctrl.userMcpServers.map((s) => s.name), ['custom_user_mcp']);

      await ctrl.toggleMcpServer('context7_context7', false);
      expect(ctrl.calls.where((c) => c.$1 == 'ToggleMcpServer'), isEmpty);
      expect(ctrl.inAppNotice, contains('Context7'));

      ctrl.clearInAppNotice();
      await ctrl.toggleMcpServer('custom_user_mcp', false);
      expect(
        ctrl.calls.where((c) => c.$1 == 'ToggleMcpServer').single.$2,
        {'serverName': 'custom_user_mcp', 'enable': false},
      );

      await ctrl.toggleMcpServer('missing_mcp', false);
      expect(ctrl.inAppNotice, contains('mcp_config.json'));
    });

    test('refreshSlashCommands waits for models and sends cascadeConfig on model/workspace changes', () async {
      var modelsReady = false;
      final ctrl = await _startedController(
        handlers: {
          'GetCascadeModelConfigData': (_) async => modelsReady
              ? {
                  'clientModelConfigs': [
                    {
                      'modelId': 'gemini-4-neon',
                      'label': 'Gemini 4 Neon',
                      'modelOrAlias': {'model': 'MODEL_GEMINI_4_NEON'},
                      'isRecommended': true,
                    },
                    {
                      'modelId': 'gemini-4-flash',
                      'label': 'Gemini 4 Flash',
                      'modelOrAlias': {'model': 'MODEL_GEMINI_4_FLASH'},
                    },
                  ],
                }
              : const <String, dynamic>{},
          'GetSlashCommands': (_) async => {
            'commands': [
              {'name': 'plan', 'description': 'Create a plan'},
            ],
          },
        },
      );

      ctrl.calls.clear();
      await ctrl.refreshSlashCommands();
      expect(ctrl.calls.where((c) => c.$1 == 'GetSlashCommands'), isEmpty);

      modelsReady = true;
      await ctrl.refreshModels();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final initialCalls = ctrl.calls
          .where((c) => c.$1 == 'GetSlashCommands')
          .toList();
      expect(initialCalls, hasLength(1));
      expect(
        ((initialCalls.single.$2['cascadeConfig'] as Map)['plannerConfig']
            as Map)['requestedModel'],
        {'model': 'MODEL_GEMINI_4_NEON'},
      );
      expect(ctrl.slashCommands.map((c) => c.name), ['/plan']);

      ctrl.selectModel(ctrl.models.last);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final afterModelCalls = ctrl.calls
          .where((c) => c.$1 == 'GetSlashCommands')
          .toList();
      expect(afterModelCalls, hasLength(2));
      expect(
        ((afterModelCalls.last.$2['cascadeConfig'] as Map)['plannerConfig']
            as Map)['requestedModel'],
        {'model': 'MODEL_GEMINI_4_FLASH'},
      );

      await ctrl.openWorkspace('/tmp/sample-workspace');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final afterWorkspaceCalls = ctrl.calls
          .where((c) => c.$1 == 'GetSlashCommands')
          .toList();
      expect(afterWorkspaceCalls.length, greaterThanOrEqualTo(3));
    });
  });
}
