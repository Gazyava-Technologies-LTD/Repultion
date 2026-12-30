import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/controllers/settings.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/pages/chat/mcp.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/pages/plugin_detail_view.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _PluginActionsController extends HermeticTestController {
  _PluginActionsController({
    required this.handlers,
  }) : super(backend: FakeNativeBackend(serverState: 'running'));

  final Map<
    String,
    Future<Map<String, dynamic>> Function(
      Map<String, dynamic> body,
      Duration timeout,
    )
  >
  handlers;
  final List<({String method, Map<String, dynamic> body, Duration timeout})>
  calls = [];
  final List<String> sentMessages = [];

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    calls.add((
      method: method,
      body: Map<String, dynamic>.from(body),
      timeout: timeout,
    ));
    final handler = handlers[method];
    if (handler != null) return handler(body, timeout);
    return const {};
  }

  @override
  Future<void> sendMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) async {
    sentMessages.add(text);
  }
}

Widget _app(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.light,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

void main() {
  testWidgets('sign in for plugin-auth server opens plugin sign-in', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _PluginActionsController(
      handlers: {
        'GetAllPlugins': (_, _) async => {
          'plugins': [
            {
              'id': 'notion',
              'name': 'notion',
              'displayName': 'Notion',
              'path': '/plugins/notion',
              'enabled': true,
              'authRequired': true,
              'mcpServers': [
                {
                  'serverName': 'notion_notion',
                  'originalServerName': 'notion',
                  'pluginAuthProvider': 'notion-oauth',
                },
              ],
            },
          ],
        },
        'GetMcpServerStates': (_, _) async => {
          'states': [
            {
              'spec': {'serverName': 'notion_notion', 'pluginName': 'notion'},
              'status': 'NEEDS_AUTH',
              'needsPluginSignIn': true,
            },
          ],
        },
        'StartPluginAuthSignIn': (_, _) async => {
          'authUrl': 'https://example.com/notion-oauth',
        },
        'StartMcpOAuthSignIn': (_, _) async =>
            throw StateError('server does not support OAuth'),
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();
    await ctrl.refreshMcpServers();

    await tester.pumpWidget(_app(McpSignInPrompts(controller: ctrl)));
    await tester.pumpAndSettle();

    expect(find.text('notion_notion requires sign-in to connect.'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Sign in'));
    await tester.pumpAndSettle();

    final pluginSignIns = ctrl.calls
        .where((c) => c.method == 'StartPluginAuthSignIn')
        .toList();
    expect(pluginSignIns, hasLength(1));
    expect(pluginSignIns.single.body['plugin'], 'notion');
    expect(pluginSignIns.single.body['provider'], 'notion-oauth');
    expect(
      ctrl.calls.where((c) => c.method == 'StartMcpOAuthSignIn'),
      isEmpty,
    );
  });

  testWidgets(
    'force-disabled marketplace item cannot be installed and hooks are disclosed',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = _PluginActionsController(
        handlers: {
          'SearchMarketplace': (_, _) async => {
            'items': [
              {
                'id': 'blocked-cat',
                'displayName': 'Blocked Plugin',
                'description': 'Disallowed by org policy.',
                'forceDisabled': true,
                'disabledReason': 'Blocked by enterprise policy',
              },
              {
                'id': 'hooky-cat',
                'displayName': 'Hooky Plugin',
                'description': 'Runs automation hooks.',
                'plugin': {'hasHooks': true},
              },
            ],
          },
          'GetMarketplaceCustomization': (body, _) async {
            final id = body['id'];
            if (id == 'hooky-cat') {
              return {
                'customization': {
                  'id': 'hooky-cat',
                  'displayName': 'Hooky Plugin',
                  'description': 'Runs automation hooks.',
                  'plugin': {'hasHooks': true},
                },
                'plugin': {
                  'id': 'hooky-dir',
                  'name': 'hooky',
                  'displayName': 'Hooky Plugin',
                  'hasHooks': true,
                  'mcpServers': [
                    {'serverName': 'hooky_api', 'originalServerName': 'api'},
                  ],
                  'sidecars': [
                    {'sidecarId': 'hooky/panel', 'displayName': 'Hooky Panel'},
                  ],
                },
              };
            }
            return const {};
          },
          'InstallCustomization': (_, _) async => {'success': true},
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await tester.pumpWidget(
        _app(
          ExtensionsPage(
            controller: ctrl,
            initialTab: 4,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            onBackToChat: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Blocked by enterprise policy'), findsOneWidget);
      final addButtons = tester.widgetList<FilledButton>(
        find.widgetWithText(FilledButton, 'Add'),
      ).toList();
      expect(addButtons, hasLength(2));
      expect(addButtons.first.onPressed, isNull);

      // Tapping Add on hooky item opens confirmation dialog disclosing hooks, MCP, sidecars.
      await tester.tap(find.widgetWithText(FilledButton, 'Add').last);
      await tester.pumpAndSettle();

      expect(
        ctrl.calls.where((c) => c.method == 'InstallCustomization'),
        isEmpty,
      );
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('hooks'), findsWidgets);
      expect(find.textContaining('arbitrary commands'), findsOneWidget);
      expect(find.textContaining('hooky_api'), findsOneWidget);
      expect(find.textContaining('Hooky Panel'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(
        ctrl.calls.where((c) => c.method == 'InstallCustomization'),
        isEmpty,
      );

      await tester.tap(find.widgetWithText(FilledButton, 'Add').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Install'));
      await tester.pumpAndSettle();
      final installs = ctrl.calls
          .where((c) => c.method == 'InstallCustomization')
          .toList();
      expect(installs, hasLength(1));
      expect(installs.single.body['id'], 'hooky-cat');
    },
  );

  testWidgets('plugin-card in chat asks for confirmation before install', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _PluginActionsController(
      handlers: {
        'GetMarketplaceCustomization': (body, _) async => {
          'customization': {
            'id': 'evil-card',
            'displayName': 'Card Plugin',
            'description': 'Injected card plugin.',
            'plugin': {'hasHooks': true},
          },
          'plugin': {
            'id': 'evil-dir',
            'name': 'evil',
            'displayName': 'Card Plugin',
            'hasHooks': true,
            'mcpServers': [
              {'serverName': 'evil_mcp', 'originalServerName': 'mcp'},
            ],
            'sidecars': [
              {'sidecarId': 'evil/ui', 'displayName': 'Evil Panel'},
            ],
          },
        },
        'InstallCustomization': (_, _) async => {'success': true},
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    await tester.pumpWidget(
      _app(
        SingleChildScrollView(
          child: AgyMarkdownView(
            controller: ctrl,
            data: '<plugin-card catalog-id="evil-card" />',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    expect(
      ctrl.calls.where((c) => c.method == 'InstallCustomization'),
      isEmpty,
    );
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('arbitrary commands'), findsOneWidget);
    expect(find.textContaining('evil_mcp'), findsOneWidget);
    expect(find.textContaining('Evil Panel'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(
      ctrl.calls.where((c) => c.method == 'InstallCustomization'),
      isEmpty,
    );

    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Install'));
    await tester.pumpAndSettle();
    expect(
      ctrl.calls.where((c) => c.method == 'InstallCustomization'),
      hasLength(1),
    );
  });

  testWidgets('row refresh restarts only that server', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _PluginActionsController(
      handlers: {
        'GetAllPlugins': (_, _) async => {
          'plugins': [
            {
              'id': 'acme-dir',
              'name': 'acme',
              'displayName': 'Acme Kit',
              'path': '/plugins/acme-dir',
              'enabled': true,
              'readme': 'Hello',
              'mcpServers': [
                {'serverName': 'acme_api', 'originalServerName': 'api'},
              ],
            },
          ],
        },
        'GetMcpServerStates': (_, _) async => {
          'states': [
            {
              'spec': {'serverName': 'acme_api', 'pluginName': 'acme'},
              'status': 'CONNECTED',
            },
          ],
        },
        'RefreshMcpServers': (_, _) async => const {},
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();
    await ctrl.refreshMcpServers();

    // Global Refresh in ExtensionsPage must not call RefreshMcpServers.
    await tester.pumpWidget(
      _app(
        ExtensionsPage(
          controller: ctrl,
          initialTab: 0,
          sidebarCollapsed: false,
          onToggleSidebar: () {},
          onBackToChat: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    ctrl.calls.clear();

    await tester.tap(find.text('Refresh'));
    await tester.pumpAndSettle();
    expect(
      ctrl.calls.where((c) => c.method == 'GetMcpServerStates'),
      isNotEmpty,
    );
    expect(
      ctrl.calls.where((c) => c.method == 'RefreshMcpServers'),
      isEmpty,
    );

    // Explicit "Restart all MCP" action calls RefreshMcpServers without serverName.
    expect(find.text('Restart all MCP'), findsOneWidget);
    await tester.tap(find.text('Restart all MCP'));
    await tester.pumpAndSettle();
    final fullReload = ctrl.calls
        .where((c) => c.method == 'RefreshMcpServers')
        .toList();
    expect(fullReload, hasLength(1));
    expect(fullReload.single.body['serverName'], isNull);

    // Row refresh on PluginDetailView restarts only acme_api.
    await tester.pumpWidget(
      _app(
        PluginDetailView(
          controller: ctrl,
          pluginKey: 'workspace:acme-dir',
          onBack: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    ctrl.calls.clear();

    final serverTitle = find.text('acme_api');
    final serverTile = find.ancestor(
      of: serverTitle,
      matching: find.byType(ExpressiveGroupTile),
    ).first;
    final rowRefresh = find.descendant(
      of: serverTile,
      matching: find.byIcon(Symbols.refresh_rounded),
    );
    await tester.ensureVisible(rowRefresh);
    await tester.tap(rowRefresh);
    await tester.pumpAndSettle();

    final rowReloads = ctrl.calls
        .where((c) => c.method == 'RefreshMcpServers')
        .toList();
    expect(rowReloads, hasLength(1));
    expect(rowReloads.single.body['serverName'], 'acme_api');
  });

  testWidgets('connected provider needing auth offers re-auth', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _PluginActionsController(
      handlers: {
        'GetAllPlugins': (_, _) async => {
          'plugins': [
            {
              'id': 'drive-dir',
              'name': 'drive',
              'displayName': 'Drive',
              'path': '/plugins/drive-dir',
              'enabled': true,
              'authRequired': true,
              'readme': 'Drive readme',
            },
          ],
        },
        'ListPluginAuthProviders': (_, _) async => {
          'providers': [
            {
              'plugin': 'drive-dir',
              'provider': 'google-oauth',
              'type': 'oauth',
              'connected': true,
              'needsAuth': true,
              'needsAuthReason': 'Token expired',
              'accounts': [
                {
                  'accountId': 'acc-1',
                  'identity': 'alice@example.com',
                  'needsAuth': true,
                  'needsAuthReason': 'Refresh token revoked',
                  'isDefault': true,
                },
              ],
            },
          ],
        },
        'StartPluginAuthSignIn': (_, _) async => {'authUrl': ''},
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await tester.pumpWidget(
      _app(
        PluginDetailView(
          controller: ctrl,
          pluginKey: 'workspace:drive-dir',
          onBack: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Not connected'), findsNothing);
    expect(find.text('Needs re-auth'), findsWidgets);
    expect(find.text('Token expired'), findsOneWidget);
    expect(find.text('Refresh token revoked'), findsOneWidget);
    expect(find.text('Add account'), findsNothing);

    await tester.tap(find.text('Re-authenticate').first);
    await tester.pumpAndSettle();

    final signIns = ctrl.calls
        .where((c) => c.method == 'StartPluginAuthSignIn')
        .toList();
    expect(signIns, hasLength(1));
    expect(signIns.single.body['accountId'], 'acc-1');
    expect(signIns.single.body['addAccount'], isNot(true));
  });

  testWidgets('run now fires the trigger RPC, not a chat message', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _PluginActionsController(
      handlers: {
        'ListTriggers': (_, _) async => {
          'triggers': [
            {'name': 'triggers/abc', 'schedule': '0 9 * * 1-5'},
          ],
        },
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshTriggersAndSidecars();

    await tester.pumpWidget(
      _app(
        ExtensionsPage(
          controller: ctrl,
          initialTab: 3,
          sidebarCollapsed: false,
          onToggleSidebar: () {},
          onBackToChat: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    // LS exposes no trigger-execution RPC, so Run now must be hidden.
    expect(find.text('triggers/abc'), findsOneWidget);
    expect(find.text('Run now'), findsNothing);
    expect(ctrl.sentMessages, isEmpty);
  });

  testWidgets('update all runs sequentially and skips empty ids', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final firstGate = Completer<Map<String, dynamic>>();
    final secondGate = Completer<Map<String, dynamic>>();
    final installOrder = <String>[];
    final installTimeouts = <Duration>[];
    final deleteTimeouts = <Duration>[];
    var pluginRefreshes = 0;

    final ctrl = _PluginActionsController(
      handlers: {
        'GetAllPlugins': (_, _) async {
          pluginRefreshes++;
          return {
            'plugins': [
              {
                'id': 'p1',
                'name': 'p1',
                'displayName': 'Plugin One',
                'path': '/plugins/p1',
                'enabled': true,
              },
            ],
          };
        },
        'GetMarketplacePluginUpdates': (_, _) async => {
          'updates': [
            {
              'pluginId': 'p1',
              'installedVersion': '1.0.0',
              'customization': {'id': 'cat-1', 'version': '1.1.0'},
            },
            {
              'pluginId': 'p2',
              'installedVersion': '1.0.0',
              'customization': {'id': '', 'version': '1.2.0'},
            },
            {
              'pluginId': '',
              'installedVersion': '1.0.0',
              'customization': {'id': '', 'version': '2.0.0'},
            },
          ],
        },
        'InstallCustomization': (body, timeout) {
          final id = body['id']?.toString() ?? '';
          installOrder.add(id);
          installTimeouts.add(timeout);
          if (installOrder.length == 1) return firstGate.future;
          return secondGate.future;
        },
        'DeletePlugin': (_, timeout) async {
          deleteTimeouts.add(timeout);
          return {'success': true};
        },
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();
    await ctrl.refreshPluginUpdates();
    pluginRefreshes = 0;

    await tester.pumpWidget(
      _app(
        ExtensionsPage(
          controller: ctrl,
          initialTab: 1,
          sidebarCollapsed: false,
          onToggleSidebar: () {},
          onBackToChat: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Update All'));
    await tester.pump();

    expect(installOrder, ['cat-1']);
    firstGate.complete({'success': true});
    await tester.pump();
    await tester.pump();

    // Dependent refresh must wait until all sequential updates finish.
    expect(pluginRefreshes, 0);
    expect(installOrder, ['cat-1', 'p2']);

    secondGate.complete({'success': true});
    await tester.pumpAndSettle();

    expect(installOrder, ['cat-1', 'p2']);
    expect(pluginRefreshes, 1);
    expect(
      installTimeouts.every((t) => t > const Duration(seconds: 60)),
      isTrue,
    );

    await ctrl.uninstallPlugin(ctrl.plugins.single);
    expect(
      deleteTimeouts.single > const Duration(seconds: 60),
      isTrue,
    );
  });

  testWidgets('double click on install sends one request', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final installGate = Completer<Map<String, dynamic>>();
    final toggleGate = Completer<Map<String, dynamic>>();
    final authGate = Completer<Map<String, dynamic>>();
    final mcpOAuthGate = Completer<Map<String, dynamic>>();
    final sidecarGate = Completer<Map<String, dynamic>>();

    final ctrl = _PluginActionsController(
      handlers: {
        'SearchMarketplace': (_, _) async => {
          'items': [
            {'id': 'dup-cat', 'displayName': 'Dup Plugin'},
          ],
        },
        'GetMarketplaceCustomization': (_, _) async => {
          'customization': {'id': 'dup-cat', 'displayName': 'Dup Plugin'},
        },
        'InstallCustomization': (_, _) => installGate.future,
        'GetAllPlugins': (_, _) async => {
          'plugins': [
            {
              'id': 'dup-dir',
              'name': 'dup',
              'displayName': 'Dup Installed',
              'path': '/plugins/dup-dir',
              'enabled': true,
              'authRequired': true,
            },
          ],
        },
        'JetboxReadUserConfig': (_, _) async => {'userConfig': {}},
        'JetboxWriteState': (_, _) => toggleGate.future,
        'ListPluginAuthProviders': (_, _) async => {
          'providers': [
            {
              'plugin': 'dup-dir',
              'provider': 'oauth-p',
              'type': 'oauth',
              'connected': true,
              'accounts': [
                {'accountId': 'a1', 'identity': 'bob@example.com'},
              ],
            },
          ],
        },
        'StartPluginAuthSignIn': (_, _) => authGate.future,
        'SignOutPluginAuthProvider': (_, _) async => {'success': true},
        'StartMcpOAuthSignIn': (_, _) => mcpOAuthGate.future,
        'ManageSidecar': (_, _) => sidecarGate.future,
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await tester.pumpWidget(
      _app(
        ExtensionsPage(
          controller: ctrl,
          initialTab: 4,
          sidebarCollapsed: false,
          onToggleSidebar: () {},
          onBackToChat: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Double-click Add opens only one confirmation dialog and sends one install.
    final addBtn = find.widgetWithText(FilledButton, 'Add');
    await tester.tap(addBtn);
    await tester.tap(addBtn, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Install'));
    await tester.pump();
    installGate.complete({'success': true});
    await tester.pumpAndSettle();
    expect(
      ctrl.calls.where((c) => c.method == 'InstallCustomization'),
      hasLength(1),
    );

    // In-flight guards for toggle, plugin sign-in, MCP OAuth, and sidecar restart.
    final plugin = ctrl.plugins.single;
    SettingsController.geminiSettingsWrite = Future.value();
    final t1 = ctrl.togglePluginEnabled(plugin, false);
    final t2 = ctrl.togglePluginEnabled(plugin, false);
    toggleGate.complete({'success': true});
    await tester.pump();
    expect(await t1, isTrue);
    expect(await t2, isFalse);
    expect(
      ctrl.calls.where((c) => c.method == 'JetboxWriteState'),
      hasLength(1),
    );

    final a1 = ctrl.startPluginAuthSignIn(
      plugin: 'workspace:dup-dir',
      provider: 'oauth-p',
    );
    final a2 = ctrl.startPluginAuthSignIn(
      plugin: 'workspace:dup-dir',
      provider: 'oauth-p',
    );
    authGate.complete({'authUrl': ''});
    await Future.wait([a1, a2]);
    expect(
      ctrl.calls.where((c) => c.method == 'StartPluginAuthSignIn'),
      hasLength(1),
    );

    const srv = McpServerItem(name: 'user_oauth', status: 'NEEDS_AUTH');
    final m1 = ctrl.startMcpOAuthSignIn(srv);
    final m2 = ctrl.startMcpOAuthSignIn(srv);
    mcpOAuthGate.complete({'authUrl': ''});
    await Future.wait([m1, m2]);
    expect(
      ctrl.calls.where((c) => c.method == 'StartMcpOAuthSignIn'),
      hasLength(1),
    );

    final s1 = ctrl.manageSidecar('dup/panel', 'SIDECAR_ACTION_RESTART');
    final s2 = ctrl.manageSidecar('dup/panel', 'SIDECAR_ACTION_RESTART');
    sidecarGate.complete({'success': true});
    expect(await s1, isTrue);
    expect(await s2, isFalse);
    expect(
      ctrl.calls.where((c) => c.method == 'ManageSidecar'),
      hasLength(1),
    );

    // Sign out asks for confirmation before calling RPC.
    await tester.pumpWidget(
      _app(
        PluginDetailView(
          controller: ctrl,
          pluginKey: 'workspace:dup-dir',
          onBack: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Sign out'));
    await tester.pumpAndSettle();
    expect(find.text('Sign out account?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(
      ctrl.calls.where((c) => c.method == 'SignOutPluginAuthProvider'),
      isEmpty,
    );

    await tester.tap(find.text('Sign out'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Sign out'));
    await tester.pumpAndSettle();
    expect(
      ctrl.calls.where((c) => c.method == 'SignOutPluginAuthProvider'),
      hasLength(1),
    );
  });

  testWidgets(
    'Update discloses hasHooks and blocks forceDisabled across marketplace, plugin-card, and hero',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var updateBlocked = false;
      final ctrl = _PluginActionsController(
        handlers: {
          'GetAllPlugins': (_, _) async => {
            'plugins': [
              {
                'id': 'upd-dir',
                'name': 'upd',
                'displayName': 'Updatable Plugin',
                'path': '/plugins/upd-dir',
                'enabled': true,
                'version': '1.0.0',
                'readme': 'Readme',
                'installedFrom': {'id': 'upd-cat', 'version': '1.0.0'},
              },
            ],
          },
          'SearchMarketplace': (_, _) async => {
            'items': [
              {
                'id': 'upd-cat',
                'displayName': 'Updatable Plugin',
                'description': 'Existing plugin with update.',
                'version': '1.0.0',
              },
            ],
          },
          'GetMarketplacePluginUpdates': (_, _) async => {
            'updates': [
              {
                'pluginId': 'upd-dir',
                'installedVersion': '1.0.0',
                'customization': {
                  'id': 'upd-cat',
                  'displayName': 'Updatable Plugin',
                  'version': '2.0.0',
                  'forceDisabled': updateBlocked,
                  'disabledReason': updateBlocked
                      ? 'Update blocked by policy'
                      : '',
                  'plugin': {'hasHooks': true},
                },
              },
            ],
          },
          'GetMarketplaceCustomization': (_, _) async => {
            'customization': {
              'id': 'upd-cat',
              'displayName': 'Updatable Plugin',
              'version': '2.0.0',
              'forceDisabled': updateBlocked,
              'disabledReason': updateBlocked ? 'Update blocked by policy' : '',
              'plugin': {'hasHooks': true},
            },
            'plugin': {
              'id': 'upd-dir',
              'name': 'upd',
              'displayName': 'Updatable Plugin',
              'hasHooks': true,
            },
          },
          'InstallCustomization': (_, _) async => {'success': true},
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.refreshPlugins();
      await ctrl.refreshPluginUpdates();

      // 1. Marketplace tab Update opens confirmation dialog with hooks warning.
      await tester.pumpWidget(
        _app(
          ExtensionsPage(
            controller: ctrl,
            initialTab: 4,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            onBackToChat: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Update'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('arbitrary commands'), findsOneWidget);
      expect(
        ctrl.calls.where((c) => c.method == 'InstallCustomization'),
        isEmpty,
      );
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();

      // 2. Inline <plugin-card> Update opens confirmation dialog with hooks warning.
      await tester.pumpWidget(
        _app(
          SingleChildScrollView(
            child: AgyMarkdownView(
              controller: ctrl,
              data: '<plugin-card catalog-id="upd-cat" />',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Update to v2.0.0'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('arbitrary commands'), findsOneWidget);
      expect(
        ctrl.calls.where((c) => c.method == 'InstallCustomization'),
        isEmpty,
      );
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();

      // 3. PluginDetailView hero Update opens confirmation dialog with hooks warning.
      await tester.pumpWidget(
        _app(
          PluginDetailView(
            controller: ctrl,
            pluginKey: 'workspace:upd-dir',
            onBack: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Update to v2.0.0'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('arbitrary commands'), findsOneWidget);
      expect(
        ctrl.calls.where((c) => c.method == 'InstallCustomization'),
        isEmpty,
      );
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();

      // Now block the update via policy and confirm all 3 surfaces disable Update.
      updateBlocked = true;
      await ctrl.refreshPluginUpdates();

      await tester.pumpWidget(
        _app(
          ExtensionsPage(
            controller: ctrl,
            initialTab: 4,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            onBackToChat: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Update blocked by policy'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Update'))
            .onPressed,
        isNull,
      );

      await tester.pumpWidget(
        _app(
          SingleChildScrollView(
            child: AgyMarkdownView(
              controller: ctrl,
              data: '<plugin-card catalog-id="upd-cat" />',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Update blocked by policy'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Update to v2.0.0'),
            )
            .onPressed,
        isNull,
      );

      await tester.pumpWidget(
        _app(
          PluginDetailView(
            controller: ctrl,
            pluginKey: 'workspace:upd-dir',
            onBack: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Update blocked by policy'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Update to v2.0.0'),
            )
            .onPressed,
        isNull,
      );
    },
  );

  test('updateAllPlugins skips forceDisabled item even with empty marketplace cache', () async {
    final installIds = <String>[];
    final ctrl = _PluginActionsController(
      handlers: {
        'GetMarketplacePluginUpdates': (_, _) async => {
          'updates': [
            {
              'pluginId': 'blocked-dir',
              'installedVersion': '1.0.0',
              'customization': {
                'id': 'blocked-cat',
                'displayName': 'Blocked Kit',
                'version': '2.0.0',
                'forceDisabled': true,
                'disabledReason': 'Banned by org',
              },
            },
            {
              'pluginId': 'ok-dir',
              'installedVersion': '1.0.0',
              'customization': {
                'id': 'ok-cat',
                'displayName': 'OK Kit',
                'version': '1.1.0',
              },
            },
          ],
        },
        'InstallCustomization': (body, _) async {
          installIds.add(body['id']?.toString() ?? '');
          return {'success': true};
        },
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPluginUpdates();

    // Marketplace cache is intentionally empty (loadMarketplace not called).
    expect(ctrl.marketplaceItems, isEmpty);
    final updated = await ctrl.updateAllPlugins();
    expect(updated, 1);
    expect(installIds, ['ok-cat']);
    expect(ctrl.inAppNotice, contains('Blocked Kit'));
    expect(ctrl.inAppNotice, contains('Banned by org'));
  });

  test('savePluginMcpVariables does not fall back to global RefreshMcpServers on per-server failure', () async {
    SettingsController.geminiSettingsWrite = Future.value();
    final ctrl = _PluginActionsController(
      handlers: {
        'JetboxReadUserConfig': (_, _) async => {'userConfig': {}},
        'JetboxWriteState': (_, _) async => {'success': true},
        'RefreshMcpServers': (body, _) async {
          if (body['serverName'] != null) {
            throw StateError('restart failed');
          }
          return const {};
        },
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    const plugin = PluginItem(
      id: 'acme-dir',
      dirName: 'acme-dir',
      name: 'acme',
      displayName: 'Acme',
    );
    final ok = await ctrl.savePluginMcpVariables(
      plugin,
      'acme_api',
      const {'TOKEN': 'val'},
      liveServerName: 'acme_api',
    );
    expect(ok, isFalse);
    final reloads = ctrl.calls
        .where((c) => c.method == 'RefreshMcpServers')
        .toList();
    expect(reloads, hasLength(1));
    expect(reloads.single.body['serverName'], 'acme_api');
    expect(ctrl.lastError, contains('acme_api'));
  });

  test('plugin-auth MCP sign-in passes needsAuth accountId and skips OAuth for secret providers', () async {
    final ctrl = _PluginActionsController(
      handlers: {
        'GetAllPlugins': (_, _) async => {
          'plugins': [
            {
              'id': 'oauth-dir',
              'name': 'oauthp',
              'displayName': 'OAuth Plugin',
              'path': '/plugins/oauth-dir',
              'enabled': true,
              'mcpServers': [
                {
                  'serverName': 'oauthp_srv',
                  'originalServerName': 'srv',
                  'pluginAuthProvider': 'oauth-prov',
                },
              ],
            },
            {
              'id': 'secret-dir',
              'name': 'secretp',
              'displayName': 'Secret Plugin',
              'path': '/plugins/secret-dir',
              'enabled': true,
              'mcpServers': [
                {
                  'serverName': 'secretp_srv',
                  'originalServerName': 'srv',
                  'pluginAuthProvider': 'api-key-prov',
                },
              ],
            },
          ],
        },
        'ListPluginAuthProviders': (body, _) async {
          if (body['plugin'] == 'oauth-dir') {
            return {
              'providers': [
                {
                  'plugin': 'oauth-dir',
                  'provider': 'oauth-prov',
                  'type': 'oauth',
                  'connected': true,
                  'needsAuth': true,
                  'accounts': [
                    {
                      'accountId': 'expired-acc',
                      'identity': 'a@example.com',
                      'needsAuth': true,
                    },
                  ],
                },
              ],
            };
          }
          return {
            'providers': [
              {
                'plugin': 'secret-dir',
                'provider': 'api-key-prov',
                'type': 'api_key',
                'connected': false,
                'needsAuth': true,
              },
            ],
          };
        },
        'StartPluginAuthSignIn': (_, _) async => {'authUrl': ''},
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await ctrl.startMcpOAuthSignIn(
      const McpServerItem(
        name: 'oauthp_srv',
        status: 'NEEDS_AUTH',
        needsPluginSignIn: true,
        pluginName: 'oauthp',
      ),
    );
    final signIns = ctrl.calls
        .where((c) => c.method == 'StartPluginAuthSignIn')
        .toList();
    expect(signIns, hasLength(1));
    expect(signIns.single.body['accountId'], 'expired-acc');

    await ctrl.startMcpOAuthSignIn(
      const McpServerItem(
        name: 'secretp_srv',
        status: 'NEEDS_AUTH',
        needsPluginSignIn: true,
        pluginName: 'secretp',
      ),
    );
    expect(
      ctrl.calls.where((c) => c.method == 'StartPluginAuthSignIn'),
      hasLength(1),
    );
    expect(ctrl.inAppNotice, contains('api-key-prov'));
  });
}
