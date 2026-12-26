import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/pages/plugin_detail_view.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/sidecar_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ManagerTestController extends HermeticTestController {
  _ManagerTestController({
    List<PluginItem>? plugins,
    List<MarketplaceItem>? marketplaceItems,
    List<MarketplaceFeaturedCard>? featured,
    List<MarketplaceShelfGroup>? shelves,
    List<MarketplacePluginUpdateInfo>? updates,
    List<SidecarStatusItem>? sidecarItems,
    Map<String, List<PluginAuthProviderInfo>>? authProviders,
    Map<String, List<PluginPermissionGrantInfo>>? grants,
  }) : _plugins = plugins ?? const [],
       _marketItems = marketplaceItems ?? const [],
       _featured = featured ?? const [],
       _shelves = shelves ?? const [],
       _updates = updates ?? const [],
       _sidecars = sidecarItems ?? const [],
       _auth = authProviders != null ? Map.of(authProviders) : {},
       _grants = grants != null ? Map.of(grants) : {},
       super(backend: FakeNativeBackend(serverState: 'running'));

  List<PluginItem> _plugins;
  final List<MarketplaceItem> _marketItems;
  final List<MarketplaceFeaturedCard> _featured;
  final List<MarketplaceShelfGroup> _shelves;
  List<MarketplacePluginUpdateInfo> _updates;
  final List<SidecarStatusItem> _sidecars;
  final Map<String, List<PluginAuthProviderInfo>> _auth;
  final Map<String, List<PluginPermissionGrantInfo>> _grants;
  final List<String> events = [];
  ClientSettings _settingsOverride = const ClientSettings();

  @override
  ClientSettings get settings => _settingsOverride;

  @override
  ServerStatus get serverStatus => const ServerStatus(state: 'running', port: 5678);

  @override
  List<PluginItem> get plugins => _plugins;

  @override
  List<MarketplaceItem> get marketplaceItems => _marketItems;

  @override
  List<MarketplaceFeaturedCard> get marketplaceFeaturedCards => _featured;

  @override
  List<MarketplaceShelfGroup> get marketplaceShelves => _shelves;

  @override
  List<MarketplacePluginUpdateInfo> get pluginUpdates => _updates;

  @override
  List<SidecarStatusItem> get sidecarItems => _sidecars;

  @override
  List<Map<String, dynamic>> get sidecars => [
    for (final s in _sidecars) {'name': s.displayName, 'status': s.status},
  ];

  @override
  List<PluginAuthProviderInfo> pluginAuthProvidersFor(String pluginName) =>
      _auth[pluginName] ?? const [];

  @override
  List<PluginPermissionGrantInfo> pluginPermissionGrantsFor(String pluginName) =>
      _grants[pluginName] ?? const [];

  @override
  PluginItem? findPluginByKey(String key) =>
      _plugins.where((p) => p.effectiveDirName == key || p.name == key || p.catalogId == key).firstOrNull;

  @override
  PluginItem? installedPluginForCatalogId(String catalogId) =>
      _plugins.where((p) => p.catalogId == catalogId || p.effectiveDirName == catalogId).firstOrNull;

  @override
  MarketplacePluginUpdateInfo? pluginUpdateFor(PluginItem plugin) =>
      _updates.where((u) => u.pluginId == plugin.effectiveDirName).firstOrNull;

  @override
  Future<PluginItem?> fetchPluginDetails(String pluginId) async => findPluginByKey(pluginId);

  @override
  Future<List<PluginAuthProviderInfo>> refreshPluginAuthProviders(String pluginName) async =>
      pluginAuthProvidersFor(pluginName);

  @override
  Future<List<PluginPermissionGrantInfo>> refreshPluginPermissionGrants(String pluginName) async =>
      pluginPermissionGrantsFor(pluginName);

  @override
  Future<bool> togglePluginEnabled(PluginItem plugin, bool enabled) async {
    events.add('toggle:${plugin.effectiveDirName}:$enabled');
    _plugins = [
      for (final p in _plugins)
        p.effectiveDirName == plugin.effectiveDirName ? p.copyWith(enabled: enabled) : p,
    ];
    notifyListeners();
    return true;
  }

  @override
  Future<bool> uninstallPlugin(PluginItem plugin) async {
    if (plugin.isBuiltin) return false;
    events.add('uninstall:${plugin.effectiveDirName}');
    _plugins = _plugins.where((p) => p.effectiveDirName != plugin.effectiveDirName).toList();
    notifyListeners();
    return true;
  }

  @override
  Future<bool> revokePluginPermissionGrant(PluginPermissionGrantInfo grant) async {
    events.add('revoke:${grant.grant}');
    final key = _grants.entries
        .where((e) => e.value.any((g) => g.grant == grant.grant))
        .map((e) => e.key)
        .firstOrNull ??
        grant.plugin;
    final list = List<PluginPermissionGrantInfo>.from(_grants[key] ?? const []);
    list.removeWhere((g) => g.grant == grant.grant);
    _grants[key] = list;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> setDefaultPluginAuthAccount({
    required String plugin,
    required String provider,
    required String accountId,
  }) async {
    events.add('default:$plugin:$provider:$accountId');
    return true;
  }

  @override
  Future<bool> signOutPluginAuthProvider({
    required String plugin,
    required String provider,
    required String accountId,
  }) async {
    events.add('signout:$plugin:$provider:$accountId');
    return true;
  }

  @override
  Future<bool> savePluginMcpVariables(
    PluginItem plugin,
    String serverName,
    Map<String, String> variables, {
    String? liveServerName,
  }) async {
    events.add(
      'savevars:${plugin.effectiveDirName}:$serverName:${variables.values.join(",")}',
    );
    return true;
  }

  @override
  PluginThemeInfo? get activePluginTheme {
    final id = _settingsOverride.activePluginThemeId;
    if (id == null || id.isEmpty) return null;
    return _plugins
        .where((p) => p.enabled && !p.forceDisabled)
        .expand((p) => p.themes)
        .where((t) => t.id == id)
        .firstOrNull;
  }

  @override
  Future<void> setActivePluginTheme(String? themeId) async {
    events.add('theme:${themeId ?? "reset"}');
    _settingsOverride = themeId == null
        ? _settingsOverride.copyWith(clearActivePluginThemeId: true)
        : _settingsOverride.copyWith(activePluginThemeId: themeId);
    notifyListeners();
  }

  @override
  void updateClientSettings(ClientSettings next) {
    _settingsOverride = next;
    notifyListeners();
  }

  @override
  Future<void> loadMarketplace({
    String query = '',
    String groupId = '',
    String sort = 'MARKETPLACE_SORT_MOST_INSTALLED',
    bool force = false,
  }) async {
    events.add('market:$query:$groupId:$sort');
  }

  @override
  Future<bool> installMarketplaceCustomization(
    String catalogId, {
    String? bundleId,
    bool isUpgrade = false,
  }) async {
    events.add('install:$catalogId:$isUpgrade');
    if (isUpgrade) {
      _updates = _updates.where((u) => u.customization?.id != catalogId && u.pluginId != catalogId).toList();
    }
    notifyListeners();
    return true;
  }

  @override
  Future<({MarketplaceItem? item, PluginItem? previewPlugin})> lookupMarketplaceCustomization(
    String catalogId, {
    bool includePreview = false,
  }) async => (
    item: _marketItems.where((i) => i.id == catalogId).firstOrNull,
    previewPlugin: const PluginItem(
      id: 'preview-dir',
      name: 'preview',
      displayName: 'Preview Plugin',
      suggestedPrompts: ['Try this plugin'],
      skills: [PluginSkillInfo(name: 'do-it', description: 'Does it')],
    ),
  );

  @override
  Future<String> fetchSidecarLogs(String sidecarId, {int tailLines = 200}) async =>
      'Log line 1 from $sidecarId';

  @override
  Future<bool> manageSidecar(String sidecarId, String action) async {
    events.add('sidecar:$sidecarId:$action');
    return true;
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async => const {};

  @override
  List<ConversationSummary> get conversations => const [
    ConversationSummary(
      cascadeId: 'c1',
      trajectoryId: 't1',
      title: 'Plugin chat',
      stepCount: 2,
    ),
  ];

  @override
  String? get activeCascadeId => 'c1';

  @override
  List<ChatStep> get activeSteps => const [
    ChatStep(
      index: 0,
      kind: ChatStepKind.plannerResponse,
      rawType: 'PLANNER_RESPONSE',
      status: 'DONE',
      text: 'Manage [Acme Kit](customization://acme-dir) or open [Board](sidecar://acme/panel/view).',
    ),
  ];
}

PluginItem _sampleUserPlugin() => const PluginItem(
  id: 'acme-dir',
  dirName: 'acme-dir',
  name: 'acme',
  displayName: 'Acme Kit',
  description: 'Complete Antigravity developer kit.',
  version: '2.0.0',
  author: PluginAuthorInfo(name: 'Acme Inc', url: 'https://acme.test'),
  homepage: 'https://acme.test',
  repository: 'https://github.com/acme/kit',
  suggestedPrompts: ['Audit this repo', 'Summarize open issues'],
  skills: [PluginSkillInfo(name: 'audit', description: 'Audit code quality', path: '/p/acme/SKILL.md')],
  agents: [PluginAgentInfo(name: 'reviewer', description: 'Code reviewer')],
  rules: [PluginRuleInfo(title: 'AGENTS.md', path: '/p/acme/rules/AGENTS.md')],
  mcpServers: [
    PluginMcpServerInfo(
      serverName: 'acme_api',
      originalServerName: 'api',
      variables: [PluginMcpVariable(name: 'API_KEY', title: 'API Key', secret: true)],
    ),
  ],
  hasHooks: true,
  hooksJson: '{"PreToolUse": []}',
  sidecars: [
    PluginSidecarInfo(
      sidecarId: 'acme/panel',
      displayName: 'Acme Panel',
      hasWebUi: true,
      views: [SidecarUiViewInfo(entrypoint: 'SIDECAR_UI_ENTRYPOINT_AUX_PANE', path: '/view')],
    ),
  ],
  themes: [
    PluginThemeInfo(id: 'acme-ocean', label: 'Acme Ocean', mode: 'dark', primaryHex: '#0077cc'),
  ],
  readme: '# Acme Kit\n\nReady to use.',
  installedFrom: MarketplaceInstallInfo(id: 'acme-cat', version: '2.0.0'),
);

void main() {
  testWidgets('ExtensionsPage filters plugins, toggles switches, and shows update banner', (tester) async {
    tester.view.physicalSize = const Size(1340, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _ManagerTestController(
      plugins: [
        _sampleUserPlugin(),
        const PluginItem(
          id: 'swarm',
          dirName: 'swarm',
          name: 'swarm',
          displayName: 'Swarm',
          isBuiltin: true,
          enabled: false,
        ),
      ],
      updates: const [
        MarketplacePluginUpdateInfo(
          pluginId: 'acme-dir',
          installedVersion: '2.0.0',
          customization: MarketplaceItem(id: 'acme-cat', displayName: 'Acme Kit', version: '2.1.0'),
        ),
      ],
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.dark,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: ExtensionsPage(
            controller: ctrl,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            onBackToChat: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('1 plugin update available'), findsOneWidget);
    expect(find.text('Acme Kit'), findsOneWidget);
    expect(find.text('Swarm'), findsOneWidget);

    await tester.tap(find.text('Built-in').first);
    await tester.pumpAndSettle();
    expect(find.text('Swarm'), findsOneWidget);
    expect(find.text('Acme Kit'), findsNothing);

    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Update All'));
    await tester.pumpAndSettle();
    expect(ctrl.events, contains('install:acme-cat:true'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('PluginDetailView renders all sections and handles prompts, theme, variables, grants, and uninstall', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _ManagerTestController(
      plugins: [_sampleUserPlugin()],
      sidecarItems: const [
        SidecarStatusItem(
          sidecarId: 'acme/panel',
          displayName: 'Acme Panel',
          status: 'SIDECAR_STATUS_RUNNING',
          webPort: 9090,
          hasWebUi: true,
        ),
      ],
      authProviders: const {
        'workspace:acme-dir': [
          PluginAuthProviderInfo(
            plugin: 'acme',
            provider: 'oauth',
            connected: true,
            accounts: [
              PluginAuthAccountInfo(accountId: 'a1', identity: 'alice@test', isDefault: true),
              PluginAuthAccountInfo(accountId: 'a2', identity: 'bob@test', isDefault: false),
            ],
          ),
        ],
      },
      grants: const {
        'workspace:acme-dir': [
          PluginPermissionGrantInfo(
            grant: 'net(acme.test)',
            plugin: 'acme',
            actionLabel: 'Access acme.test',
            scope: 'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL',
          ),
        ],
      },
    );
    addTearDown(ctrl.dispose);

    String? ranPrompt;
    var uninstalled = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: PluginDetailView(
            controller: ctrl,
            pluginKey: 'acme-dir',
            onBack: () {},
            onRunPrompt: (p) => ranPrompt = p,
            onUninstalled: () => uninstalled = true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Acme Kit'), findsWidgets);
    await tester.tap(find.text('Audit this repo'));
    expect(ranPrompt, 'Audit this repo');

    final mainScroll = find.descendant(
      of: find.byType(ListView).first,
      matching: find.byType(Scrollable),
    ).first;

    Future<void> scrollAndTap(Finder target, {double delta = 200}) async {
      await tester.scrollUntilVisible(target, delta, scrollable: mainScroll);
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await scrollAndTap(find.text('Set default'));
    expect(ctrl.events, contains('default:workspace:acme-dir:oauth:a2'));

    await tester.scrollUntilVisible(find.text('Save & Restart MCP'), 200, scrollable: mainScroll);
    await tester.ensureVisible(find.byType(TextField).first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'top-secret');
    await tester.ensureVisible(find.text('Save & Restart MCP'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save & Restart MCP'));
    await tester.pumpAndSettle();
    expect(ctrl.events, contains('savevars:acme-dir:acme_api:top-secret'));

    await scrollAndTap(find.text('Apply Theme'));
    expect(ctrl.events, contains('theme:acme-ocean'));
    expect(find.text('Active · Reset'), findsOneWidget);

    await scrollAndTap(find.text('Revoke'));
    expect(find.text('Revoke permission?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Revoke permission?'), findsNothing);
    expect(ctrl.events, isNot(contains('revoke:net(acme.test)')));

    await scrollAndTap(find.text('Revoke'));
    expect(find.text('Revoke permission?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Revoke'));
    await tester.pumpAndSettle();
    expect(ctrl.events, contains('revoke:net(acme.test)'));

    // Scroll back up to uninstall button
    await scrollAndTap(find.text('Uninstall'), delta: -300);
    expect(find.text('Uninstall Acme Kit?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Uninstall'));
    await tester.pumpAndSettle();
    expect(uninstalled, isTrue);
    expect(ctrl.events, contains('uninstall:acme-dir'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Marketplace tab renders featured cards, shelves, install, preview, and handles 2x scale', (tester) async {
    tester.view.physicalSize = const Size(920, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _ManagerTestController(
      featured: const [
        MarketplaceFeaturedCard(
          id: 'feat-1',
          eyebrow: 'FEATURED',
          displayName: 'Top Pick',
          description: 'Editors choice plugin',
        ),
      ],
      shelves: const [
        MarketplaceShelfGroup(id: 'dev', displayName: 'Developer Tools'),
      ],
      marketplaceItems: const [
        MarketplaceItem(
          id: 'git-kit',
          displayName: 'Git Kit',
          description: 'Git helpers',
          version: '1.1.0',
          installCount: 2500,
          author: PluginAuthorInfo(name: 'Google'),
        ),
      ],
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.dark,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        builder: (context, nav) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(2.0)),
          child: nav!,
        ),
        home: Scaffold(
          body: ExtensionsPage(
            controller: ctrl,
            initialTab: 4,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            onBackToChat: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Top Pick'), findsOneWidget);
    expect(find.text('Developer Tools'), findsOneWidget);
    expect(find.text('Git Kit'), findsOneWidget);
    final marketScroll = find.descendant(
      of: find.byType(ListView).first,
      matching: find.byType(Scrollable),
    ).first;
    await tester.scrollUntilVisible(find.text('Preview'), 120, scrollable: marketScroll);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview'));
    await tester.pumpAndSettle();
    expect(find.text('Suggested prompts'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('NativeSidecarsPanel displays Plugin Panels mode for focused sidecar', (tester) async {
    final ctrl = _ManagerTestController(
      sidecarItems: const [
        SidecarStatusItem(
          sidecarId: 'acme/panel',
          displayName: 'Acme Panel',
          description: 'Live panel',
          status: 'SIDECAR_STATUS_RUNNING',
          webPort: 8080,
          hasWebUi: true,
        ),
      ],
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: NativeSidecarsPanel(
            controller: ctrl,
            focusedSidecarId: 'acme/panel',
            focusedViewPath: '/view',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Plugin Panels'), findsOneWidget);
    expect(find.text('Acme Panel'), findsOneWidget);
    expect(find.text('Open Web UI'), findsOneWidget);
    await tester.tap(find.text('Logs'));
    await tester.pumpAndSettle();
    expect(find.text('Log line 1 from acme/panel'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('AgyAppShell deep-links customization:// and sidecar:// pills from chat', (tester) async {
    tester.view.physicalSize = const Size(1340, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _ManagerTestController(
      plugins: [_sampleUserPlugin()],
      sidecarItems: const [
        SidecarStatusItem(
          sidecarId: 'acme/panel',
          displayName: 'Acme Panel',
          status: 'SIDECAR_STATUS_RUNNING',
          hasWebUi: true,
        ),
      ],
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: AgyAppShell(controller: ctrl),
      ),
    );
    await tester.pumpAndSettle();

    // Tap sidecar:// pill -> opens Inspector Sidecars / Plugin Panels
    await tester.tap(find.text('Board'));
    await tester.pumpAndSettle();
    expect(find.text('UI Plugin Sidecars (1)'), findsOneWidget);

    // Tap customization:// pill -> opens PluginDetailView
    await tester.tap(find.text('Acme Kit'));
    await tester.pumpAndSettle();
    expect(find.text('Suggested Prompts'), findsOneWidget);

    // Pre-seed draft and tap Suggested Prompt -> must preserve existing draft!
    ctrl.setDraftText(ctrl.activeCascadeId, 'Existing draft: ');
    await tester.tap(find.text('Audit this repo'));
    await tester.pumpAndSettle();
    expect(ctrl.getDraftText(ctrl.activeCascadeId), contains('Existing draft:'));
    expect(ctrl.getDraftText(ctrl.activeCascadeId), contains('Audit this repo'));
    expect(tester.takeException(), isNull);
  });

  test('buildAgyTheme applies full PluginThemeInfo surfaces only on matching mode', () {
    const darkPluginTheme = PluginThemeInfo(
      id: 'night',
      label: 'Night',
      mode: 'dark',
      primaryHex: '#6366f1',
      backgroundHex: '#101218',
      sidebarHex: '#181b24',
      cardHex: '#202430',
      foregroundHex: '#e6e8f0',
      errorHex: '#ff5c5c',
    );

    final dark = buildAgyTheme(
      brightness: Brightness.dark,
      seedColor: const Color(0xFF6366F1),
      pluginTheme: darkPluginTheme,
    );
    expect(dark.colorScheme.surface, const Color(0xFF101218));
    expect(dark.colorScheme.surfaceContainerLow, const Color(0xFF181B24));
    expect(dark.colorScheme.surfaceContainer, const Color(0xFF202430));
    expect(dark.colorScheme.onSurface, const Color(0xFFE6E8F0));
    expect(dark.colorScheme.error, const Color(0xFFFF5C5C));

    final light = buildAgyTheme(
      brightness: Brightness.light,
      seedColor: const Color(0xFF6366F1),
      pluginTheme: darkPluginTheme,
    );
    expect(light.colorScheme.surface, const Color(0xFFFFFFFF));
  });

  testWidgets('Settings Appearance shows active plugin theme notice and clears it on palette pick', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _ManagerTestController(plugins: [_sampleUserPlugin()]);
    addTearDown(ctrl.dispose);
    await ctrl.setActivePluginTheme('acme-ocean');

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: SettingsPage(
            controller: ctrl,
            onBackToChat: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Appearance'));
    await tester.pumpAndSettle();
    expect(find.text('Plugin theme active: Acme Ocean'), findsOneWidget);
    expect(find.text('Reset'), findsOneWidget);

    await tester.tap(find.byTooltip('Moss'));
    await tester.pumpAndSettle();
    expect(ctrl.settings.activePluginThemeId, isNull);
    expect(find.text('Plugin theme active: Acme Ocean'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ExtensionsPage MCP tab and PluginDetailView disable Switch for plugin MCP servers', (tester) async {
    tester.view.physicalSize = const Size(1340, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _RealPluginRpcController(
      handlers: {
        'GetAllPlugins': (_) async => {
          'plugins': [
            {
              'id': 'acme-dir',
              'name': 'acme',
              'displayName': 'Acme Kit',
              'description': 'Complete Antigravity developer kit.',
              'path': '/plugins/acme-dir',
              'enabled': true,
              'readme': '# Acme Kit',
              'mcpServers': [
                {
                  'serverName': 'acme_api',
                  'originalServerName': 'api',
                },
              ],
            },
          ],
        },
        'GetMcpServerStates': (_) async => {
          'states': [
            {
              'spec': {
                'serverName': 'acme_api',
                'pluginId': 'acme-dir',
                'disabled': false,
              },
              'status': 'CONNECTED',
            },
            {
              'spec': {'serverName': 'custom_local', 'disabled': false},
              'status': 'CONNECTED',
            },
          ],
        },
        'ToggleMcpServer': (_) async => const {},
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();
    await ctrl.refreshMcpServers();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: ExtensionsPage(
            controller: ctrl,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            onBackToChat: () {},
            initialTab: 0,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('User MCP Servers'), findsOneWidget);
    expect(find.text('Plugin MCP Servers'), findsOneWidget);
    expect(find.text('acme_api'), findsOneWidget);
    expect(find.text('custom_local'), findsOneWidget);
    expect(find.byType(Switch), findsOneWidget);
    expect(find.text('Enabled'), findsOneWidget);

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(
      ctrl.calls.where((c) => c.$1 == 'ToggleMcpServer').single.$2,
      {'serverName': 'custom_local', 'enable': false},
    );

    await tester.tap(find.byTooltip('Open Acme Kit'));
    await tester.pumpAndSettle();
    expect(find.byType(PluginDetailView), findsOneWidget);
    // Only the plugin-level enable/disable Switch should exist inside PluginDetailView.
    final detailSwitches = find.descendant(
      of: find.byType(PluginDetailView),
      matching: find.byType(Switch),
    );
    expect(detailSwitches, findsOneWidget);
    expect(find.text('Enabled'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _RealPluginRpcController extends HermeticTestController {
  _RealPluginRpcController({required this.handlers})
    : super(backend: FakeNativeBackend(serverState: 'running'));

  final Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>
      handlers;
  final List<(String method, Map<String, dynamic> body)> calls = [];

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
