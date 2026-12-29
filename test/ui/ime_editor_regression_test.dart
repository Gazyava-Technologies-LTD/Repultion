import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/chat_composer_shortcuts.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ImeTestController extends HermeticTestController {
  _ImeTestController({this.sendKeyMode = 'enter'})
      : super(
          backend: FakeNativeBackend(
            nativeLoaded: false,
            initialSettings: ClientSettings(sendKeyMode: sendKeyMode),
          ),
        );

  final String sendKeyMode;
  final List<String> sent = [];
  final List<String> splitSent = [];

  @override
  ClientSettings get settings => ClientSettings(sendKeyMode: sendKeyMode);

  @override
  String? get activeCascadeId => 'main';

  @override
  String? get splitCascadeId => 'split';

  @override
  List<ConversationSummary> get conversations => const [
        ConversationSummary(
          cascadeId: 'main',
          trajectoryId: 't-main',
          title: 'Main chat',
        ),
        ConversationSummary(
          cascadeId: 'split',
          trajectoryId: 't-split',
          title: 'Split chat',
        ),
      ];

  @override
  List<ModelOption> get models => const [
        ModelOption(label: 'Gemini 3.1 Pro (High)', id: 'gemini'),
      ];

  @override
  ModelOption? get selectedModelOption => models.first;

  @override
  ModelOption? get splitSelectedModel => models.first;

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

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    switch (method) {
      case 'ReadDir':
        return {'entries': const []};
      case 'ReadFile':
        return {'content': base64Encode(utf8.encode('hello'))};
    }
    return const {};
  }
}

void main() {
  test('isChatSendKey blocks Enter while IME composing is active', () {
    const enterDown = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.enter,
      logicalKey: LogicalKeyboardKey.enter,
      timeStamp: Duration.zero,
    );
    const numpadEnterDown = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.numpadEnter,
      logicalKey: LogicalKeyboardKey.numpadEnter,
      timeStamp: Duration.zero,
    );
    const activeComposing = TextEditingValue(
      text: 'nihon',
      selection: TextSelection.collapsed(offset: 5),
      composing: TextRange(start: 0, end: 5),
    );
    const emptyComposing = TextEditingValue(
      text: 'nihon',
      selection: TextSelection.collapsed(offset: 5),
      composing: TextRange.empty,
    );

    expect(isChatSendKey(enterDown, 'enter', value: activeComposing), isFalse);
    expect(
      isChatSendKey(numpadEnterDown, 'enter', value: activeComposing),
      isFalse,
    );
    expect(isChatSendKey(enterDown, 'enter', isComposing: true), isFalse);
    expect(isChatSendKey(enterDown, 'enter', value: emptyComposing), isTrue);
    expect(
      isChatSendKey(numpadEnterDown, 'enter', value: emptyComposing),
      isTrue,
    );
  });

  testWidgets(
    'ChatPage skips submit and slash/mention completion during IME composing and sends when empty',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = _ImeTestController()..startServer();
      addTearDown(ctrl.dispose);
      await pumpUntilRunning(tester, ctrl);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatPage(
              controller: ctrl,
              sidebarCollapsed: true,
              onToggleSidebar: () {},
              inspectorOpen: false,
              inspectorTab: InspectorTab.files,
              onOpenInspectorTab: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();

      final composer = find.widgetWithText(
        TextField,
        'Ask anything, @ to mention, / for actions',
      );
      expect(composer, findsOneWidget);
      await tester.showKeyboard(composer);
      await tester.pump();

      // Active IME composing on plain text must not submit on Enter.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'hello',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      await tester.pump();

      final before = tester.widget<TextField>(composer);
      ctrl.notifyListeners();
      await tester.pump();
      final after = tester.widget<TextField>(composer);
      expect(after.controller, same(before.controller));
      expect(after.focusNode, same(before.focusNode));
      expect(after.focusNode!.hasFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(ctrl.sent, isEmpty);
      expect(
        tester.widget<TextField>(composer).controller!.value.composing,
        const TextRange(start: 0, end: 5),
      );

      // Active IME composing on slash query must not complete/dismiss/send.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '/plan',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(ctrl.sent, isEmpty);
      expect(tester.widget<TextField>(composer).controller!.text, '/plan');
      expect(
        tester.widget<TextField>(composer).controller!.value.composing,
        const TextRange(start: 0, end: 5),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(tester.widget<TextField>(composer).controller!.text, '/plan');

      // Once composing is committed/empty, Enter submits normally.
      await tester.showKeyboard(composer);
      await tester.pump();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'hello',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange.empty,
        ),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(ctrl.sent, ['hello']);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      ctrl.dispose();
    },
  );

  testWidgets(
    'SplitChatPane skips Enter send during active IME composing and sends when empty',
    (tester) async {
      tester.view.physicalSize = const Size(600, 500);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = _ImeTestController()..startServer();
      addTearDown(ctrl.dispose);
      await pumpUntilRunning(tester, ctrl);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SplitChatPane(
              controller: ctrl,
              onOpenFile: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();

      final splitField = find.widgetWithText(TextField, 'Reply in split view…');
      expect(splitField, findsOneWidget);
      await tester.showKeyboard(splitField);
      await tester.pump();

      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'hello',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(ctrl.splitSent, isEmpty);
      expect(
        tester.widget<TextField>(splitField).controller!.value.composing,
        const TextRange(start: 0, end: 5),
      );

      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'hello',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange.empty,
        ),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(ctrl.splitSent, ['hello']);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      ctrl.dispose();
    },
  );

  testWidgets(
    'InspectorPanel code editor skips Enter/Tab/auto-close during IME composing and edits normally when empty',
    (tester) async {
      tester.view.physicalSize = const Size(900, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = _ImeTestController()..startServer();
      addTearDown(ctrl.dispose);
      await pumpUntilRunning(tester, ctrl);

      final fileUri = pathToFileUri(
        p.join(Directory.systemTemp.path, 'agy-ime-test', 'main.dart'),
      );
      await tester.runAsync(() => ctrl.openFile(fileUri));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: ctrl,
              builder: (_, _) => InspectorPanel(
                controller: ctrl,
                activeTab: InspectorTab.files,
                onTabChanged: (_) {},
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Edit'));
      await tester.pump();

      final editorFinder = find.byWidgetPredicate(
        (w) => w is TextField && w.controller is CodeEditingController,
      );
      expect(editorFinder, findsOneWidget);
      final editorCtrl =
          tester.widget<TextField>(editorFinder).controller! as CodeEditingController;

      await tester.showKeyboard(editorFinder);
      await tester.pump();

      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'hello',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft, character: '[');
      await tester.pump();

      expect(editorCtrl.text, 'hello');
      expect(editorCtrl.value.composing, const TextRange(start: 0, end: 5));

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(editorCtrl.text, 'hello');
      expect(tester.takeException(), isNull);

      await tester.showKeyboard(editorFinder);
      await tester.pump();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'hello',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange.empty,
        ),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(editorCtrl.text, 'hello\n  ');
      expect(editorCtrl.value.composing, TextRange.empty);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(editorCtrl.text, 'hello\n');
      expect(editorCtrl.value.composing, TextRange.empty);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      ctrl.dispose();
    },
  );

  test(
    'CodeEditingController programmatic edits clear composing, preserve CRLF, and handle trailing newlines safely',
    () {
      // 1. Shrinking selection under active composing never throws AssertionError.
      final ed = CodeEditingController(text: 'abcdef\n');
      addTearDown(ed.dispose);
      ed.value = const TextEditingValue(
        text: 'abcdef\n',
        selection: TextSelection(baseOffset: 0, extentOffset: 6),
        composing: TextRange(start: 2, end: 5),
      );
      ed.insertNewlineWithAutoIndent();
      expect(ed.text, '\n\n');
      expect(ed.selection, const TextSelection.collapsed(offset: 1));
      expect(ed.value.composing, TextRange.empty);

      // 2. insertTab / outdent / tryAutoClosePair clear active composing.
      ed.value = const TextEditingValue(
        text: 'hello',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      );
      ed.insertTab();
      expect(ed.text, 'hello  ');
      expect(ed.value.composing, TextRange.empty);

      ed.value = const TextEditingValue(
        text: '  hello',
        selection: TextSelection.collapsed(offset: 7),
        composing: TextRange(start: 2, end: 7),
      );
      ed.outdent();
      expect(ed.text, 'hello');
      expect(ed.selection, const TextSelection.collapsed(offset: 5));
      expect(ed.value.composing, TextRange.empty);

      ed.value = const TextEditingValue(
        text: 'hello',
        selection: TextSelection(baseOffset: 0, extentOffset: 5),
        composing: TextRange(start: 0, end: 5),
      );
      expect(ed.tryAutoClosePair('('), isTrue);
      expect(ed.text, '(hello)');
      expect(ed.selection, const TextSelection(baseOffset: 1, extentOffset: 6));
      expect(ed.value.composing, TextRange.empty);

      // 3. CRLF line endings stay CRLF on insertNewlineWithAutoIndent, insertTab, and outdent.
      ed.value = const TextEditingValue(
        text: '  void f() {\r\n}',
        selection: TextSelection.collapsed(offset: 12),
      );
      ed.insertNewlineWithAutoIndent();
      expect(ed.text, '  void f() {\r\n    \r\n}');
      expect(ed.selection, const TextSelection.collapsed(offset: 18));
      expect(ed.value.composing, TextRange.empty);

      ed.value = const TextEditingValue(
        text: 'foo\r\nbar\r\n',
        selection: TextSelection(baseOffset: 0, extentOffset: 5),
      );
      ed.insertTab();
      expect(ed.text, '  foo\r\nbar\r\n');
      expect(ed.selection, const TextSelection(baseOffset: 2, extentOffset: 7));
      expect(ed.value.composing, TextRange.empty);

      ed.value = const TextEditingValue(
        text: 'foo\r\nbar\r\n',
        selection: TextSelection(baseOffset: 0, extentOffset: 10),
      );
      ed.insertTab();
      expect(ed.text, '  foo\r\n  bar\r\n');
      expect(ed.selection, const TextSelection(baseOffset: 2, extentOffset: 14));

      ed.outdent();
      expect(ed.text, 'foo\r\nbar\r\n');
      expect(ed.selection, const TextSelection(baseOffset: 0, extentOffset: 10));
      expect(ed.value.composing, TextRange.empty);

      // 4. Trailing \n at end-of-buffer never produces phantom indentation or RangeError.
      ed.value = const TextEditingValue(
        text: 'foo\n',
        selection: TextSelection(baseOffset: 0, extentOffset: 4),
      );
      ed.insertTab();
      expect(ed.text, '  foo\n');
      expect(ed.selection, const TextSelection(baseOffset: 2, extentOffset: 6));

      ed.outdent();
      expect(ed.text, 'foo\n');
      expect(ed.selection, const TextSelection(baseOffset: 0, extentOffset: 4));

      ed.value = const TextEditingValue(
        text: '  foo\n',
        selection: TextSelection.collapsed(offset: 6),
      );
      ed.outdent();
      expect(ed.text, '  foo\n');
      ed.insertNewlineWithAutoIndent();
      expect(ed.text, '  foo\n\n');
      expect(ed.selection, const TextSelection.collapsed(offset: 7));
      expect(ed.value.composing, TextRange.empty);

      // 5. Tab and single-space outdent.
      ed.value = const TextEditingValue(
        text: '\tfoo\n bar\n',
        selection: TextSelection(baseOffset: 0, extentOffset: 10),
      );
      ed.outdent();
      expect(ed.text, 'foo\nbar\n');
      expect(ed.selection, const TextSelection(baseOffset: 0, extentOffset: 8));
      expect(ed.value.composing, TextRange.empty);
    },
  );
}
