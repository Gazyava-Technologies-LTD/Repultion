import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/plugin_chat_widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ChatPluginTestController extends HermeticTestController {
  _ChatPluginTestController({
    List<PluginItem> plugins = const [],
    List<MarketplacePluginUpdateInfo> updates = const [],
    this.catalog = const {},
    Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
        handlers,
  }) : _pluginsOverride = plugins,
       _updatesOverride = updates,
       _handlers = handlers ?? {},
       super(backend: FakeNativeBackend(serverState: 'running'));

  List<PluginItem> _pluginsOverride;
  List<MarketplacePluginUpdateInfo> _updatesOverride;
  final Map<String, MarketplaceItem> catalog;
  final Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>
      _handlers;
  final Set<String> _installing = {};
  final List<(String, Map<String, dynamic>)> calls = [];

  @override
  ServerStatus get serverStatus => const ServerStatus(state: 'running', port: 1234);

  @override
  List<PluginItem> get plugins => _pluginsOverride;

  @override
  List<MarketplacePluginUpdateInfo> get pluginUpdates => _updatesOverride;

  @override
  Set<String> get installingCatalogIds => _installing;

  @override
  PluginItem? findPluginByKey(String key) =>
      _pluginsOverride.where((p) => p.effectiveDirName == key || p.name == key || p.catalogId == key).firstOrNull;

  @override
  PluginItem? installedPluginForCatalogId(String catalogId) =>
      _pluginsOverride.where((p) => p.catalogId == catalogId || p.effectiveDirName == catalogId).firstOrNull;

  @override
  MarketplacePluginUpdateInfo? pluginUpdateFor(PluginItem plugin) =>
      _updatesOverride.where((u) => u.pluginId == plugin.effectiveDirName).firstOrNull;

  @override
  PluginItem? findPluginForMcpServer(McpServerItem server) => _pluginsOverride
      .where(
        (p) =>
            (server.pluginName.isNotEmpty &&
                (p.id == server.pluginName ||
                    p.effectiveDirName == server.pluginName ||
                    p.name == server.pluginName)) ||
            (server.pluginName.isEmpty &&
                p.mcpServers.any(
                  (m) => m.serverName.isNotEmpty && m.serverName == server.name,
                )),
      )
      .firstOrNull;

  @override
  Future<({MarketplaceItem? item, PluginItem? previewPlugin})>
      lookupMarketplaceCustomization(
    String catalogId, {
    bool includePreview = false,
  }) async {
    return (
      item: catalog[catalogId],
      previewPlugin: installedPluginForCatalogId(catalogId),
    );
  }

  @override
  Future<bool> installMarketplaceCustomization(
    String catalogId, {
    String? bundleId,
    bool isUpgrade = false,
  }) async {
    calls.add(('InstallCustomization', {'id': catalogId, 'isUpgrade': isUpgrade}));
    _installing.add(catalogId);
    notifyListeners();
    await Future<void>.delayed(Duration.zero);
    _installing.remove(catalogId);
    if (isUpgrade) {
      _updatesOverride = const [];
    } else {
      final item = catalog[catalogId];
      _pluginsOverride = [
        ..._pluginsOverride,
        PluginItem(
          id: catalogId,
          dirName: catalogId,
          name: item?.displayName ?? catalogId,
          displayName: item?.displayName ?? catalogId,
          description: item?.description ?? '',
          version: item?.version ?? '1.0.0',
          installedFrom: MarketplaceInstallInfo(id: catalogId, version: item?.version ?? '1.0.0'),
        ),
      ];
    }
    notifyListeners();
    return true;
  }

  @override
  Future<bool> togglePluginEnabled(PluginItem plugin, bool enabled) async {
    calls.add(('togglePluginEnabled', {'id': plugin.effectiveDirName, 'enabled': enabled}));
    _pluginsOverride = [
      for (final p in _pluginsOverride)
        p.effectiveDirName == plugin.effectiveDirName ? p.copyWith(enabled: enabled) : p,
    ];
    notifyListeners();
    return true;
  }

  @override
  Future<({String html, String mimeType, String metaJson})?> fetchMcpAppResource(
    String serverName,
    String uri,
  ) async => (
    html: '<html><body><h1>Tasks</h1></body></html>',
    mimeType: 'text/html;profile=mcp-app',
    metaJson: '{}',
  );

  final List<String> launchEvents = [];

  @override
  Future<Map<String, dynamic>?> launchMcpApp(
    String serverName,
    String toolName, {
    String argumentsJson = '{}',
    String? cascadeId,
  }) async {
    launchEvents.add(
      'launch:$serverName:$toolName:$argumentsJson:${cascadeId ?? ''}',
    );
    final override = launchOverride;
    if (override != null) return override();
    return {
      'callToolResultJson': jsonEncode({
        'structuredContent': {'status': 'refreshed', 'items': 5},
      }),
    };
  }

  Future<Map<String, dynamic>?> Function()? launchOverride;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    calls.add((method, body));
    final h = _handlers[method];
    return h != null ? h(body) : const {};
  }
}

Widget _wrap(
  Widget child, {
  Brightness brightness = Brightness.light,
  double scale = 1.0,
}) => MaterialApp(
  theme: buildAgyTheme(
    brightness: brightness,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  builder: (context, nav) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: nav!,
  ),
  home: Scaffold(body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: child)),
);

void main() {
  for (final brightness in Brightness.values) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('<plugin-card> installs cleanly in $brightness at ${scale}x', (tester) async {
        tester.view.physicalSize = const Size(920, 620);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final ctrl = _ChatPluginTestController(
          catalog: const {
            'tasks-cat': MarketplaceItem(
              id: 'tasks-cat',
              displayName: 'Tasks Board',
              description: 'Manage tasks interactively inside Antigravity.',
              version: '1.3.0',
              installCount: 4200,
              author: PluginAuthorInfo(name: 'Google'),
            ),
          },
        );
        addTearDown(ctrl.dispose);
        String? managedDir;

        await tester.pumpWidget(
          _wrap(
            AgyMarkdownView(
              controller: ctrl,
              data: 'Recommended:\n\n<plugin-card catalog-id="tasks-cat"></plugin-card>',
              onOpenCustomization: (dir) => managedDir = dir,
            ),
            brightness: brightness,
            scale: scale,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Tasks Board'), findsOneWidget);
        expect(find.text('Add'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('Add'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, 'Install'));
        await tester.pumpAndSettle();
        expect(find.text('Installed'), findsOneWidget);
        expect(find.text('Manage'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('Manage'));
        await tester.pump();
        expect(managedDir, 'workspace:tasks-cat');
      });
    }
  }

  testWidgets('<plugin-card> shows Enable, Sign in, and Update states', (tester) async {
    final plugin = const PluginItem(
      id: 'drive-dir',
      dirName: 'drive-dir',
      name: 'drive',
      displayName: 'Google Drive',
      description: 'Search and share files.',
      version: '1.0.0',
      enabled: false,
      authRequired: true,
      isAuthenticated: false,
      installedFrom: MarketplaceInstallInfo(id: 'drive-cat', version: '1.0.0'),
    );
    final update = const MarketplacePluginUpdateInfo(
      pluginId: 'drive-dir',
      installedVersion: '1.0.0',
      customization: MarketplaceItem(id: 'drive-cat', displayName: 'Google Drive', version: '1.2.0'),
    );
    final ctrl = _ChatPluginTestController(
      plugins: [plugin],
      updates: [update],
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrap(
        AgyMarkdownView(
          controller: ctrl,
          data: '<plugin-card catalog-id="drive-cat" />',
          onOpenCustomization: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Enable'), findsOneWidget);
    expect(find.text('Sign in'), findsOneWidget);
    expect(find.text('Update to v1.2.0'), findsOneWidget);

    await tester.tap(find.text('Enable'));
    await tester.pumpAndSettle();
    expect(find.text('Installed'), findsOneWidget);

    await tester.tap(find.text('Update to v1.2.0'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Update'));
    await tester.pumpAndSettle();
    expect(find.text('Update to v1.2.0'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Inline customization, sidecar, and conversation pills fire callbacks via tap and keyboard', (tester) async {
    String? openedPlugin;
    (String, String)? openedSidecar;
    String? openedConv;

    await tester.pumpWidget(
      _wrap(
        AgyMarkdownView(
          data:
              'Open [Drive](customization://drive-dir), [Board](sidecar://tasks/board/aux), and [Prev](conversation://conv-42).',
          onOpenCustomization: (d) => openedPlugin = d,
          onOpenSidecar: (id, path) => openedSidecar = (id, path),
          onOpenConversation: (c) => openedConv = c,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Drive'));
    expect(openedPlugin, 'drive-dir');
    await tester.tap(find.text('Board'));
    expect(openedSidecar, ('tasks/board', '/aux'));
    await tester.tap(find.text('Prev'));
    expect(openedConv, 'conv-42');

    // Keyboard activation
    openedPlugin = null;
    final focusTarget = find.descendant(
      of: find.byType(InlineCustomizationPill),
      matching: find.byType(InkWell),
    );
    for (var i = 0; i < 6; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      if (FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<InkWell>() ==
          tester.widget<InkWell>(focusTarget)) {
        break;
      }
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(openedPlugin, 'drive-dir');
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChatStepCard renders mcpTool owning plugin badge, progress, and McpAppInlineCard', (tester) async {
    final ctrl = _ChatPluginTestController(
      plugins: const [
        PluginItem(
          id: 'tasks-dir',
          dirName: 'tasks-dir',
          name: 'tasks',
          displayName: 'Tasks Plugin',
          mcpServers: [
            PluginMcpServerInfo(serverName: 'tasks_srv', originalServerName: 'srv'),
          ],
        ),
      ],
    );
    addTearDown(ctrl.dispose);
    var openedPane = false;

    final step = ChatStep(
      index: 3,
      kind: ChatStepKind.mcpTool,
      rawType: 'CORTEX_STEP_TYPE_MCP_TOOL',
      status: 'DONE',
      title: 'Create task board',
      text: 'tasks_srv:create_board',
      mcpServerName: 'tasks_srv',
      mcpToolName: 'create_board',
      mcpProgressMessage: 'Halfway done',
      mcpProgress: 1,
      mcpProgressTotal: 2,
      mcpAppView: McpAppViewInfo(
        resourceUri: 'ui://tasks/board.html',
        callToolResultJson: jsonEncode({
          'structuredContent': {'boardName': 'Sprint 1', 'tasks': 4},
        }),
        entrypoints: const [
          McpAppEntrypointInfo(type: 'MCP_APP_ENTRYPOINT_TYPE_AUX_PANE', title: 'Tasks UI'),
        ],
      ),
    );

    await tester.pumpWidget(
      _wrap(
        ChatStepCard(
          step: step,
          showThinking: true,
          codeFontSize: 13,
          controller: ctrl,
          onOpenMcpAppInSidePane: (_, _, _, {toolArgsJson = '{}', cascadeId}) =>
              openedPane = true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Tasks Plugin'), findsAtLeastNWidgets(1));
    expect(find.text('Halfway done'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('Tasks UI'), findsOneWidget);
    expect(find.text('Sprint 1'), findsOneWidget);

    await tester.tap(find.text('Open in Side Pane'));
    expect(openedPane, isTrue);

    await tester.tap(find.text('Re-run'));
    await tester.pumpAndSettle();
    expect(find.text('refreshed'), findsOneWidget);

    await tester.tap(find.text('Inspect HTML'));
    await tester.pumpAndSettle();
    expect(find.text('<html><body><h1>Tasks</h1></body></html>'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChatPage slash autocomplete includes /plugin, /theme, and enabled plugin skills', (tester) async {
    final ctrl = _ChatPluginTestController(
      plugins: const [
        PluginItem(
          id: 'qa-dir',
          dirName: 'qa-dir',
          name: 'qa',
          displayName: 'QA Suite',
          enabled: true,
          skills: [
            PluginSkillInfo(name: 'audit-ui', description: 'Run UI audit'),
          ],
        ),
        PluginItem(
          id: 'off-dir',
          dirName: 'off-dir',
          name: 'off',
          displayName: 'Disabled Plugin',
          enabled: false,
          skills: [
            PluginSkillInfo(name: 'hidden-skill', description: 'Should stay hidden'),
          ],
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
          body: ChatPage(
            controller: ctrl,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            inspectorOpen: false,
            inspectorTab: InspectorTab.files,
            onOpenInspectorTab: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final composer = find.widgetWithText(
      TextField,
      'Ask anything, @ to mention, / for actions',
    );
    await tester.enterText(composer, '/plugin');
    await tester.pumpAndSettle();
    expect(find.text('plugin'), findsOneWidget);

    await tester.enterText(composer, '/theme');
    await tester.pumpAndSettle();
    expect(find.text('theme'), findsOneWidget);

    await tester.enterText(composer, '/audit-ui');
    await tester.pumpAndSettle();
    expect(find.text('audit-ui'), findsOneWidget);

    await tester.enterText(composer, '/hidden-skill');
    await tester.pumpAndSettle();
    expect(find.text('hidden-skill'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PluginLogoAvatar loads local PNG asynchronously and tears down cleanly', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('repultion-logo-');
    addTearDown(() async {
      clearPluginLogoCache();
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      for (var i = 0; i < 20; i++) {
        try {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
          return;
        } on PathAccessException {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }
    });
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==',
    );
    final logoFile = File.fromUri(tmp.uri.resolve('logo.png'))
      ..writeAsBytesSync(png);
    final avatar = find.byType(PluginLogoAvatar);

    final loaded = await tester.runAsync(() async {
      await tester.pumpWidget(
        _wrap(
          PluginLogoAvatar(
            name: 'Logo Test',
            localPath: logoFile.path,
            size: 40,
          ),
        ),
      );
      // Real filesystem I/O can outlast a frame, especially on Windows CI.
      final loader = find.descendant(
        of: avatar,
        matching: find.byType(FutureBuilder<Uint8List?>),
      );
      return tester.widget<FutureBuilder<Uint8List?>>(loader).future!;
    });
    expect(loaded, orderedEquals(png));
    await tester.pump();
    expect(
      find.descendant(of: avatar, matching: find.byType(Image)),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  test('Round 4: parseSidecarUri prefers longest knownSidecarId and preserves query/fragment', () {
    final parsed = parseSidecarUri(
      'sidecar://dash/settings/team?tab=1#sec',
      knownSidecarIds: const ['dash', 'other/panel'],
    );
    expect(parsed?.sidecarId, 'dash');
    expect(parsed?.viewPath, '/settings/team?tab=1#sec');

    final nested = parseSidecarUri(
      'sidecar://acme/board/view?id=9#latest',
      knownSidecarIds: const ['acme', 'acme/board'],
    );
    expect(nested?.sidecarId, 'acme/board');
    expect(nested?.viewPath, '/view?id=9#latest');
  });

  testWidgets('Round 4: <plugin-card> inside inline code does not render install card', (tester) async {
    final ctrl = _ChatPluginTestController();
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      _wrap(
        AgyMarkdownView(
          data: 'Use `<plugin-card catalog-id="example/plugin"/>` to embed a card.',
          controller: ctrl,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(InlinePluginMarketplaceCard), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Round 4: McpAppInlineCard rerun replaces structured content and reports invalid JSON', (tester) async {
    final ctrl = _ChatPluginTestController();
    addTearDown(ctrl.dispose);
    ctrl.launchOverride = () async => {
      'callToolResultJson': jsonEncode({
        'content': [
          {'type': 'text', 'text': 'Fresh text-only result'},
        ],
      }),
    };
    await tester.pumpWidget(
      _wrap(
        McpAppInlineCard(
          appView: McpAppViewInfo(
            resourceUri: 'mcp://demo/view',
            callToolResultJson: jsonEncode({
              'structuredContent': {'oldKey': 'oldVal'},
              'content': [
                {'type': 'text', 'text': 'initial text'},
              ],
            }),
          ),
          serverName: 'demo_srv',
          toolName: 'demo_tool',
          toolArgsJson: '{"x":1}',
          cascadeId: 'conv-42',
          controller: ctrl,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('oldKey'), findsOneWidget);

    await tester.tap(find.text('Re-run'));
    await tester.pumpAndSettle();
    expect(find.text('oldKey'), findsNothing);
    expect(find.text('Fresh text-only result'), findsOneWidget);
    expect(
      ctrl.launchEvents,
      contains('launch:demo_srv:demo_tool:{"x":1}:conv-42'),
    );

    ctrl.launchOverride = () async => {'callToolResultJson': '{broken json'};
    await tester.tap(find.text('Re-run'));
    await tester.pumpAndSettle();
    expect(find.text('Re-run returned invalid JSON.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
