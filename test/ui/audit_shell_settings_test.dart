import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/settings/general.dart';
import 'package:agy_client/ui/shell/navigation.dart';
import 'package:agy_client/ui/shell/sidebar/lists.dart';
import 'package:agy_client/ui/shell/sidebar/projects.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/command_palette_dialog.dart';
import 'package:agy_client/ui/widgets/create_project_dialog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ShellSettingsController extends HermeticTestController {
  _ShellSettingsController({
    ClientSettings? initialSettings,
    this.createResult = const (ok: true, project: null, error: null),
    this.testConversations = const [],
    this.testProjects = const [],
    this.testDirEntries = const [],
    this.searchHandler,
  }) : _settingsState = initialSettings ?? const ClientSettings(autoStartServer: false),
       super(
         backend: FakeNativeBackend(
           serverState: 'running',
           initialSettings: initialSettings ?? const ClientSettings(autoStartServer: false),
         ),
       );

  final ({bool ok, ProjectItem? project, String? error}) createResult;
  final List<ConversationSummary> testConversations;
  final List<ProjectItem> testProjects;
  final List<WorkspaceEntry> testDirEntries;
  final List<String> Function(String query)? searchHandler;

  ClientSettings _settingsState;
  int createCalls = 0;
  int refreshCalls = 0;
  final List<String> fileSearchQueries = [];

  @override
  ServerStatus get serverStatus => const ServerStatus(state: 'running', port: 5678);

  @override
  ClientSettings get settings => _settingsState;

  @override
  void updateClientSettings(ClientSettings next) {
    _settingsState = next;
    notifyListeners();
  }

  @override
  Future<({bool ok, ProjectItem? project, String? error})> createProject({
    List<String> folderPathsOrUris = const [],
    String? name,
    bool isRemote = false,
    bool reportError = true,
  }) async {
    createCalls++;
    return createResult;
  }

  @override
  Future<void> refreshConversations() async {
    refreshCalls++;
  }

  @override
  Future<void> refreshVoiceStatus() async {}

  @override
  List<ConversationSummary> get conversations => testConversations;

  @override
  List<ProjectItem> get projects => testProjects;

  @override
  List<ProjectItem> get visibleProjects =>
      testProjects.where((p) => !p.isInternalProject).toList(growable: false);

  @override
  List<WorkspaceEntry> get dirEntries => testDirEntries;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'SearchFiles') {
      final q = body['query']?.toString() ?? '';
      fileSearchQueries.add(q);
      return {'files': searchHandler?.call(q) ?? const <String>[]};
    }
    return const {};
  }
}

class _FakeShellNavigation with ShellNavigation {
  _FakeShellNavigation({String filter = 'all'}) {
    sidebarFilter = filter;
    initializedProjectExpansion = true;
  }

  VoidCallback? onChanged;

  @override
  String mcpAppSessionKey(AgyController ctrl) => 'test';
  @override
  Future<void> createNewProject(AgyController ctrl) async {}
  @override
  void toggleSidebar() {}
  @override
  void toggleSidebarSearch() {}
  @override
  Future<void> openSettings({bool openAccount = false}) async {}
  @override
  void openInspectorTab(InspectorTab tab) {}
  @override
  void openReviewForFile(String uri) {}
  @override
  void openCustomization(String dirOrId) {}
  @override
  void openSidecarPanel(String sidecarId, String viewPath) {}
  @override
  void openMcpAppInSidePane(
    McpAppViewInfo view,
    String serverName,
    String toolName, {
    String toolArgsJson = '{}',
    String? cascadeId,
  }) {}
  @override
  void runSuggestedPrompt(String prompt) {}
  @override
  void openConversationById(String id) {}
  @override
  void openSplitConversation(
    AgyController ctrl,
    String id, {
    bool isSideQuestion = false,
  }) {}
  @override
  bool isTerminalVisible() => false;
  @override
  void updateShell(VoidCallback update) {
    update();
    onChanged?.call();
  }

  @override
  Future<void> promptRename(
    BuildContext context,
    AgyController ctrl,
    ConversationSummary item,
  ) async {}
  @override
  Future<void> copyConversationMarkdown(
    BuildContext context,
    AgyController ctrl,
    String cascadeId,
  ) async {}
  @override
  Future<void> revealInFileManager(String fsPath) async {}
}

double _contrastRatio(Color a, Color b) {
  final l1 = a.computeLuminance();
  final l2 = b.computeLuminance();
  final lighter = l1 > l2 ? l1 : l2;
  final darker = l1 > l2 ? l2 : l1;
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  testWidgets(
    'created project with null payload closes the dialog and refreshes',
    (tester) async {
      final ctrl = _ShellSettingsController(
        createResult: const (ok: true, project: null, error: null),
      );
      addTearDown(ctrl.dispose);

      CreateProjectDialogOutcome? outcome;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                onPressed: () async {
                  outcome = await showCreateProjectDialog(
                    context: context,
                    controller: ctrl,
                    initialRemote: true,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'RaceProject');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Create Project'));
      await tester.pumpAndSettle();

      expect(ctrl.createCalls, 1);
      expect(ctrl.refreshCalls, 1);
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('Failed to create project.'), findsNothing);
      expect(outcome, isNotNull);
      expect(outcome!.skipped, isFalse);
      expect(outcome!.project, isNull);
    },
  );

  testWidgets('openai voice preset uses /v1/audio/transcriptions', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _ShellSettingsController(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        voiceEngine: 'openai_compatible',
      ),
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(body: GeneralSettings(ctrl)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('OpenAI'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('OpenAI'));
    await tester.pumpAndSettle();
    expect(
      ctrl.settings.voiceApiUrl,
      'https://api.openai.com/v1/audio/transcriptions',
    );

    await tester.tap(find.text('Groq'));
    await tester.pumpAndSettle();
    expect(
      ctrl.settings.voiceApiUrl,
      'https://api.groq.com/openai/v1/audio/transcriptions',
    );
  });

  testWidgets('voice setting save after background change keeps other fields', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _ShellSettingsController(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        voiceEngine: 'local',
        activeWorkspaceUri: 'file:///old',
      ),
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(body: GeneralSettings(ctrl)),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> editAndVerify({
      required String triggerLabel,
      required String newValue,
      required String bgWorkspace,
      required VoidCallback verify,
    }) async {
      final scrollable = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.text(triggerLabel),
        200,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(triggerLabel));
      await tester.pumpAndSettle();

      ctrl.updateClientSettings(
        ctrl.settings.copyWith(activeWorkspaceUri: bgWorkspace),
      );
      await tester.pump();

      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        newValue,
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      expect(ctrl.settings.activeWorkspaceUri, bgWorkspace);
      verify();
    }

    await editAndVerify(
      triggerLabel: 'Set path',
      newValue: '/opt/sherpa-onnx',
      bgWorkspace: 'file:///bg-1',
      verify: () => expect(ctrl.settings.voiceRuntimePath, '/opt/sherpa-onnx'),
    );

    ctrl.updateClientSettings(
      ctrl.settings.copyWith(voiceEngine: 'openai_compatible'),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Endpoint URL'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Edit').first);
    await tester.pumpAndSettle();
    ctrl.updateClientSettings(
      ctrl.settings.copyWith(activeWorkspaceUri: 'file:///bg-2'),
    );
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'https://api.openai.com/v1/audio/transcriptions',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(ctrl.settings.activeWorkspaceUri, 'file:///bg-2');
    expect(
      ctrl.settings.voiceApiUrl,
      'https://api.openai.com/v1/audio/transcriptions',
    );

    await tester.scrollUntilVisible(
      find.text('API model'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Edit').last);
    await tester.pumpAndSettle();
    ctrl.updateClientSettings(
      ctrl.settings.copyWith(activeWorkspaceUri: 'file:///bg-3'),
    );
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'whisper-1',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(ctrl.settings.activeWorkspaceUri, 'file:///bg-3');
    expect(ctrl.settings.voiceApiModel, 'whisper-1');

    await editAndVerify(
      triggerLabel: 'Set key',
      newValue: 'sk-test-123',
      bgWorkspace: 'file:///bg-4',
      verify: () => expect(ctrl.settings.voiceApiKey, 'sk-test-123'),
    );
  });

  testWidgets('project groups apply the sidebar filter and offer show more', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final convs = <ConversationSummary>[
      for (var i = 0; i < 18; i++)
        ConversationSummary(
          cascadeId: 'c-$i',
          trajectoryId: 't-$i',
          title: 'Chat $i',
          pinned: i < 2,
        ),
      const ConversationSummary(
        cascadeId: 'c-arch',
        trajectoryId: 't-arch',
        title: 'Archived Chat',
        archived: true,
      ),
      const ConversationSummary(
        cascadeId: 'c-sub',
        trajectoryId: 't-sub',
        title: 'Subagent Chat',
        isSubagent: true,
      ),
      const ConversationSummary(
        cascadeId: 'c-int',
        trajectoryId: 't-int',
        title: 'Internal Chat',
      ),
    ];
    final internalProj = const ProjectItem(
      id: 'android-cli-plugin/device-hub',
      name: 'Device Hub',
      conversationIds: ['c-int'],
    );
    final proj = ProjectItem(
      id: 'p1',
      name: 'Alpha Project',
      conversationIds: [for (final c in convs) c.cascadeId],
    );
    final convById = {for (final c in convs) c.cascadeId: c};

    final ctrl = _ShellSettingsController(
      testConversations: convs,
      testProjects: [proj, internalProj],
    );
    addTearDown(ctrl.dispose);

    final shell = _FakeShellNavigation(filter: 'pinned')
      ..expandedProjects.add('p1');

    late StateSetter rebuildHost;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.dark,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              rebuildHost = setState;
              shell.onChanged = () => setState(() {});
              return SingleChildScrollView(
                child: SidebarProjects(shell, ctrl, [proj], convById, ''),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Chat 0'), findsOneWidget);
    expect(find.text('Chat 1'), findsOneWidget);
    expect(find.text('Chat 2'), findsNothing);
    expect(find.text('Archived Chat'), findsNothing);
    expect(find.text('Subagent Chat'), findsNothing);
    expect(find.text('Internal Chat'), findsNothing);

    rebuildHost(() => shell.sidebarFilter = 'all');
    await tester.pumpAndSettle();

    expect(find.text('Archived Chat'), findsNothing);
    expect(find.text('Subagent Chat'), findsNothing);
    expect(find.text('Internal Chat'), findsNothing);
    expect(find.text('Chat 14'), findsOneWidget);
    expect(find.text('Chat 15'), findsNothing);
    expect(find.text('Show 3 more'), findsOneWidget);

    await tester.tap(find.text('Show 3 more'));
    await tester.pumpAndSettle();

    expect(find.text('Chat 17'), findsOneWidget);
    expect(find.text('Show 3 more'), findsNothing);
  });

  testWidgets('palette hides archived and internal items and keeps a file quota', (
    tester,
  ) async {
    final convs = <ConversationSummary>[
      for (var i = 0; i < 30; i++)
        ConversationSummary(
          cascadeId: 'c-$i',
          trajectoryId: 't-$i',
          title: 'Item chat $i',
        ),
      const ConversationSummary(
        cascadeId: 'c-arch',
        trajectoryId: 't-arch',
        title: 'Item archived chat',
        archived: true,
      ),
      const ConversationSummary(
        cascadeId: 'c-sub',
        trajectoryId: 't-sub',
        title: 'Item subagent chat',
        isSubagent: true,
      ),
      const ConversationSummary(
        cascadeId: 'c-int',
        trajectoryId: 't-int',
        title: 'Item internal chat',
      ),
    ];
    const projects = [
      ProjectItem(id: 'p-vis', name: 'Item visible project'),
      ProjectItem(id: 'p-arch', name: 'Item archived project', archived: true),
      ProjectItem(
        id: 'android-cli-plugin/device-hub',
        name: 'Item internal project',
        conversationIds: ['c-int'],
      ),
    ];
    const files = [
      WorkspaceEntry(
        uri: 'file:///ws/item_a.dart',
        name: 'item_a.dart',
        isDirectory: false,
      ),
      WorkspaceEntry(
        uri: 'file:///ws/item_b.dart',
        name: 'item_b.dart',
        isDirectory: false,
      ),
    ];

    final ctrl = _ShellSettingsController(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        activeWorkspaceUri: 'file:///ws',
      ),
      testConversations: convs,
      testProjects: projects,
      testDirEntries: files,
      searchHandler: (_) => const ['file:///ws/nested/item_nested.dart'],
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.dark,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showAgyCommandPalette(
                context: context,
                controller: ctrl,
                onNewConversation: () {},
                onOpenSettings: () {},
                onOpenPlugins: () {},
                onOpenOverview: () {},
                onToggleSidebar: () {},
                onSelectConversation: (_) {},
                onOpenFile: (_) {},
                onSelectProject: (_) {},
              ),
              child: const Text('Open palette'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open palette'));
    await tester.pumpAndSettle();

    // Empty query still shows projects and files instead of only commands + chats.
    expect(find.text('Item visible project'), findsOneWidget);
    expect(find.text('item_a.dart'), findsOneWidget);
    expect(find.text('Item archived chat'), findsNothing);
    expect(find.text('Item subagent chat'), findsNothing);
    expect(find.text('Item internal chat'), findsNothing);
    expect(find.text('Item archived project'), findsNothing);
    expect(find.text('Item internal project'), findsNothing);

    await tester.enterText(find.byType(TextField), 'item');
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();

    expect(find.text('Item archived chat'), findsNothing);
    expect(find.text('Item subagent chat'), findsNothing);
    expect(find.text('Item internal chat'), findsNothing);
    expect(find.text('Item archived project'), findsNothing);
    expect(find.text('Item internal project'), findsNothing);
    expect(find.text('Item visible project'), findsOneWidget);
    expect(find.text('item_a.dart'), findsOneWidget);
    expect(find.text('item_nested.dart'), findsOneWidget);
  });

  test('plugin theme keeps onPrimary contrast at least 4.5', () {
    expect(parseHexColorArgb('#1e1e1eff'), 0xFF1E1E1E);
    expect(parseHexColorArgb('1A73E880'), 0x801A73E8);

    const amberLight = PluginThemeInfo(
      id: 'amber',
      label: 'Amber',
      mode: 'light',
      primaryHex: '#FFC107',
      primaryForegroundHex: '#000000',
    );
    final amberTheme = buildAgyTheme(
      brightness: Brightness.light,
      seedColor: const Color(kAgyDefaultSeedArgb),
      pluginTheme: amberLight,
    );
    expect(amberTheme.colorScheme.primary, const Color(0xFFFFC107));
    expect(amberTheme.colorScheme.onPrimary, const Color(0xFF000000));
    expect(
      _contrastRatio(
        amberTheme.colorScheme.primary,
        amberTheme.colorScheme.onPrimary,
      ),
      greaterThanOrEqualTo(4.5),
    );

    const amberBadFg = PluginThemeInfo(
      id: 'amber-bad',
      label: 'Amber Bad',
      mode: 'light',
      primaryHex: '#FFC107',
      primaryForegroundHex: '#FFFFFF',
    );
    final amberBadTheme = buildAgyTheme(
      brightness: Brightness.light,
      seedColor: const Color(kAgyDefaultSeedArgb),
      pluginTheme: amberBadFg,
    );
    expect(
      _contrastRatio(
        amberBadTheme.colorScheme.primary,
        amberBadTheme.colorScheme.onPrimary,
      ),
      greaterThanOrEqualTo(4.5),
    );

    const darkNoMode = PluginThemeInfo(
      id: 'dark-auto',
      label: 'Dark Auto',
      mode: '',
      backgroundHex: '#101218',
      foregroundHex: '#E6E8F0',
    );
    final lightWithDarkNoMode = buildAgyTheme(
      brightness: Brightness.light,
      seedColor: const Color(kAgyDefaultSeedArgb),
      pluginTheme: darkNoMode,
    );
    expect(lightWithDarkNoMode.colorScheme.surface, const Color(0xFFFFFFFF));

    final darkWithDarkNoMode = buildAgyTheme(
      brightness: Brightness.dark,
      seedColor: const Color(kAgyDefaultSeedArgb),
      pluginTheme: darkNoMode,
    );
    expect(darkWithDarkNoMode.colorScheme.surface, const Color(0xFF101218));
    expect(
      _contrastRatio(
        darkWithDarkNoMode.colorScheme.onSurface,
        darkWithDarkNoMode.colorScheme.surfaceContainerHighest,
      ),
      greaterThanOrEqualTo(4.5),
    );

    const transparentBg = PluginThemeInfo(
      id: 'transparent',
      label: 'Transparent',
      mode: 'dark',
      backgroundHex: '#00000000',
      foregroundHex: '#FFFFFF',
    );
    final transparentDark = buildAgyTheme(
      brightness: Brightness.dark,
      seedColor: const Color(kAgyDefaultSeedArgb),
      pluginTheme: transparentBg,
    );
    expect(transparentDark.colorScheme.surface.a, 1.0);

    const zeroContrast = PluginThemeInfo(
      id: 'invisible',
      label: 'Invisible',
      mode: 'dark',
      backgroundHex: '#222222',
      foregroundHex: '#222222',
    );
    final baseDark = buildAgyTheme(
      brightness: Brightness.dark,
      seedColor: const Color(kAgyDefaultSeedArgb),
    );
    final fallbackDark = buildAgyTheme(
      brightness: Brightness.dark,
      seedColor: const Color(kAgyDefaultSeedArgb),
      pluginTheme: zeroContrast,
    );
    expect(fallbackDark.colorScheme.surface, baseDark.colorScheme.surface);
    expect(fallbackDark.colorScheme.onSurface, baseDark.colorScheme.onSurface);
  });

  testWidgets(
    'palette enforces 6/5/3/4 empty and 4/10/4/6 query category quotas with backfill',
    (tester) async {
      final convs = [
        for (var i = 0; i < 20; i++)
          ConversationSummary(
            cascadeId: 'qc-$i',
            trajectoryId: 'qt-$i',
            title: 'Chat o $i',
          ),
      ];
      final projects = [
        for (var i = 0; i < 10; i++)
          ProjectItem(id: 'qp-$i', name: 'Project $i'),
      ];
      final files = [
        for (var i = 0; i < 10; i++)
          WorkspaceEntry(
            uri: 'file:///ws/file_o_$i.dart',
            name: 'file_o_$i.dart',
            isDirectory: false,
          ),
      ];

      final ctrl = _ShellSettingsController(
        initialSettings: const ClientSettings(
          autoStartServer: false,
          activeWorkspaceUri: 'file:///ws',
        ),
        testConversations: convs,
        testProjects: projects,
        testDirEntries: files,
      );
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showAgyCommandPalette(
                  context: context,
                  controller: ctrl,
                  onNewConversation: () {},
                  onOpenSettings: () {},
                  onOpenPlugins: () {},
                  onOpenOverview: () {},
                  onToggleSidebar: () {},
                  onSelectConversation: (_) {},
                  onOpenFile: (_) {},
                  onSelectProject: (_) {},
                ),
                child: const Text('Open palette'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open palette'));
      await tester.pumpAndSettle();

      // Empty query quotas: 6 commands, 5 chats, 3 projects, 4 files (18 total).
      expect(find.text('New Conversation'), findsOneWidget);
      expect(find.text('Check Backend Updates'), findsOneWidget);
      expect(find.text('Chat o 4'), findsOneWidget);
      expect(find.text('Chat o 5'), findsNothing);
      expect(find.text('Project 2'), findsOneWidget);
      expect(find.text('Project 3'), findsNothing);
      expect(find.text('file_o_3.dart'), findsOneWidget);
      expect(find.text('file_o_4.dart'), findsNothing);

      // Query 'o' matches all 4 categories -> exact 4/10/4/6 = 24.
      await tester.enterText(find.byType(TextField), 'o');
      await tester.pumpAndSettle();
      expect(find.text('New Conversation'), findsOneWidget);
      expect(find.text('Plugins & Tools'), findsOneWidget);
      expect(find.text('Settings'), findsNothing);
      expect(find.text('Chat o 9'), findsOneWidget);
      expect(find.text('Chat o 10'), findsNothing);
      expect(find.text('Project 3'), findsOneWidget);
      expect(find.text('Project 4'), findsNothing);
      expect(find.text('file_o_5.dart'), findsOneWidget);
      expect(find.text('file_o_6.dart'), findsNothing);

      // Backfill: 'Chat' matches 1 command ('New Conversation') + 20 chats -> all 20 fit.
      await tester.enterText(find.byType(TextField), 'Chat');
      await tester.pumpAndSettle();
      expect(find.text('New Conversation'), findsOneWidget);
      expect(find.text('Chat o 19'), findsOneWidget);
    },
  );

  testWidgets(
    'palette preserves ctrl.searchResults and cancels debounce timer on dispose',
    (tester) async {
      final ctrl = _ShellSettingsController(
        initialSettings: const ClientSettings(
          autoStartServer: false,
          activeWorkspaceUri: 'file:///ws',
        ),
        searchHandler: (q) => q == 'seed'
            ? const ['file:///ws/existing_panel_result.dart']
            : const ['file:///ws/palette_only.dart'],
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.searchFilesInWorkspace('seed');
      expect(ctrl.searchResults, ['file:///ws/existing_panel_result.dart']);
      ctrl.fileSearchQueries.clear();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showAgyCommandPalette(
                  context: context,
                  controller: ctrl,
                  onNewConversation: () {},
                  onOpenSettings: () {},
                  onOpenPlugins: () {},
                  onOpenOverview: () {},
                  onToggleSidebar: () {},
                  onSelectConversation: (_) {},
                  onOpenFile: (_) {},
                  onSelectProject: (_) {},
                ),
                child: const Text('Open palette'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open palette'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'palette');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();

      expect(find.text('palette_only.dart'), findsOneWidget);
      expect(ctrl.searchResults, ['file:///ws/existing_panel_result.dart']);

      // Typing and closing before debounce elapses cancels the timer cleanly.
      ctrl.fileSearchQueries.clear();
      await tester.enterText(find.byType(TextField), 'cancelled');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(ctrl.fileSearchQueries, isEmpty);
    },
  );

  testWidgets(
    'palette resolves relative SearchFiles paths against activeWorkspaceUri',
    (tester) async {
      String? openedUri;
      final ctrl = _ShellSettingsController(
        initialSettings: const ClientSettings(
          autoStartServer: false,
          activeWorkspaceUri: 'file:///ws',
        ),
        searchHandler: (_) => const ['nested/rel_item.dart'],
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showAgyCommandPalette(
                  context: context,
                  controller: ctrl,
                  onNewConversation: () {},
                  onOpenSettings: () {},
                  onOpenPlugins: () {},
                  onOpenOverview: () {},
                  onToggleSidebar: () {},
                  onSelectConversation: (_) {},
                  onOpenFile: (uri) => openedUri = uri,
                  onSelectProject: (_) {},
                ),
                child: const Text('Open palette'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open palette'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'rel');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();

      expect(find.text('rel_item.dart'), findsOneWidget);
      expect(find.text('/ws/nested/rel_item.dart'), findsOneWidget);
      await tester.tap(find.text('rel_item.dart'));
      await tester.pumpAndSettle();
      expect(openedUri, 'file:///ws/nested/rel_item.dart');
    },
  );

  testWidgets(
    'project subtitle and hideEmptyProjects ignore archived, hidden, internal, and missing ids',
    (tester) async {
      const convs = [
        ConversationSummary(
          cascadeId: 'c-vis',
          trajectoryId: 't-vis',
          title: 'Visible chat',
        ),
        ConversationSummary(
          cascadeId: 'c-arch',
          trajectoryId: 't-arch',
          title: 'Archived chat',
          archived: true,
        ),
        ConversationSummary(
          cascadeId: 'c-sub',
          trajectoryId: 't-sub',
          title: 'Subagent chat',
          isSubagent: true,
        ),
        ConversationSummary(
          cascadeId: 'c-int',
          trajectoryId: 't-int',
          title: 'Internal chat',
        ),
      ];
      const projects = [
        ProjectItem(
          id: 'p-mixed',
          name: 'Mixed Project',
          conversationIds: ['c-vis', 'c-arch', 'c-sub', 'c-int', 'c-missing'],
        ),
        ProjectItem(
          id: 'p-only-hidden',
          name: 'Ghost Project',
          conversationIds: ['c-arch', 'c-sub', 'c-int', 'c-missing'],
        ),
        ProjectItem(
          id: 'android-cli-plugin/device-hub',
          name: 'Device Hub',
          conversationIds: ['c-int'],
        ),
      ];

      final ctrl = _ShellSettingsController(
        testConversations: convs,
        testProjects: projects,
      );
      addTearDown(ctrl.dispose);

      final shell = _FakeShellNavigation()..hideEmptyProjects = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: Column(
              children: [
                Expanded(child: SidebarLists(shell, ctrl)),
                Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showAgyCommandPalette(
                      context: context,
                      controller: ctrl,
                      onNewConversation: () {},
                      onOpenSettings: () {},
                      onOpenPlugins: () {},
                      onOpenOverview: () {},
                      onToggleSidebar: () {},
                      onSelectConversation: (_) {},
                      onOpenFile: (_) {},
                      onSelectProject: (_) {},
                    ),
                    child: const Text('Open palette'),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Mixed Project'), findsOneWidget);
      expect(find.text('Ghost Project'), findsNothing);

      await tester.tap(find.text('Open palette'));
      await tester.pumpAndSettle();

      expect(find.text('Mixed Project'), findsWidgets);
      expect(find.text('1 conversations'), findsOneWidget);
      expect(find.text('0 conversations'), findsOneWidget);
    },
  );

  test(
    'plugin theme preserves contrast for low-contrast sidebar/card and background-only themes',
    () {
      const badSurfacesDark = PluginThemeInfo(
        id: 'bad-surfaces',
        label: 'Bad Surfaces',
        mode: 'dark',
        backgroundHex: '#101218',
        foregroundHex: '#E6E8F0',
        sidebarHex: '#DCE0EC',
        cardHex: '#E0E4EE',
      );
      final fixedDark = buildAgyTheme(
        brightness: Brightness.dark,
        seedColor: const Color(kAgyDefaultSeedArgb),
        pluginTheme: badSurfacesDark,
      );
      expect(
        _contrastRatio(
          fixedDark.colorScheme.onSurface,
          fixedDark.colorScheme.surfaceContainerLow,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(
          fixedDark.colorScheme.onSurface,
          fixedDark.colorScheme.surfaceContainer,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(
          fixedDark.colorScheme.onSurface,
          fixedDark.colorScheme.surfaceContainerHigh,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(
          fixedDark.colorScheme.onSurface,
          fixedDark.colorScheme.surfaceContainerHighest,
        ),
        greaterThanOrEqualTo(4.5),
      );

      const bgOnlyDark = PluginThemeInfo(
        id: 'bg-only',
        label: 'BG Only',
        mode: 'dark',
        backgroundHex: '#202632',
      );
      final bgOnlyTheme = buildAgyTheme(
        brightness: Brightness.dark,
        seedColor: const Color(kAgyDefaultSeedArgb),
        pluginTheme: bgOnlyDark,
      );
      expect(
        _contrastRatio(
          bgOnlyTheme.colorScheme.onSurfaceVariant,
          bgOnlyTheme.colorScheme.surface,
        ),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(
          bgOnlyTheme.colorScheme.onSurfaceVariant,
          bgOnlyTheme.colorScheme.surfaceContainerHighest,
        ),
        greaterThanOrEqualTo(4.5),
      );
    },
  );

  test(
    'resolvePaletteWorkspaceFile distinguishes POSIX and Windows drive URIs',
    () {
      final posixOnWin = resolvePaletteWorkspaceFile(
        'nested/rel_item.dart',
        'file:///ws',
        windows: true,
      );
      expect(posixOnWin, isNotNull);
      expect(posixOnWin!.path, '/ws/nested/rel_item.dart');
      expect(posixOnWin.uri, 'file:///ws/nested/rel_item.dart');
      expect(posixOnWin.name, 'rel_item.dart');

      final winDrive = resolvePaletteWorkspaceFile(
        'nested/rel_item.dart',
        'file:///C:/ws',
        windows: true,
      );
      expect(winDrive, isNotNull);
      expect(winDrive!.path, r'C:\ws\nested\rel_item.dart');
      expect(winDrive.uri, 'file:///C:/ws/nested/rel_item.dart');
      expect(winDrive.name, 'rel_item.dart');

      final encodedWinDrive = resolvePaletteWorkspaceFile(
        'nested/rel_item.dart',
        'file:///c%3A/ws',
        windows: true,
      );
      expect(encodedWinDrive, isNotNull);
      expect(encodedWinDrive!.path, r'c:\ws\nested\rel_item.dart');
      expect(encodedWinDrive.uri, 'file:///c:/ws/nested/rel_item.dart');
      expect(encodedWinDrive.name, 'rel_item.dart');
    },
  );
}
