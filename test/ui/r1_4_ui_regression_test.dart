import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/android_sidecar.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/pages/chat/mcp.dart';
import 'package:agy_client/ui/pages/extensions/badges.dart';
import 'package:agy_client/ui/pages/extensions/content.dart';
import 'package:agy_client/ui/pages/extensions/mcp.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/plugin_detail_view.dart';
import 'package:agy_client/ui/pages/settings/diagnostics.dart';
import 'package:agy_client/ui/pages/settings/general.dart';
import 'package:agy_client/ui/shell/navigation.dart';
import 'package:agy_client/ui/shell/sidebar/projects.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/command_palette_dialog.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/sidecar_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _R14UiBackend extends FakeNativeBackend {
  _R14UiBackend({
    super.serverState = 'stopped',
    super.initialSettings = const ClientSettings(autoStartServer: false),
  });

  @override
  ServerStatus getServerStatus() => ServerStatus(
    state: serverState,
    port: serverState == 'running' ? 7671 : 0,
    pid: serverState == 'running' ? 4242 : null,
  );
}

class _R14UiController extends HermeticTestController {
  _R14UiController({
    required _R14UiBackend backend,
    this.testProjects,
    this.testConversations = const [],
    this.inMemoryGeminiSettings = false,
  }) : _uiBackend = backend,
       super(backend: backend);

  final _R14UiBackend _uiBackend;
  List<ProjectItem>? testProjects;
  final List<ConversationSummary> testConversations;
  final bool inMemoryGeminiSettings;

  @override
  Future<void> updateGeminiUserSettings(GeminiUserSettings next) async {
    if (!inMemoryGeminiSettings) {
      return super.updateGeminiUserSettings(next);
    }
    settingsController.geminiUserSettings = next;
    notifyListeners();
  }

  void setGeminiUserSettingsForTest(GeminiUserSettings next) {
    settingsController.geminiUserSettings = next;
    notifyListeners();
  }

  void setServerStateForTest(String state) {
    _uiBackend.serverState = state;
    notifySlices({ChangeSlice.server}, shellVisible: false, lastError: null);
  }

  @override
  ServerStatus get serverStatus => _uiBackend.getServerStatus();

  @override
  List<ProjectItem> get projects => testProjects ?? super.projects;

  @override
  List<ConversationSummary> get conversations =>
      testConversations.isNotEmpty ? testConversations : super.conversations;

  void pushMcp(List<Map<String, dynamic>> states) {
    final slices = <ChangeSlice>{};
    pluginController.applyPluginEvent('mcp_states', {'states': states}, slices);
    notifyListeners();
  }

  void pushPlugins(List<Map<String, dynamic>> plugins) {
    final slices = <ChangeSlice>{};
    pluginController.applyPluginEvent('plugins', {'plugins': plugins}, slices);
    notifyListeners();
  }

  void bumpWorkspaceGeneration() {
    workspaceController.trackedWorkspaces = const [];
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async => const {};
}

class _FakeShell with ShellNavigation {
  _FakeShell() {
    initializedProjectExpansion = true;
  }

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
  void openBackgroundTask(String? taskId) {}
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
  void updateShell(VoidCallback update) => update();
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

class _ControlledProcess implements Process {
  _ControlledProcess({required this.exitFuture, required String stdoutText})
    : stdout = Stream.value(stdoutText.codeUnits),
      stderr = const Stream.empty();

  final Future<int> exitFuture;

  @override
  Future<int> get exitCode => exitFuture;

  @override
  final Stream<List<int>> stdout;

  @override
  final Stream<List<int>> stderr;

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  int get pid => 555;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}

double _contrastRatio(Color a, Color b) {
  final l1 = a.computeLuminance();
  final l2 = b.computeLuminance();
  final lighter = l1 > l2 ? l1 : l2;
  final darker = l1 > l2 ? l2 : l1;
  return (lighter + 0.05) / (darker + 0.05);
}

Widget _app(Widget child, {ThemeData? theme}) => MaterialApp(
  theme:
      theme ??
      buildAgyTheme(
        brightness: Brightness.dark,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
  home: Scaffold(body: child),
);

void main() {
  testWidgets('R1-3-1: MCP Sign in buttons are disabled when server is stopped', (
    tester,
  ) async {
    final ctrl = _R14UiController(backend: _R14UiBackend(serverState: 'stopped'));
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    ctrl.pushPlugins([
      {
        'id': 'acme',
        'name': 'acme',
        'path': '/plugins/acme',
        'enabled': true,
        'mcpServers': [
          {'serverName': 'acme_api', 'originalServerName': 'api'},
        ],
      },
    ]);
    ctrl.pushMcp([
      {
        'spec': {'serverName': 'acme_api', 'pluginName': 'acme'},
        'status': 'MCP_SERVER_STATUS_NEEDS_AUTH',
      },
    ]);
    final plugin = ctrl.plugins.single;

    await tester.pumpWidget(
      _app(
        Column(
          children: [
            Builder(
              builder: (context) => buildMcpServersSection(context, ctrl, plugin),
            ),
            Expanded(
              child: Builder(
                builder: (context) => buildMcpList(
                  context,
                  ctrl,
                  expandedServers: const {},
                  update: (_) {},
                  openPlugin: (_) {},
                ),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    final buttons = tester
        .widgetList<FilledButton>(find.widgetWithText(FilledButton, 'Sign in'))
        .toList();
    expect(buttons, hasLength(2));
    for (final button in buttons) {
      expect(button.onPressed, isNull);
    }
  });

  testWidgets('R1-3-2: PluginDetailView passes untrustedReadme=true, safe allowedImageBaseDir, and no privileged callbacks', (
    tester,
  ) async {
    final ctrl = _R14UiController(backend: _R14UiBackend(serverState: 'running'));
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    final absPluginPath = Platform.isWindows
        ? r'C:\opt\plugins\demo'
        : '/opt/plugins/demo';
    for (final (path, expectedBase) in [
      ('', null),
      ('relative/plugin', null),
      if (Platform.isWindows) ('/opt/plugins/demo', null),
      (absPluginPath, absPluginPath),
    ]) {
      ctrl.pushPlugins([
        {
          'id': 'demo',
          'name': 'demo',
          'path': path,
          'enabled': true,
          'readme': '# Hello\n\nSee [x](customization://evil)',
        },
      ]);
      await tester.pumpWidget(
        _app(
          PluginDetailView(
            key: ValueKey(path),
            controller: ctrl,
            pluginKey: 'demo',
            onBack: () {},
            onOpenFile: (_) {},
            onOpenCustomization: (_) {},
            onOpenSidecar: (_, _) {},
          ),
        ),
      );
      await tester.pump();
      final md = tester.widget<AgyMarkdownView>(find.byType(AgyMarkdownView));
      expect(md.untrustedReadme, isTrue);
      expect(md.allowedImageBaseDir, expectedBase);
      expect(md.onOpenFile, isNull);
      expect(md.onOpenCustomization, isNull);
      expect(md.onOpenSidecar, isNull);
    }
  });

  testWidgets('R1-3-8: NativeSidecarsPanel refcounts in-flight AVD launches across workspace changes', (
    tester,
  ) async {
    final backend = _R14UiBackend(
      serverState: 'running',
      initialSettings: const ClientSettings(
        autoStartServer: false,
        activeWorkspaceUri: 'file:///ws-1',
      ),
    );
    final ctrl = _R14UiController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    final firstLaunchLookup = Completer<int>();
    final secondLaunchLookup = Completer<int>();
    var emulatorLookups = 0;
    final runner = ProcessRunner(
      isWindows: false,
      environment: const {},
      fileExists: (path) async => path == '/usr/bin/which',
      startProcess: (
        exe,
        args, {
        workingDirectory,
        environment,
        mode = ProcessStartMode.normal,
        runInShell = false,
      }) async {
        if (args.contains('adb')) {
          return _ControlledProcess(
            exitFuture: Future.value(0),
            stdoutText: '/opt/sdk/adb\n',
          );
        }
        if (args.contains('devices')) {
          return _ControlledProcess(
            exitFuture: Future.value(0),
            stdoutText: 'List of devices attached\n',
          );
        }
        if (args.contains('-list-avds')) {
          return _ControlledProcess(
            exitFuture: Future.value(0),
            stdoutText: 'Pixel_8\n',
          );
        }
        if (args.contains('emulator')) {
          emulatorLookups++;
          if (emulatorLookups == 2) {
            return _ControlledProcess(
              exitFuture: firstLaunchLookup.future,
              stdoutText: '/opt/sdk/emulator\n',
            );
          }
          if (emulatorLookups == 4) {
            return _ControlledProcess(
              exitFuture: secondLaunchLookup.future,
              stdoutText: '/opt/sdk/emulator\n',
            );
          }
          return _ControlledProcess(
            exitFuture: Future.value(0),
            stdoutText: '/opt/sdk/emulator\n',
          );
        }
        return _ControlledProcess(
          exitFuture: Future.value(0),
          stdoutText: '',
        );
      },
    );

    await tester.pumpWidget(
      _app(NativeSidecarsPanel(controller: ctrl, processRunner: runner)),
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
    await pumpWidgetUntil(tester, () => find.text('Pixel_8').evaluate().isNotEmpty);

    // Launch 1 starts and blocks inside resolveTool('emulator').
    await tester.tap(find.text('Pixel_8'));
    await pumpWidgetUntil(tester, () => emulatorLookups == 2);

    // Switch workspace (clears _launchingAvds, keeps in-flight refcount = 1).
    ctrl.updateClientSettings(
      ctrl.settings.copyWith(activeWorkspaceUri: 'file:///ws-2'),
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
    await pumpWidgetUntil(tester, () => find.text('Pixel_8').evaluate().isNotEmpty);

    // Launch 2 starts (refcount = 2) and blocks inside resolveTool('emulator').
    await tester.tap(find.text('Pixel_8'));
    await pumpWidgetUntil(tester, () => emulatorLookups == 4);

    // Launch 1 finishes -> refcount drops to 1 (must stay protected!).
    firstLaunchLookup.complete(0);
    await tester.pump();
    await tester.pump();

    // Refresh completes while Launch 2 is still in flight; ActionChip must remain disabled.
    await tester.tap(find.byTooltip('Refresh ADB & AVDs'));
    await pumpWidgetUntil(tester, () => emulatorLookups >= 5);
    await tester.pump(const Duration(milliseconds: 50));
    final chipWhileActive = tester.widget<ActionChip>(
      find.widgetWithText(ActionChip, 'Pixel_8'),
    );
    expect(chipWhileActive.onPressed, isNull);

    secondLaunchLookup.complete(0);
    await tester.pumpAndSettle();
  });

  test('R1-3-13: redactSupportLogLine handles escaped quotes and backslashes in JSON passwords', () {
    expect(
      redactSupportLogLine(r'payload="{\"password\":\"foo\\\"bar\"}"'),
      r'payload="{\"password\":\"[REDACTED]\"}"',
    );
    expect(
      redactSupportLogLine(r'payload="{\"password\":\"foo\\\\\"}"'),
      r'payload="{\"password\":\"[REDACTED]\"}"',
    );
    expect(
      redactSupportLogLine(r'payload="{\"pwd\":\"a\\\"b\\\"c\"}"'),
      r'payload="{\"pwd\":\"[REDACTED]\"}"',
    );
  });

  test('R1-3-13: plugin theme error/onError meets WCAG AA contrast', () {
    for (final (brightness, mode, hex) in [
      (Brightness.dark, 'dark', '#FFFF00'),
      (Brightness.dark, 'dark', '#400000'),
      (Brightness.light, 'light', '#400000'),
      (Brightness.light, 'light', '#FFFF00'),
    ]) {
      final theme = buildAgyTheme(
        brightness: brightness,
        seedColor: const Color(kAgyDefaultSeedArgb),
        pluginTheme: PluginThemeInfo(
          id: 'err-$mode-$hex',
          label: 'Error $mode $hex',
          mode: mode,
          errorHex: hex,
        ),
      );
      expect(
        _contrastRatio(theme.colorScheme.error, theme.colorScheme.onError),
        greaterThanOrEqualTo(4.5),
        reason: '$mode $hex',
      );
    }
  });

  testWidgets('R1-3-13: command palette pluralizes conversation count accurately', (
    tester,
  ) async {
    final ctrl = _R14UiController(
      backend: _R14UiBackend(serverState: 'running'),
      testConversations: const [
        ConversationSummary(cascadeId: 'c1', trajectoryId: 't1', title: 'One'),
        ConversationSummary(cascadeId: 'c2', trajectoryId: 't2', title: 'Two'),
        ConversationSummary(cascadeId: 'c3', trajectoryId: 't3', title: 'Three'),
      ],
      testProjects: const [
        ProjectItem(id: 'p1', name: 'Solo Project', conversationIds: ['c1']),
        ProjectItem(
          id: 'p2',
          name: 'Pair Project',
          conversationIds: ['c2', 'c3'],
        ),
      ],
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => FilledButton(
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
            child: const Text('Palette'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Palette'));
    await tester.pumpAndSettle();

    expect(find.text('1 conversation'), findsOneWidget);
    expect(find.text('2 conversations'), findsOneWidget);
  });

  testWidgets('R1-3-13: SidebarProjects resets expanded list state on controller change', (
    tester,
  ) async {
    final convs = {
      for (var i = 0; i < 18; i++)
        'c$i': ConversationSummary(
          cascadeId: 'c$i',
          trajectoryId: 't$i',
          title: 'Chat $i',
        ),
    };
    final proj = ProjectItem(
      id: 'p1',
      name: 'Alpha',
      conversationIds: convs.keys.toList(),
    );
    final ctrl1 = _R14UiController(
      backend: _R14UiBackend(serverState: 'running'),
      testProjects: [proj],
      testConversations: convs.values.toList(),
    );
    final ctrl2 = _R14UiController(
      backend: _R14UiBackend(serverState: 'running'),
      testProjects: [proj],
      testConversations: convs.values.toList(),
    );
    addTearDown(ctrl1.dispose);
    addTearDown(ctrl2.dispose);
    final shell = _FakeShell()..expandedProjects.add('p1');

    await tester.pumpWidget(
      _app(
        SingleChildScrollView(
          child: SidebarProjects(shell, ctrl1, [proj], convs, ''),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show 13 more'));
    await tester.pumpAndSettle();
    expect(find.text('Chat 17'), findsOneWidget);
    expect(find.text('Show less'), findsOneWidget);

    await tester.pumpWidget(
      _app(
        SingleChildScrollView(
          child: SidebarProjects(shell, ctrl2, [proj], convs, ''),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Chat 17'), findsNothing);
    expect(find.text('Show 13 more'), findsOneWidget);
  });

  testWidgets('R1-3-13: GeneralSettings command allowlist dialog merges against latest items', (
    tester,
  ) async {
    final ctrl = _R14UiController(
      backend: _R14UiBackend(serverState: 'running'),
      inMemoryGeminiSettings: true,
    );
    addTearDown(ctrl.dispose);
    ctrl.setGeminiUserSettingsForTest(
      const GeminiUserSettings(commandAllowlist: ['git status']),
    );

    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_app(GeneralSettings(ctrl)));
    await tester.pumpAndSettle();

    // Open Add dialog on Command allowlist (first Add button).
    final addButton = find.widgetWithText(TextButton, 'Add').first;
    await tester.ensureVisible(addButton);
    await tester.tap(addButton);
    await tester.pumpAndSettle();

    // Simulate concurrent addition and unrelated flag change while dialog is open.
    await ctrl.updateGeminiUserSettings(
      ctrl.geminiUserSettings.copyWith(
        commandAllowlist: ['git status', 'cargo test'],
        enableTerminalSandbox: true,
      ),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'flutter test');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(
      ctrl.geminiUserSettings.commandAllowlist,
      ['git status', 'cargo test', 'flutter test'],
    );
    expect(ctrl.geminiUserSettings.enableTerminalSandbox, isTrue);
  });

  testWidgets('R1-3-14: buildThemesSection does not overflow on narrow viewport with long label and mode', (
    tester,
  ) async {
    final ctrl = _R14UiController(backend: _R14UiBackend(serverState: 'running'));
    addTearDown(ctrl.dispose);
    final longLabel = 'VeryLongUnbreakableThemeLabel_${'X' * 120}';
    final longMode = 'very_long_mode_${'Y' * 80}';
    final plugin = PluginItem(
      id: 'theme-plugin',
      name: 'theme-plugin',
      themes: [
        PluginThemeInfo(
          id: 't1',
          label: longLabel,
          mode: longMode,
          primaryHex: '#3366FF',
          backgroundHex: '#111111',
          sidebarHex: '#222222',
          cardHex: '#333333',
        ),
      ],
    );

    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(2.0),
            ),
            child: SizedBox(
              width: 240,
              child: SingleChildScrollView(
                child: buildThemesSection(context, ctrl, plugin),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('R1-3-1: McpSignInPrompts gates Sign in on serverStatus.isRunning and rebuilds', (
    tester,
  ) async {
    final ctrl = _R14UiController(backend: _R14UiBackend(serverState: 'stopped'));
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    ctrl.pushMcp([
      {
        'spec': {'serverName': 'acme_api', 'pluginName': 'acme'},
        'status': 'MCP_SERVER_STATUS_NEEDS_AUTH',
      },
    ]);

    await tester.pumpWidget(_app(McpSignInPrompts(controller: ctrl)));
    await tester.pump();

    FilledButton signInButton() => tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Sign in'),
    );

    expect(signInButton().onPressed, isNull);

    ctrl.setServerStateForTest('running');
    await tester.pump();
    expect(signInButton().onPressed, isNotNull);

    ctrl.setServerStateForTest('stopped');
    await tester.pump();
    expect(signInButton().onPressed, isNull);
  });

  testWidgets('R1-3-13: GeneralSettings InputChip.onDeleted reads latest items', (
    tester,
  ) async {
    final ctrl = _R14UiController(
      backend: _R14UiBackend(serverState: 'running'),
      inMemoryGeminiSettings: true,
    );
    addTearDown(ctrl.dispose);
    ctrl.setGeminiUserSettingsForTest(
      const GeminiUserSettings(commandAllowlist: ['git status', 'cargo test']),
    );

    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_app(GeneralSettings(ctrl)));
    await tester.pumpAndSettle();

    final chipFinder = find.widgetWithText(InputChip, 'git status');
    await tester.ensureVisible(chipFinder);
    final staleOnDeleted = tester.widget<InputChip>(chipFinder).onDeleted!;

    await ctrl.updateGeminiUserSettings(
      ctrl.geminiUserSettings.copyWith(
        commandAllowlist: ['git status', 'cargo test', 'go test'],
      ),
    );
    await tester.pump();

    staleOnDeleted();
    await tester.pump();

    expect(
      ctrl.geminiUserSettings.commandAllowlist,
      ['cargo test', 'go test'],
    );
  });

  testWidgets('R1-3-13: SidebarProjects clears expanded list state when projects become empty', (
    tester,
  ) async {
    final convs = {
      for (var i = 0; i < 18; i++)
        'c$i': ConversationSummary(
          cascadeId: 'c$i',
          trajectoryId: 't$i',
          title: 'Chat $i',
        ),
    };
    final proj = ProjectItem(
      id: 'p1',
      name: 'Alpha',
      conversationIds: convs.keys.toList(),
    );
    final ctrl = _R14UiController(
      backend: _R14UiBackend(serverState: 'running'),
      testProjects: [proj],
      testConversations: convs.values.toList(),
    );
    addTearDown(ctrl.dispose);
    final shell = _FakeShell()..expandedProjects.add('p1');

    Widget buildSidebar(List<ProjectItem> projects) => _app(
      SingleChildScrollView(
        child: SidebarProjects(shell, ctrl, projects, convs, ''),
      ),
    );

    await tester.pumpWidget(buildSidebar([proj]));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show 13 more'));
    await tester.pumpAndSettle();
    expect(find.text('Chat 17'), findsOneWidget);
    expect(find.text('Show less'), findsOneWidget);

    // Collapsing the project clears expanded state so re-expanding starts at 5.
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(buildSidebar([proj]));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(buildSidebar([proj]));
    await tester.pumpAndSettle();
    expect(find.text('Chat 17'), findsNothing);
    expect(find.text('Show 13 more'), findsOneWidget);

    // Expand again and confirm stale project removal also resets it.
    await tester.tap(find.text('Show 13 more'));
    await tester.pumpAndSettle();
    expect(find.text('Chat 17'), findsOneWidget);

    ctrl.testProjects = const [];
    await tester.pumpWidget(buildSidebar(const []));
    await tester.pumpAndSettle();

    ctrl.testProjects = [proj];
    await tester.pumpWidget(buildSidebar([proj]));
    await tester.pumpAndSettle();
    expect(find.text('Chat 17'), findsNothing);
    expect(find.text('Show 13 more'), findsOneWidget);
  });

  testWidgets('R1-3-14: BadgeChip constrains label to single line with ellipsis', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        SizedBox(
          width: 80,
          child: BadgeChip(
            'very_long_mode_label_${'Y' * 40}',
            background: Colors.black,
            foreground: Colors.white,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final text = tester.widget<Text>(
      find.descendant(of: find.byType(BadgeChip), matching: find.byType(Text)),
    );
    expect(text.maxLines, 1);
    expect(text.overflow, TextOverflow.ellipsis);
  });
}
