import 'dart:async';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/workspace_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _InspectorController extends HermeticTestController {
  _InspectorController() : super(backend: FakeNativeBackend());

  bool fileOpen = false;
  FilePreviewKind fileKind = FilePreviewKind.notebook;
  bool gitReady = false;
  List<TerminalSession> sessions = const [];

  @override
  ContextUsage? activeContextUsage;

  @override
  String? get openedFileUri =>
      fileOpen ? 'file:///workspace/notes.ipynb' : null;

  @override
  String get openedFileContent => fileKind == FilePreviewKind.notebook
      ? '''
        {"cells": [{
          "cell_type": "code",
          "execution_count": 1,
          "source": ["print('Notebook output')"],
          "outputs": [{"output_type": "stream", "text": ["Notebook output"]}]
        }]}
        '''
      : 'Workspace notes';

  @override
  FilePreviewKind get openedFileKind => fileKind;

  @override
  bool get openedFileDirty => fileOpen;

  @override
  VcsState get vcsState => gitReady
      ? const VcsState(
          currentRef: 'feature/workspace-layout',
          commitsAhead: 3,
          commitsBehind: 2,
          workingChanges: [
            VcsChangeItem(
              path: 'lib/ui/pages/inspector_panel.dart',
              status: 'M',
            ),
          ],
        )
      : super.vcsState;

  @override
  List<TerminalSession> get terminals => sessions;

  @override
  TerminalSession? get activeTerminal => sessions.firstOrNull;

  void showTerminals(List<TerminalSession> next) {
    sessions = next;
    notifyListeners();
  }

  @override
  String get activeCascadeId => 'main';

  @override
  List<ChatStep> get activeSteps => const [
    ChatStep(
      index: 0,
      kind: ChatStepKind.runCommand,
      rawType: 'RUN_COMMAND',
      status: 'DONE',
      title: 'Run the workspace checks',
    ),
  ];

  @override
  List<({String cascadeId, String title})> get sideQuestions => const [
    (cascadeId: 'side', title: 'A question about the workspace'),
  ];

  @override
  List<FileDiffItem> get activeDiffs => const [
    FileDiffItem(
      uri: 'file:///workspace/review.txt',
      originalContent: 'before\n',
      modifiedContent: 'after\n',
    ),
  ];
}

void main() {
  const tabs = {
    InspectorTab.overview: 'Side Questions',
    InspectorTab.diffs: 'Uncommitted',
    InspectorTab.files: 'Open a folder to browse files',
    InspectorTab.git: 'No Git repo detected',
    InspectorTab.terminal: 'Tap New to open an interactive ANSI PTY terminal',
    InspectorTab.sidecars: 'Device Hub',
  };

  for (final entry in tabs.entries) {
    testWidgets('smoke: Inspector ${entry.key.name}', (tester) async {
      final ctrl = _InspectorController();
      addTearDown(ctrl.dispose);
      await _pumpPage(tester, _inspector(ctrl, entry.key, 540));
      expect(find.text(entry.value), findsOneWidget);
    });

    testWidgets('layout: Inspector ${entry.key.name} at 920x620 and 2x', (
      tester,
    ) async {
      final ctrl = _InspectorController();
      addTearDown(ctrl.dispose);
      await _pumpPage(tester, _inspector(ctrl, entry.key, 340), textScale: 2);
      expect(find.text(entry.value), findsOneWidget);
      if (entry.key == InspectorTab.diffs) {
        final commit = find.text('Commit');
        final options = find.byTooltip('Commit & Git options');
        final expand = find.byTooltip('Expand all lines');
        final collapse = find.byTooltip('Collapse all files');
        final center = tester.getCenter(commit).dy;
        for (final control in [options, expand, collapse]) {
          expect(tester.getCenter(control).dy, closeTo(center, 1));
        }
      }
      if (entry.key == InspectorTab.overview) {
        await tester.ensureVisible(find.text('Background Tasks'));
        await tester.tap(find.text('Background Tasks'));
        await tester.pumpAndSettle();
        expect(find.text('Run the workspace checks'), findsOneWidget);
      }
      if (entry.key == InspectorTab.sidecars) {
        await tester.tap(find.text('Compose Preview'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Rescan @Preview'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  for (final (size, width, scale) in const [
    (Size(920, 620), 340.0, 1.3),
    (Size(1340, 860), 460.0, 2.0),
    (Size(1920, 1080), 460.0, 2.0),
    (Size(2560, 1440), 460.0, 2.0),
  ]) {
    testWidgets('layout: Overview tasks at ${size.width} and ${scale}x', (
      tester,
    ) async {
      final ctrl = _InspectorController();
      addTearDown(ctrl.dispose);
      await _pumpPage(
        tester,
        _inspector(ctrl, InspectorTab.overview, width),
        size: size,
        textScale: scale,
      );
      expect(find.text('Background Tasks').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('layout: Overview context usage at 2x', (tester) async {
    final ctrl = _InspectorController()
      ..activeContextUsage = const ContextUsage(
        estimatedTokensUsed: 64000,
        maxContextTokens: 64000,
      );
    addTearDown(ctrl.dispose);
    await _pumpPage(
      tester,
      _inspector(ctrl, InspectorTab.overview, 340),
      textScale: 2,
    );
    expect(find.text('Context Window').hitTestable(), findsOneWidget);
    expect(find.text('100%').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('smoke: inspector terminal without sessions', (tester) async {
    final ctrl = _InspectorController();
    addTearDown(ctrl.dispose);
    await _pumpPage(tester, _inspector(ctrl, InspectorTab.terminal, 560));
    expect(find.text('New'), findsOneWidget);
    expect(
      find.text('Tap New to open an interactive ANSI PTY terminal'),
      findsOneWidget,
    );
  });

  testWidgets('smoke: WorkspacePage', (tester) async {
    final ctrl = _InspectorController();
    addTearDown(ctrl.dispose);
    await _pumpPage(tester, WorkspacePage(controller: ctrl));
    expect(find.text('Open folder'), findsOneWidget);
    expect(find.text('Files'), findsOneWidget);
    expect(find.text('Select a file to view or edit'), findsOneWidget);
  });

  testWidgets('Workspace keeps its file search focused when resized at 2x', (
    tester,
  ) async {
    final ctrl = _InspectorController()..fileOpen = true;
    addTearDown(ctrl.dispose);
    await _pumpPage(
      tester,
      WorkspacePage(controller: ctrl),
      size: const Size(920, 620),
      textScale: 2,
    );
    final search = find.widgetWithText(TextField, 'Search files…');
    final editableSearch = find.descendant(
      of: search,
      matching: find.byType(EditableText),
    );
    final openFolder = find.text('Open folder');
    final save = find.text('Save');

    await tester.enterText(search, 'notes');
    expect(
      tester.widget<EditableText>(editableSearch).focusNode.hasFocus,
      isTrue,
    );
    expect(
      tester.getRect(openFolder).right,
      lessThan(tester.getRect(save).left),
    );

    tester.view.physicalSize = const Size(340, 540);
    await tester.pumpAndSettle();
    expect(
      tester.widget<EditableText>(editableSearch).focusNode.hasFocus,
      isTrue,
    );
    expect(tester.widget<TextField>(search).controller!.text, 'notes');
    expect(
      tester.getRect(openFolder).bottom,
      lessThan(tester.getRect(save).top),
    );
    expect(save.hitTestable(), findsOneWidget);
    expect(find.text('Modified').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Workspace search and commit fields keep a rounded focus outline',
    (tester) async {
      final ctrl = _WorkspaceGitController();
      addTearDown(ctrl.dispose);
      await _pumpPage(tester, WorkspacePage(controller: ctrl));

      final search = find.widgetWithText(TextField, 'Search files…');
      final commit = find.widgetWithText(TextField, 'Commit message…');
      void expectRoundedOutline(Finder finder) {
        final decorator = find.descendant(
          of: finder,
          matching: find.byType(InputDecorator),
        );
        final field = tester.widget<InputDecorator>(decorator);
        final scheme = Theme.of(tester.element(decorator)).colorScheme;
        expect(field.isFocused, isTrue);
        for (final border in [
          field.decoration.enabledBorder,
          field.decoration.focusedBorder,
        ]) {
          expect(
            border,
            isA<OutlineInputBorder>()
                .having(
                  (b) => b.borderRadius.topLeft.x,
                  'radius',
                  greaterThan(0),
                )
                .having((b) => b.borderSide.width, 'width', greaterThan(0)),
          );
        }
        expect(
          field.decoration.focusedBorder?.borderSide.color,
          scheme.primary,
        );
      }

      await tester.tap(search);
      await tester.pumpAndSettle();
      expectRoundedOutline(search);

      await tester.tap(find.text('Git (0)'));
      await tester.pumpAndSettle();
      await tester.tap(commit);
      await tester.pumpAndSettle();
      expectRoundedOutline(commit);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Workspace keeps rejected or revised commit messages', (
    tester,
  ) async {
    final ctrl = _WorkspaceGitController();
    addTearDown(ctrl.dispose);
    await _pumpPage(tester, WorkspacePage(controller: ctrl));
    await tester.tap(find.text('Git (0)'));
    await tester.pumpAndSettle();

    final field = find.widgetWithText(TextField, 'Commit message…');
    final submit = find.widgetWithText(FilledButton, 'Commit');
    final message = tester.widget<TextField>(field).controller!;
    ctrl.gitError = 'Previous Git error';
    await tester.enterText(field, 'Original message');
    await tester.pumpAndSettle();
    await tester.tap(submit);
    await tester.pump();
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    ctrl.gitError = 'No staged changes';
    ctrl.commitResult.complete(false);
    await tester.pumpAndSettle();
    expect(message.text, 'Original message');
    expect(find.text('Commit failed: No staged changes'), findsOneWidget);
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);

    ctrl.commitResult = Completer<bool>();
    await tester.tap(submit);
    await tester.pump();
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await tester.enterText(field, 'Revised while waiting');
    ctrl.commitResult.complete(true);
    await tester.pumpAndSettle();
    expect(message.text, 'Revised while waiting');
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);

    ctrl.commitResult = Completer<bool>();
    await tester.tap(submit);
    await tester.pump();
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    expect(ctrl.commitMessages, [
      'Original message',
      'Original message',
      'Revised while waiting',
    ]);
    ctrl.commitResult.complete(true);
    await tester.pumpAndSettle();
    expect(message.text, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Workspace shows commit exceptions and ignores prior errors', (
    tester,
  ) async {
    final ctrl = _WorkspaceGitController()..gitError = 'Older Git failure';
    addTearDown(ctrl.dispose);
    await _pumpPage(tester, WorkspacePage(controller: ctrl));
    await tester.tap(find.text('Git (0)'));
    await tester.pumpAndSettle();

    final field = find.widgetWithText(TextField, 'Commit message…');
    final submit = find.widgetWithText(FilledButton, 'Commit');
    await tester.enterText(field, 'Keep this draft');
    await tester.tap(submit);
    ctrl.commitResult.complete(false);
    await tester.pumpAndSettle();
    expect(find.text('Commit failed'), findsOneWidget);
    expect(find.textContaining('Older Git failure'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    ctrl.commitResult = Completer<bool>();
    await tester.tap(submit);
    ctrl.commitResult.completeError(StateError('Commit RPC failed'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Commit RPC failed'), findsOneWidget);
    expect(
      tester.widget<TextField>(field).controller!.text,
      'Keep this draft',
    );
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Workspace ignores commits from an earlier workspace visit', (
    tester,
  ) async {
    final ctrl = _WorkspaceGitController();
    addTearDown(ctrl.dispose);
    await ctrl.openWorkspace('/workspace');
    await _pumpPage(tester, WorkspacePage(controller: ctrl));
    await tester.tap(find.text('Git (0)'));
    await tester.pumpAndSettle();

    final field = find.widgetWithText(TextField, 'Commit message…');
    final submit = find.widgetWithText(FilledButton, 'Commit');
    await tester.enterText(field, 'Keep this draft');
    for (final committed in [false, true]) {
      ctrl.commitResult = Completer<bool>();
      await tester.tap(submit);
      await ctrl.openWorkspace('/other-workspace');
      await ctrl.openWorkspace('/workspace');
      ctrl.gitError = 'Expired commit error';
      ctrl.commitResult.complete(committed);
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(
        tester.widget<TextField>(field).controller!.text,
        'Keep this draft',
      );
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    }
    expect(ctrl.commitMessages, ['Keep this draft', 'Keep this draft']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Workspace disables stage actions while busy or offline', (
    tester,
  ) async {
    final ctrl = _WorkspaceGitController()
      ..workspaceGitState = const VcsState(
        currentRef: 'main',
        stagedChanges: [VcsChangeItem(path: 'staged.txt', status: 'A')],
        workingChanges: [VcsChangeItem(path: 'modified.txt', status: 'M')],
      );
    addTearDown(ctrl.dispose);
    await _pumpPage(tester, WorkspacePage(controller: ctrl));
    await tester.tap(find.text('Git (2)'));
    await tester.pumpAndSettle();

    void expectStageActionsEnabled(bool enabled) {
      for (final label in ['Stage', 'Unstage']) {
        final button = tester.widget<IconButton>(
          find.byWidgetPredicate(
            (widget) => widget is IconButton && widget.tooltip == label,
          ),
        );
        expect(button.onPressed != null, enabled, reason: label);
      }
    }

    expectStageActionsEnabled(true);
    await tester.tap(find.byTooltip('Generate commit message'));
    await tester.pump();
    expectStageActionsEnabled(false);
    ctrl.generatedResult.complete('Generated message');
    await tester.pumpAndSettle();
    expectStageActionsEnabled(true);

    ctrl.serverRunning = false;
    ctrl.notifyListeners();
    await tester.pumpAndSettle();
    expectStageActionsEnabled(false);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Workspace ignores stale generated messages and disposed requests',
    (tester) async {
      final ctrl = _WorkspaceGitController();
      addTearDown(ctrl.dispose);
      await ctrl.openWorkspace('/workspace');
      await _pumpPage(tester, WorkspacePage(controller: ctrl));
      await tester.tap(find.text('Git (0)'));
      await tester.pumpAndSettle();

      final field = find.widgetWithText(TextField, 'Commit message…');
      final generate = find.byTooltip('Generate commit message');
      await tester.tap(generate);
      expect(ctrl.generationRequests, 1);
      await tester.enterText(field, 'Manual message');
      ctrl.generatedResult.complete('Generated message');
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(field).controller!.text,
        'Manual message',
      );

      ctrl.generatedResult = Completer<String?>();
      await tester.tap(generate);
      expect(ctrl.generationRequests, 2);
      await ctrl.openWorkspace('/other-workspace');
      await ctrl.openWorkspace('/workspace');
      ctrl.generatedResult.complete('Generated in an earlier workspace visit');
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(field).controller!.text,
        'Manual message',
      );

      ctrl.generatedResult = Completer<String?>();
      await tester.tap(generate);
      expect(ctrl.generationRequests, 3);
      await tester.pumpWidget(const SizedBox.shrink());
      ctrl.generatedResult.complete('Late message');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Terminal applies code font settings and keeps focus after Enter',
    (tester) async {
      final ctrl = _WorkspaceGitController()
        ..showTerminals(const [
          TerminalSession(terminalId: 'one', title: 'Checks', output: 'ready'),
        ]);
      addTearDown(ctrl.dispose);
      await _pumpPage(tester, _inspector(ctrl, InspectorTab.terminal, 560));

      final output = find.descendant(
        of: find.byType(AnsiTerminalView),
        matching: find.byWidgetPredicate(
          (widget) => widget is Text && widget.textSpan?.toPlainText() == 'ready',
        ),
      );
      final command = find.widgetWithText(
        TextField,
        'Run command or click terminal above for direct TTY…',
      );
      final fontSize = ctrl.settings.codeFontSize + 2;
      ctrl.updateClientSettings(ctrl.settings.copyWith(codeFontSize: fontSize));
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(output).style?.fontSize, fontSize - 0.5);
      expect(tester.widget<TextField>(command).style?.fontSize, fontSize - 0.5);

      await tester.enterText(command, 'pwd');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      final field = tester.widget<TextField>(command);
      expect(ctrl.terminalInputs, [('one', 'pwd\r')]);
      expect(field.controller!.text, isEmpty);
      expect(field.focusNode!.hasFocus, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('layout: opened notebook with unsaved edits at 2x', (
    tester,
  ) async {
    final ctrl = _InspectorController()..fileOpen = true;
    addTearDown(ctrl.dispose);
    await _pumpPage(
      tester,
      _inspector(ctrl, InspectorTab.files, 340),
      textScale: 2,
    );
    expect(find.text('Raw JSON').hitTestable(), findsOneWidget);
    expect(find.text('Save').hitTestable(), findsOneWidget);
    expect(find.text('In [1]'), findsOneWidget);
    expect(find.text('Notebook output'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('layout: Find & Replace in a file at 2x', (tester) async {
    final ctrl = _InspectorController()
      ..fileOpen = true
      ..fileKind = FilePreviewKind.text;
    addTearDown(ctrl.dispose);
    await _pumpPage(
      tester,
      _inspector(ctrl, InspectorTab.files, 340),
      textScale: 2,
    );
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Find & Replace in file'));
    await tester.pumpAndSettle();
    expect(find.text('Replace').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('layout: Git branch and changed file at 2x', (tester) async {
    final ctrl = _InspectorController()..gitReady = true;
    addTearDown(ctrl.dispose);
    await _pumpPage(
      tester,
      _inspector(ctrl, InspectorTab.git, 340),
      textScale: 2,
    );
    expect(find.text('feature/workspace-layout'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byTooltip('Stage'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byTooltip('Stage').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'layout: terminal sessions arriving in a standalone panel at 2x',
    (tester) async {
      final ctrl = _InspectorController();
      addTearDown(ctrl.dispose);
      await _pumpPage(
        tester,
        _inspector(ctrl, InspectorTab.terminal, 340),
        textScale: 2,
      );
      ctrl.showTerminals(const [
        TerminalSession(terminalId: 'one', title: 'Workspace checks'),
        TerminalSession(terminalId: 'two', title: 'Run tests'),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('Workspace checks'), findsOneWidget);
      expect(find.byTooltip('Split terminals').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

class _WorkspaceGitController extends _InspectorController {
  Completer<bool> commitResult = Completer<bool>();
  Completer<String?> generatedResult = Completer<String?>();
  final commitMessages = <String>[];
  final terminalInputs = <(String, String)>[];
  int generationRequests = 0;
  String? gitError;
  bool serverRunning = true;
  VcsState? workspaceGitState;

  @override
  String? get lastError => gitError;

  @override
  VcsState get vcsState => workspaceGitState ?? super.vcsState;

  @override
  ServerStatus get serverStatus => serverRunning
      ? const ServerStatus(state: 'running', port: 7671)
      : const ServerStatus(state: 'stopped');

  @override
  Future<bool> gitCommit(String message) {
    commitMessages.add(message);
    return commitResult.future;
  }

  @override
  Future<String?> generateCommitMessage() {
    generationRequests++;
    return generatedResult.future;
  }

  @override
  String? get activeTerminalId => activeTerminal?.terminalId;

  @override
  bool canSendTerminalInput(String terminalId) =>
      serverRunning && activeTerminalId == terminalId;

  @override
  Future<void> sendTerminalInput(String terminalId, String input) async {
    terminalInputs.add((terminalId, input));
  }
}

Widget _inspector(AgyController ctrl, InspectorTab tab, double width) => Align(
  alignment: Alignment.centerRight,
  child: SizedBox(
    width: width,
    child: InspectorPanel(
      controller: ctrl,
      activeTab: tab,
      onTabChanged: (_) {},
      onToggleExpandWidth: () {},
      onClose: () {},
    ),
  ),
);

Future<void> _pumpPage(
  WidgetTester tester,
  Widget body, {
  Size size = const Size(920, 620),
  double textScale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAgyTheme(
        brightness: Brightness.light,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(body: body),
    ),
  );
  await tester.pumpAndSettle();
}
