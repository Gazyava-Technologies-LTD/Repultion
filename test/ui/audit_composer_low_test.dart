import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show Tristate;

import 'package:agy_client/core/agy_controller.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/pages/chat/attachments.dart';
import 'package:agy_client/ui/pages/chat/candidates.dart';
import 'package:agy_client/ui/pages/chat/changes.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/pages/chat/suggestions.dart';
import 'package:agy_client/ui/pages/chat/timeline.dart';
import 'package:agy_client/ui/pages/chat/timeline_index.dart';
import 'package:agy_client/ui/pages/chat/voice_controls.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_composer_shortcuts.dart';
import 'package:agy_client/ui/widgets/composer_popovers.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _LowComposerController extends HermeticTestController {
  _LowComposerController({
    ServerStatus serverStatus = const ServerStatus(state: 'running', port: 7671),
    ClientSettings settings = const ClientSettings(autoStartServer: false),
  }) : _serverStatus = serverStatus,
       _settings = settings,
       super(
         backend: FakeNativeBackend(
           nativeLoaded: false,
           serverState: serverStatus.state,
           initialSettings: settings,
         ),
       );

  ServerStatus _serverStatus;
  ClientSettings _settings;
  bool allowAppendDraft = true;
  final List<String> sent = [];
  final List<String> splitSent = [];

  @override
  ServerStatus get serverStatus => _serverStatus;

  set serverStatus(ServerStatus value) {
    _serverStatus = value;
    notifyListeners();
  }

  @override
  ClientSettings get settings => _settings;

  set settings(ClientSettings value) {
    _settings = value;
    notifyListeners();
  }

  @override
  String? activeCascadeId;

  void switchConversation(String? id) {
    activeCascadeId = id;
    notifySlices(
      {ChangeSlice.mainConversation},
      shellVisible: false,
      lastError: lastError,
    );
  }

  @override
  String? splitCascadeId;

  @override
  bool splitIsSideQuestion = false;

  @override
  List<({String cascadeId, String title})> sideQuestions = const [];

  @override
  List<ChatStep> activeSteps = const [];

  @override
  List<ChatStep> get activeVisibleSteps => activeSteps;

  @override
  List<ChatStep> splitVisibleSteps = const [];

  @override
  TerminalSession? activeTerminal;

  @override
  VcsState vcsState = const VcsState();

  @override
  List<ConversationSummary> conversations = const [];

  @override
  List<ModelOption> models = const [
    ModelOption(
      label: 'Gemini 3.1 Pro (High)',
      id: 'gemini-pro-high',
      provider: 'google',
    ),
    ModelOption(
      label: 'Claude Sonnet 4',
      id: 'claude-sonnet-4',
      provider: 'anthropic',
    ),
  ];

  @override
  ModelOption? get selectedModelOption => models.first;

  @override
  ModelOption? get splitSelectedModel => models.first;

  @override
  bool appendToChatDraft(String snippet, {ChatDraftTarget? target}) {
    if (!allowAppendDraft) return false;
    return super.appendToChatDraft(snippet, target: target);
  }

  @override
  Future<void> sendMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) async {
    sent.add(text);
  }

  @override
  Future<void> sendSplitMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) async {
    splitSent.add(text);
  }
}

Widget _wrapApp(Widget child, {Brightness brightness = Brightness.dark}) =>
    MaterialApp(
      theme: buildAgyTheme(
        brightness: brightness,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
      home: Scaffold(body: child),
    );

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() predicate, {
  Duration budget = const Duration(seconds: 10),
}) async {
  final sw = Stopwatch()..start();
  while (!predicate()) {
    if (sw.elapsed >= budget) {
      throw TimeoutException('Condition not met within $budget');
    }
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  await tester.pump();
}

double _contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

Color _effectiveColor(WidgetTester tester, Finder boxFinder, Color color) {
  var alpha = color.a;
  for (final element in tester.elementList(
    find.ancestor(
      of: boxFinder,
      matching: find.byWidgetPredicate(
        (w) => w is Opacity || w is AnimatedOpacity,
      ),
    ),
  )) {
    final w = element.widget;
    if (w is Opacity) alpha *= w.opacity;
    if (w is AnimatedOpacity) alpha *= w.opacity;
  }
  final scheme = Theme.of(tester.element(boxFinder)).colorScheme;
  return Color.alphaBlend(color.withValues(alpha: alpha), scheme.surface);
}

const _onePixelPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==';

void main() {
  setUp(resetMentionCandidatesCache);
  tearDown(resetMentionCandidatesCache);

  testWidgets('drop handler survives composer recreation', (tester) async {
    final tempDir = Directory.systemTemp.createTempSync('audit_uc14_drop_');
    final dropDir = Directory('${tempDir.path}/ctx')..createSync();
    final ctrlA = _LowComposerController()..activeCascadeId = 'a';
    final ctrlB = _LowComposerController()..activeCascadeId = 'b';
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      ctrlA.dispose();
      ctrlB.dispose();
    });

    await ctrlA.initialize();
    await ctrlB.initialize();
    Widget composerFor(String id, _LowComposerController ctrl) => ChatComposer(
      key: ValueKey(id),
      controller: ctrl,
      isEmptyDraft: false,
      onOpenPlugins: () {},
      onSend: (text, _) async => ctrl.sent.add(text),
    );

    Future<void> sendDrop() async {
      const codec = StandardMethodCodec();
      final message = codec.encodeMethodCall(
        MethodCall('onFilesDropped', [dropDir.path]),
      );
      await tester.runAsync(() async {
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'agy_client/drop',
          message,
          (_) {},
        );
      });
    }

    // Mount A, then mount B before A disposes (mirrors AnimatedSwitcher), then dispose A.
    await tester.pumpWidget(
      _wrapApp(Stack(children: [composerFor('a', ctrlA)])),
    );
    await tester.pump();
    await tester.pumpWidget(
      _wrapApp(
        Stack(children: [composerFor('a', ctrlA), composerFor('b', ctrlB)]),
      ),
    );
    await tester.pump();
    await tester.pumpWidget(
      _wrapApp(Stack(children: [composerFor('b', ctrlB)])),
    );
    await tester.pump();

    await sendDrop();
    await _waitFor(
      tester,
      () => ctrlB.getDraftText('b').contains('@${dropDir.path}'),
    );
    expect(ctrlB.getDraftText('b'), contains('@${dropDir.path} '));

    // Mount C on top of B, then dispose C -> handler reverts to B.
    final ctrlC = _LowComposerController()..activeCascadeId = 'c';
    addTearDown(ctrlC.dispose);
    await ctrlC.initialize();
    await tester.pumpWidget(
      _wrapApp(
        Stack(children: [composerFor('b', ctrlB), composerFor('c', ctrlC)]),
      ),
    );
    await tester.pump();
    await tester.pumpWidget(
      _wrapApp(Stack(children: [composerFor('b', ctrlB)])),
    );
    await tester.pump();

    ctrlB.clearDraft('b');
    await sendDrop();
    await _waitFor(
      tester,
      () => ctrlB.getDraftText('b').contains('@${dropDir.path}'),
    );
    expect(ctrlB.getDraftText('b'), contains('@${dropDir.path} '));
    expect(ctrlC.getDraftText('c'), isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('@terminal inserts fenced block on its own line without ansi', (
    tester,
  ) async {
    final ctrl = _LowComposerController()
      ..activeTerminal = TerminalSession(
        terminalId: 't1',
        title: 'Build',
        output:
            '\x1b[32mhello\x1b[0m\n\x1b]0;title\x07\x1b[1;31mworld\x1b[0m\x1b[0m',
      );
    addTearDown(ctrl.dispose);

    final termCandidate = matchingMentions(ctrl, 'terminal').first;
    expect(termCandidate.insertText, '```terminal\nhello\nworld\n```');
    expect(termCandidate.insertText.contains('\x1b'), isFalse);

    String bodyOf(String insertText) {
      final firstNl = insertText.indexOf('\n');
      final lastNl = insertText.lastIndexOf('\n');
      return insertText.substring(firstNl + 1, lastNl);
    }

    // Incomplete trailing CSI and OSC must not leak partial parameters/title.
    ctrl.activeTerminal = const TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: 'ok\x1b[31',
    );
    expect(bodyOf(matchingMentions(ctrl, 'terminal').first.insertText), 'ok');

    ctrl.activeTerminal = const TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: 'ok\x1b]0;title',
    );
    expect(bodyOf(matchingMentions(ctrl, 'terminal').first.insertText), 'ok');

    // ANSI CSI/OSC straddling the 64 KiB windowStart must still be stripped.
    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: '${'a' * 100000}\x1b[38;2;255;100;10m${'x' * 65530}',
    );
    expect(
      bodyOf(matchingMentions(ctrl, 'terminal').first.insertText),
      '${'a' * 6}${'x' * 65530}',
    );

    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: '${'a' * 100000}\x1b]0;${'t' * 200}\x07${'x' * 65530}',
    );
    final oscCut = bodyOf(matchingMentions(ctrl, 'terminal').first.insertText);
    expect(oscCut, '${'a' * 6}${'x' * 65530}');
    expect(oscCut.contains('\x07'), isFalse);

    // 40-line cap preserved.
    final fortyLines = [for (var i = 1; i <= 40; i++) 'line$i'];
    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: 'head\n${fortyLines.join('\n')}',
    );
    expect(
      bodyOf(matchingMentions(ctrl, 'terminal').first.insertText),
      fortyLines.join('\n'),
    );

    // Surrogate pair (emoji) at the 64 KiB boundary is not split.
    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: '${'a' * 100}😀${'a' * 65535}',
    );
    final emojiCut = bodyOf(
      matchingMentions(ctrl, 'terminal').first.insertText,
    );
    expect(emojiCut, 'a' * 65535);
    expect(emojiCut.codeUnits.first, isNot(inInclusiveRange(0xDC00, 0xDFFF)));

    // Multi-byte UTF-8 output is bounded by UTF-8 bytes, not just chars.
    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: 'я' * 40000, // 80,000 UTF-8 bytes, 40,000 UTF-16 code units
    );
    final body = bodyOf(matchingMentions(ctrl, 'terminal').first.insertText);
    expect(utf8.encode(body).length, lessThanOrEqualTo(64 * 1024));

    // Nested triple backticks use a 4+ backtick fence.
    ctrl.activeTerminal = const TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: '```dart\nprint(1);\n```',
    );
    final nestedFence = matchingMentions(ctrl, 'terminal').first.insertText;
    expect(
      nestedFence,
      '````terminal\n```dart\nprint(1);\n```\n````',
    );

    // Empty VCS state must not claim live status output; populated ref keeps summary.
    final gitCandidate = matchingMentions(ctrl, 'git').first;
    expect(gitCandidate.subtitle, isNot('Current git status & branch'));
    ctrl.vcsState = const VcsState(
      currentRef: 'main',
      stagedChanges: [VcsChangeItem(path: 'lib/a.dart', status: 'M', staged: true)],
      workingChanges: [VcsChangeItem(path: 'lib/b.dart', status: 'M')],
    );
    final gitActive = matchingMentions(ctrl, 'git').first;
    expect(gitActive.subtitle, 'Branch: main (staged: 1, modified: 1)');
    expect(gitActive.insertText, contains('lib/a.dart'));
    expect(gitActive.insertText, contains('lib/b.dart'));

    // Widget insertion puts both standard and 4-backtick fences on their own lines.
    ctrl.activeTerminal = const TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: '\x1b[32mhello\x1b[0m\n\x1b[31mworld\x1b[0m',
    );
    await tester.pumpWidget(
      _wrapApp(
        SizedBox(
          width: 720,
          child: ChatComposer(
            controller: ctrl,
            isEmptyDraft: false,
            onOpenPlugins: () {},
            onSend: (text, _) async => ctrl.sent.add(text),
          ),
        ),
      ),
    );
    await tester.pump();
    final field = find.byType(TextField);
    await tester.enterText(field, 'check @ter');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    final text = tester.widget<TextField>(field).controller!.text;
    expect(text, 'check \n```terminal\nhello\nworld\n```\n');
    expect(text.contains('\x1b'), isFalse);

    ctrl.activeTerminal = const TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: '```sh\necho hi\n```',
    );
    await tester.enterText(field, 'check @ter');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(
      tester.widget<TextField>(field).controller!.text,
      'check \n````terminal\n```sh\necho hi\n```\n````\n',
    );
  });

  testWidgets('composer stays editable while the server is down', (
    tester,
  ) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': 'offline pasted'};
      }
      if (call.method == 'Clipboard.hasStrings') {
        return <String, dynamic>{'value': true};
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });

    final ctrl = _LowComposerController(
      serverStatus: const ServerStatus(state: 'stopped'),
    )..splitCascadeId = 'split-1';
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrapApp(
        Column(
          children: [
            Expanded(
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
            SizedBox(
              height: 160,
              child: ChatComposer(
                controller: ctrl,
                isEmptyDraft: false,
                onOpenPlugins: () {},
                onSend: (text, _) async => ctrl.sent.add(text),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    final mainField = find.widgetWithText(
      TextField,
      'Ask anything, @ to mention, / for actions',
    );
    final splitField = find.widgetWithText(TextField, 'Reply in split view…');
    expect(tester.widget<TextField>(mainField).enabled, isTrue);
    expect(tester.widget<TextField>(splitField).enabled, isTrue);

    await tester.enterText(mainField, 'offline draft');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(ctrl.getDraftText(null), 'offline draft');
    expect(ctrl.sent, isEmpty);

    // Offline Ctrl+V pastes plain text instead of swallowing the shortcut.
    await tester.tap(mainField);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    try {
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    }
    await tester.pump();
    await tester.pump();
    expect(
      tester.widget<TextField>(mainField).controller!.text,
      contains('offline pasted'),
    );

    await tester.enterText(splitField, 'offline split draft');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(ctrl.getDraftText('split-1', split: true), 'offline split draft');
    expect(ctrl.splitSent, isEmpty);
  });

  testWidgets('online paste is dropped if server stops during async read', (
    tester,
  ) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': 'should drop'};
      }
      if (call.method == 'Clipboard.hasStrings') {
        return <String, dynamic>{'value': true};
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });

    final gate = Completer<Map<String, dynamic>>();
    final ctrl = _AsyncPasteController(gate);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrapApp(
        SizedBox(
          width: 720,
          child: ChatComposer(
            controller: ctrl,
            isEmptyDraft: false,
            onOpenPlugins: () {},
            onSend: (text, _) async => ctrl.sent.add(text),
          ),
        ),
      ),
    );
    await tester.pump();

    final field = find.byType(TextField);
    await tester.tap(field);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    try {
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    }
    // Server stops while clipboard read is in flight.
    ctrl.serverStatus = const ServerStatus(state: 'stopped');
    gate.complete(const {'kind': 'none'});
    await tester.pump();
    await tester.pump();

    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
  });

  testWidgets('search shows no matches state and searches tool output', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      tester.view.physicalSize = const Size(1100, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = _LowComposerController()
        ..activeCascadeId = 'c1'
        ..conversations = const [
          ConversationSummary(
            cascadeId: 'c1',
            trajectoryId: 't1',
            title: 'Search test',
          ),
        ]
        ..activeSteps = const [
          ChatStep(
            index: 0,
            kind: ChatStepKind.userInput,
            rawType: 'USER_INPUT',
            status: 'DONE',
            text: 'First prompt',
          ),
          ChatStep(
            index: 1,
            kind: ChatStepKind.mcpTool,
            rawType: 'MCP_TOOL',
            status: 'DONE',
            title: 'Read file',
            subtitle: 'lib/unique_subtitle.dart',
            codeOrOutput: 'needle_tool_output_42',
          ),
          ChatStep(
            index: 2,
            kind: ChatStepKind.plannerResponse,
            rawType: 'PLANNER_RESPONSE',
            status: 'DONE',
            text: 'First reply',
          ),
          ChatStep(
            index: 3,
            kind: ChatStepKind.userInput,
            rawType: 'USER_INPUT',
            status: 'DONE',
            text: 'Second prompt',
          ),
          ChatStep(
            index: 4,
            kind: ChatStepKind.plannerResponse,
            rawType: 'PLANNER_RESPONSE',
            status: 'DONE',
            text: 'Second reply',
          ),
        ];
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrapApp(
          ChatPage(
            controller: ctrl,
            sidebarCollapsed: true,
            onToggleSidebar: () {},
            inspectorOpen: false,
            inspectorTab: InspectorTab.files,
            onOpenInspectorTab: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ConversationTurnNavigator), findsOneWidget);

      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      final searchField = find.widgetWithText(
        TextField,
        'Search in conversation…',
      );
      expect(searchField, findsOneWidget);

      // No matches state and liveRegion counter, turn navigator hidden.
      await tester.enterText(searchField, 'no_such_text_xyz');
      await tester.pumpAndSettle();
      expect(find.text('No matches'), findsOneWidget);
      final zeroCounter = find.text('0 matches');
      expect(zeroCounter, findsOneWidget);
      expect(
        tester.getSemantics(zeroCounter).getSemanticsData().flagsCollection.isLiveRegion,
        isTrue,
      );
      expect(find.byType(ConversationTurnNavigator), findsNothing);

      // Plural match counter.
      await tester.enterText(searchField, 'prompt');
      await tester.pumpAndSettle();
      expect(find.text('2 matches'), findsOneWidget);
      expect(find.byType(ConversationTurnNavigator), findsNothing);

      // Tool output is searchable.
      await tester.enterText(searchField, 'needle_tool_output_42');
      await tester.pumpAndSettle();
      expect(find.text('No matches'), findsNothing);
      expect(find.text('1 match'), findsOneWidget);
      expect(find.byType(ConversationTurnNavigator), findsNothing);

      // Subtitle is searchable.
      await tester.enterText(searchField, 'unique_subtitle.dart');
      await tester.pumpAndSettle();
      expect(find.text('No matches'), findsNothing);
      expect(find.text('1 match'), findsOneWidget);
      expect(find.byType(ConversationTurnNavigator), findsNothing);

      // Clearing query restores the turn navigator.
      await tester.enterText(searchField, '');
      await tester.pumpAndSettle();
      expect(find.byType(ConversationTurnNavigator), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('holding enter after send inserts no newlines', (tester) async {
    final ctrl = _LowComposerController()..splitCascadeId = 'split-1';
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrapApp(
        Column(
          children: [
            Expanded(
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
            SizedBox(
              height: 160,
              child: ChatComposer(
                controller: ctrl,
                isEmptyDraft: false,
                onOpenPlugins: () {},
                onSend: (text, _) async => ctrl.sent.add(text),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    for (final (hint, sentList) in [
      ('Ask anything, @ to mention, / for actions', ctrl.sent),
      ('Reply in split view…', ctrl.splitSent),
    ]) {
      ctrl.settings = const ClientSettings(
        autoStartServer: false,
        sendKeyMode: 'enter',
      );
      await tester.pump();
      final field = find.widgetWithText(TextField, hint);
      await tester.tap(field);
      await tester.enterText(field, 'hello');
      await tester.pump();
      final focusNode = tester.widget<TextField>(field).focusNode!;

      const down = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.enter,
        logicalKey: LogicalKeyboardKey.enter,
        timeStamp: Duration.zero,
      );
      const repeat = KeyRepeatEvent(
        physicalKey: PhysicalKeyboardKey.enter,
        logicalKey: LogicalKeyboardKey.enter,
        timeStamp: Duration(milliseconds: 200),
      );
      expect(isChatSendKeyRepeat(down, 'enter'), isFalse);
      expect(isChatSendKeyRepeat(repeat, 'enter'), isTrue);
      expect(isChatSendKeyRepeat(repeat, 'ctrl_enter'), isFalse);
      expect(
        isChatSendKeyRepeat(
          repeat,
          'enter',
          value: const TextEditingValue(
            text: 'hi',
            selection: TextSelection.collapsed(offset: 2),
            composing: TextRange(start: 0, end: 2),
          ),
        ),
        isFalse,
      );
      expect(
        focusNode.onKeyEvent!(focusNode, down),
        KeyEventResult.handled,
      );
      expect(sentList, ['hello']);
      expect(
        focusNode.onKeyEvent!(focusNode, repeat),
        KeyEventResult.handled,
      );
      expect(sentList, ['hello']);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);

      // Shift+Enter repeat in enter mode stays ignored so newlines still work.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      try {
        expect(
          focusNode.onKeyEvent!(focusNode, repeat),
          KeyEventResult.ignored,
        );
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      }

      // In ctrl_enter mode: plain Enter repeat is ignored, Ctrl+Enter repeat is handled.
      ctrl.settings = const ClientSettings(
        autoStartServer: false,
        sendKeyMode: 'ctrl_enter',
      );
      await tester.pump();
      expect(
        focusNode.onKeyEvent!(focusNode, repeat),
        KeyEventResult.ignored,
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      try {
        expect(
          focusNode.onKeyEvent!(focusNode, repeat),
          KeyEventResult.handled,
        );
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }
      expect(sentList, ['hello']);
    }
  });

  testWidgets(
    'split send button respects ime and side question uses conversation link',
    (tester) async {
      final ctrl = _LowComposerController()
        ..activeCascadeId = 'main-1'
        ..splitCascadeId = 'sq-7'
        ..splitIsSideQuestion = true
        ..sideQuestions = const [(cascadeId: 'sq-7', title: 'Cache Design')]
        ..splitVisibleSteps = const [
          ChatStep(
            index: 0,
            kind: ChatStepKind.plannerResponse,
            rawType: 'PLANNER_RESPONSE',
            status: 'DONE',
            text: 'Use an LRU cache.',
          ),
        ];
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrapApp(
          SizedBox(
            width: 420,
            height: 600,
            child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Send button must respect active IME composing.
      final splitField = find.widgetWithText(
        TextField,
        'Ask a side question…',
      );
      await tester.showKeyboard(splitField);
      await tester.pump();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'nihon',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      await tester.pump();
      await tester.tap(find.byTooltip('Send (Enter)'));
      await tester.pump();
      expect(ctrl.splitSent, isEmpty);

      final headerInsert = find.byKey(
        const ValueKey('split_header_insert_to_main'),
      );
      final stepInsert = find.byKey(const ValueKey('step_insert_to_main'));
      expect(headerInsert, findsOneWidget);
      expect(stepInsert, findsOneWidget);

      // Header button inserts conversation:// link and shows snackbar when true.
      await tester.tap(headerInsert);
      await tester.pumpAndSettle();
      expect(
        ctrl.getDraftText('main-1'),
        '@[Cache Design](conversation://sq-7) ',
      );
      expect(find.text('Inserted into main conversation'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      // Reply action bar button uses same conversation:// link.
      await tester.tap(stepInsert);
      await tester.pumpAndSettle();
      expect(
        ctrl.getDraftText('main-1'),
        '@[Cache Design](conversation://sq-7) @[Cache Design](conversation://sq-7) ',
      );
      expect(find.text('Inserted into main conversation'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      // When appendToChatDraft returns false, no snackbar is shown for either button.
      ctrl.allowAppendDraft = false;
      await tester.tap(headerInsert);
      await tester.pumpAndSettle();
      expect(find.text('Inserted into main conversation'), findsNothing);
      await tester.tap(stepInsert);
      await tester.pumpAndSettle();
      expect(find.text('Inserted into main conversation'), findsNothing);
    },
  );

  testWidgets('composer controls have semantic labels and focus', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      // 1. AddContextButton has label and button flag without duplication.
      await tester.pumpWidget(
        _wrapApp(
          AddContextButton(
            enabled: true,
            onPickFiles: () {},
            onPickFolder: () {},
            onInsertMention: () {},
            onInsertAction: () {},
            onInsertBrowser: () {},
            onSetupDrive: () {},
          ),
        ),
      );
      await tester.pump();
      final addNode = tester.getSemantics(
        find.descendant(
          of: find.byType(AddContextButton),
          matching: find.byType(InkWell),
        ),
      );
      expect(addNode.tooltip, 'Add context');
      expect(addNode.label, isEmpty);
      expect(addNode.flagsCollection.isButton, isTrue);

      // 2. Attachments: remove label + >= 20x20 target, keyboard-focusable preview.
      var previewed = false;
      var removed = false;
      final imgAtt = PendingAttachment(
        name: 'photo.png',
        mimeType: 'image/png',
        base64Data: _onePixelPngBase64,
      );
      await tester.pumpWidget(
        _wrapApp(
          ComposerAttachments(
            attachments: [imgAtt],
            onRemove: (_) => removed = true,
            onPreview: (_, _) => previewed = true,
          ),
        ),
      );
      await tester.pump();
      final imgWidget = tester.widget<Image>(
        find.descendant(
          of: find.byType(ComposerAttachments),
          matching: find.byType(Image),
        ),
      );
      expect(imgWidget.fit, BoxFit.contain);
      expect(imgWidget.filterQuality, FilterQuality.medium);
      final removeFinder = find.byTooltip('Remove photo.png');
      expect(removeFinder, findsOneWidget);
      final removeSize = tester.getSize(removeFinder);
      expect(removeSize.width, greaterThanOrEqualTo(20));
      expect(removeSize.height, greaterThanOrEqualTo(20));
      expect(tester.getSemantics(removeFinder).tooltip, 'Remove photo.png');
      await tester.tap(removeFinder);
      expect(removed, isTrue);

      final previewFinder = find.byTooltip('Preview photo.png');
      expect(previewFinder, findsOneWidget);
      expect(tester.getSemantics(previewFinder).tooltip, 'Preview photo.png');
      expect(
        find.descendant(of: previewFinder, matching: find.byType(InkWell)),
        findsOneWidget,
      );
      await tester.tap(previewFinder);
      expect(previewed, isTrue);
      previewed = false;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(previewed, isTrue);

      // 3. ConversationTurnNavigator: focusable dots and idle contrast >= 3:1 (dark & light).
      String? selectedEntryId;
      for (final brightness in [Brightness.dark, Brightness.light]) {
        await tester.pumpWidget(
          _wrapApp(
            Stack(
              children: [
                ConversationTurnNavigator(
                  turns: const [
                    (turnNumber: 1, preview: 'One', entryId: 'e1'),
                    (turnNumber: 2, preview: 'Two', entryId: 'e2'),
                  ],
                  onSelectTurn: (id) => selectedEntryId = id,
                ),
              ],
            ),
            brightness: brightness,
          ),
        );
        await tester.pumpAndSettle();
        final dotFinder = find.byTooltip('Turn 1 of 2: One');
        final dotBox = find
            .descendant(
              of: dotFinder,
              matching: find.byType(AnimatedContainer),
            )
            .first;
        final dec = tester.widget<AnimatedContainer>(dotBox).decoration!
            as BoxDecoration;
        final effective = _effectiveColor(tester, dotBox, dec.color!);
        final surface = Theme.of(tester.element(dotBox)).colorScheme.surface;
        expect(
          _contrastRatio(effective, surface),
          greaterThanOrEqualTo(3.0),
          reason: 'Turn dot contrast in $brightness must be >= 3:1',
        );
        final inkWell = find.descendant(
          of: dotFinder,
          matching: find.byType(InkWell),
        );
        expect(inkWell, findsOneWidget);
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(selectedEntryId, 'e1');
        selectedEntryId = null;
      }

      // 4. ComposerVoiceButton has no duplicate label + tooltip.
      final ctrl = _LowComposerController();
      addTearDown(ctrl.dispose);
      await tester.pumpWidget(
        _wrapApp(ComposerVoiceButton(controller: ctrl)),
      );
      await tester.pump();
      final voiceData = tester
          .getSemantics(
            find.descendant(
              of: find.byType(ComposerVoiceButton),
              matching: find.byType(FilledButton),
            ),
          )
          .getSemanticsData();
      expect(voiceData.label, isEmpty);
      expect(voiceData.tooltip, 'Voice input');
      expect(voiceData.flagsCollection.isButton, isTrue);

      // 5. Suggestions expose selected + liveRegion for active item.
      final scrollCtrl = ScrollController();
      addTearDown(scrollCtrl.dispose);
      await tester.pumpWidget(
        _wrapApp(
          SlashSuggestions(
            items: const [
              SlashCommandItem(
                name: '/plan',
                title: 'plan',
                description: 'Plan work',
                category: 'builtin',
              ),
              SlashCommandItem(
                name: '/goal',
                title: 'goal',
                description: 'Run goal',
                category: 'builtin',
              ),
            ],
            selectedIndex: 0,
            maxHeight: 200,
            scrollController: scrollCtrl,
            onSelected: (_) {},
            onHoverIndex: (_) {},
          ),
        ),
      );
      await tester.pump();
      final planSem = tester.getSemantics(
        find.ancestor(
          of: find.text('plan'),
          matching: find.byType(InkWell),
        ),
      );
      final goalSem = tester.getSemantics(
        find.ancestor(
          of: find.text('goal'),
          matching: find.byType(InkWell),
        ),
      );
      expect(planSem.flagsCollection.isSelected, Tristate.isTrue);
      expect(planSem.flagsCollection.isLiveRegion, isTrue);
      expect(goalSem.flagsCollection.isSelected, Tristate.isFalse);
      expect(goalSem.flagsCollection.isLiveRegion, isFalse);

      // 6. TurnFilesChangedCard toggle exposes expanded state.
      await tester.pumpWidget(
        _wrapApp(
          TurnFilesChangedCard(
            turnChanges: const (
              files: 1,
              added: 2,
              removed: 1,
              entries: [
                (
                  uri: 'file:///repo/a.dart',
                  fileName: 'a.dart',
                  dirPath: '/repo',
                  added: 2,
                  removed: 1,
                ),
              ],
            ),
            expanded: false,
            onToggle: () {},
            onReview: () {},
            onOpenFile: (_) {},
          ),
        ),
      );
      await tester.pump();
      final collapsedSem = tester.getSemantics(
        find.ancestor(
          of: find.text('1 file changed'),
          matching: find.byType(InkWell),
        ),
      );
      expect(collapsedSem.flagsCollection.isExpanded, Tristate.isFalse);

      await tester.pumpWidget(
        _wrapApp(
          TurnFilesChangedCard(
            turnChanges: const (
              files: 1,
              added: 2,
              removed: 1,
              entries: [
                (
                  uri: 'file:///repo/a.dart',
                  fileName: 'a.dart',
                  dirPath: '/repo',
                  added: 2,
                  removed: 1,
                ),
              ],
            ),
            expanded: true,
            onToggle: () {},
            onReview: () {},
            onOpenFile: (_) {},
          ),
        ),
      );
      await tester.pump();
      final expandedSem = tester.getSemantics(
        find.ancestor(
          of: find.text('1 file changed'),
          matching: find.byType(InkWell),
        ),
      );
      expect(expandedSem.flagsCollection.isExpanded, Tristate.isTrue);

      // 7. ModelPickerButton popover family rows expose selected state.
      await tester.pumpWidget(
        _wrapApp(
          ModelPickerButton(
            compact: false,
            models: ctrl.models,
            selected: ctrl.models.first,
            quotaGroups: const [],
            planName: 'Pro',
            refreshingQuota: false,
            onSelected: (_) {},
            onRefreshQuota: () {},
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byType(ModelPickerButton));
      await tester.pumpAndSettle();
      final geminiRow = tester.getSemantics(
        find.ancestor(
          of: find.text('Gemini 3.1 Pro'),
          matching: find.byType(InkWell),
        ).last,
      );
      final claudeRow = tester.getSemantics(
        find.ancestor(
          of: find.text('Claude Sonnet 4'),
          matching: find.byType(InkWell),
        ).last,
      );
      expect(geminiRow.flagsCollection.isSelected, Tristate.isTrue);
      expect(claudeRow.flagsCollection.isSelected, Tristate.isFalse);
    } finally {
      semantics.dispose();
    }
  });

  test(
    'merged work groups keep focus title and case-sensitive paths stay separate',
    () {
      final entries = buildChatTimelineEntries(const [
        ChatStep(
          index: 0,
          kind: ChatStepKind.updateFocus,
          rawType: 'UPDATE_FOCUS',
          status: 'DONE',
          text: 'Investigating cache',
        ),
        ChatStep(
          index: 1,
          kind: ChatStepKind.mcpTool,
          rawType: 'MCP_TOOL',
          status: 'DONE',
          title: 'Step 1',
        ),
        ChatStep(
          index: 2,
          kind: ChatStepKind.updateSteps,
          rawType: 'UPDATE_STEPS',
          status: 'DONE',
          checklistItems: [
            AgentChecklistItem(title: 'Task A', status: 'in_progress'),
          ],
        ),
        ChatStep(
          index: 3,
          kind: ChatStepKind.mcpTool,
          rawType: 'MCP_TOOL',
          status: 'DONE',
          title: 'Step 2',
        ),
        ChatStep(
          index: 4,
          kind: ChatStepKind.updateSteps,
          rawType: 'UPDATE_STEPS',
          status: 'DONE',
          checklistItems: [
            AgentChecklistItem(title: 'Task A', status: 'done'),
            AgentChecklistItem(title: 'Task B', status: 'pending'),
          ],
        ),
      ]);
      expect(entries.first.workGroup?.length, 2);
      expect(entries.first.focusTitle, 'Investigating cache');

      final index = TimelineIndex();
      const steps = [
        ChatStep(
          index: 0,
          kind: ChatStepKind.codeAction,
          rawType: 'CODE_ACTION',
          status: 'DONE',
          fileUri: 'file:///repo/README.md',
          subtitle: '+2 -1',
        ),
        ChatStep(
          index: 1,
          kind: ChatStepKind.codeAction,
          rawType: 'CODE_ACTION',
          status: 'DONE',
          fileUri: 'file:///repo/Readme.md',
          subtitle: '+3 -0',
        ),
        ChatStep(
          index: 2,
          kind: ChatStepKind.plannerResponse,
          rawType: 'PLANNER_RESPONSE',
          status: 'DONE',
          text: 'Done',
        ),
      ];
      index.entries(steps, steps, '');
      final changes = index.changesFor(2)!;
      if (!Platform.isWindows) {
        expect(changes.files, 2);
        expect(changes.added, 5);
        expect(changes.removed, 1);
        expect(
          changes.entries.map((e) => e.fileName),
          ['README.md', 'Readme.md'],
        );
      } else {
        expect(changes.files, 1);
      }
    },
  );

  testWidgets('trailing slash in a sentence does not hijack enter', (
    tester,
  ) async {
    final ctrl = _LowComposerController();
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrapApp(
        SizedBox(
          width: 720,
          child: ChatComposer(
            controller: ctrl,
            isEmptyDraft: false,
            onOpenPlugins: () {},
            onSend: (text, _) async => ctrl.sent.add(text),
          ),
        ),
      ),
    );
    await tester.pump();
    final field = find.byType(TextField);

    // Trailing slash mid-sentence does not open popup or hijack Enter.
    await tester.enterText(field, 'what about /');
    await tester.pump();
    expect(find.byType(SlashSuggestions), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(ctrl.sent, ['what about /']);

    // Short /e token mid-sentence does not open popup or hijack Enter.
    await tester.enterText(field, 'what about /e');
    await tester.pump();
    expect(find.byType(SlashSuggestions), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(ctrl.sent, ['what about /', 'what about /e']);

    // Bare "/" at start of message shows popup, but Enter is not hijacked:
    // enter mode submits "/" directly without substituting a command.
    ctrl.sent.clear();
    await tester.enterText(field, '/');
    await tester.pump();
    expect(find.byType(SlashSuggestions), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(ctrl.sent, ['/']);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);

    // In ctrl_enter mode, bare "/" + plain Enter returns ignored so newline
    // insertion is preserved and no command is substituted.
    ctrl.sent.clear();
    ctrl.settings = const ClientSettings(
      autoStartServer: false,
      sendKeyMode: 'ctrl_enter',
    );
    await tester.enterText(field, '/');
    await tester.pump();
    expect(find.byType(SlashSuggestions), findsOneWidget);
    final focusNode = tester.widget<TextField>(field).focusNode!;
    const enterDown = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.enter,
      logicalKey: LogicalKeyboardKey.enter,
      timeStamp: Duration.zero,
    );
    expect(focusNode.onKeyEvent!(focusNode, enterDown), KeyEventResult.ignored);
    expect(tester.widget<TextField>(field).controller!.text, '/');
    expect(ctrl.sent, isEmpty);

    ctrl.settings = const ClientSettings(autoStartServer: false);
    await tester.pump();

    // Explicit action ("+" -> "Actions") opens slash popup after existing text.
    await tester.enterText(field, 'hello');
    await tester.pump();
    await tester.tap(find.byType(AddContextButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Actions'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'hello /');
    expect(find.byType(SlashSuggestions), findsOneWidget);

    // Replacing entire input (Ctrl+A + paste) clears explicit slash mode.
    await tester.enterText(field, 'what about /pl');
    await tester.pump();
    expect(find.byType(SlashSuggestions), findsNothing);

    // Switching conversations clears explicit slash mode.
    await tester.enterText(field, 'hello');
    await tester.pump();
    await tester.tap(find.byType(AddContextButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Actions'));
    await tester.pumpAndSettle();
    expect(find.byType(SlashSuggestions), findsOneWidget);
    ctrl.switchConversation('other-conv');
    await tester.pump();
    await tester.enterText(field, 'hello /pl');
    await tester.pump();
    expect(find.byType(SlashSuggestions), findsNothing);

    // Normal explicit action flow still completes slash commands mid-input.
    await tester.enterText(field, 'hello');
    await tester.pump();
    await tester.tap(find.byType(AddContextButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Actions'));
    await tester.pumpAndSettle();
    await tester.enterText(field, 'hello /pl');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, 'hello /plan ');
  });

  test('R1-2-4: terminal mention strips >256 KiB ANSI and truncated OSC ESC', () {
    final ctrl = _LowComposerController();
    addTearDown(ctrl.dispose);

    String bodyOf(String insertText) {
      final firstNl = insertText.indexOf('\n');
      final lastNl = insertText.lastIndexOf('\n');
      return insertText.substring(firstNl + 1, lastNl);
    }

    // Truncated OSC ending with bare ESC must not leak title or ESC.
    ctrl.activeTerminal = const TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: 'ok\x1B]0;title\x1B',
    );
    expect(bodyOf(matchingMentions(ctrl, 'terminal').first.insertText), 'ok');

    // Unterminated OSC followed by another CSI sequence strips both cleanly.
    ctrl.activeTerminal = const TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: 'ok\x1B]0;title\x1B[31mred',
    );
    expect(
      bodyOf(matchingMentions(ctrl, 'terminal').first.insertText),
      'okred',
    );

    // Truncated OSC ending with bare ESC before newline strips ESC completely.
    ctrl.activeTerminal = const TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: 'ok\x1B]0;title\x1B\nmore',
    );
    final oscNewline = bodyOf(
      matchingMentions(ctrl, 'terminal').first.insertText,
    );
    expect(oscNewline, 'ok\nmore');
    expect(oscNewline.contains('\x1B'), isFalse);

    // Output larger than 256 KiB with ANSI straddling the 256 KiB scanStart boundary.
    final hugeOutput = '${'a' * 300000}\x1B[38;2;255;100;10m${'x' * 262140}';
    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: hugeOutput,
    );
    final hugeBody = bodyOf(matchingMentions(ctrl, 'terminal').first.insertText);
    expect(hugeBody.contains('\x1B'), isFalse);
    expect(hugeBody.contains('[38;2;'), isFalse);
    expect(hugeBody.endsWith('x' * 100), isTrue);

    // CSI straddling scanStart whose cleaned tail fits inside the last 64 KiB:
    // scanStart lands exactly on '0;10m' of '\x1B[38;2;0;10m'.
    final csiBoundary =
        '${'a' * 300000}\x1B[38;2;0;10m${'\x1B[0m' * 65510}${'y' * 99}';
    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: csiBoundary,
    );
    final csiBody = bodyOf(matchingMentions(ctrl, 'terminal').first.insertText);
    expect(csiBody.contains('\x1B'), isFalse);
    expect(csiBody.contains('0;10m'), isFalse);
    expect(csiBody.endsWith('y' * 99), isTrue);

    // OSC straddling scanStart whose terminated body fits inside the last 64 KiB.
    final oscBoundary =
        '${'a' * 1000}\x1B]0;${'t' * 262144}\x07\x1B[0;10m${'z' * 100}';
    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Build',
      output: oscBoundary,
    );
    final oscBoundaryBody = bodyOf(
      matchingMentions(ctrl, 'terminal').first.insertText,
    );
    expect(oscBoundaryBody.contains('\x1B'), isFalse);
    expect(oscBoundaryBody.contains('0;10m'), isFalse);
    expect(oscBoundaryBody.contains('t'), isFalse);
    expect(oscBoundaryBody.endsWith('z' * 100), isTrue);
  });

  testWidgets(
    'R1-2-4: switching conversation to matching non-empty draft clears slash/mention popover',
    (tester) async {
      final ctrl = _LowComposerController()..activeCascadeId = 'conv-a';
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.setDraftText('conv-a', '/pl');
      ctrl.setDraftText('conv-b', '/pl');

      await tester.pumpWidget(
        _wrapApp(
          ChatComposer(
            controller: ctrl,
            isEmptyDraft: false,
            onOpenPlugins: () {},
            onSend: (_, _) async {},
          ),
        ),
      );
      await tester.pump();
      final field = find.byType(TextField);
      // Focus and re-enter '/pl' so slash popover opens on conv-a.
      await tester.tap(field);
      await tester.pump();
      await tester.enterText(field, '');
      await tester.pump();
      await tester.enterText(field, '/pl');
      await tester.pump();
      expect(find.byType(SlashSuggestions), findsOneWidget);

      // Switch to conv-b whose draft text is identical ('/pl').
      ctrl.switchConversation('conv-b');
      await tester.pump();
      expect(find.byType(SlashSuggestions), findsNothing);
      expect(tester.widget<TextField>(field).controller!.text, '/pl');
    },
  );

  testWidgets(
    'R1-2-5: failed mention file search is not cached and retries on next query',
    (tester) async {
      final ctrl = _MentionErrorController()..activeCascadeId = 'conv-m';
      ctrl.settings = const ClientSettings(
        autoStartServer: false,
        activeWorkspaceUri: 'file:///ws',
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await tester.pumpWidget(
        _wrapApp(
          ChatComposer(
            controller: ctrl,
            isEmptyDraft: false,
            onOpenPlugins: () {},
            onSend: (_, _) async {},
          ),
        ),
      );
      await tester.pump();
      final field = find.byType(TextField);
      await tester.enterText(field, '@abc');
      await _waitFor(tester, () => ctrl.queryCalls == 1);

      // First call threw; re-triggering the same query must call again and succeed.
      await tester.enterText(field, '@ab');
      await tester.pump();
      await tester.enterText(field, '@abc');
      await _waitFor(
        tester,
        () =>
            ctrl.queryCalls == 2 &&
            find.textContaining('abc.dart').evaluate().isNotEmpty,
      );
      expect(ctrl.queryCalls, 2);
    },
  );

  testWidgets(
    'R1-2-16: attachment image preview dialog renders errorBuilder for corrupt image bytes',
    (tester) async {
      final ctrl = _LowComposerController()..activeCascadeId = 'conv-img';
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.setDraftAttachments('conv-img', [
        PendingAttachment(
          name: 'broken.png',
          mimeType: 'image/png',
          base64Data: base64Encode([1, 2, 3, 4]),
        ),
      ]);

      await tester.pumpWidget(
        _wrapApp(
          ChatComposer(
            controller: ctrl,
            isEmptyDraft: false,
            onOpenPlugins: () {},
            onSend: (_, _) async {},
          ),
        ),
      );
      await tester.pump();
      // Tap attachment preview tooltip to open the zoomable preview dialog.
      await tester.tap(find.byTooltip('Preview broken.png'));
      await _waitFor(
        tester,
        () => find.text('Could not decode image preview').evaluate().isNotEmpty,
      );
      expect(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byIcon(Symbols.broken_image_rounded),
        ),
        findsOneWidget,
      );
    },
  );
}

class _MentionErrorController extends _LowComposerController {
  int queryCalls = 0;

  @override
  Future<List<String>> queryWorkspaceFiles(String query) async {
    queryCalls++;
    if (queryCalls == 1) {
      throw StateError('transient search failure');
    }
    return const ['file:///ws/lib/abc.dart'];
  }
}

class _AsyncPasteController extends HermeticTestController {
  _AsyncPasteController(this._gate)
    : _serverStatus = const ServerStatus(state: 'running', port: 7671),
      super(
        backend: _AsyncClipboardBackend(_gate),
      );

  final Completer<Map<String, dynamic>> _gate;
  ServerStatus _serverStatus;
  final List<String> sent = [];

  @override
  ServerStatus get serverStatus => _serverStatus;

  set serverStatus(ServerStatus value) {
    _serverStatus = value;
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> readClipboardMedia() => _gate.future;

  @override
  Future<void> sendMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) async {
    sent.add(text);
  }
}

class _AsyncClipboardBackend extends FakeNativeBackend {
  _AsyncClipboardBackend(this._gate)
    : super(
        nativeLoaded: false,
        serverState: 'running',
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final Completer<Map<String, dynamic>> _gate;

  @override
  Future<Map<String, dynamic>> readClipboardMediaAsync() => _gate.future;
}
