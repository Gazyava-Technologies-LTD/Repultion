import 'dart:ui' show PointerDeviceKind;

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/account_switcher_popover.dart';
import 'package:agy_client/ui/widgets/conversation_delete_dialog.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:agy_client/ui/widgets/permission_picker_popover.dart';
import 'package:agy_client/ui/widgets/popover_motion.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _SmokeController extends HermeticTestController {
  _SmokeController() : super(backend: FakeNativeBackend(nativeLoaded: false));

  bool sideQuestion = false;
  String? deleted;
  String? selected = 'project-chat';

  @override
  String? get activeCascadeId => selected;

  @override
  ServerStatus get serverStatus =>
      const ServerStatus(state: 'running', port: 7671);

  @override
  List<ProjectItem> get projects => const [
    ProjectItem(
      id: 'project',
      name: 'Smoke project',
      conversationIds: ['project-chat'],
    ),
  ];

  @override
  List<ProjectItem> get visibleProjects => projects;

  @override
  List<ConversationSummary> get conversations => const [
    ConversationSummary(
      cascadeId: 'project-chat',
      trajectoryId: '',
      title: 'Project chat',
    ),
    ConversationSummary(
      cascadeId: 'loose-chat',
      trajectoryId: '',
      title: 'Unassigned chat',
    ),
  ];

  @override
  List<ModelOption> get models => const [
    ModelOption(label: 'Gemini Pro', id: 'gemini'),
  ];

  @override
  ModelOption get splitSelectedModel => models.first;

  @override
  String? get splitCascadeId => sideQuestion ? 'side' : null;

  @override
  bool get splitIsSideQuestion => sideQuestion;

  @override
  void closeSplitConversation({bool notify = true}) {
    sideQuestion = false;
    super.closeSplitConversation(notify: notify);
  }

  @override
  void startNewDraft({ProjectItem? project, bool preserveDraft = false}) {
    selected = null;
    super.startNewDraft(project: project, preserveDraft: preserveDraft);
  }

  @override
  Future<void> deleteConversation(String cascadeId) async {
    deleted = cascadeId;
  }
}

Future<void> _pump(
  WidgetTester tester,
  Widget home, {
  double textScale = 2,
  Brightness brightness = Brightness.light,
}) async {
  tester.view.physicalSize = const Size(920, 620);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAgyTheme(
        brightness: brightness,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: home,
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  expect(finder.hitTestable(), findsOneWidget);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _pressControl(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

void _expectOnScreen(WidgetTester tester, Finder finder) {
  expect(finder, findsWidgets);
  for (final element in finder.evaluate()) {
    final bounds = tester.getRect(find.byWidget(element.widget));
    expect(bounds.left, greaterThanOrEqualTo(0));
    expect(bounds.top, greaterThanOrEqualTo(0));
    expect(bounds.right, lessThanOrEqualTo(920));
    expect(bounds.bottom, lessThanOrEqualTo(620));
  }
}

void main() {
  late _SmokeController ctrl;

  setUp(() {
    ctrl = _SmokeController();
    addTearDown(ctrl.dispose);
  });

  testWidgets('sidebar lists, filters and collapses at 2x text scale', (
    tester,
  ) async {
    await _pump(tester, AgyAppShell(controller: ctrl));
    final sidebarList = find
        .descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        )
        .first;
    final project = find.text('Smoke project');
    final looseChat = find.text('Unassigned chat');
    await tester.scrollUntilVisible(project, 40, scrollable: sidebarList);
    expect(project, findsOneWidget);
    final projectChat = find.descendant(
      of: sidebarList,
      matching: find.text('Project chat'),
    );
    await tester.scrollUntilVisible(projectChat, 40, scrollable: sidebarList);
    expect(projectChat, findsOneWidget);
    await tester.scrollUntilVisible(looseChat, 40, scrollable: sidebarList);
    expect(looseChat, findsOneWidget);

    await _tap(tester, find.byTooltip('Search conversations'));
    final search = find.widgetWithText(TextField, 'Search conversations…');
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
    await tester.enterText(search, 'no matching conversation');
    await tester.pumpAndSettle();
    expect(looseChat, findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    await tester.scrollUntilVisible(looseChat, 40, scrollable: sidebarList);
    expect(looseChat, findsOneWidget);

    await _tap(tester, find.byTooltip('Collapse sidebar (Ctrl+B)'));
    expect(find.text('Smoke project'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('sidebar starts a new draft', (tester) async {
    await _pump(tester, AgyAppShell(controller: ctrl), textScale: 1);
    await _tap(tester, find.text('New Conversation'));
    expect(ctrl.activeCascadeId, isNull);
    expect(find.text('Welcome back. Where should we pick up?'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('sidebar rows use compact desktop heights at default scale', (
    tester,
  ) async {
    await _pump(tester, AgyAppShell(controller: ctrl), textScale: 1);
    for (final label in ['New Conversation', 'Smoke project']) {
      final row = find.widgetWithText(InkWell, label).first;
      expect(tester.getSize(row).height, lessThan(40), reason: label);
      expect(row.hitTestable(), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'sidebar and Windows search sit above the canvas in ${brightness.name}',
      (tester) async {
        await _pump(
          tester,
          AgyAppShell(controller: ctrl),
          textScale: 1,
          brightness: brightness,
        );
        final project = find.text('Smoke project');
        final conversation = find.text('Unassigned chat');
        final account = find.byType(AccountSwitcherPill);
        final lifted = Theme.of(
          tester.element(account),
        ).colorScheme.surfaceContainer;
        final canvas = tester.widget<Scaffold>(find.byType(Scaffold).first);

        Color? surfaceOf(Finder finder) => tester
            .element(finder)
            .findAncestorWidgetOfExactType<Material>()
            ?.color;

        expect(lifted, isNot(canvas.backgroundColor));
        expect(surfaceOf(find.text('New Conversation')), lifted);
        expect(surfaceOf(find.text('Search  Ctrl+K')), lifted);

        final avatar = find.descendant(
          of: account,
          matching: find.byType(CircleAvatar),
        );
        final accountSurface = surfaceOf(avatar);
        expect(accountSurface, lifted);
        final statusDot = find.descendant(
          of: account,
          matching: find.byWidgetPredicate((widget) {
            if (widget is! Container) return false;
            final decoration = widget.decoration;
            return decoration is BoxDecoration &&
                decoration.shape == BoxShape.circle &&
                decoration.border is Border;
          }),
        );
        final decoration =
            tester.widget<Container>(statusDot).decoration! as BoxDecoration;
        expect((decoration.border! as Border).top.color, accountSurface);

        expect(surfaceOf(project), Colors.transparent);
        expect(surfaceOf(conversation), Colors.transparent);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(tester.getCenter(project));
        await tester.pumpAndSettle();
        expect(surfaceOf(project), lifted);
        await mouse.moveTo(tester.getCenter(conversation));
        await tester.pumpAndSettle();
        expect(surfaceOf(project), Colors.transparent);
        expect(surfaceOf(conversation), lifted);
        expect(tester.takeException(), isNull);
      },
      variant: const TargetPlatformVariant({TargetPlatform.windows}),
    );
  }

  testWidgets('blocked Chat sidebar shortcuts preserve an explicit choice', (
    tester,
  ) async {
    await _pump(tester, AgyAppShell(controller: ctrl));
    final collapse = find.byTooltip('Collapse sidebar (Ctrl+B)');
    final expand = find.byTooltip('Expand sidebar (Ctrl+B)');
    await _tap(tester, collapse);
    expect(expand.hitTestable(), findsOneWidget);

    tester.view.physicalSize = const Size(540, 620);
    await tester.pumpAndSettle();
    expect(expand, findsNothing);
    await _pressControl(tester, LogicalKeyboardKey.keyB);
    await _pressControl(tester, LogicalKeyboardKey.keyK);
    await _tap(tester, find.text('Toggle Sidebar'));
    expect(collapse, findsNothing);

    tester.view.physicalSize = const Size(920, 620);
    await tester.pumpAndSettle();
    expect(collapse, findsNothing);
    await _tap(tester, expand);
    expect(collapse.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Extensions restores the automatic sidebar as room returns', (
    tester,
  ) async {
    await _pump(tester, AgyAppShell(controller: ctrl));
    final collapse = find.byTooltip('Collapse sidebar (Ctrl+B)');
    final expand = find.byTooltip('Expand sidebar (Ctrl+B)');
    await _tap(tester, find.text('Plugins'));
    expect(find.byType(ExtensionsPage), findsOneWidget);
    expect(collapse.hitTestable(), findsOneWidget);

    tester.view.physicalSize = const Size(540, 620);
    await tester.pumpAndSettle();
    expect(expand, findsNothing);
    await _pressControl(tester, LogicalKeyboardKey.keyB);

    tester.view.physicalSize = const Size(645, 620);
    await tester.pumpAndSettle();
    expect(expand.hitTestable(), findsOneWidget);
    expect(collapse, findsNothing);

    tester.view.physicalSize = const Size(920, 620);
    await tester.pumpAndSettle();
    expect(collapse.hitTestable(), findsOneWidget);
    expect(expand, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a closing sidebar can reopen with its search intact', (
    tester,
  ) async {
    await _pump(tester, AgyAppShell(controller: ctrl));
    await _tap(tester, find.byTooltip('Search conversations'));

    final search = find.widgetWithText(TextField, 'Search conversations…');
    final collapse = find.byTooltip('Collapse sidebar (Ctrl+B)');
    await tester.enterText(search, 'Smoke project');
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);

    await tester.tap(collapse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(search, findsOneWidget);
    expect(search.hitTestable(), findsNothing);
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isFalse);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(search.hitTestable(), findsOneWidget);
    expect(tester.widget<TextField>(search).controller!.text, 'Smoke project');

    await _tap(tester, collapse);
    expect(search, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('split pane shows the /btw header and composer', (tester) async {
    ctrl.sideQuestion = true;
    await _pump(tester, AgyAppShell(controller: ctrl));
    final pane = find.byType(SplitChatPane);
    expect(pane, findsOneWidget);
    expect(find.text('Side Question').hitTestable(), findsOneWidget);
    final composer = find.widgetWithText(TextField, 'Ask a side question…');
    expect(composer.hitTestable(), findsOneWidget);
    expect(
      find.descendant(of: pane, matching: find.byType(ModelPickerButton)),
      findsOneWidget,
    );
    ctrl.setDraftText('side', 'A side draft', split: true);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(composer).controller!.text, 'A side draft');
    await _tap(tester, find.byTooltip('Close Split View'));
    expect(pane, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('command palette searches conversations and dismisses', (
    tester,
  ) async {
    await _pump(tester, AgyAppShell(controller: ctrl));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    final search = find.widgetWithText(
      TextField,
      'Search chats, projects, files, or commands…',
    );
    expect(search.hitTestable(), findsOneWidget);
    _expectOnScreen(tester, find.byType(Dialog));
    await tester.enterText(search, 'Unassigned');
    await tester.pumpAndSettle();
    expect(
      find
          .descendant(
            of: find.byType(Dialog),
            matching: find.text('Unassigned chat'),
          )
          .hitTestable(),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('model, permission and account popovers fit and dismiss', (
    tester,
  ) async {
    ModelOption? model;
    String? preset;
    final modelButton = ModelPickerButton(
      models: ctrl.models,
      selected: ctrl.models.first,
      quotaGroups: const [],
      onSelected: (value) => model = value,
    );
    final permissionButton = PermissionPickerButton(
      effectivePreset: kPresetRequestReview,
      globalPreset: kPresetRequestReview,
      onSelected: (value) => preset = value,
    );
    final accountButton = AccountSwitcherPill(
      controller: ctrl,
      onOpenSettings: () {},
    );
    await _pump(
      tester,
      Scaffold(
        body: Align(
          alignment: Alignment.bottomLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(width: 268, child: accountButton),
              modelButton,
              permissionButton,
            ],
          ),
        ),
      ),
    );
    final popover = find.byType(PopoverFocus);
    final card = find.descendant(
      of: popover,
      matching: find.byType(PopoverMotion),
    );
    Finder option(String title) =>
        find.descendant(of: popover, matching: find.text(title));

    await _tap(tester, find.byWidget(modelButton));
    _expectOnScreen(tester, card);
    await _tap(tester, option('View Usage'));
    _expectOnScreen(tester, find.byKey(const ValueKey('usage_flyout')));
    await _tap(
      tester,
      find.descendant(of: card.first, matching: find.text('Gemini Pro')),
    );
    expect(model, ctrl.models.first);
    expect(popover, findsNothing);

    await _tap(tester, find.byWidget(permissionButton));
    _expectOnScreen(tester, card);
    await tester.ensureVisible(option('Auto'));
    await tester.pumpAndSettle();
    await _tap(tester, option('Auto'));
    expect(preset, kPresetAuto);
    expect(popover, findsNothing);

    await _tap(tester, find.byWidget(accountButton));
    _expectOnScreen(tester, card);
    expect(option('Account settings').hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(popover, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('delete dialog cancels and confirms the requested chat', (
    tester,
  ) async {
    await _pump(
      tester,
      Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => confirmConversationDeletion(
              context,
              ctrl,
              'project-chat',
              'Project chat',
            ),
            child: const Text('Open delete dialog'),
          ),
        ),
      ),
    );
    await _tap(tester, find.text('Open delete dialog'));
    expect(find.text('Delete conversation?'), findsOneWidget);
    expect(find.text('Project chat'), findsOneWidget);
    await _tap(tester, find.text('Cancel'));
    expect(ctrl.deleted, isNull);
    await _tap(tester, find.text('Open delete dialog'));
    await _tap(tester, find.text('Delete'));
    expect(ctrl.deleted, 'project-chat');
    expect(tester.takeException(), isNull);
  });
}
