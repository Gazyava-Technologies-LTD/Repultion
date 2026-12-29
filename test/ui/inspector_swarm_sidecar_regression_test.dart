import 'dart:convert';
import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/git_process.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:agy_client/ui/widgets/swarm_panel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _imageUri = 'file:///workspace/preview.png';
const _branch = '__create__';

class _Controller extends HermeticTestController {
  _Controller() : this._(FakeNativeBackend(nativeLoaded: false));
  _Controller._(this.fakeBackend) : super(backend: fakeBackend);

  final FakeNativeBackend fakeBackend;

  final List<String> checkedOut = [];
  final List<(String, String)> sent = [];
  String? hookOutput;
  String? commitFailure;

  @override
  String? get lastError => commitFailure;

  @override
  ServerStatus get serverStatus =>
      const ServerStatus(state: 'running', port: 7671);

  @override
  String activeCascadeId = 'conversation-a';

  @override
  List<FileDiffItem> activeDiffs = const [FileDiffItem(uri: _imageUri)];

  @override
  List<ChatStep> activeSteps = const [];

  @override
  VcsState get vcsState =>
      const VcsState(currentRef: 'main', repoPath: 'file:///workspace');

  @override
  Future<bool> gitCommit(String message) async {
    commitFailure = hookOutput;
    return false;
  }

  @override
  Future<List<({String name, bool isCurrent})>> gitListBranches() async => [
    (name: 'main', isCurrent: true),
    (name: _branch, isCurrent: false),
  ];

  @override
  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) async => [];

  @override
  Future<({bool ok, String output})> gitCheckoutBranch(String name) async {
    checkedOut.add(name);
    return (ok: true, output: '');
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'SendTerminalInput' && body['input'] is String) {
      sent.add((
        body['terminalId'] as String,
        utf8.decode(base64Decode(body['input'] as String)),
      ));
    }
    return method == 'ListTerminals'
        ? {
            'terminals': [
              {'terminalId': 'one', 'title': 'First shell'},
              {'terminalId': 'two', 'title': 'Second shell'},
            ],
          }
        : {};
  }
}

class _CompletedGitProcess extends Fake implements Process {
  _CompletedGitProcess(String output)
    : stdout = Stream.value(utf8.encode(output));

  @override
  final Stream<List<int>> stdout;

  @override
  final Stream<List<int>> stderr = const Stream.empty();

  @override
  final Future<int> exitCode = Future.value(0);
}

Future<void> _pumpPage(
  WidgetTester tester,
  Widget body, {
  double textScale = 1,
  bool reduceMotion = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: reduceMotion,
        ),
        child: child!,
      ),
      home: Scaffold(body: body),
    ),
  );
  await tester.pump();
}

Future<void> _pumpInspector(
  WidgetTester tester,
  _Controller ctrl,
  InspectorTab tab, {
  double textScale = 1,
  bool reduceMotion = false,
  String? focusDiffUri,
}) => _pumpPage(
  tester,
  InspectorPanel(
    controller: ctrl,
    activeTab: tab,
    onTabChanged: (_) {},
    onClose: () {},
    focusDiffUri: focusDiffUri,
  ),
  textScale: textScale,
  reduceMotion: reduceMotion,
);

void main() {
  test('ANSI foreground stays readable on the themed terminal background', () {
    for (final (isDark, background) in const [
      (false, Color(0xFFFFFBFF)),
      (true, Color(0xFF0E1116)),
    ]) {
      final spans = parseAnsiToTextSpans(
        '\x1b[33mstandard\x1b[96mbright\x1b[38;2;122;122;122mRGB',
        baseStyle: const TextStyle(),
        isDark: isDark,
        terminalBackground: background,
      );
      expect(spans, hasLength(3));
      for (final span in spans) {
        final fg = span.style!.color!.computeLuminance() + 0.05;
        final bg = background.computeLuminance() + 0.05;
        expect(fg > bg ? fg / bg : bg / fg, greaterThanOrEqualTo(4.5));
      }
    }
  });

  testWidgets('Review clears its turn filter on conversation change', (
    tester,
  ) async {
    final controller = _Controller()
      ..activeSteps = [
        const ChatStep(
          index: 1,
          kind: ChatStepKind.userInput,
          rawType: '',
          status: 'DONE',
          text: 'Missing image turn',
        ),
        ChatStep(
          index: 2,
          kind: ChatStepKind.codeAction,
          rawType: '',
          status: 'DONE',
          fileUri: Platform.isWindows
              ? 'file:///workspace/missing.png'
              : 'file:///workspace/Preview.png',
        ),
      ];
    addTearDown(controller.dispose);
    await _pumpInspector(tester, controller, InspectorTab.diffs);
    final image = find.byType(VisualImageDiffCard);
    final filter = find.byTooltip('Filter changes by turn');

    await tester.tap(filter);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Missing image turn'));
    await tester.pumpAndSettle();
    expect(find.text('No file diffs match the selected turn.'), findsOneWidget);
    expect(image, findsNothing);

    controller.activeSteps = const [];
    await _pumpInspector(tester, controller, InspectorTab.diffs);
    expect(find.text('Turn unavailable'), findsOneWidget);
    expect(image, findsNothing);

    controller.activeCascadeId = 'conversation-b';
    await _pumpInspector(tester, controller, InspectorTab.diffs);
    expect(find.text('Agent edits (1)'), findsOneWidget);
    expect(image, findsOneWidget);

    await tester.tap(find.byTooltip('Collapse image diff'));
    await tester.pump();
    expect(image, findsNothing);
    expect(find.text('On disk'), findsNothing);
    await tester.tap(find.text('preview.png').first);
    await tester.pump();
    expect(image, findsOneWidget);
  });

  testWidgets('Review scrolls to the actual image card with reduced motion', (
    tester,
  ) async {
    const targetUri = 'file:///workspace/image-3.png';
    final controller = _Controller()
      ..activeDiffs = [
        for (var index = 0; index < 7; index++)
          FileDiffItem(uri: 'file:///workspace/image-$index.png'),
      ];
    addTearDown(controller.dispose);
    await _pumpInspector(
      tester,
      controller,
      InspectorTab.diffs,
      reduceMotion: true,
    );
    final list = find.byType(CustomScrollView);
    final card = find.byWidgetPredicate(
      (widget) =>
          widget is VisualImageDiffCard && widget.fileName == 'image-3.png',
    );
    expect(card, findsNothing);

    await _pumpInspector(
      tester,
      controller,
      InspectorTab.diffs,
      focusDiffUri: targetUri,
      reduceMotion: true,
    );
    expect(tester.getTopLeft(card).dy, closeTo(tester.getTopLeft(list).dy, 1));
  });

  testWidgets('Review commit hook error scrolls at 920x620 and 200%', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(920, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _Controller();
    addTearDown(controller.dispose);
    await _pumpInspector(tester, controller, InspectorTab.diffs, textScale: 2);

    await tester.tap(find.text('Commit'));
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    await tester.enterText(
      find.descendant(of: dialog, matching: find.byType(TextField)),
      'Review changes',
    );
    controller.hookOutput = List.filled(
      100,
      'Hook rejected the change.',
    ).join('\n');
    await tester.tap(
      find.descendant(of: dialog, matching: find.text('Commit')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final message = find.byWidgetPredicate(
      (widget) =>
          widget is SelectableText &&
          (widget.data?.startsWith('Commit failed') ?? false),
    );
    final errorView = find
        .ancestor(of: message, matching: find.byType(SingleChildScrollView))
        .first;
    final scroll = find
        .descendant(of: errorView, matching: find.byType(Scrollable))
        .first;
    final position = tester.state<ScrollableState>(scroll).position;
    expect(position.maxScrollExtent, greaterThan(0));
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Git opens a branch literally named __create__', (tester) async {
    final controller = _Controller();
    addTearDown(controller.dispose);
    const worktreePath = '/synthetic/worktree';
    final commands = <({String executable, List<String> args, String? root})>[];
    await withGitProcessStarter(
      () async {
        await _pumpInspector(tester, controller, InspectorTab.git);
        await tester.pumpAndSettle();
        expect(find.text(worktreePath), findsOneWidget);

        await tester.tap(find.byTooltip('Switch or manage branches'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(_branch));
        await tester.pumpAndSettle();
        expect(controller.checkedOut, [_branch]);
        expect(find.text('Create Branch'), findsNothing);
      },
      (executable, args, {workingDirectory, environment}) async {
        commands.add((
          executable: executable,
          args: args,
          root: workingDirectory,
        ));
        return _CompletedGitProcess(
          'worktree $worktreePath\x00'
          'HEAD 0123456789012345678901234567890123456789\x00'
          'branch refs/heads/worktree-test\x00\x00',
        );
      },
    );
    expect(commands, hasLength(1));
    final command = commands.single;
    expect(command.executable, 'git');
    expect(command.root, fileUriToPath(controller.vcsState.repoPath));
    expect(command.args, [
      '-c',
      'core.fsmonitor=false',
      '-c',
      'core.hooksPath=/dev/null',
      'worktree',
      'list',
      '--porcelain',
      '-z',
    ]);
  });

  testWidgets('Inspector terminal preserves and clears drafts by session', (
    tester,
  ) async {
    final controller = _Controller()..startServer();
    addTearDown(controller.dispose);
    await pumpUntilRunning(
      tester,
      controller,
      isReady: () => controller.fakeBackend.serverState == 'running',
    );
    await controller.refreshTerminals();
    controller.selectTerminal('one');
    await _pumpInspector(tester, controller, InspectorTab.terminal);
    final command = find.byType(TextField);
    String draft() => tester.widget<TextField>(command).controller!.text;

    Future<void> select(String title) async {
      await tester.tap(find.text(title));
      await tester.pump();
    }

    await tester.enterText(command, 'echo first');
    await select('Second shell');
    expect(draft(), isEmpty);
    await tester.enterText(command, 'echo second');
    await select('First shell');
    expect(draft(), 'echo first');
    await tester.tap(find.byTooltip('Run command'));
    await tester.pump();
    expect(controller.sent, [('one', 'echo first\r')]);
    expect(draft(), isEmpty);
    await select('Second shell');
    expect(draft(), 'echo second');
  });

  testWidgets('PTY focus exit preserves ordinary Tab input', (tester) async {
    final sent = <String>[];
    final next = FocusNode();
    addTearDown(next.dispose);
    await _pumpPage(
      tester,
      Column(
        children: [
          Expanded(
            child: AnsiTerminalView(output: 'shell', onSendInput: sent.add),
          ),
          TextButton(
            focusNode: next,
            onPressed: () {},
            child: const Text('Next'),
          ),
        ],
      ),
    );
    await tester.tap(find.byType(AnsiTerminalView));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    expect(sent, ['\t']);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(next.hasFocus, isTrue);
    expect(sent, ['\t']);
  });

  testWidgets(
    'Swarm screenshot can be reached with Tab and opened with Enter',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('swarm_thumbnail_');
      addTearDown(() async {
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        PathAccessException? lastError;
        for (var i = 0; i < 20; i++) {
          try {
            if (directory.existsSync()) directory.deleteSync(recursive: true);
            return;
          } on PathAccessException catch (e) {
            lastError = e;
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
        }
        if (lastError != null) {
          throw PathAccessException(
            directory.path,
            lastError.osError ?? const OSError(),
            'Failed to delete temp dir after 20 retries: ${lastError.message}',
          );
        }
      });
      final swarm = Directory(p.join(directory.path, 'swarm'))..createSync();
      final image = File(p.join(swarm.path, 'preview.png'))
        ..writeAsBytesSync(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==',
          ),
        );
      File(p.join(swarm.path, 'board.jsonl')).writeAsStringSync(
        jsonEncode({
          'from': 'reviewer',
          'body': 'Screenshot: ${image.path} | Review preview',
        }),
      );
      debugSwarmBrainRoot = p.dirname(directory.path);
      addTearDown(() => debugSwarmBrainRoot = null);
      final controller = _Controller()
        ..activeCascadeId = p.basename(directory.path);
      addTearDown(controller.dispose);
      final semantics = tester.ensureSemantics();
      try {
        await tester.runAsync(() async {
          await _pumpPage(tester, SwarmPanel(controller: controller));
          final timeline = find.text('Timeline (1)');
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (timeline.evaluate().isEmpty &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
          }
          expect(timeline, findsOneWidget);
          await tester.tap(timeline);
          await tester.pump();

          final thumbnail = find.bySemanticsLabel(
            'Open screenshot: Review preview',
          );
          expect(thumbnail, findsOneWidget);
          final semanticsNode = tester.getSemantics(thumbnail);
          expect(
            semanticsNode.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          final imageWidget = find.descendant(
            of: thumbnail,
            matching: find.byType(Image),
          );
          final imageDeadline = DateTime.now().add(const Duration(seconds: 10));
          while (imageWidget.evaluate().isEmpty &&
              DateTime.now().isBefore(imageDeadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
          }
          expect(imageWidget, findsOneWidget);
          final focus = Focus.of(tester.element(imageWidget));
          for (var step = 0; step < 12 && !focus.hasPrimaryFocus; step++) {
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
          }
          expect(focus.hasPrimaryFocus, isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          final dialog = find.byType(Dialog);
          final dialogDeadline = DateTime.now().add(const Duration(seconds: 5));
          while (dialog.evaluate().isEmpty &&
              DateTime.now().isBefore(dialogDeadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
          }
          expect(dialog, findsOneWidget);
        });
      } finally {
        semantics.dispose();
      }
    },
  );
}
