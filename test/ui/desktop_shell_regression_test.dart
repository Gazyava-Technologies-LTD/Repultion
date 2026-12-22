import 'dart:ui' show PointerDeviceKind;

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/pages/inspector/overview.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';

const _mainTitle =
    'How the desktop application arranges long conversation names';
const _projectName = 'Gazyava-Technologies-LTD-desktop-workspace-preview';
const _draftHint = 'Ask anything, @ to mention, / for actions';
const _splitHint = 'Reply in split view…';

Finder _field(String hint) => find.widgetWithText(TextField, hint);

class _DesktopController extends AgyController {
  _DesktopController({
    this.existingChat = true,
    this.sendKeyMode = 'enter',
    this.queuedMessageDelivery = 'queue',
    this.projectsList = const [],
    this.sideQuestionsList = const [],
  }) : super(
         backend: FakeNativeBackend(
           nativeLoaded: false,
           initialSettings: ClientSettings(
             sendKeyMode: sendKeyMode,
             queuedMessageDelivery: queuedMessageDelivery,
           ),
         ),
       );

  final bool existingChat;
  final String sendKeyMode;
  final String queuedMessageDelivery;
  final List<ProjectItem> projectsList;
  final List<({String cascadeId, String title})> sideQuestionsList;
  final sent = <(String?, String, List<PendingAttachment>)>[];
  final deleted = <String>[];
  final renamed = <(String, String?)>[];
  final terminalInput = <(String, String)>[];
  List<Map<String, String>> terminalsOnServer = const [];
  List<ChatStep> history = const [];
  bool generating = false;
  int stops = 0;
  String? paletteResult;

  @override
  ClientSettings get settings => ClientSettings(
    sendKeyMode: sendKeyMode,
    queuedMessageDelivery: queuedMessageDelivery,
  );
  @override
  String? get activeCascadeId => existingChat ? 'main' : null;
  @override
  List<ProjectItem> get projects => projectsList;
  @override
  List<ProjectItem> get visibleProjects => projectsList;
  @override
  List<({String cascadeId, String title})> get sideQuestions => sideQuestionsList;
  @override
  bool get activeGenerating => generating;
  @override
  List<ChatStep> get activeSteps =>
      history.isEmpty ? super.activeSteps : history;
  @override
  List<ConversationSummary> get conversations => [
    const ConversationSummary(
      cascadeId: 'main',
      trajectoryId: 'main-trajectory',
      title: _mainTitle,
      workspaceName: _projectName,
      stepCount: 1,
    ),
    const ConversationSummary(
      cascadeId: 'split',
      trajectoryId: 'split-trajectory',
      title: 'The other conversation',
    ),
    for (var index = 0; index < 15; index++)
      ConversationSummary(
        cascadeId: 'result-$index',
        trajectoryId: '',
        title: 'Palette result ${index.toString().padLeft(2, '0')}',
      ),
  ];
  @override
  List<ModelOption> get models => const [
    ModelOption(label: 'Gemini 3.1 Pro (High)', id: 'gemini'),
  ];
  @override
  ModelOption get selectedModelOption => models.first;
  @override
  List<FileDiffItem> get activeDiffs => const [
    FileDiffItem(
      uri: 'file:///sample/lib/main.dart',
      originalContent: 'void main() {}\n',
      modifiedContent: 'void main() { runApp(App()); }\n',
      hasModelEdited: true,
    ),
  ];

  @override
  Future<void> selectConversation(String cascadeId) async {
    paletteResult = cascadeId;
  }

  Future<void> enqueueMessageForEditing(String text) async {
    await super.selectConversation('main');
    generating = true;
    await super.sendMessage(text);
  }

  @override
  Future<void> sendMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) async {
    sent.add((activeCascadeId, text, attachments));
  }

  @override
  Future<void> cancelActiveCascade() async {
    stops++;
    generating = false;
    notifyListeners();
  }

  @override
  Future<void> deleteConversation(String cascadeId) async {
    deleted.add(cascadeId);
  }

  @override
  Future<void> updateConversationAnnotations(
    String cascadeId, {
    String? title,
    bool? pinned,
    bool? starred,
    bool? archived,
  }) async {
    renamed.add((cascadeId, title));
  }

  @override
  Future<void> sendTerminalInput(String terminalId, String input) async {
    terminalInput.add((terminalId, input));
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async =>
      method == 'ListTerminals' ? {'terminals': terminalsOnServer} : const {};
}

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _hotkey(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await _pump(tester);
}

Future<_DesktopController> _open(
  WidgetTester tester, {
  Size size = const Size(1340, 860),
  double textScale = 1,
  bool disableAnimations = false,
  bool existingChat = true,
  String sendKeyMode = 'enter',
  String queuedMessageDelivery = 'queue',
  List<ProjectItem> projectsList = const [],
  List<({String cascadeId, String title})> sideQuestionsList = const [],
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final ctrl = _DesktopController(
    existingChat: existingChat,
    sendKeyMode: sendKeyMode,
    queuedMessageDelivery: queuedMessageDelivery,
    projectsList: projectsList,
    sideQuestionsList: sideQuestionsList,
  )..startServer();
  addTearDown(ctrl.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAgyTheme(
        brightness: Brightness.light,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: disableAnimations,
        ),
        child: child!,
      ),
      home: AgyAppShell(controller: ctrl),
    ),
  );
  await _pump(tester);
  return ctrl;
}

void main() {
  testWidgets('Large text makes room for chat and keeps the sidebar toggle usable', (
    tester,
  ) async {
    await _open(tester, size: const Size(920, 620), textScale: 2);
    final chat = find.byType(ChatPage);
    tester.widget<ChatPage>(chat).onOpenInspectorTab(InspectorTab.files);
    await _pump(tester);
    expect(tester.getSize(chat).width, greaterThan(420));
    await tester.tap(find.byTooltip('Expand sidebar (Ctrl+B)'));
    await _pump(tester);
    expect(find.byTooltip('Collapse sidebar (Ctrl+B)').hitTestable(), findsOneWidget);
    expect(find.byType(InspectorPanel), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Chat Send requires text or an attachment and Stop stays enabled', (
    tester,
  ) async {
    final ctrl = await _open(tester);
    final composer = _field(_draftHint);
    final send = find.byKey(const ValueKey('btn_send'));
    final sendButton = find.descendant(
      of: send,
      matching: find.byType(FilledButton),
    );
    expect(tester.widget<FilledButton>(sendButton).onPressed, isNull);

    await tester.enterText(composer, '   ');
    await _pump(tester);
    expect(tester.widget<FilledButton>(sendButton).onPressed, isNull);

    const attachment = PendingAttachment(
      name: 'notes.txt',
      mimeType: 'text/plain',
      base64Data: 'bm90ZXM=',
    );
    ctrl.setDraftAttachments('main', [attachment]);
    await _pump(tester);
    expect(tester.widget<FilledButton>(sendButton).onPressed, isNotNull);
    await tester.tap(send);
    await _pump(tester);
    final (conversation, text, attachments) = ctrl.sent.single;
    expect(conversation, 'main');
    expect(text, isEmpty);
    expect(attachments, [attachment]);

    await tester.enterText(composer, 'draft');
    await _pump(tester);
    expect(tester.widget<FilledButton>(sendButton).onPressed, isNotNull);
    ctrl.generating = true;
    ctrl.clearDraft('main');
    await _pump(tester);
    final stop = find.byKey(const ValueKey('btn_stop'));
    await tester.tap(stop);
    await _pump(tester);
    expect(ctrl.stops, 1);
    expect(ctrl.sent, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  for (final (delivery, tooltip) in [
    ('queue', 'Queue message (Ctrl+Enter)'),
    ('immediate', 'Send immediately (Ctrl+Enter)'),
  ]) {
    testWidgets('Chat $delivery shows Ctrl+Enter and waits for IME commit', (
      tester,
    ) async {
      final ctrl = await _open(
        tester,
        sendKeyMode: 'ctrl_enter',
        queuedMessageDelivery: delivery,
      );
      ctrl.generating = true;
      final composer = _field(_draftHint);
      await tester.showKeyboard(composer);
      const composing = TextEditingValue(
        text: '日本語',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 0, end: 3),
      );
      tester.testTextInput.updateEditingValue(composing);
      await _pump(tester);

      final send = find.byTooltip(tooltip);
      expect(send, findsOneWidget);
      await _hotkey(tester, LogicalKeyboardKey.enter);
      await tester.tap(send);
      await _pump(tester);
      expect(ctrl.sent, isEmpty);

      await tester.showKeyboard(composer);
      tester.testTextInput.updateEditingValue(
        composing.copyWith(composing: TextRange.empty),
      );
      await _pump(tester);
      await _hotkey(tester, LogicalKeyboardKey.enter);
      expect(ctrl.sent.single.$2, composing.text);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Chat edit and revert dialogs respect reduced motion', (
    tester,
  ) async {
    final ctrl = await _open(tester, disableAnimations: true);
    ctrl.history = const [
      ChatStep(
        index: 0,
        kind: ChatStepKind.userInput,
        rawType: 'USER_INPUT',
        status: 'DONE',
        text: 'Previous message',
      ),
    ];
    await ctrl.enqueueMessageForEditing('Queued draft');
    await _pump(tester);
    expect(ctrl.queuedMessages.single.text, 'Queued draft');

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);

    Future<void> openDialog(String tooltip, String title) async {
      await mouse.moveTo(tester.getCenter(find.text('Previous message')));
      await tester.pump();
      await tester.tap(find.byTooltip(tooltip));
      await tester.pump();
      final dialog = find.widgetWithText(AlertDialog, title);
      expect(dialog, findsOneWidget);
      expect(
        ModalRoute.of(tester.element(dialog))!.transitionDuration,
        Duration.zero,
      );
    }

    void expectEditor(String hint, String expectedText) {
      final field = tester.widget<TextField>(_field(hint));
      expect(field.controller!.text, expectedText);
      final border = field.decoration!.focusedBorder;
      expect(border, isA<OutlineInputBorder>());
      expect(
        (border as OutlineInputBorder).borderRadius,
        BorderRadius.circular(8),
      );
    }

    await openDialog('Edit & resend message', 'Edit & Resend Message');
    expectEditor('Edit your message…', 'Previous message');
    await tester.tap(find.text('Cancel'));
    await tester.pump();

    await openDialog('Revert to here', 'Revert conversation?');
    await tester.tap(find.text('Cancel'));
    await tester.pump();

    await openDialog('Edit queued message', 'Edit Queued Message');
    expectEditor('Edit queued message…', 'Queued draft');
    await tester.enterText(
      _field('Edit queued message…'),
      'Updated queued draft',
    );
    await tester.tap(find.text('Save'));
    await _pump(tester);
    expect(ctrl.queuedMessages.single.text, 'Updated queued draft');
    expect(ctrl.sent, isEmpty);
    expect(tester.takeException(), isNull);
  });

  const cases = [
    Size(920, 620),
    Size(1100, 700),
    Size(1280, 720),
    Size(1340, 860),
    Size(1600, 900),
    Size(1920, 1080),
  ];
  for (final size in cases) {
    for (final scale in [1.0, 1.5]) {
      testWidgets('Send and Stop stay reachable at ${size.width} × $scale', (
        tester,
      ) async {
        final ctrl = await _open(tester, size: size, textScale: scale);
        final chat = find.byType(ChatPage);
        final send = find.byKey(const ValueKey('btn_send'));
        final inspector = find.byType(InspectorPanel);
        const attachment = PendingAttachment(
          name: 'notes.txt',
          mimeType: 'text/plain',
          base64Data: 'bm90ZXM=',
        );

        void expectSendVisible() {
          expect(send.hitTestable(), findsOneWidget);
          expect(tester.getRect(chat).contains(tester.getCenter(send)), isTrue);
          expect(tester.takeException(), isNull);
        }

        ctrl.setDraftAttachments('main', [attachment]);
        await _pump(tester);
        await tester.enterText(
          _field(_draftHint),
          'Review these changes before sending.',
        );
        for (final tab in [InspectorTab.files, InspectorTab.diffs]) {
          tester.widget<ChatPage>(chat).onOpenInspectorTab(tab);
          await _pump(tester);
          expectSendVisible();
        }
        tester.widget<InspectorPanel>(inspector).onToggleExpandWidth!();
        await _pump(tester);
        expectSendVisible();
        final inspectorRect = tester.getRect(inspector);
        await tester.dragFrom(
          inspectorRect.centerLeft - const Offset(6, 0),
          const Offset(-160, 0),
        );
        await _pump(tester);
        expectSendVisible();

        await ctrl.openSplitConversation('split');
        await _pump(tester);
        await _hotkey(tester, LogicalKeyboardKey.keyJ);
        expect(inspector, findsOneWidget);
        expectSendVisible();

        if (size.width < 1270) {
          expect(find.byType(SplitChatPane), findsNothing);
          bool selected(String label) => tester
              .widgetList<Semantics>(
                find.ancestor(of: find.text(label), matching: find.byType(Semantics)),
              )
              .any((node) => node.properties.selected == true);
          expect(selected('Inspector'), isTrue);
          expect(selected('Split view'), isFalse);
          await tester.tap(find.text('Split view'));
          await _pump(tester);
          expect(selected('Split view'), isTrue);
          expect(selected('Inspector'), isFalse);
          final split = _field(_splitHint);
          await tester.enterText(split, 'draft for the side conversation');
          expectSendVisible();
          await tester.tap(find.text('Inspector'));
          await _pump(tester);
          await tester.tap(find.text('Split view'));
          await _pump(tester);
          expect(
            tester.widget<TextField>(split).controller!.text,
            'draft for the side conversation',
          );
          await tester.tap(find.text('Inspector'));
          await _pump(tester);
        } else {
          expect(find.byType(SplitChatPane), findsOneWidget);
        }
        expectSendVisible();
        await tester.tap(send);
        await _pump(tester);
        final (id, message, attachments) = ctrl.sent.single;
        expect(id, 'main');
        expect(message, 'Review these changes before sending.');
        expect(attachments, [attachment]);

        ctrl.generating = true;
        ctrl.setDraftText('main', ' ');
        ctrl.clearDraft('main');
        await ctrl.openSplitConversation('split');
        await _pump(tester);
        final stop = find.byKey(const ValueKey('btn_stop'));
        expect(stop.hitTestable(), findsOneWidget);
        await tester.tap(stop);
        await _pump(tester);
        expect(ctrl.stops, 1);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('Settings traps send and shell shortcuts, then restores focus', (
    tester,
  ) async {
    final ctrl = await _open(tester, existingChat: false);
    await tester.enterText(_field(_draftHint), 'unsent draft');
    await _hotkey(tester, LogicalKeyboardKey.comma);
    expect(find.byType(SettingsPage), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _hotkey(tester, LogicalKeyboardKey.keyN);
    await _hotkey(tester, LogicalKeyboardKey.keyJ);
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(ctrl.sent, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _pump(tester);
    final composer = tester.widget<TextField>(_field(_draftHint));
    expect(composer.controller!.text, 'unsent draft');
    expect(composer.focusNode!.hasFocus, isTrue);
    expect(find.byType(InspectorPanel), findsNothing);
  });

  testWidgets('Settings prevents keyboard input from reaching the terminal', (
    tester,
  ) async {
    final ctrl = await _open(tester);
    ctrl.terminalsOnServer = [
      {'terminalId': 'one', 'title': 'First shell'},
    ];
    await _hotkey(tester, LogicalKeyboardKey.keyJ);
    await tester.tap(find.byType(AnsiTerminalView));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await _pump(tester);
    expect(ctrl.terminalInput.single.$1, 'one');
    ctrl.terminalInput.clear();

    await _hotkey(tester, LogicalKeyboardKey.comma);
    expect(find.byType(SettingsPage), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await _pump(tester);
    expect(ctrl.terminalInput, isEmpty);
  });

  testWidgets('Sidebar search takes focus and Escape closes one route', (
    tester,
  ) async {
    await _open(tester);
    await tester.enterText(_field(_draftHint), 'chat draft');
    await tester.tap(find.byTooltip('Search conversations'));
    await _pump(tester);
    final search = _field('Search conversations…');
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _pump(tester);
    expect(search, findsNothing);

    await tester.tap(find.text('Plugins'));
    await _pump(tester);
    await _hotkey(tester, LogicalKeyboardKey.keyK);
    expect(
      _field('Search chats, projects, files, or commands…'),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _pump(tester);
    expect(find.byType(ExtensionsPage), findsOneWidget);
    await _hotkey(tester, LogicalKeyboardKey.keyJ);
    expect(find.byType(ExtensionsPage), findsNothing);
    expect(
      tester.widget<InspectorPanel>(find.byType(InspectorPanel)).activeTab,
      InspectorTab.terminal,
    );
  });

  testWidgets('chat search clears in place and respects reduced motion', (
    tester,
  ) async {
    await _open(tester, disableAnimations: true);
    final send = find.byKey(const ValueKey('btn_send'));
    expect(tester.getSize(send).height, 34);

    await tester.tap(_field(_draftHint));
    await _hotkey(tester, LogicalKeyboardKey.keyF);
    final search = _field('Search in conversation…');
    final searchTransition = find.ancestor(
      of: search,
      matching: find.descendant(
        of: find.byType(ChatPage),
        matching: find.byType(AnimatedSize),
      ),
    );
    expect(searchTransition, findsNothing);

    await tester.enterText(search, 'missing result');
    await tester.pump();
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pump();
    final field = tester.widget<TextField>(search);
    expect(field.controller!.text, isEmpty);
    expect(field.focusNode!.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(search, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('arrow keys scroll to the selected palette result', (
    tester,
  ) async {
    final ctrl = await _open(tester);
    await _hotkey(tester, LogicalKeyboardKey.keyK);
    await tester.enterText(
      _field('Search chats, projects, files, or commands…'),
      'Palette result',
    );
    for (var index = 0; index < 14; index++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
    }
    await _pump(tester);
    final result = find.text('Palette result 14').hitTestable();
    expect(result, findsOneWidget);
    expect(tester.widget<Text>(result).maxLines, 1);
    final row = find
        .ancestor(of: result, matching: find.byType(Material))
        .first;
    expect(tester.widget<Material>(row).animationDuration, Duration.zero);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _pump(tester);
    expect(ctrl.paletteResult, 'result-14');
  });

  testWidgets(
    'conversation deletion awaits confirmation and rename exits safely',
    (tester) async {
      final ctrl = await _open(tester);
      final sidebarTitle = find.text(_mainTitle).first;
      await tester.tap(sidebarTitle, buttons: 2);
      await _pump(tester);
      await tester.tap(find.text('Rename'));
      await _pump(tester);
      await tester.enterText(_field('Title'), 'Revised title');
      await tester.tap(find.text('Save'));
      await _pump(tester);
      expect(ctrl.renamed, [('main', 'Revised title')]);
      expect(tester.takeException(), isNull);

      await tester.tap(sidebarTitle, buttons: 2);
      await _pump(tester);
      await tester.tap(find.text('Delete'));
      await _pump(tester);
      expect(ctrl.deleted, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _pump(tester);
      expect(ctrl.deleted, isEmpty);

      await tester.tap(find.byTooltip('Conversation actions'));
      await _pump(tester);
      await tester.tap(find.text('Delete conversation'));
      await _pump(tester);
      expect(ctrl.deleted, isEmpty);
      await tester.tap(find.text('Delete').hitTestable());
      await _pump(tester);
      expect(ctrl.deleted, ['main']);
    },
  );

  testWidgets(
    'Enter and NumpadEnter complete slash commands and @ mentions in ctrl_enter mode',
    (tester) async {
      final ctrl = await _open(tester, sendKeyMode: 'ctrl_enter');
      String composerText() =>
          tester.widget<TextField>(_field(_draftHint)).controller!.text;

      await tester.enterText(_field(_draftHint), '/pl');
      await _pump(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _pump(tester);
      expect(composerText(), '/plan ');
      expect(ctrl.sent, isEmpty);

      await tester.enterText(_field(_draftHint), '/go');
      await _pump(tester);
      await tester.sendKeyEvent(
        LogicalKeyboardKey.numpadEnter,
        physicalKey: PhysicalKeyboardKey.numpadEnter,
      );
      await _pump(tester);
      expect(composerText(), '/goal ');
      expect(ctrl.sent, isEmpty);

      await tester.enterText(_field(_draftHint), '/plan');
      await _pump(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _pump(tester);
      expect(composerText(), '/plan ');
      expect(ctrl.sent, isEmpty);

      await tester.enterText(_field(_draftHint), '@te');
      await _pump(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _pump(tester);
      expect(composerText(), '@terminal ');
      expect(ctrl.sent, isEmpty);

      await tester.enterText(_field(_draftHint), '@gi');
      await _pump(tester);
      await tester.sendKeyEvent(
        LogicalKeyboardKey.numpadEnter,
        physicalKey: PhysicalKeyboardKey.numpadEnter,
      );
      await _pump(tester);
      expect(composerText(), '@git ');
      expect(ctrl.sent, isEmpty);
    },
  );

  testWidgets(
    'repeating ArrowDown and ArrowUp updates selection in slash and @ menus',
    (tester) async {
      final ctrl = await _open(tester);
      String composerText() =>
          tester.widget<TextField>(_field(_draftHint)).controller!.text;
      Color? rowColor(String label) {
        final container = tester.widget<Container>(
          find.ancestor(
            of: find.descendant(
              of: find.byType(ChatPage),
              matching: find.text(label),
            ),
            matching: find.byWidgetPredicate(
              (w) => w is Container && w.color != null,
            ),
          ).first,
        );
        return container.color;
      }

      await tester.enterText(_field(_draftHint), '/');
      await _pump(tester);
      expect(rowColor('btw'), isNot(Colors.transparent));
      expect(rowColor('goal'), Colors.transparent);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(rowColor('goal'), isNot(Colors.transparent));

      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(rowColor('plan'), isNot(Colors.transparent));

      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(rowColor('compact'), isNot(Colors.transparent));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(rowColor('plan'), isNot(Colors.transparent));

      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(rowColor('goal'), isNot(Colors.transparent));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();

      await tester.sendKeyEvent(
        LogicalKeyboardKey.numpadEnter,
        physicalKey: PhysicalKeyboardKey.numpadEnter,
      );
      await _pump(tester);
      expect(composerText(), '/goal ');
      expect(ctrl.sent, isEmpty);

      await tester.enterText(_field(_draftHint), '@');
      await _pump(tester);
      expect(rowColor('terminal'), isNot(Colors.transparent));
      expect(rowColor('git'), Colors.transparent);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(rowColor('git'), isNot(Colors.transparent));

      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(rowColor('symbol'), isNot(Colors.transparent));

      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(rowColor('main.dart'), isNot(Colors.transparent));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(rowColor('symbol'), isNot(Colors.transparent));

      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(rowColor('git'), isNot(Colors.transparent));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();

      await tester.sendKeyEvent(
        LogicalKeyboardKey.numpadEnter,
        physicalKey: PhysicalKeyboardKey.numpadEnter,
      );
      await _pump(tester);
      expect(composerText(), '@git ');
      expect(ctrl.sent, isEmpty);
    },
  );

  testWidgets(
    'ArrowUp reveals the last slash suggestion and Tab selects it at scale 2',
    (tester) async {
      final ctrl = await _open(
        tester,
        size: const Size(920, 620),
        textScale: 2,
      );
      final composer = _field(_draftHint);
      final lastSuggestion = find.descendant(
        of: find.byType(ChatPage),
        matching: find.text('antigravity-guide'),
      );

      await tester.enterText(composer, '/');
      await _pump(tester);
      expect(lastSuggestion.hitTestable(), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(lastSuggestion.hitTestable(), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await _pump(tester);
      expect(
        tester.widget<TextField>(composer).controller!.text,
        '/antigravity-guide ',
      );
      expect(ctrl.sent, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'shared slot keeps Inspector on project onOpenFiles and switches to Split on Overview Side Question tap',
    (tester) async {
      final ctrl = await _open(
        tester,
        size: const Size(1100, 700),
        projectsList: const [
          ProjectItem(
            id: 'proj-1',
            name: 'Sample Project',
            workspaceUris: ['file:///sample'],
            conversationIds: ['main'],
          ),
        ],
        sideQuestionsList: const [
          (cascadeId: 'sq-1', title: 'Side question one'),
        ],
      );

      await ctrl.openSplitConversation('sq-1', isSideQuestion: true);
      await _pump(tester);
      expect(find.byType(SplitChatPane), findsOneWidget);
      expect(find.byType(InspectorPanel), findsNothing);

      await tester.tap(find.text('Sample Project'), buttons: 2);
      await _pump(tester);
      await tester.tap(find.text('Open in Files'));
      await _pump(tester);

      expect(find.byType(InspectorPanel), findsOneWidget);
      expect(find.byType(SplitChatPane), findsNothing);
      expect(
        tester.widget<InspectorPanel>(find.byType(InspectorPanel)).activeTab,
        InspectorTab.files,
      );

      tester
          .widget<InspectorPanel>(find.byType(InspectorPanel))
          .onTabChanged(InspectorTab.overview);
      await _pump(tester);
      final overviewOverlay = find.byType(OverviewFloatingOverlay);
      expect(overviewOverlay, findsOneWidget);
      final sideQuestionRow = find.descendant(
        of: overviewOverlay,
        matching: find.text('Side question one'),
      );
      expect(sideQuestionRow, findsOneWidget);

      await tester.tap(sideQuestionRow);
      await _pump(tester);

      expect(overviewOverlay, findsNothing);
      expect(find.byType(SplitChatPane), findsOneWidget);
      expect(find.byType(InspectorPanel), findsNothing);
      expect(ctrl.splitCascadeId, 'sq-1');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'CommandPaletteDialog guards Enter/NumpadEnter during IME composing and keeps Tab focus on search',
    (tester) async {
      final ctrl = await _open(tester);
      await _hotkey(tester, LogicalKeyboardKey.keyK);

      final search = _field('Search chats, projects, files, or commands…');
      expect(search, findsOneWidget);
      expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);

      await tester.showKeyboard(search);
      await tester.pump();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'Setti',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(
        LogicalKeyboardKey.numpadEnter,
        physicalKey: PhysicalKeyboardKey.numpadEnter,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await _pump(tester);

      expect(search, findsOneWidget);
      expect(find.byType(SettingsPage), findsNothing);
      expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
      expect(
        tester.widget<TextField>(search).controller!.value.composing,
        const TextRange(start: 0, end: 5),
      );

      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'Palette result 01',
          selection: TextSelection.collapsed(offset: 17),
          composing: TextRange.empty,
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _pump(tester);

      expect(search, findsNothing);
      expect(ctrl.paletteResult, 'result-1');

      await _hotkey(tester, LogicalKeyboardKey.keyK);
      await tester.showKeyboard(search);
      await tester.pump();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'Palette result 02',
          selection: TextSelection.collapsed(offset: 17),
          composing: TextRange.empty,
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(
        LogicalKeyboardKey.numpadEnter,
        physicalKey: PhysicalKeyboardKey.numpadEnter,
      );
      await _pump(tester);

      expect(search, findsNothing);
      expect(ctrl.paletteResult, 'result-2');
      expect(tester.takeException(), isNull);
    },
  );
}
