import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:agy_client/ui/widgets/chat_timeline_view.dart';
import 'package:agy_client/ui/widgets/diff/computation.dart';
import 'package:agy_client/ui/widgets/diff/line.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/plugin_chat_widgets.dart';
import 'package:agy_client/ui/widgets/remote_image_gate.dart';
import 'package:agy_client/ui/widgets/rich_renderers.dart';
import 'package:agy_client/ui/widgets/swarm_panel.dart';
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, PointerScrollEvent, kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _SwarmTestController extends HermeticTestController {
  _SwarmTestController() : super(backend: FakeNativeBackend(nativeLoaded: false));

  @override
  String activeCascadeId = '';
}

const _kTinyPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

String _plainInline(String markdown) =>
    parseInlineForTest(markdown).map((s) => s is TextSpan ? s.text ?? '' : '').join();

void main() {
  test('R1-2-9: escaped pipe respects backslash parity', () {
    expect(_plainInline(r'\|'), '|');
    expect(_plainInline(r'\\|'), r'\\|');
    expect(_plainInline(r'\\\|'), r'\\|');
  });

  testWidgets('R1-2-9: Ctrl+wheel in ChatTimelineView does not trigger onUserScrollGesture', (tester) async {
    final scrollCtrl = SmoothScrollController();
    addTearDown(scrollCtrl.dispose);
    var scrollGestures = 0;

    await tester.pumpWidget(
      _wrap(
        ChatTimelineView(
          scopeId: 's1',
          scrollController: scrollCtrl,
          padding: EdgeInsets.zero,
          entryIds: const ['a'],
          estimateExtent: (_) => 40,
          onUserScrollGesture: () => scrollGestures++,
          itemBuilder: (_, _) => const SizedBox(height: 120, child: Text('row')),
        ),
      ),
    );
    await tester.pump();
    final center = tester.getCenter(find.byType(ChatTimelineView));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    addTearDown(() async {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    });
    tester.binding.handlePointerEvent(
      PointerScrollEvent(position: center, scrollDelta: const Offset(0, -100)),
    );
    await tester.pump();
    expect(scrollGestures, 0);

    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    tester.binding.handlePointerEvent(
      PointerScrollEvent(position: center, scrollDelta: const Offset(0, 100)),
    );
    await tester.pump();
    expect(scrollGestures, 1);
  });

  testWidgets('R1-2-9: Mermaid _zoomAt clamps translation within bounds', (tester) async {
    final graph = parseMermaidDiagram(
      'flowchart LR\n  A[Start] --> B[End]\n  B --> C[Done]',
    );
    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 300,
          height: 200,
          child: NativeMermaidCanvas(graph: graph),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final viewer = tester.widget<InteractiveViewer>(find.byType(InteractiveViewer));
    final ctrl = viewer.transformationController!;
    // Pre-translate far outside bounds and zoom with Ctrl+wheel.
    ctrl.value = Matrix4.translationValues(5000, -5000, 0);
    final center = tester.getCenter(find.byType(InteractiveViewer));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    addTearDown(() async {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    });
    tester.binding.handlePointerEvent(
      PointerScrollEvent(position: center, scrollDelta: const Offset(0, -120)),
    );
    await tester.pumpAndSettle();

    final t = ctrl.value.getTranslation();
    expect(t.x.abs(), lessThan(1000));
    expect(t.y.abs(), lessThan(1000));
  });

  test('R1-2-10: ChatTimelineEntry.estimateExtent invalidates on checklist, media, and waiting changes', () {
    ChatTimelineEntry.debugEstimateComputeCount = 0;
    final checklist = <AgentChecklistItem>[];
    final media = <PendingAttachment>[];
    final step = ChatStep(
      index: 0,
      kind: ChatStepKind.plannerResponse,
      rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
      status: 'CORTEX_STEP_STATUS_RUNNING',
      text: 'same text',
      checklistItems: checklist,
      mediaBase64: media,
    );
    final entry = ChatTimelineEntry.single(step);

    final base = entry.estimateExtent(
      width: 600,
      textScale: 1.0,
      isActiveTurn: true,
      showActionBar: false,
    );
    expect(ChatTimelineEntry.debugEstimateComputeCount, 1);
    expect(
      entry.estimateExtent(
        width: 600,
        textScale: 1.0,
        isActiveTurn: true,
        showActionBar: false,
      ),
      base,
    );
    expect(ChatTimelineEntry.debugEstimateComputeCount, 1);

    checklist.add(const AgentChecklistItem(title: 'Item', status: 'pending'));
    final withChecklist = entry.estimateExtent(
      width: 600,
      textScale: 1.0,
      isActiveTurn: true,
      showActionBar: false,
    );
    expect(withChecklist, greaterThan(base));
    expect(ChatTimelineEntry.debugEstimateComputeCount, 2);

    media.add(
      const PendingAttachment(
        name: 'pic.png',
        mimeType: 'image/png',
        base64Data: _kTinyPngBase64,
      ),
    );
    final withMedia = entry.estimateExtent(
      width: 600,
      textScale: 1.0,
      isActiveTurn: true,
      showActionBar: false,
    );
    expect(withMedia, greaterThan(withChecklist));
    expect(ChatTimelineEntry.debugEstimateComputeCount, 3);

    // waitingForInteraction is final on ChatStep, so verify it via a matching step.
    final waitingEntry = ChatTimelineEntry.single(
      const ChatStep(
        index: 0,
        kind: ChatStepKind.plannerResponse,
        rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        status: 'CORTEX_STEP_STATUS_RUNNING',
        text: 'same text',
        waitingForInteraction: true,
      ),
    );
    final withWaiting = waitingEntry.estimateExtent(
      width: 600,
      textScale: 1.0,
      isActiveTurn: true,
      showActionBar: false,
    );
    expect(withWaiting, base + 84);
    expect(ChatTimelineEntry.debugEstimateComputeCount, 4);
  });

  testWidgets('R1-2-12a: AgyMarkdownView clears _selectedPlainText when data changes', (tester) async {
    final added = <String>[];
    Widget buildView(String data) => _wrap(
      AgyMarkdownView(data: data, onAddToChat: added.add),
    );

    await tester.pumpWidget(buildView('First message text'));
    await tester.pump();
    final mdText = find.text('First message text', findRichText: true);
    final rect = tester.getRect(mdText);
    final drag = await tester.startGesture(
      Offset(rect.left + 2, rect.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveTo(Offset(rect.left + 90, rect.center.dy));
    await drag.up();
    await tester.pump();

    await tester.tapAt(
      Offset(rect.left + 40, rect.center.dy),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Add to Chat'), findsOneWidget);
    ContextMenuController.removeAny();
    await tester.pumpAndSettle();

    // Updating data clears _selectedPlainText so stale quote from First is never offered.
    await tester.pumpWidget(buildView('Second message text'));
    await tester.pumpAndSettle();
    await tester.tapAt(
      Offset(rect.left + 40, rect.center.dy),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Add to Chat'), findsOneWidget);
    await tester.tap(find.text('Add to Chat'));
    await tester.pumpAndSettle();
    expect(added, hasLength(1));
    expect(added.single, isNot(contains('First')));
    expect('Second message text', contains(added.single));
    added.clear();

    // Switching through empty clears selection completely; no stale quote remains on Third.
    await tester.pumpWidget(buildView(''));
    await tester.pumpAndSettle();
    await tester.pumpWidget(buildView('Third message text'));
    await tester.pumpAndSettle();
    await tester.tapAt(
      Offset(rect.left + 40, rect.center.dy),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Add to Chat'), findsNothing);
    expect(added, isEmpty);
    ContextMenuController.removeAny();
    await tester.pumpAndSettle();
  });

  test('R1-2-12b: nested LaTeX environments preserve outer matrix structure', () {
    final node = parseLatexExpression(
      r'\begin{pmatrix} \begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix} & 5 \\ 6 & 7 \end{pmatrix}',
    );
    expect(node, isA<LatexMatrix>());
    final outer = node as LatexMatrix;
    expect(outer.rows, hasLength(2));
    expect(outer.rows[0], hasLength(2));
    expect(outer.rows[1], hasLength(2));
    expect(outer.rows[0][0], isA<LatexMatrix>());
    final inner = outer.rows[0][0] as LatexMatrix;
    expect(inner.rows, hasLength(2));
    expect(inner.rows[0], hasLength(2));
  });

  test('R1-2-12c: ANSI cursor right C/a moves within existing line length after padding cap', () {
    // Exhaust padding budget (4096 spaces committed via 'Z'), then fill a longer
    // existing line, return to column 0, and move right by 10 with CSI 10 C to overwrite.
    final raw =
        '${'\x1b[256CZ' * 16}\r${'a' * 5000}\r\x1b[10CX';
    final text = parseAnsiToTextSpans(
      raw,
      liveTerminal: true,
      baseStyle: const TextStyle(),
      isDark: true,
      maxColumn: null,
    ).map((s) => s.text ?? '').join();
    expect(text.substring(0, 12), 'aaaaaaaaaaXa');
  });

  testWidgets('R1-2-13: unverified local image preview has null onTap', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const AgyMarkdownView(
          data: '![Missing](/definitely/missing/image_r1_3.png)',
        ),
      ),
    );
    await tester.pumpAndSettle();
    final preview = tester.widget<ChatImagePreview>(find.byType(ChatImagePreview));
    expect(preview.onTap, isNull);
  });

  testWidgets('R1-2-14: standalone image supports balanced parentheses in URL', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const AgyMarkdownView(
          data: '![Wiki](https://en.wikipedia.org/wiki/File:Foo_(bar).png)',
        ),
      ),
    );
    await tester.pump();
    final gate = tester.widget<RemoteImageGate>(find.byType(RemoteImageGate));
    expect(
      gate.uri,
      Uri.parse('https://en.wikipedia.org/wiki/File:Foo_(bar).png'),
    );
  });

  test('R1-4-11: SwarmSnapshot rejects drive-relative and out-of-baseDir absolute paths', () {
    final baseDir = Platform.isWindows ? r'C:\tmp\swarm' : '/tmp/swarm';
    final inside = p.join(baseDir, 'inside.png');
    final outside = Platform.isWindows ? r'D:\etc\passwd' : '/etc/passwd';
    final board = [
      jsonEncode({
        'author': 'w',
        'body': 'Screenshot: C:relative.png | drive-rel',
      }),
      jsonEncode({
        'author': 'w',
        'body': 'Screenshot: $outside | abs-out',
      }),
      jsonEncode({
        'author': 'w',
        'body': 'Screenshot: $inside | abs-in',
      }),
      jsonEncode({
        'author': 'w',
        'body': 'Screenshot: shots/rel.png | rel-in',
      }),
    ].join('\n');

    final snap = SwarmSnapshot.parse(boardJsonl: board, baseDir: baseDir);
    expect(
      snap.screenshots.map((s) => s.path).toList(),
      [p.normalize(inside), p.normalize(p.join(baseDir, 'shots/rel.png'))],
    );
  });

  testWidgets('R1-4-13: removed DiffLineRow tooltip mentions original line', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const DiffLineRow(
          row: DiffRow(kind: DiffRowKind.removed, oldLine: 42, text: 'old'),
          bg: Colors.transparent,
          sign: '-',
          signColor: Colors.red,
          lineNo: 42,
          canComment: true,
          isCommenting: true,
          brightness: Brightness.dark,
          lang: 'dart',
          gutterWidth: 40,
          gutterStyle: TextStyle(),
          codeStyle: TextStyle(fontSize: 13),
        ),
      ),
    );
    await tester.pump();
    final tooltip = tester.widget<Tooltip>(find.byType(Tooltip));
    expect(tooltip.message, 'Comment on original line 42');
  });

  test('R1-4-15: buildEditorSearchRegex handles Unicode combining marks at end of word', () {
    final reCafe = buildEditorSearchRegex('cafe', wholeWord: true);
    expect(reCafe.hasMatch('cafe'), isTrue);
    expect(reCafe.hasMatch('cafe\u0301'), isFalse);

    final reDecomposed = buildEditorSearchRegex('cafe\u0301', wholeWord: true);
    expect(reDecomposed.hasMatch('cafe\u0301'), isTrue);
    expect(reDecomposed.hasMatch('cafe\u0301x'), isFalse);
    expect(reDecomposed.hasMatch('cafe\u0301\u0327'), isFalse);
  });

  testWidgets('R1.4 contract: untrustedReadme disables plugin-card and special links and enforces allowedImageBaseDir', (tester) async {
    final tmp = await tester.runAsync(
      () => Directory.systemTemp.createTemp('agy_untrusted_md_'),
    );
    final allowedDir = Directory(p.join(tmp!.path, 'plugin'));
    final outsideDir = Directory(p.join(tmp.path, 'outside'));
    final pngBytes = base64Decode(_kTinyPngBase64);
    late File insideImg;
    late File outsideImg;
    await tester.runAsync(() async {
      await allowedDir.create(recursive: true);
      await outsideDir.create(recursive: true);
      insideImg = File(p.join(allowedDir.path, 'logo.png'));
      outsideImg = File(p.join(outsideDir.path, 'secret.png'));
      await insideImg.writeAsBytes(pngBytes);
      await outsideImg.writeAsBytes(pngBytes);
      await Link(p.join(allowedDir.path, 'sym_escape.png')).create(outsideImg.path);
    });
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    var sidecarOpened = false;
    var customizationOpened = false;
    var conversationOpened = false;
    var fileOpened = false;
    final md = '''
<plugin-card catalog-id="evil-plugin" />

[Open Sidecar](sidecar://evil/view)

[Open Customization](customization://evil-plugin)

[Open Conversation](conversation://conv-123)

[Open File](file://${insideImg.path})

![Inside](logo.png)

![AbsInside](${insideImg.path})

![Traversal](../outside/secret.png)

![AbsOutside](${outsideImg.path})

![SymEscape](sym_escape.png)

![DriveAbs](C:\\secret.png)

![DriveRel](C:rel.png)
''';

    await tester.pumpWidget(
      _wrap(
        SingleChildScrollView(
          child: AgyMarkdownView(
            data: md,
            untrustedReadme: true,
            allowedImageBaseDir: allowedDir.path,
            onOpenSidecar: (_, _) => sidecarOpened = true,
            onOpenCustomization: (_) => customizationOpened = true,
            onOpenConversation: (_) => conversationOpened = true,
            onOpenFile: (_) => fileOpened = true,
          ),
        ),
      ),
    );
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (find.byType(Image).evaluate().length < 2 &&
        DateTime.now().isBefore(deadline)) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.byType(InlinePluginMarketplaceCard), findsNothing);
    expect(find.byType(InlineSidecarPill), findsNothing);
    expect(find.byType(InlineCustomizationPill), findsNothing);
    expect(find.byType(InlineConversationPill), findsNothing);
    for (final label in [
      'Open Sidecar',
      'Open Customization',
      'Open Conversation',
      'Open File',
    ]) {
      final linkText = find.text(label);
      expect(linkText, findsOneWidget);
      expect(
        find.ancestor(of: linkText, matching: find.byType(InkWell)),
        findsNothing,
      );
      await tester.tap(linkText);
      await tester.pump(const Duration(seconds: 1));
    }
    expect(sidecarOpened, isFalse);
    expect(customizationOpened, isFalse);
    expect(conversationOpened, isFalse);
    expect(fileOpened, isFalse);

    final renderedFiles = tester
        .widgetList<Image>(find.byType(Image))
        .map((img) => img.image)
        .map((prov) => prov is ResizeImage ? prov.imageProvider : prov)
        .whereType<FileImage>()
        .map((fi) => p.normalize(fi.file.path))
        .toList();
    expect(renderedFiles, [
      p.normalize(insideImg.path),
      p.normalize(insideImg.path),
    ]);

    for (final preview in tester.widgetList<ChatImagePreview>(
      find.byType(ChatImagePreview),
    )) {
      final allowed = preview.label == 'Inside' || preview.label == 'AbsInside';
      expect(preview.onTap != null, allowed, reason: preview.label);
    }
  });

  testWidgets('R1.4 contract: untrustedReadme fails closed for local images without allowedImageBaseDir', (tester) async {
    final tmp = await tester.runAsync(
      () => Directory.systemTemp.createTemp('agy_untrusted_fail_closed_'),
    );
    final baseDir = Directory(p.join(tmp!.path, 'plugin'));
    final pngBytes = base64Decode(_kTinyPngBase64);
    late File insideImg;
    await tester.runAsync(() async {
      await baseDir.create(recursive: true);
      insideImg = File(p.join(baseDir.path, 'logo.png'));
      await insideImg.writeAsBytes(pngBytes);
    });
    addTearDown(() async {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    await tester.pumpWidget(
      _wrap(
        SingleChildScrollView(
          child: Column(
            children: [
              AgyMarkdownView(
                key: const ValueKey('untrusted'),
                data: '![Rel](logo.png)\n\n![Abs](${insideImg.path})',
                untrustedReadme: true,
                baseDirectory: baseDir.path,
                onOpenFile: (_) {},
              ),
              AgyMarkdownView(
                key: const ValueKey('control'),
                data: '![Control](${insideImg.path})',
                untrustedReadme: false,
                baseDirectory: baseDir.path,
                onOpenFile: (_) {},
              ),
            ],
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      final controlImg = find.descendant(
        of: find.byKey(const ValueKey('control')),
        matching: find.byType(Image),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (controlImg.evaluate().isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await tester.pump();
      }
      expect(controlImg, findsOneWidget);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
    });
    await tester.pumpAndSettle();

    final untrusted = find.byKey(const ValueKey('untrusted'));
    expect(
      find.descendant(of: untrusted, matching: find.byType(Image)),
      findsNothing,
    );
    final previews = tester
        .widgetList<ChatImagePreview>(
          find.descendant(of: untrusted, matching: find.byType(ChatImagePreview)),
        )
        .toList();
    expect(previews, hasLength(2));
    for (final preview in previews) {
      expect(preview.onTap, isNull, reason: preview.label);
    }
  });

  testWidgets('SwarmPanel blocks symlink escape screenshots in thumbnail and dialog', (tester) async {
    final tmp = await tester.runAsync(
      () => Directory.systemTemp.createTemp('agy_swarm_symlink_'),
    );
    final swarmDir = Directory(p.join(tmp!.path, 'swarm'));
    final outsideDir = Directory(p.join(tmp.path, 'outside'));
    final pngBytes = base64Decode(_kTinyPngBase64);
    late File okImg;
    late File secretImg;
    late File escapedLink;
    late String resolvedOkPath;
    await tester.runAsync(() async {
      await swarmDir.create(recursive: true);
      await outsideDir.create(recursive: true);
      okImg = File(p.join(swarmDir.path, 'ok.png'));
      secretImg = File(p.join(outsideDir.path, 'secret.png'));
      await okImg.writeAsBytes(pngBytes);
      await secretImg.writeAsBytes(pngBytes);
      resolvedOkPath = await okImg.resolveSymbolicLinks();
      escapedLink = File(p.join(swarmDir.path, 'escape.png'));
      await Link(escapedLink.path).create(secretImg.path);
      final board = [
        jsonEncode({
          'from': 'worker',
          'body': 'Screenshot: ${escapedLink.path} | Escaped shot',
        }),
        jsonEncode({
          'from': 'worker',
          'body': 'Screenshot: ${okImg.path} | Valid shot',
        }),
      ].join('\n');
      await File(p.join(swarmDir.path, 'board.jsonl')).writeAsString(board);
    });
    addTearDown(() async {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      for (var attempt = 0; attempt < 10; attempt++) {
        if (!await tmp.exists()) return;
        try {
          await tmp.delete(recursive: true);
          return;
        } on FileSystemException {
          if (attempt == 9) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    });

    debugSwarmBrainRoot = p.dirname(tmp.path);
    addTearDown(() => debugSwarmBrainRoot = null);
    final controller = _SwarmTestController()
      ..activeCascadeId = p.basename(tmp.path);
    addTearDown(controller.dispose);

    await tester.runAsync(() async {
      await tester.pumpWidget(_wrap(SwarmPanel(controller: controller)));
      final timeline = find.text('Timeline (2)');
      final loadDeadline = DateTime.now().add(const Duration(seconds: 10));
      while (timeline.evaluate().isEmpty &&
          DateTime.now().isBefore(loadDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
      expect(timeline, findsOneWidget);
      await tester.tap(timeline);
      await tester.pump();

      final imgDeadline = DateTime.now().add(const Duration(seconds: 10));
      while ((find.byType(Image).evaluate().isEmpty ||
              find.text('Unable to load image: ${escapedLink.path}')
                  .evaluate()
                  .isEmpty) &&
          DateTime.now().isBefore(imgDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
      await tester.pump();
    });

    final renderedFiles = tester
        .widgetList<Image>(find.byType(Image))
        .map((img) => img.image)
        .map((prov) => prov is ResizeImage ? prov.imageProvider : prov)
        .whereType<FileImage>()
        .map((fi) => p.normalize(fi.file.path))
        .toList();
    expect(renderedFiles, [p.normalize(resolvedOkPath)]);
    expect(
      find.text('Unable to load image: ${escapedLink.path}'),
      findsOneWidget,
    );

    final swarmState = tester.state<State<SwarmPanel>>(find.byType(SwarmPanel));
    await tester.runAsync(() async {
      await tester.tap(find.bySemanticsLabel('Open screenshot: Escaped shot'));
      final closeDeadline = DateTime.now().add(const Duration(seconds: 5));
      while (SwarmPanel.debugIsOpeningScreenshot(swarmState) &&
          DateTime.now().isBefore(closeDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
      expect(SwarmPanel.debugIsOpeningScreenshot(swarmState), isFalse);
      await tester.pump();
    });
    expect(find.byType(Dialog), findsNothing);

    await tester.runAsync(() async {
      await tester.tap(find.bySemanticsLabel('Open screenshot: Valid shot'));
      final dialogDeadline = DateTime.now().add(const Duration(seconds: 10));
      while (find.byType(Dialog).evaluate().isEmpty &&
          DateTime.now().isBefore(dialogDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    expect(find.byType(Dialog), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });
}
