import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector/diff_store.dart';
import 'package:agy_client/ui/pages/inspector/previews.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/remote_image_gate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

// 1x1 transparent PNG.
const _kTinyPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

class _TestWorkspaceController extends HermeticTestController {
  _TestWorkspaceController() : super(backend: FakeNativeBackend());

  @override
  String activeCascadeId = 'conv-1';

  @override
  List<ChatStep> activeSteps = const [];

  @override
  List<FileDiffItem> activeDiffs = const [];

  final List<String> openedFiles = [];
  bool recordOpenedFilesOnly = false;

  @override
  Future<void> openFile(String fileUri, {bool recordHistory = true}) {
    openedFiles.add(fileUri);
    if (recordOpenedFilesOnly) return Future.value();
    return super.openFile(fileUri, recordHistory: recordHistory);
  }
}

Widget _wrapApp(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.light,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: SizedBox(width: 600, height: 600, child: child)),
);

ImageProvider<Object> _unwrapImageProvider(ImageProvider<Object> provider) {
  if (provider is ResizeImage) return provider.imageProvider;
  return provider;
}

void main() {
  testWidgets(
    'WS-16: relative image and link paths in md preview resolve from the file directory within the workspace',
    (tester) async {
      final tmp = await tester.runAsync(
        () => Directory.systemTemp.createTemp('agy_ws16_'),
      );
      final wsDir = Directory(p.join(tmp!.path, 'ws'));
      final docsDir = Directory(p.join(wsDir.path, 'docs'));
      final assetsDir = Directory(p.join(docsDir.path, 'assets'));
      final outsideDir = Directory(p.join(tmp.path, 'outside'));
      final pngBytes = base64Decode(_kTinyPngBase64);
      late File mdFile;
      late File relImg;
      late File outsideImg;
      late File siblingDoc;
      late File outsideDoc;

      await tester.runAsync(() async {
        await assetsDir.create(recursive: true);
        await outsideDir.create(recursive: true);
        mdFile = File(p.join(docsDir.path, 'guide.md'));
        relImg = File(p.join(assetsDir.path, 'pic.png'));
        outsideImg = File(p.join(outsideDir.path, 'secret.png'));
        siblingDoc = File(p.join(docsDir.path, 'a.md'));
        outsideDoc = File(p.join(outsideDir.path, 'secret.md'));
        await relImg.writeAsBytes(pngBytes);
        await outsideImg.writeAsBytes(pngBytes);
        await siblingDoc.writeAsString('# Sibling\n');
        await outsideDoc.writeAsString('# Secret\n');
        await mdFile.writeAsString('Guide');
        await Link(p.join(assetsDir.path, 'escape_link.png')).create(outsideImg.path);
        await Link(p.join(docsDir.path, 'escape_link.md')).create(outsideDoc.path);
      });

      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final ctrl = _TestWorkspaceController()..recordOpenedFilesOnly = true;
      addTearDown(ctrl.dispose);
      await tester.runAsync(() => ctrl.openWorkspace(wsDir.path));
      final previews = FilePreviews(() => ctrl);

      const markdown = '''
![pic](assets/pic.png)

![bad](../../outside/secret.png)

![sym](assets/escape_link.png)

![remote](https://tracker.example/pixel.png)

[Sibling](a.md)

[SiblingLine](a.md#L3)

[Escape](../../outside/secret.md)

[SymEscape](escape_link.md)
''';

      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (context) => previews.buildRichFilePreview(
              context,
              pathToFileUri(mdFile.path),
              markdown,
              13,
            ),
          ),
        ),
      );
      for (var i = 0; i < 400 && find.byType(Image).evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      // Relative image inside workspace resolves from docs/ and renders.
      final images = tester.widgetList<Image>(find.byType(Image)).toList();
      final fileImages = images
          .map((img) => _unwrapImageProvider(img.image))
          .whereType<FileImage>()
          .map((fi) => p.normalize(fi.file.path))
          .toList();
      expect(fileImages, [p.normalize(relImg.path)]);

      // Only the verified inside-workspace image shows an Inspect button;
      // blocked symlink and traversal images hide Inspect.
      expect(find.text('Inspect'), findsOneWidget);

      // UR-1 remote image gate remains intact.
      expect(find.byType(RemoteImageGate), findsOneWidget);
      expect(
        images.map((img) => _unwrapImageProvider(img.image)).whereType<CappedNetworkImage>(),
        isEmpty,
      );

      // Relative link opens resolved file URI inside workspace.
      await tester.tap(find.text('Sibling'));
      for (var i = 0; i < 400 && ctrl.openedFiles.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(ctrl.openedFiles, contains(pathToFileUri(siblingDoc.path)));

      // Line fragment is preserved on relative links.
      final countBeforeLine = ctrl.openedFiles.length;
      await tester.tap(find.text('SiblingLine'));
      for (var i = 0; i < 400 && ctrl.openedFiles.length == countBeforeLine; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(ctrl.openedFiles, contains('${pathToFileUri(siblingDoc.path)}#L3'));

      // Traversal link and symlink escaping workspace are both rejected.
      final countBeforeEscape = ctrl.openedFiles.length;
      await tester.tap(find.text('Escape'));
      await tester.tap(find.text('SymEscape'));
      await tester.runAsync(() async {
        expect(
          await launchSafeMarkdownLink(
            '../../outside/secret.md',
            onOpenFile: (_) {},
            baseDirectory: docsDir.path,
            workspaceRoot: wsDir.path,
          ),
          isFalse,
        );
        expect(
          await launchSafeMarkdownLink(
            'escape_link.md',
            onOpenFile: (_) {},
            baseDirectory: docsDir.path,
            workspaceRoot: wsDir.path,
          ),
          isFalse,
        );
      });
      await tester.pump();
      expect(ctrl.openedFiles.length, countBeforeEscape);

      // Inspect button on valid image opens the resolved file URI.
      await tester.tap(find.text('Inspect'));
      for (var i = 0; i < 400 && ctrl.openedFiles.length == countBeforeEscape; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(ctrl.openedFiles, contains(pathToFileUri(relImg.path)));
      expect(ctrl.openedFiles.length, countBeforeEscape + 1);
    },
  );

  testWidgets(
    'WS-17: notebook with unexpected output shapes renders and decodes images once',
    (tester) async {
      final ctrl = _TestWorkspaceController();
      addTearDown(ctrl.dispose);
      final previews = FilePreviews(() => ctrl);
      final hugeStdout = List.generate(300, (i) => 'stdout-line-$i').join('\n');
      final notebookJson = jsonEncode({
        'cells': [
          {
            'cell_type': 'code',
            'execution_count': 1,
            'source': ['print("bad shapes")'],
            'outputs': {'unexpected': true},
          },
          {
            'cell_type': 'code',
            'execution_count': 2,
            'source': ['raise ValueError("boom")'],
            'outputs': [
              {
                'output_type': 'error',
                'ename': 'ValueError',
                'evalue': 'boom',
                'traceback': 'single-string-traceback',
              },
              {
                'output_type': 'stream',
                'text': '$hugeStdout\nTAIL_MARKER',
              },
              {
                'output_type': 'display_data',
                'data': {'image/png': _kTinyPngBase64},
              },
            ],
          },
        ],
      });

      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);
      await tester.pumpWidget(
        _wrapApp(
          ValueListenableBuilder<int>(
            valueListenable: tick,
            builder: (context, _, _) => previews.buildRichFilePreview(
              context,
              'file:///workspace/demo.ipynb',
              notebookJson,
              13,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.textContaining('ValueError: boom'), findsOneWidget);
      expect(find.textContaining('single-string-traceback'), findsOneWidget);

      // Capture decoded MemoryImage provider on first build.
      final firstImg = tester.widget<Image>(find.byType(Image));
      final firstProvider = _unwrapImageProvider(firstImg.image);
      expect(firstProvider, isA<MemoryImage>());

      // Rebuild with identical rawJson: MemoryImage instance must be reused.
      tick.value = 1;
      await tester.pumpAndSettle();
      final secondImg = tester.widget<Image>(find.byType(Image));
      final secondProvider = _unwrapImageProvider(secondImg.image);
      expect(identical(firstProvider, secondProvider), isTrue);

      // Huge stdout is truncated initially with a 'Show more' button.
      expect(find.textContaining('TAIL_MARKER'), findsNothing);
      final showMore = find.widgetWithText(TextButton, 'Show more');
      expect(showMore, findsOneWidget);
      for (var i = 0; i < 20 && tester.getCenter(showMore).dy > 560; i++) {
        await tester.drag(find.byType(ListView), const Offset(0, -300));
        await tester.pumpAndSettle();
      }
      await tester.tap(showMore);
      await tester.pumpAndSettle();
      expect(find.textContaining('TAIL_MARKER'), findsOneWidget);
    },
  );

  testWidgets(
    'WS-23: review labels say agent edits and overview totals mark partial counts',
    (tester) async {
      final ctrl = _TestWorkspaceController();
      addTearDown(ctrl.dispose);
      final oversizedText = List.generate(
        60000,
        (i) => 'line_$i = $i',
      ).join('\n');
      ctrl.activeDiffs = [
        const FileDiffItem(
          uri: 'file:///workspace/code.dart',
          originalContent: 'a\nb\n',
          modifiedContent: 'a\nc\nd\n',
        ),
        const FileDiffItem(
          uri: 'file:///workspace/photo.png',
          originalContent: '1\n2\n3\n4\n5\n',
          modifiedContent: '1\n2\n9\n8\n7\n6\n',
        ),
        FileDiffItem(
          uri: 'file:///workspace/huge.txt',
          originalContent: oversizedText,
          modifiedContent: '$oversizedText\nextra\n',
        ),
      ];
      ctrl.activeSteps = const [
        ChatStep(
          index: 0,
          kind: ChatStepKind.userInput,
          rawType: 'USER_INPUT',
          status: 'DONE',
          text: 'Edit code file',
        ),
        ChatStep(
          index: 1,
          kind: ChatStepKind.codeAction,
          rawType: 'CODE_ACTION',
          status: 'DONE',
          fileUri: 'file:///workspace/code.dart',
        ),
      ];

      await tester.pumpWidget(
        _wrapApp(
          InspectorPanel(
            controller: ctrl,
            activeTab: InspectorTab.diffs,
            onTabChanged: (_) {},
            onClose: () {},
          ),
        ),
      );
      await tester.pump();

      // Label says 'Agent edits (3)', not 'Uncommitted'.
      expect(find.text('Uncommitted'), findsNothing);
      expect(find.text('Agent edits (3)'), findsOneWidget);

      // Selecting a turn explicitly notes that it filters only the file list.
      await tester.tap(find.text('Agent edits (3)'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Uncommitted'), findsNothing);
      expect(find.text('Agent edits (3)'), findsAtLeastNWidgets(1));
      await tester.tap(find.textContaining('Edit code file'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('filters only the file list', findRichText: true),
        findsOneWidget,
      );

      // Overview excludes image diff lines and marks partial totals with '≥'.
      await tester.pumpWidget(
        _wrapApp(
          InspectorPanel(
            controller: ctrl,
            activeTab: InspectorTab.overview,
            onTabChanged: (_) {},
            onClose: () {},
          ),
        ),
      );
      await tester.pump();

      // code.dart is +2 -1; photo.png must be excluded; huge.txt is oversized.
      expect(find.text('≥+2'), findsOneWidget);
      expect(find.text('≥-1'), findsOneWidget);
    },
  );

  testWidgets(
    'WS-24: replace acts on the match after the caret and keeps selection; case and whole-word toggles work',
    (tester) async {
      final tmp = await tester.runAsync(
        () => Directory.systemTemp.createTemp('agy_ws24_'),
      );
      late File codeFile;
      await tester.runAsync(() async {
        codeFile = File(p.join(tmp!.path, 'sample.dart'));
        await codeFile.writeAsString('id Identity ID id');
      });
      addTearDown(() async {
        if (await tmp!.exists()) await tmp.delete(recursive: true);
      });

      final ctrl = _TestWorkspaceController();
      addTearDown(ctrl.dispose);
      await tester.runAsync(() async {
        await ctrl.openWorkspace(tmp!.path);
        await ctrl.openFile(pathToFileUri(codeFile.path));
      });

      await tester.pumpWidget(
        _wrapApp(
          InspectorPanel(
            controller: ctrl,
            activeTab: InspectorTab.files,
            onTabChanged: (_) {},
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open Find in View mode and verify matches are highlighted.
      await tester.tap(find.byTooltip('Find & Replace in file'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Find in file…'),
        'id',
      );
      await tester.pumpAndSettle();
      expect(find.text('4 hits'), findsOneWidget);

      // View mode highlights matches with a non-null backgroundColor.
      final viewRich = tester
          .widgetList<Text>(find.descendant(
            of: find.byType(HighlightedCodeViewer),
            matching: find.byType(Text),
          ))
          .firstWhere((t) => (t.textSpan?.toPlainText() ?? '').contains('Identity'));
      bool hasBg(InlineSpan? span) {
        if (span == null) return false;
        if (span is TextSpan) {
          if (span.style?.backgroundColor != null) return true;
          return span.children?.any(hasBg) ?? false;
        }
        return false;
      }
      expect(hasBg(viewRich.textSpan), isTrue);

      // Toggle case-sensitive (Aa).
      await tester.tap(find.byTooltip('Match case'));
      await tester.pumpAndSettle();
      expect(find.text('2 hits'), findsOneWidget);

      // Turn off case-sensitive, turn on whole-word.
      await tester.tap(find.byTooltip('Match case'));
      await tester.tap(find.byTooltip('Match whole word'));
      await tester.pumpAndSettle();
      expect(find.text('3 hits'), findsOneWidget);

      // Turn both on -> only exact whole-word lowercase 'id' (2 hits).
      await tester.tap(find.byTooltip('Match case'));
      await tester.pumpAndSettle();
      expect(find.text('2 hits'), findsOneWidget);

      // Switch to Edit mode and place caret after the first 'id'.
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      final editorFinder = find.widgetWithText(TextField, 'id Identity ID id');
      final editorCtrl = tester.widget<TextField>(editorFinder).controller!;
      editorCtrl.selection = const TextSelection.collapsed(offset: 5);

      await tester.enterText(
        find.widgetWithText(TextField, 'Replace with…'),
        'KEY',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Replace'));
      await tester.pumpAndSettle();

      // Must replace the second 'id' (after caret), not the first 'id'.
      expect(editorCtrl.text, 'id Identity ID KEY');
      // Selection stays valid and moves to the remaining match ('id' at 0..2).
      expect(editorCtrl.selection, const TextSelection(baseOffset: 0, extentOffset: 2));
    },
  );

  testWidgets(
    'WS-25: long lines scroll horizontally and highlight applies after the file opens',
    (tester) async {
      final longLine = 'final x = "${'a' * 400}";';
      await tester.pumpWidget(
        _wrapApp(
          SizedBox(
            width: 300,
            height: 200,
            child: HighlightedCodeViewer(
              content: 'short\n$longLine\nend',
              filePath: '/workspace/long.dart',
              fontSize: 13,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final horizontalScrolls = tester
          .widgetList<Scrollable>(find.byType(Scrollable))
          .where((s) => s.axisDirection == AxisDirection.right)
          .toList();
      expect(horizontalScrolls, isNotEmpty);
      final hState = tester.state<ScrollableState>(
        find.byWidget(horizontalScrolls.first),
      );
      expect(hState.position.maxScrollExtent, greaterThan(0));

      // Highlight #L applies only on successful commit of openFile.
      final tmp = await tester.runAsync(
        () => Directory.systemTemp.createTemp('agy_ws25_'),
      );
      late File existing;
      await tester.runAsync(() async {
        existing = File(p.join(tmp!.path, 'ok.dart'));
        await existing.writeAsString('1\n2\n3\n4\n5\n');
      });
      addTearDown(() async {
        if (await tmp!.exists()) await tmp.delete(recursive: true);
      });

      final ctrl = _TestWorkspaceController();
      addTearDown(ctrl.dispose);
      await tester.runAsync(() => ctrl.openWorkspace(tmp!.path));
      await tester.runAsync(
        () => ctrl.openFile('${pathToFileUri(existing.path)}#L2'),
      );
      expect(ctrl.openedFileHighlightStart, 2);

      // Opening a failing file (FileSystemException) must NOT overwrite highlight before commit.
      final failPath = p.join(tmp!.path, 'fail.dart');
      await tester.runAsync(
        () => IOOverrides.runZoned(
          () => ctrl.openFile('${pathToFileUri(failPath)}#L9'),
          createFile: (path) {
            if (path == failPath) {
              throw FileSystemException('Permission denied', path);
            }
            return File(path);
          },
        ),
      );
      expect(ctrl.openedFileHighlightStart, 2);

      // addedLinesForUri hides markers when current content != modifiedContent.
      final diffItem = FileDiffItem(
        uri: pathToFileUri(existing.path),
        originalContent: 'a\nb\n',
        modifiedContent: 'a\nb\nc\n',
      );
      ctrl.activeDiffs = [diffItem];
      final store = ReviewDiffStore(
        readController: () => ctrl,
        isMounted: () => true,
        showsDiffs: () => true,
        showsOverview: () => false,
        readDiffComputer: () => null,
        onChanged: () {},
      );
      expect(
        store.addedLinesForUri(ctrl, diffItem.uri),
        contains(3),
      );
      // Opening ok.dart with modified/drifted content hides addedLineNumbers in Files tab.
      await tester.runAsync(() async {
        await existing.writeAsString('completely different\n');
        await ctrl.openFile(pathToFileUri(existing.path));
      });
      await tester.pumpWidget(
        _wrapApp(
          InspectorPanel(
            controller: ctrl,
            activeTab: InspectorTab.files,
            onTabChanged: (_) {},
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      final viewer = tester.widget<HighlightedCodeViewer>(
        find.byType(HighlightedCodeViewer),
      );
      expect(viewer.addedLineNumbers, isEmpty);
    },
  );

  testWidgets(
    'WS-17: notebook truncation preserves surrogate pairs and skips/handles empty or corrupt images',
    (tester) async {
      final ctrl = _TestWorkspaceController();
      addTearDown(ctrl.dispose);
      final previews = FilePreviews(() => ctrl);
      final surrogateBoundary = '${'a' * 3999}😀${'b' * 20}';
      final garbageBase64 = base64Encode(const [1, 2, 3, 4, 5, 6, 7, 8]);
      final notebookJson = jsonEncode({
        'cells': [
          {
            'cell_type': 'code',
            'execution_count': 1,
            'source': ['print("emoji and bad images")'],
            'outputs': [
              {'output_type': 'stream', 'text': surrogateBoundary},
              {
                'output_type': 'display_data',
                'data': {'image/png': '   '},
              },
              {
                'output_type': 'display_data',
                'data': {'image/png': garbageBase64},
              },
            ],
          },
        ],
      });

      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (context) => previews.buildRichFilePreview(
              context,
              'file:///workspace/edge.ipynb',
              notebookJson,
              13,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Empty base64 entry is dropped, leaving only the garbage-bytes Image.
      expect(find.byType(Image), findsOneWidget);

      // Truncated output ends cleanly before the emoji with no lone surrogate.
      final selectable = tester.widget<SelectableText>(
        find.byWidgetPredicate(
          (w) => w is SelectableText && (w.data?.startsWith('aaaa') ?? false),
        ),
      );
      final rendered = selectable.data!;
      expect(rendered.endsWith('…'), isTrue);
      final body = rendered.substring(0, rendered.length - 1);
      expect(body.length, 3999);
      for (var i = 0; i < body.length; i++) {
        final cu = body.codeUnitAt(i);
        expect(cu >= 0xD800 && cu <= 0xDFFF, isFalse);
      }

      // Corrupt image bytes hit errorBuilder cleanly without crashing.
      for (
        var i = 0;
        i < 40 && find.text('Unable to decode notebook image.').evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(find.text('Unable to decode notebook image.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'WS-23: overview invalidates stale totals on diff change until new stats complete and clears oversized flag on snapshot change',
    (tester) async {
      final ctrl = _TestWorkspaceController();
      addTearDown(ctrl.dispose);
      final pendingDiff = Completer<ComputedDiff>();
      ctrl.activeDiffs = const [
        FileDiffItem(
          uri: 'file:///workspace/a.dart',
          originalContent: 'a\nb\n',
          modifiedContent: 'a\nc\nd\n',
        ),
      ];

      await tester.pumpWidget(
        _wrapApp(
          InspectorPanel(
            controller: ctrl,
            activeTab: InspectorTab.overview,
            onTabChanged: (_) {},
            onClose: () {},
            debugComputeReviewDiff: (_, _) => pendingDiff.future,
          ),
        ),
      );
      await tester.pump();
      // Baseline stable totals: +2 -1 (exact, no ≥).
      expect(find.text('+2'), findsOneWidget);
      expect(find.text('-1'), findsOneWidget);

      // Update to a large (non-oversized) diff while async stats are pending.
      final largeText = 'x' * 5000;
      ctrl.activeDiffs = [
        FileDiffItem(
          uri: 'file:///workspace/a.dart',
          originalContent: largeText,
          modifiedContent: '$largeText\ny',
        ),
      ];
      ctrl.notifyListeners();
      await tester.pump();
      // Stale totals (+2 -1) must be invalidated; partial totals shown until ready.
      expect(find.text('+2'), findsNothing);
      expect(find.text('≥+0'), findsOneWidget);
      expect(find.text('≥-0'), findsOneWidget);
      pendingDiff.complete(
        const ComputedDiff(rawRows: [], addedCount: 1, removedCount: 0),
      );
      await tester.pumpAndSettle();
      expect(find.text('+1'), findsOneWidget);
      expect(find.text('-0'), findsOneWidget);
      expect(find.textContaining('≥'), findsNothing);

      // Oversized flag is cleared when the same URI shrinks below the limit.
      final huge = List.generate(60000, (i) => 'line_$i = $i').join('\n');
      final store = ReviewDiffStore(
        readController: () => ctrl,
        isMounted: () => true,
        showsDiffs: () => false,
        showsOverview: () => true,
        readDiffComputer: () => null,
        onChanged: () {},
      );
      expect(
        store.diffStatsOrScheduleAsync(
          FileDiffItem(
            uri: 'file:///workspace/b.txt',
            originalContent: huge,
            modifiedContent: '$huge\nextra',
          ),
        ),
        isNull,
      );
      expect(store.isStatsOversized('file:///workspace/b.txt'), isTrue);
      final smallCounts = store.diffStatsOrScheduleAsync(
        const FileDiffItem(
          uri: 'file:///workspace/b.txt',
          originalContent: 'a\n',
          modifiedContent: 'a\nb\n',
        ),
      );
      expect(smallCounts, (added: 1, removed: 0));
      expect(store.isStatsOversized('file:///workspace/b.txt'), isFalse);
    },
  );

  test(
    'WS-24: buildEditorSearchRegex supports Unicode word boundaries and trailing punctuation',
    () {
      const sample = 'мир мирный id idЯ foo(x) barfoo(y)';
      final ruMatches = buildEditorSearchRegex(
        'мир',
        wholeWord: true,
      ).allMatches(sample).toList();
      expect(ruMatches.map((m) => m.group(0)), ['мир']);

      final mixedMatches = buildEditorSearchRegex(
        'id',
        wholeWord: true,
      ).allMatches(sample).toList();
      expect(mixedMatches.map((m) => m.group(0)), ['id']);

      final callMatches = buildEditorSearchRegex(
        'foo(',
        wholeWord: true,
      ).allMatches(sample).toList();
      expect(callMatches.map((m) => m.group(0)), ['foo(']);
    },
  );

  testWidgets(
    'WS-25: viewer horizontal extent accounts for tabs and wide CJK/emoji lines',
    (tester) async {
      Future<double> measureExtent(String content) async {
        await tester.pumpWidget(
          _wrapApp(
            Center(
              child: SizedBox(
                width: 240,
                height: 160,
                child: HighlightedCodeViewer(
                  key: ValueKey(content),
                  content: content,
                  filePath: '/workspace/wide.txt',
                  fontSize: 13,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final hScroll = tester
            .widgetList<Scrollable>(find.byType(Scrollable))
            .firstWhere((s) => s.axisDirection == AxisDirection.right);
        return tester
            .state<ScrollableState>(find.byWidget(hScroll))
            .position
            .maxScrollExtent;
      }

      final asciiExtent = await measureExtent('a' * 40);
      final tabbedExtent = await measureExtent('${'\t' * 20}${'a' * 20}');
      final mixedWideExtent = await measureExtent('${'a' * 35}\n${'漢' * 30}');
      final cjkOnlyExtent = await measureExtent('漢' * 30);
      final emojiExtent = await measureExtent('😀' * 40);
      expect(asciiExtent, greaterThan(200));
      expect(tabbedExtent, greaterThan(asciiExtent));
      // Under Flutter's square Ahem test font, '漢'*30 (score 60) measures narrower
      // than 'a'*35 (score 35), confirming wide runes outscore ASCII for selection.
      expect(mixedWideExtent, cjkOnlyExtent);
      expect(emojiExtent, greaterThan(200));
    },
  );
}
