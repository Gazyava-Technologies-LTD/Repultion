import 'dart:async';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/pages/inspector/overview.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/settings/account.dart';
import 'package:agy_client/ui/pages/settings/appearance.dart';
import 'package:agy_client/ui/pages/settings/application.dart';
import 'package:agy_client/ui/pages/settings/controls.dart';
import 'package:agy_client/ui/pages/settings/conversations.dart';
import 'package:agy_client/ui/pages/settings/general.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/shell/navigation.dart';
import 'package:agy_client/ui/shell/sidebar/conversation_tile.dart';
import 'package:agy_client/ui/shell/sidebar/project_row.dart';
import 'package:agy_client/ui/shell/sidebar/projects.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/create_project_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ShellLowController extends HermeticTestController {
  _ShellLowController({
    ClientSettings? initialSettings,
    this.testProjects = const [],
    this.testConversations = const [],
    this.testAccounts = const [],
    this.testVoiceState = const VoiceState(),
    this.testTokenBase = const CustomizationTokenBase(),
    this.testAlphaGateState = 'unpatched',
    this.failCreateProjectError,
    FakeNativeBackend? backend,
  }) : _settingsState =
           initialSettings ?? const ClientSettings(autoStartServer: false),
       super(
         backend:
             backend ??
             FakeNativeBackend(
               nativeLoaded: false,
               serverState: 'running',
               initialSettings:
                   initialSettings ??
                   const ClientSettings(autoStartServer: false),
             ),
       );

  ClientSettings _settingsState;
  final List<ProjectItem> testProjects;
  final List<ConversationSummary> testConversations;
  final List<AccountProfile> testAccounts;
  final VoiceState testVoiceState;
  final CustomizationTokenBase testTokenBase;
  final String testAlphaGateState;
  final String? failCreateProjectError;
  RemoteHostDescriptor? testRemote;

  final List<String> openWorkspaceCalls = [];
  final List<Map<String, dynamic>> createProjectCalls = [];

  File prefsFile(String dataDir) => settingsController.uiPreferencesFile(dataDir);

  void reloadUiPrefs(String dataDir, {String? homeDir}) =>
      settingsController.loadUiPreferences(dataDir, homeDir: homeDir);

  Future<void> flushUiPrefs() => settingsController.flushUiPreferences();

  void setTestRemote(RemoteHostDescriptor? remote) {
    testRemote = remote;
    notifySlices(
      {ChangeSlice.server, ChangeSlice.workspace},
      shellVisible: false,
      lastError: lastError,
    );
  }

  @override
  ServerStatus get serverStatus =>
      const ServerStatus(state: 'running', port: 5678);

  @override
  ClientSettings get settings => _settingsState;

  @override
  void updateClientSettings(ClientSettings next) {
    _settingsState = next;
    notifySlices(
      {ChangeSlice.settings},
      shellVisible: true,
      lastError: lastError,
    );
  }

  @override
  List<ProjectItem> get projects => testProjects;

  @override
  List<ProjectItem> get visibleProjects =>
      testProjects.where((p) => !p.isInternalProject).toList(growable: false);

  @override
  List<ConversationSummary> get conversations => testConversations;

  @override
  List<AccountProfile> get accounts =>
      testAccounts.isEmpty ? super.accounts : testAccounts;

  @override
  List<AccountProfile> get sortedAccounts =>
      testAccounts.isEmpty ? super.sortedAccounts : testAccounts;

  @override
  AccountProfile get activeAccount =>
      testAccounts.isEmpty ? super.activeAccount : testAccounts.first;

  @override
  VoiceState get voiceState => testVoiceState;

  @override
  CustomizationTokenBase get customizationTokenBase => testTokenBase;

  @override
  String get alphaGateState => testAlphaGateState;

  @override
  RemoteHostDescriptor? get activeRemote => testRemote;

  @override
  bool get isSshRemoteActive => testRemote != null;

  @override
  Future<void> openWorkspace(String uri) async {
    openWorkspaceCalls.add(uri);
  }

  @override
  Future<void> refreshVoiceStatus() async {}

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'CreateProject') {
      createProjectCalls.add(body);
      if (failCreateProjectError != null) {
        throw StateError(failCreateProjectError!);
      }
      return const {};
    }
    if (method == 'ListProjects') {
      return const {'projectIds': <String>[]};
    }
    return const {};
  }
}

class _TrackingShellNavigation with ShellNavigation {
  bool mutatedDuringBuild = false;
  bool _initialized = false;

  @override
  bool get initializedProjectExpansion => _initialized;

  @override
  set initializedProjectExpansion(bool value) {
    final stack = StackTrace.current.toString();
    if (stack.contains('_SidebarProjectsState.build') ||
        stack.contains('_SidebarProjectsState._buildProjectGroup')) {
      mutatedDuringBuild = true;
    }
    _initialized = value;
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

class _FakeSshConfigFile extends Fake implements File {
  _FakeSshConfigFile(this.path, this._content);

  @override
  final String path;
  final String _content;

  @override
  Future<bool> exists() async => true;

  @override
  Future<String> readAsString({dynamic encoding}) async => _content;
}

ThemeData _testTheme() => buildAgyTheme(
  brightness: Brightness.dark,
  seedColor: const Color(kAgyDefaultSeedArgb),
);

Widget _wrap(Widget child, {bool disableAnimations = true}) => MaterialApp(
  theme: _testTheme(),
  builder: (context, widget) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: disableAnimations),
    child: widget!,
  ),
  home: Scaffold(body: child),
);

Future<void> _sendCtrlKey(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool shift = false,
}) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

Future<void> _sendShiftF10(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.f10);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'US-17: single click on a conversation opens it without double-tap delay',
    (tester) async {
      final ctrl = _ShellLowController();
      addTearDown(ctrl.dispose);

      var taps = 0;
      var renames = 0;
      const item = ConversationSummary(
        cascadeId: 'c1',
        trajectoryId: 't1',
        title: 'Quick open chat',
      );

      await tester.pumpWidget(
        _wrap(
          SidebarConversationTile(
            controller: ctrl,
            item: item,
            selected: false,
            onTap: () => taps++,
            onTogglePin: () {},
            onRename: () => renames++,
            onFork: () {},
            onCopyMarkdown: () {},
            onDelete: (_) {},
          ),
        ),
      );

      await tester.tap(find.text('Quick open chat'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(taps, 1, reason: 'onTap must fire without waiting for kDoubleTapTimeout');

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.f2);
      await tester.pump();
      expect(renames, 1, reason: 'F2 should trigger rename on focused tile');
    },
  );

  testWidgets('US-18: second ctrl+comma closes settings and esc closes wide overview', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final ctrl = _ShellLowController();
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    await tester.pumpWidget(_wrap(AgyAppShell(controller: ctrl)));
    await tester.pumpAndSettle();

    await _sendCtrlKey(tester, LogicalKeyboardKey.comma);
    expect(find.byType(SettingsPage), findsOneWidget);

    await _sendCtrlKey(tester, LogicalKeyboardKey.comma);
    expect(
      find.byType(SettingsPage),
      findsNothing,
      reason: 'Second Ctrl+, should close settings immediately',
    );

    await _sendCtrlKey(tester, LogicalKeyboardKey.keyO, shift: true);
    expect(find.byType(OverviewFloatingOverlay), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(
      find.byType(OverviewFloatingOverlay),
      findsNothing,
      reason: 'Esc should close floating Overview overlay in wide mode',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets(
    'US-21: settings search finds region fix and account and drops false keywords',
    (tester) async {
      final ctrl = _ShellLowController();
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrap(SettingsPage(controller: ctrl, onBackToChat: () {})),
      );
      await tester.pumpAndSettle();

      final search = find.widgetWithText(TextField, 'Search settings');

      await tester.enterText(search, 'region');
      await tester.pumpAndSettle();
      expect(find.text('Application'), findsOneWidget);
      expect(find.text('No settings found'), findsNothing);

      await tester.enterText(search, 'region fix');
      await tester.pumpAndSettle();
      expect(find.text('Application'), findsOneWidget);
      expect(find.text('No settings found'), findsNothing);

      await tester.enterText(search, 'notifications');
      await tester.pumpAndSettle();
      expect(find.text('Notifications'), findsOneWidget);
      expect(find.text('Application'), findsNothing);

      await tester.enterText(search, 'account');
      await tester.pumpAndSettle();
      expect(find.text('No settings found'), findsNothing);
      final accountItem = find.text('Account');
      expect(accountItem, findsOneWidget);
      await tester.tap(accountItem);
      await tester.pumpAndSettle();
      expect(find.text('Account & Authentication'), findsOneWidget);
    },
  );

  testWidgets(
    'US-22: tile actions open from keyboard and resize handle is a focusable slider',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {

      final ctrl = _ShellLowController();
      addTearDown(ctrl.dispose);

      const conv = ConversationSummary(
        cascadeId: 'c1',
        trajectoryId: 't1',
        title: 'Keyboard tile',
      );
      const proj = ProjectItem(
        id: 'p1',
        name: 'Keyboard project',
        workspaceUris: ['file:///tmp/kp'],
      );

      var convTaps = 0;
      var projToggles = 0;

      // Conversation tile single Tab-stop + Enter + Menu + Shift+F10
      await tester.pumpWidget(
        _wrap(
          Column(
            children: [
              SidebarConversationTile(
                controller: ctrl,
                item: conv,
                selected: false,
                onTap: () => convTaps++,
                onTogglePin: () {},
                onRename: () {},
                onFork: () {},
                onCopyMarkdown: () {},
                onDelete: (_) {},
              ),
              SidebarProjectRow(
                controller: ctrl,
                project: proj,
                expanded: false,
                conversationCount: 1,
                onToggleExpand: () => projToggles++,
                onNewConversation: () {},
                onOpenFiles: () {},
                onRevealInExplorer: () {},
                onRefresh: () {},
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(find.byTooltip('Conversation actions'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(convTaps, 1, reason: 'First Tab must focus InkWell so Enter opens chat');

      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      expect(find.text('Rename'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      await _sendShiftF10(tester);
      expect(find.text('Rename'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // Move focus past conversation actions button onto project row (single Tab-stop)
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(find.byTooltip('Project actions'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(projToggles, 1, reason: 'Single Tab on project row must let Enter toggle it');

      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      expect(find.text('New Conversation in Project'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      await _sendShiftF10(tester);
      expect(find.text('New Conversation in Project'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // switchTile MergeSemantics + row tap
      var switched = false;
      await tester.pumpWidget(
        _wrap(
          StatefulBuilder(
            builder: (context, setState) => switchTile(
              context,
              title: 'Toggle row',
              subtitle: 'Tap anywhere to toggle',
              value: switched,
              onChanged: (v) => setState(() => switched = v),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final switchSemantics = tester
          .getSemantics(
            find.ancestor(
              of: find.text('Toggle row'),
              matching: find.byType(MergeSemantics),
            ),
          )
          .getSemanticsData();
      expect(switchSemantics.label, contains('Toggle row'));
      expect(switchSemantics.flagsCollection.isToggled, Tristate.isFalse);
      await tester.tap(find.text('Toggle row'));
      await tester.pumpAndSettle();
      expect(switched, isTrue);

      // Appearance dynamic color switch label + row tap
      final appearanceCtrl = _ShellLowController(
        initialSettings: const ClientSettings(useDynamicColor: false),
      );
      addTearDown(appearanceCtrl.dispose);
      await tester.pumpWidget(_wrap(AppearanceSettings(appearanceCtrl)));
      await tester.pumpAndSettle();

      final dynSemantics = tester
          .getSemantics(
            find.ancestor(
              of: find.text('Use system dynamic color'),
              matching: find.byType(MergeSemantics),
            ),
          )
          .getSemanticsData();
      expect(dynSemantics.label, contains('Use system dynamic color'));
      expect(dynSemantics.flagsCollection.isToggled, Tristate.isFalse);
      await tester.tap(find.text('Use system dynamic color'));
      await tester.pumpAndSettle();
      expect(appearanceCtrl.settings.useDynamicColor, isTrue);

      // Inspector resize handle focusable slider + arrow keys
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await ctrl.initialize();
      await tester.pumpWidget(_wrap(AgyAppShell(controller: ctrl)));
      await tester.pumpAndSettle();

      await _sendCtrlKey(tester, LogicalKeyboardKey.backslash);
      expect(find.byType(InspectorPanel), findsOneWidget);

      final sliderFinder = find.bySemanticsLabel('Inspector panel width');
      expect(sliderFinder, findsOneWidget);
      final sliderNode = tester.getSemantics(sliderFinder).getSemanticsData();
      expect(sliderNode.flagsCollection.isSlider, isTrue);

      final initialWidth = tester.getSize(find.byType(InspectorPanel)).width;
      final handleFocus = Focus.of(
        tester.element(
          find.descendant(
            of: sliderFinder,
            matching: find.byType(GestureDetector),
          ),
        ),
      );
      handleFocus.requestFocus();
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      final widerWidth = tester.getSize(find.byType(InspectorPanel)).width;
      expect(widerWidth, greaterThan(initialWidth));

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      final narrowerWidth = tester.getSize(find.byType(InspectorPanel)).width;
      expect(narrowerWidth, lessThan(widerWidth));

      // Plain tap on resize handle must NOT reset saved width or inspectorExpanded
      ctrl.setInspectorWidth(520.0);
      await tester.pumpAndSettle();
      final savedExpandedBefore = tester
          .widget<InspectorPanel>(find.byType(InspectorPanel))
          .isExpandedWidth;
      expect(savedExpandedBefore, isFalse);
      tester
          .widget<InspectorPanel>(find.byType(InspectorPanel))
          .onToggleExpandWidth!();
      await tester.pumpAndSettle();
      final expandedPanel = tester.widget<InspectorPanel>(
        find.byType(InspectorPanel),
      );
      expect(expandedPanel.isExpandedWidth, isTrue);
      final expandedWidth = tester.getSize(find.byType(InspectorPanel)).width;

      await tester.tap(sliderFinder);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<InspectorPanel>(find.byType(InspectorPanel))
            .isExpandedWidth,
        isTrue,
        reason: 'Plain click on resize handle must not cancel inspectorExpanded',
      );
      expect(
        tester.getSize(find.byType(InspectorPanel)).width,
        closeTo(expandedWidth, 0.5),
      );
      expect(ctrl.inspectorWidth, 520.0);

      // Flush ctrl's pending write (scheduled in FakeAsync) before teardown deletes temp dir.
      var ctrlFlushed = false;
      ctrl.flushUiPrefs().whenComplete(() => ctrlFlushed = true);
      final flushWatch = Stopwatch()..start();
      while (!ctrlFlushed && flushWatch.elapsed < const Duration(seconds: 5)) {
        await tester.pump();
        if (!ctrlFlushed) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
        }
      }
      expect(ctrlFlushed, isTrue);

      // Verify saved width persists to temp ui_preferences.json and reloads cleanly
      final prefsDir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('agy-ui-prefs-'),
      ))!;
      addTearDown(() {
        if (prefsDir.existsSync()) prefsDir.deleteSync(recursive: true);
      });
      final pCtrl = _ShellLowController();
      addTearDown(pCtrl.dispose);
      await tester.runAsync(() async {
        await pCtrl.initialize(dataDir: prefsDir.path);
        pCtrl.setInspectorWidth(narrowerWidth);
        await pCtrl.flushUiPrefs();
      });

      final reloadedCtrl = _ShellLowController();
      addTearDown(reloadedCtrl.dispose);
      await tester.runAsync(
        () => reloadedCtrl.initialize(dataDir: prefsDir.path),
      );
      expect(reloadedCtrl.inspectorWidth, closeTo(narrowerWidth, 0.5));
      expect(ctrl.inspectorWidth, 520.0);

      // Edge cases: missing file, non-Map JSON, invalid values, >16 KiB, dir/FIFO, symlinks
      await tester.runAsync(() async {
        final file = reloadedCtrl.prefsFile(prefsDir.path);
        file.deleteSync();
        reloadedCtrl.reloadUiPrefs(prefsDir.path);
        expect(reloadedCtrl.inspectorWidth, isNull);

        file.writeAsStringSync('{"inspectorWidth": 420}');
        reloadedCtrl.reloadUiPrefs(prefsDir.path);
        expect(reloadedCtrl.inspectorWidth, 420.0);

        for (final invalid in [
          '[]',
          '"x"',
          '{"inspectorWidth": -10}',
          '{"inspectorWidth": "NaN"}',
          '{"inspectorWidth": "Infinity"}',
          ' ' * 17000,
        ]) {
          file.writeAsStringSync('{"inspectorWidth": 420}');
          reloadedCtrl.reloadUiPrefs(prefsDir.path);
          expect(reloadedCtrl.inspectorWidth, 420.0);

          file.writeAsStringSync(invalid);
          reloadedCtrl.reloadUiPrefs(prefsDir.path);
          expect(reloadedCtrl.inspectorWidth, isNull, reason: 'Failed for: ${invalid.length > 40 ? 'oversized' : invalid}');
        }

        // Directory at file.path must be rejected without crashing
        file.writeAsStringSync('{"inspectorWidth": 420}');
        reloadedCtrl.reloadUiPrefs(prefsDir.path);
        expect(reloadedCtrl.inspectorWidth, 420.0);
        file.deleteSync();
        Directory(file.path).createSync();
        reloadedCtrl.reloadUiPrefs(prefsDir.path);
        expect(reloadedCtrl.inspectorWidth, isNull);
        Directory(file.path).deleteSync();

        // FIFO at file.path (if mkfifo is available) must be rejected without hanging
        if (!Platform.isWindows) {
          final mkfifo = await Process.run('mkfifo', [file.path]);
          if (mkfifo.exitCode == 0) {
            reloadedCtrl.reloadUiPrefs(prefsDir.path);
            expect(reloadedCtrl.inspectorWidth, isNull);
            file.deleteSync();
          }
        }

        // Symlink at file.path refused on read and write
        final target = File('${prefsDir.path}/real.json')
          ..writeAsStringSync('{"inspectorWidth": 500}');
        Link(file.path).createSync(target.path);
        reloadedCtrl.reloadUiPrefs(prefsDir.path);
        expect(reloadedCtrl.inspectorWidth, isNull);
        reloadedCtrl.setInspectorWidth(450);
        await reloadedCtrl.flushUiPrefs();
        expect(target.readAsStringSync(), '{"inspectorWidth": 500}');
        Link(file.path).deleteSync();

        // Symlink at file.parent refused on read and write (no files created in attacker dir)
        final attackerDir = Directory('${prefsDir.path}/attacker')..createSync();
        final linkedParent = Link('${prefsDir.path}/linked_parent')
          ..createSync(attackerDir.path);
        File('${attackerDir.path}/ui_preferences.json')
            .writeAsStringSync('{"inspectorWidth": 510}');
        reloadedCtrl.reloadUiPrefs(linkedParent.path, homeDir: prefsDir.path);
        expect(reloadedCtrl.inspectorWidth, isNull);
        reloadedCtrl.setInspectorWidth(460);
        await reloadedCtrl.flushUiPrefs();
        expect(
          File('${attackerDir.path}/ui_preferences.json').readAsStringSync(),
          '{"inspectorWidth": 510}',
        );
        linkedParent.deleteSync();

        // Symlink at file.parent.parent refused on read and write (createSync must not touch attacker)
        final attackerGrand = Directory('${prefsDir.path}/attacker_grand')
          ..createSync();
        final fakeConfig = Link('${prefsDir.path}/fake_config')
          ..createSync(attackerGrand.path);
        final nestedDataDir = '${fakeConfig.path}/agyclient';
        reloadedCtrl.reloadUiPrefs(nestedDataDir, homeDir: prefsDir.path);
        expect(reloadedCtrl.inspectorWidth, isNull);
        reloadedCtrl.setInspectorWidth(470);
        await reloadedCtrl.flushUiPrefs();
        expect(
          attackerGrand.listSync(),
          isEmpty,
          reason: 'Must not create directories or files inside symlinked grandparent',
        );
        fakeConfig.deleteSync();
      });

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets(
    'US-23: collapsing a project group does not switch the workspace',
    (tester) async {
      const conv = ConversationSummary(
        cascadeId: 'c1',
        trajectoryId: 't1',
        title: 'Chat 1',
      );
      const proj = ProjectItem(
        id: 'p1',
        name: 'Alpha Project',
        conversationIds: ['c1'],
        workspaceUris: ['file:///tmp/alpha'],
      );
      final ctrl = _ShellLowController(
        testProjects: [proj],
        testConversations: [conv],
      );
      addTearDown(ctrl.dispose);

      final shell = _TrackingShellNavigation();
      late StateSetter setHostState;
      shell.onChanged = () => setHostState(() {});

      await tester.pumpWidget(
        _wrap(
          StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return SidebarProjects(
                shell,
                ctrl,
                [proj],
                {'c1': conv},
                '',
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        shell.mutatedDuringBuild,
        isFalse,
        reason: 'initializedProjectExpansion must not be mutated during build',
      );
      expect(shell.expandedProjects, contains('p1'));

      // Collapse p1 -> must NOT call openWorkspace
      await tester.tap(find.text('Alpha Project'));
      await tester.pumpAndSettle();
      expect(shell.expandedProjects, isNot(contains('p1')));
      expect(ctrl.openWorkspaceCalls, isEmpty);

      // Expand p1 -> opens workspace
      await tester.tap(find.text('Alpha Project'));
      await tester.pumpAndSettle();
      expect(shell.expandedProjects, contains('p1'));
      expect(ctrl.openWorkspaceCalls, ['file:///tmp/alpha']);
    },
  );

  testWidgets(
    'US-24: create project dialog keeps a name per target and validates ssh paths',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = _ShellLowController(
        failCreateProjectError: 'boom rpc failure',
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(
                showCreateProjectDialog(
                  context: context,
                  controller: ctrl,
                  pickFolder: () async => '/tmp/local-proj',
                ),
              ),
              child: const Text('Open Dialog'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Dialog'));
      await tester.pumpAndSettle();

      // Local target name
      await tester.tap(find.text('Add Folder'));
      await tester.pumpAndSettle();
      final localNameField = find.byType(TextField).last;
      await tester.enterText(localNameField, 'Local Name');
      await tester.pump();

      // Switch to Remote -> name is empty (not Local Name)
      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      final remoteNameField = find.byType(TextField);
      expect(remoteNameField, findsOneWidget);
      expect(tester.widget<TextField>(remoteNameField).controller!.text, isEmpty);
      await tester.enterText(remoteNameField, 'Remote Name');
      await tester.pump();

      // Switch to SSH while disconnected -> ListenableBuilder reacts when connected
      await tester.tap(find.text('SSH'));
      await tester.pumpAndSettle();
      expect(find.text('No SSH host connected'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).enabled,
        isFalse,
      );

      ctrl.setTestRemote(
        const RemoteHostDescriptor(
          remoteMultiHop: 'ssh://dev@my_host',
          name: 'Dev Box',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Dev Box'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).enabled,
        isTrue,
      );

      // SSH name is independent of Remote / Local
      final sshPathField = find.byType(TextField).at(0);
      final sshNameField = find.byType(TextField).at(1);
      expect(tester.widget<TextField>(sshNameField).controller!.text, isEmpty);
      await tester.enterText(sshNameField, 'SSH Name');
      await tester.pump();

      // Verify Local & Remote names are retained independently
      await tester.tap(find.text('This Computer'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField).last).controller!.text,
        'Local Name',
      );
      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'Remote Name',
      );
      await tester.tap(find.text('SSH'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(sshNameField).controller!.text,
        'SSH Name',
      );

      for (final badPath in ['~/project', 'relative/dir', '//foo', '/foo\nbar']) {
        if (badPath.contains('\n')) {
          tester.widget<TextField>(sshPathField).controller!.text = badPath;
        } else {
          await tester.enterText(sshPathField, badPath);
        }
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Create Project'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining(badPath.startsWith('//') ? 'single-slash' : 'POSIX'),
          findsOneWidget,
          reason: 'Expected POSIX error for $badPath',
        );
        expect(ctrl.createProjectCalls, isEmpty);
      }

      // Valid POSIX path hits RPC; error appears in dialog ONLY (not ctrl.lastError)
      await tester.enterText(sshPathField, '/home/dev/project');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Create Project'));
      await tester.pumpAndSettle();
      expect(ctrl.createProjectCalls, hasLength(1));
      expect(find.textContaining('boom rpc failure'), findsOneWidget);
      expect(
        ctrl.lastError,
        isNull,
        reason: 'Dialog already shows the RPC error; global lastError must stay empty',
      );
    },
  );

  testWidgets('US-25: reduced motion, platform labels, ssh count, progress, graphemes', (
    tester,
  ) async {
    final prevPlatform = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = prevPlatform);

    // 1. general.dart: reduced motion without "35%"
    final voiceCtrl = _ShellLowController(
      initialSettings: const ClientSettings(voiceEngine: 'local'),
      testVoiceState: const VoiceState(
        phase: VoicePhase.installing,
        progress: 0.0,
        statusMessage: 'Downloading local voice engine…',
      ),
    );
    addTearDown(voiceCtrl.dispose);
    await tester.pumpWidget(_wrap(GeneralSettings(voiceCtrl)));
    await tester.pump();
    final indicators = tester.widgetList<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(indicators.where((i) => i.value == 0.35), isEmpty);

    // 2. application.dart: Linux text without language_server.exe + hosts.take(8) caption
    final hostsConfig = [
      for (var i = 1; i <= 10; i++) 'Host server-$i',
    ].join('\n');
    final draft = ApplicationDraft();
    addTearDown(draft.deviceName.dispose);
    final appCtrl = _ShellLowController(testAlphaGateState: 'unpatched');
    addTearDown(appCtrl.dispose);
    final outside = Zone.current;
    await IOOverrides.runZoned(
      () async {
        tester.view.physicalSize = const Size(1280, 1800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(_wrap(ApplicationSettings(appCtrl, draft)));
        await tester.pumpAndSettle();
      },
      createFile: (path) => path.endsWith('.ssh${Platform.pathSeparator}config')
          ? _FakeSshConfigFile(path, hostsConfig)
          : outside.run(() => File(path)),
    );
    expect(find.textContaining('language_server.exe'), findsNothing);
    expect(find.textContaining('language_server'), findsWidgets);
    expect(find.textContaining('Showing 8 of 10'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'SSH'), findsNWidgets(8));

    // Exactly 8 hosts must not say "Showing 8 of 8"
    final eightHostsConfig = [
      for (var i = 1; i <= 8; i++) 'Host exact-$i',
    ].join('\n');
    final draft8 = ApplicationDraft();
    addTearDown(draft8.deviceName.dispose);
    await IOOverrides.runZoned(
      () async {
        await tester.pumpWidget(
          _wrap(
            ApplicationSettings(
              appCtrl,
              draft8,
              key: const ValueKey('eight-hosts'),
            ),
          ),
        );
        await tester.pumpAndSettle();
      },
      createFile: (path) => path.endsWith('.ssh${Platform.pathSeparator}config')
          ? _FakeSshConfigFile(path, eightHostsConfig)
          : outside.run(() => File(path)),
    );
    expect(find.text('8 SSH hosts configured'), findsOneWidget);
    expect(find.textContaining('Showing 8 of 8'), findsNothing);

    // 3. settings_page.dart: Linux text instead of "Open Folder in Explorer"
    final projCtrl = _ShellLowController(
      testProjects: const [
        ProjectItem(
          id: 'p1',
          name: 'LinuxProj',
          workspaceUris: ['file:///tmp/linux-proj'],
        ),
      ],
    );
    addTearDown(projCtrl.dispose);
    await tester.pumpWidget(
      _wrap(SettingsPage(controller: projCtrl, onBackToChat: () {})),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('LinuxProj'));
    await tester.pumpAndSettle();
    expect(find.text('Open Folder in Explorer'), findsNothing);
    expect(find.text('Open Folder in File Manager'), findsOneWidget);

    // 4. settings/conversations.dart: bar percentage matches legend (> 100%)
    final convCtrl = _ShellLowController(
      testTokenBase: const CustomizationTokenBase(
        rulesBudget: 1000,
        customizationBudget: 1000,
        groups: [
          TokenGroupItem(name: 'Rule A', source: 'RULES', numTokens: 1500),
        ],
      ),
    );
    addTearDown(convCtrl.dispose);
    await tester.pumpWidget(_wrap(ConversationSettings(convCtrl, <String>{})));
    await tester.pumpAndSettle();
    expect(find.textContaining('100.0%'), findsNothing);
    expect(find.textContaining('150.0%'), findsNWidgets(2));

    // 5. settings/account.dart: grapheme cluster avatar
    final acctCtrl = _ShellLowController(
      testAccounts: const [
        AccountProfile(
          id: 'default',
          appDataDir: 'default',
          label: '🚀 Rocket',
        ),
      ],
    );
    addTearDown(acctCtrl.dispose);
    final authCtrl = TextEditingController();
    addTearDown(authCtrl.dispose);
    await tester.pumpWidget(_wrap(AccountSettings(acctCtrl, authCtrl)));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(CircleAvatar),
        matching: find.text('🚀'),
      ),
      findsOneWidget,
    );

    // 6. settings/ssh.dart: Linux terminal fallback chain and error message
    final candidates = buildSshLaunchCandidates(
      'dev@my_host',
      isWindows: false,
      isMacOS: false,
      environment: const {'TERMINAL': 'kitty'},
    );
    expect(candidates.map((c) => c.executable).toList(), [
      'kitty',
      'x-terminal-emulator',
      'gnome-terminal',
      'konsole',
      'xterm',
    ]);
    final gnome = candidates.firstWhere((c) => c.executable == 'gnome-terminal');
    expect(gnome.arguments.first, '--');
    expect(
      buildSshLaunchCommand(
        'dev@my_host',
        isWindows: false,
        isMacOS: false,
        commandExists: (exe) => exe == 'konsole',
      )?.executable,
      'konsole',
    );
    expect(
      buildSshLaunchCommand(
        'dev@my_host',
        isWindows: false,
        isMacOS: false,
        commandExists: (_) => false,
      ),
      isNull,
    );
    expect(kMissingLinuxTerminalMessage, contains(r'$TERMINAL'));
    expect(kMissingLinuxTerminalMessage, contains('gnome-terminal'));
    expect(kMissingLinuxTerminalMessage, contains('konsole'));
    expect(kMissingLinuxTerminalMessage, contains('xterm'));

    for (final badTerm in [
      '.',
      '..',
      '/',
      '//kitty',
      '/usr/bin/',
      './evil',
      'subdir/term',
      r'subdir\term',
      'xterm -e',
      '-bad',
      'term\nfoo',
      '',
    ]) {
      final list = buildSshLaunchCandidates(
        'dev@my_host',
        isWindows: false,
        isMacOS: false,
        environment: {'TERMINAL': badTerm},
      );
      expect(
        list.first.executable,
        'x-terminal-emulator',
        reason: 'Unsafe TERMINAL "$badTerm" must be ignored',
      );
    }
    final absTerm = buildSshLaunchCandidates(
      'dev@my_host',
      isWindows: false,
      isMacOS: false,
      environment: const {'TERMINAL': '/usr/bin/kitty'},
    );
    expect(absTerm.first.executable, '/usr/bin/kitty');
  });

  test('AC-17: settings ssh destination accepts underscores and rejects leading dash', () {
    expect(isValidSshDestination('my_server'), isTrue);
    expect(isValidSshDestination('user@my_host'), isTrue);
    expect(isValidSshDestination('-my_server'), isFalse);
    expect(isValidSshDestination('user@-my_host'), isFalse);
    expect(
      parseSshConfigHosts('Host my_server user@my_host -bad\n'),
      ['my_server', 'user@my_host'],
    );
    expect(
      buildSshLaunchCommand('user@my_host', isWindows: false, isMacOS: false),
      isNotNull,
    );
  });

  testWidgets(
    'US-26: group tile keeps pressed state for at least 48 ms and section header is w700',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: _testTheme(),
          home: Scaffold(
            body: Column(
              children: [
                const ExpressiveSectionHeader('Section'),
                ExpressiveGroupTile(
                  onTap: () {},
                  child: const SizedBox(
                    width: 200,
                    height: 48,
                    child: Text('Tile'),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      final headerText = tester.widget<Text>(find.text('Section'));
      expect(headerText.style?.fontWeight, FontWeight.w700);

      final tileClip = find.descendant(
        of: find.byType(ExpressiveGroupTile),
        matching: find.byType(ClipRRect),
      );
      final baseRadius =
          tester.widget<ClipRRect>(tileClip).borderRadius as BorderRadius;

      final gesture = await tester.startGesture(
        tester.getCenter(find.text('Tile')),
      );
      await tester.pump(const Duration(milliseconds: 10));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 48));

      final pressedRadius =
          tester.widget<ClipRRect>(tileClip).borderRadius as BorderRadius;
      expect(
        pressedRadius.topLeft.x,
        lessThan(baseRadius.topLeft.x),
        reason: 'Pressed corner morph should remain visible for at least 48 ms',
      );

      await tester.pumpAndSettle();
    },
  );
}
