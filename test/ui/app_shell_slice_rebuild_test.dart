import 'dart:async';
import 'dart:convert';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector/files.dart';
import 'package:agy_client/ui/pages/inspector/git.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/shell/sidebar/lists.dart';
import 'package:agy_client/ui/shell/sidebar/sidebar.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:agy_client/ui/widgets/command_palette_dialog.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _running = 'CASCADE_RUN_STATUS_RUNNING';
const _waiting = 'CASCADE_RUN_STATUS_WAITING';
const _poll = Duration(milliseconds: 33);
const _idlePoll = Duration(milliseconds: 220);

class _StreamingBackend extends FakeNativeBackend {
  _StreamingBackend() : super(nativeLoaded: false, serverState: 'running');

  final _events = <CoreEvent>[];

  void emit(String type, Map<String, dynamic> raw) {
    _events.add(CoreEvent(type: type, raw: raw));
  }

  void stream(String id, Map<String, dynamic> payload) {
    emit('streamMessage', {'streamId': id, 'payload': payload});
  }

  void step(String conversation, String status, String text) {
    stream(conversation == 'main' ? 'agent_state' : 'agent_state_split', {
      'update': {
        'conversationId': conversation,
        'mainTrajectoryUpdate': {
          'status': status,
          'stepsUpdate': {
            'indices': [0],
            'steps': [
              {
                'status': 'CORTEX_STEP_STATUS_RUNNING',
                'plannerResponse': {'response': text},
              },
            ],
          },
        },
      },
    });
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    emit('rpcResult', {
      'requestId': requestId,
      'ok': true,
      'data': switch (method) {
        'ListTerminals' => {
          'terminals': [
            {'terminalId': 'one'},
          ],
        },
        'GetCascadeTrajectorySteps' => {'steps': []},
        _ => <String, dynamic>{},
      },
    });
  }

  @override
  List<CoreEvent> pollEvents() {
    final events = List<CoreEvent>.of(_events);
    _events.clear();
    return events;
  }
}

Future<void> _pumpPolls(WidgetTester tester, int count) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(_poll);
  }
}

Future<void> _ready(WidgetTester tester, AgyController controller) async {
  await controller.initialize();
  await _pumpPolls(tester, 20);
  // Finish the post-connect refresh before measuring streamed changes.
  await tester.pump(const Duration(seconds: 4));
  await _pumpPolls(tester, 20);
}

Map<String, Listenable> _listenables(AgyController ctrl) => {
  'server': ctrl.serverChanges,
  'settings': ctrl.settingsChanges,
  'conversation': ctrl.conversationChanges,
  'workspace': ctrl.workspaceChanges,
  'terminal': ctrl.terminalChanges,
  'extensions': ctrl.extensionsChanges,
  'sidebar': ctrl.sidebarChanges,
  'shell': ctrl.shellChanges,
  'draft': ctrl.draftChanges,
  'controller': ctrl,
};

void main() {
  testWidgets(
    '100 streamed steps update ChatPage without rebuilding the shell',
    (tester) async {
      tester.view.physicalSize = const Size(1340, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = _StreamingBackend();
      final ctrl = createHermeticController(backend: backend);
      addTearDown(ctrl.dispose);
      await _ready(tester, ctrl);
      final selection = ctrl.selectConversation('main');
      await _pumpPolls(tester, 12);
      await selection;
      backend.step('main', _running, 'Starting response');
      await _pumpPolls(tester, 8);

      var rootBuilds = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.light,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: AgyAppShell(
            controller: ctrl,
            onRootShellBuild: () => rootBuilds++,
          ),
        ),
      );
      await tester.pump();
      var conversationEvents = 0;
      var legacyEvents = 0;
      var sidebarEvents = 0;
      ctrl.conversationChanges.addListener(() => conversationEvents++);
      ctrl.addListener(() => legacyEvents++);
      ctrl.sidebarChanges.addListener(() => sidebarEvents++);
      final before = rootBuilds;
      expect(before, greaterThan(0));
      for (var i = 1; i <= 100; i++) {
        backend.step('main', _running, 'Streamed response number $i');
        await tester.pump(_poll);
      }
      await tester.pump();

      expect(conversationEvents, 100);
      expect(sidebarEvents, 0);
      expect(legacyEvents, 0);
      expect(rootBuilds - before, lessThanOrEqualTo(2));
      expect(
        find
            .descendant(
              of: find.byType(ChatPage),
              matching: find.text(
                'Streamed response number 100',
                findRichText: true,
              ),
            )
            .hitTestable(),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    '50 chat tokens and 50 PTY ticks leave sidebar, title bar and Settings idle',
    (tester) async {
      tester.view.physicalSize = const Size(1340, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = _StreamingBackend();
      final ctrl = createHermeticController(backend: backend);
      addTearDown(ctrl.dispose);
      await _ready(tester, ctrl);
      final selection = ctrl.selectConversation('main');
      await _pumpPolls(tester, 12);
      await selection;
      backend.step('main', _running, 'Start streaming');
      await _pumpPolls(tester, 8);

      var shellBuilds = 0;
      final tracked = <Type, int>{
        AppSidebar: 0,
        SidebarLists: 0,
        SidebarToolbar: 0,
        InspectorFilesTab: 0,
        InspectorGitTab: 0,
        InspectorPanel: 0,
        SettingsPage: 0,
      };
      var settingsDescendantBuilds = 0;
      final previous = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (element, builtOnce) {
        previous?.call(element, builtOnce);
        final type = element.widget.runtimeType;
        if (tracked.containsKey(type)) tracked[type] = tracked[type]! + 1;
        element.visitAncestorElements((ancestor) {
          if (ancestor.widget is SettingsPage) {
            settingsDescendantBuilds++;
            return false;
          }
          return true;
        });
      };
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAgyTheme(
              brightness: Brightness.light,
              seedColor: const Color(kAgyDefaultSeedArgb),
            ).copyWith(platform: TargetPlatform.windows),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
            home: AgyAppShell(
              controller: ctrl,
              onRootShellBuild: () => shellBuilds++,
            ),
          ),
        );
        await tester.pumpAndSettle();
        Future<void> shortcut(LogicalKeyboardKey key) async {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(key);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pumpAndSettle();
        }

        final inspector = find.byType(InspectorPanel);
        await shortcut(LogicalKeyboardKey.backslash);
        expect(
          tester.widget<InspectorPanel>(inspector).activeTab,
          InspectorTab.files,
        );
        tester.widget<InspectorPanel>(inspector).onTabChanged(InspectorTab.git);
        await tester.pumpAndSettle();
        expect(find.text('No Git repo detected'), findsOneWidget);
        await shortcut(LogicalKeyboardKey.keyJ);
        await _pumpPolls(tester, 12);
        await shortcut(LogicalKeyboardKey.comma);
        expect(find.byType(SettingsPage), findsOneWidget);
        expect(find.byType(AnsiTerminalView), findsOneWidget);

        // Prove the observer saw each widget before measuring the quiet period.
        expect(
          tracked.values,
          everyElement(greaterThan(0)),
          reason: '$tracked',
        );
        expect(settingsDescendantBuilds, greaterThan(0));
        tracked.updateAll((_, _) => 0);
        settingsDescendantBuilds = 0;
        var chatEvents = 0;
        var terminalEvents = 0;
        ctrl.conversationChanges.addListener(() => chatEvents++);
        ctrl.terminalChanges.addListener(() => terminalEvents++);
        final before = shellBuilds;
        for (var i = 0; i < 50; i++) {
          backend.step('main', _running, 'Streamed token $i');
          backend.stream('term_one', {
            'output': base64Encode(utf8.encode('PTY $i\r\n')),
          });
          await tester.pump(_poll);
        }
        await tester.pumpAndSettle();

        expect(chatEvents, 50);
        expect(terminalEvents, 50);
        expect(ctrl.activeTerminal!.output, contains('PTY 49'));
        expect(shellBuilds - before, 0);
        expect(tracked.values, everyElement(0), reason: '$tracked');
        expect(settingsDescendantBuilds, 0);

        backend.stream('summaries_local', {
          'updates': {
            'main': {'title': 'Renamed chat'},
          },
        });
        await tester.pump(_poll);
        expect(tracked[SettingsPage], 0);
        expect(settingsDescendantBuilds, 0);
      } finally {
        debugOnRebuildDirtyWidget = previous;
      }
    },
  );

  testWidgets(
    'ANSI appends parse once, preserve cursor and respect scrollback',
    (tester) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      final output = ValueNotifier(
        '${List.generate(300, (i) => 'History $i').join('\n')}\nabcdef',
      );
      addTearDown(output.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<String>(
              valueListenable: output,
              builder: (context, text, _) => AnsiTerminalView(
                output: text,
                onSendInput: (_) {},
                scrollController: scroll,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final finder = find.byType(AnsiTerminalView);
      final state = tester.state<State<AnsiTerminalView>>(finder);
      int parsed() => AnsiTerminalView.debugParsedCodeUnits(state);

      expect(scroll.position.extentAfter, lessThan(1));
      expect(find.text('History 0', findRichText: true), findsNothing);
      final before = parsed();
      await tester.tap(finder);
      await tester.pump();
      expect(find.text('TTY ACTIVE · Ctrl+Shift+Tab to leave'), findsOneWidget);
      expect(parsed(), before);

      output.value += '\x1b[3';
      await tester.pumpAndSettle();
      expect(find.text('abcdef', findRichText: true), findsOneWidget);
      output.value += 'DXY\x1b[K';
      await tester.pumpAndSettle();
      expect(find.text('abcXY', findRichText: true), findsOneWidget);
      expect(parsed() - before, '\x1b[3DXY\x1b[K'.length);
      output.value += '\rDone\x1b[K\r\nNew line';
      await tester.pumpAndSettle();
      expect(find.text('Done', findRichText: true), findsOneWidget);
      expect(scroll.position.extentAfter, lessThan(1));

      final selection = tester
          .state<SelectionAreaState>(
            find.descendant(of: finder, matching: find.byType(SelectionArea)),
          )
          .selectableRegion;
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      selection.selectAll();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(copied, contains('Done\nNew line'));
      selection.clearSelection();

      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      output.value += '\nMore output';
      await tester.pumpAndSettle();
      expect(scroll.offset, 0);
      expect(find.text('History 0', findRichText: true), findsOneWidget);
      expect(find.text('More output', findRichText: true), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('palette navigation only updates the affected rows', (
    tester,
  ) async {
    final ctrl = createHermeticController(backend: FakeNativeBackend(nativeLoaded: false));
    addTearDown(ctrl.dispose);
    var openedOverview = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(
                showAgyCommandPalette(
                  context: context,
                  controller: ctrl,
                  onNewConversation: () {},
                  onOpenSettings: () {},
                  onOpenPlugins: () {},
                  onOpenOverview: () => openedOverview = true,
                  onToggleSidebar: () {},
                  onSelectConversation: (_) {},
                  onOpenFile: (_) {},
                  onSelectProject: (_) {},
                ),
              ),
              child: const Text('Open palette'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open palette'));
    await tester.pumpAndSettle();
    final untouched = find.text('Plugins & Tools');
    final initialRow = tester.widget<Text>(untouched);
    final count = debugCommandPaletteFilterCount(tester.element(untouched));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(untouched), same(initialRow));
    expect(debugCommandPaletteFilterCount(tester.element(untouched)), count);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(openedOverview, isTrue);
  });

  testWidgets('editor caches syntax and search across selection changes', (
    tester,
  ) async {
    final ctrl = CodeEditingController(text: 'final n = 1;', language: 'dart');
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: TextField(controller: ctrl)),
      ),
    );
    final context = tester.element(find.byType(TextField));
    TextSpan span() =>
        ctrl.buildTextSpan(context: context, withComposing: true);
    final syntax = span();
    ctrl.searchQuery = 'FINAL';
    final search = span();
    final matches = ctrl.searchPattern!.allMatches(ctrl.text);
    ctrl.selection = const TextSelection.collapsed(offset: 2);
    expect(span(), same(search));
    expect(ctrl.searchPattern!.allMatches(ctrl.text), same(matches));
    ctrl.searchQuery = '';
    expect(span(), same(syntax));
    ctrl.text = 'final value = 2;';
    expect(span().toPlainText(), 'final value = 2;');
  });

  testWidgets('controller events notify only their affected slices', (
    tester,
  ) async {
    final backend = _StreamingBackend();
    final ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await _ready(tester, ctrl);
    final events = <String>[];
    for (final entry in _listenables(ctrl).entries) {
      entry.value.addListener(() => events.add(entry.key));
    }
    void expectEvents(List<String> expected) {
      expect(events, unorderedEquals(expected));
      events.clear();
    }

    ctrl.setDraftText(null, 'draft');
    expectEvents(['draft', 'conversation']);
    ctrl.setDraftText(null, 'draft');
    expectEvents([]);
    ctrl.clearDraft(null);
    expectEvents(['draft', 'conversation']);

    ctrl.updateClientSettings(
      ctrl.settings.copyWith(showThinking: !ctrl.settings.showThinking),
    );
    expectEvents(['settings', 'shell', 'controller']);

    await ctrl.searchFilesInWorkspace('');
    expectEvents(['workspace', 'controller']);

    backend.stream('term_one', {'output': 'aGVsbG8='});
    await tester.pump(_idlePoll);
    expectEvents(['terminal', 'controller']);

    backend.stream('mcp_states', {'states': []});
    await tester.pump(_idlePoll);
    expectEvents(['extensions', 'controller']);

    backend.emit('serverStatus', {
      'status': {
        'state': 'running',
        'port': 7671,
        'pid': 4242,
        'baseUrl': 'http://localhost:7671',
      },
    });
    await tester.pump(_idlePoll);
    expectEvents(['server', 'shell', 'controller']);

    backend.stream('summaries_local', {
      'updates': {
        'main': {'title': 'Updated sidebar title'},
      },
    });
    await tester.pump(_idlePoll);
    expectEvents(['sidebar', 'conversation', 'shell', 'controller']);

    final opening = ctrl.openSplitConversation('split');
    expectEvents(['conversation', 'shell', 'controller']);
    await _pumpPolls(tester, 8);
    await opening;
    expectEvents(['conversation']);

    backend.step('split', _running, 'split response');
    await tester.pump(_idlePoll);
    expectEvents(['conversation', 'sidebar', 'shell', 'controller']);

    backend.step('split', _running, 'longer split response');
    await tester.pump(_idlePoll);
    expectEvents(['conversation']);

    backend.step('split', _waiting, 'Waiting for input');
    await tester.pump(_idlePoll);
    expectEvents(['conversation', 'sidebar', 'shell', 'controller']);

    ctrl.closeSplitConversation();
    expectEvents(['conversation', 'shell', 'controller']);
  });

  test('direct notifications reach all listeners and disposal is clean', () {
    final ctrl = createHermeticController(backend: FakeNativeBackend(nativeLoaded: false));
    final listenables = _listenables(ctrl);
    final events = <String>[];
    for (final entry in listenables.entries) {
      entry.value.addListener(() => events.add(entry.key));
    }

    ctrl.notifyListeners();
    expect(
      events,
      unorderedEquals(listenables.keys.where((key) => key != 'draft')),
    );
    expect(ctrl.dispose, returnsNormally);
    expect(ctrl.dispose, returnsNormally);
    for (final listenable in listenables.values) {
      expect(() => listenable.addListener(() {}), throwsFlutterError);
    }
  });
}
