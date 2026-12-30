import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/ui/widgets/file_icon.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'VirtualizedReviewDiffList lays out 200-char line wider than viewport and scrolls horizontally without blank clipping',
    (tester) async {
      final longLine = '${'A' * 190}TAIL_TOKEN';
      expect(longLine.length, 200);

      final file = ReviewDiffFile(
        uri: 'file:///workspace/long_line.dart',
        filePath: '/workspace/long_line.dart',
        fileName: 'long_line.dart',
        displayDir: 'lib',
        diff: computeUnifiedDiff('short\n', '$longLine\n'),
        collapsed: false,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                height: 240,
                child: VirtualizedReviewDiffList(
                  files: [file],
                  fontSize: 12.5,
                  expandAllHunks: true,
                  onToggleFileCollapse: (_) {},
                  onOpenFile: (_) {},
                  onCopyPath: (_) {},
                  onAddLineComment: (_, _, _, _) {},
                ),
              ),
            ),
          ),
        ),
      );

      expect(tester.widget<AgyFileIcon>(find.byType(AgyFileIcon)).path, file.filePath);
      final richFinder = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains('TAIL_TOKEN'),
      );
      expect(richFinder, findsOneWidget);

      final paragraph = tester.renderObject<RenderParagraph>(richFinder);
      final clipFinder = find
          .ancestor(of: richFinder, matching: find.byType(ClipRect))
          .first;
      final clipRect = tester.getRect(clipFinder);

      expect(clipRect.width, lessThan(320));
      expect(paragraph.size.width, greaterThan(320));
      expect(paragraph.size.width, greaterThan(clipRect.width * 2));

      final tailBoxes = paragraph.getBoxesForSelection(
        const TextSelection(baseOffset: 190, extentOffset: 200),
      );
      expect(tailBoxes, isNotEmpty);

      final initialTailRect = MatrixUtils.transformRect(
        paragraph.getTransformTo(null),
        tailBoxes.first.toRect(),
      );
      expect(initialTailRect.left, greaterThan(clipRect.right));

      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      final target = tester.getCenter(clipFinder);
      await tester.sendEventToBinding(pointer.hover(target));
      final scrollDx = initialTailRect.right - clipRect.right + 16.0;
      await tester.sendEventToBinding(pointer.scroll(Offset(scrollDx, 0)));
      await tester.pump();

      final scrolledParagraph = tester.renderObject<RenderParagraph>(richFinder);
      final scrolledTailBoxes = scrolledParagraph.getBoxesForSelection(
        const TextSelection(baseOffset: 190, extentOffset: 200),
      );
      expect(scrolledTailBoxes, isNotEmpty);

      final scrolledTailRect = MatrixUtils.transformRect(
        scrolledParagraph.getTransformTo(null),
        scrolledTailBoxes.first.toRect(),
      );
      expect(scrolledTailRect.left, greaterThanOrEqualTo(clipRect.left));
      expect(scrolledTailRect.right, lessThanOrEqualTo(clipRect.right));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'UnifiedDiffViewer renders 200-char line inside vertical ListView without unbounded height or overflow errors',
    (tester) async {
      final longLine = '${'B' * 190}END_MARKER';
      expect(longLine.length, 200);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                height: 280,
                child: ListView(
                  children: [
                    UnifiedDiffViewer(
                      filePath: 'lib/long_embedded.dart',
                      original: 'short\n',
                      modified: '$longLine\n',
                      fontSize: 12.5,
                      embedded: true,
                    ),
                    SizedBox(
                      height: 160,
                      child: UnifiedDiffViewer(
                        filePath: 'lib/long_scrollable.dart',
                        original: 'short\n',
                        modified: '$longLine\n',
                        fontSize: 12.5,
                        embedded: false,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      expect(
        tester.widgetList<AgyFileIcon>(find.byType(AgyFileIcon)).map((i) => i.path),
        ['lib/long_embedded.dart', 'lib/long_scrollable.dart'],
      );
      final richFinder = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains('END_MARKER'),
      );
      expect(richFinder, findsNWidgets(2));

      for (final paragraph in tester.renderObjectList<RenderParagraph>(richFinder)) {
        expect(paragraph.size.width, greaterThan(320));
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Initiating inline comment when oldLine == newLine mounts single TextField in VirtualizedReviewDiffList and UnifiedDiffViewer',
    (tester) async {
      const original = 'keep\nold value\nafter\n';
      const modified = 'keep\nnew value\nafter\n';

      final submittedReviewComments = <(String uri, int line, String text)>[];
      final reviewFile = ReviewDiffFile(
        uri: 'file:///workspace/paired.dart',
        filePath: '/workspace/paired.dart',
        fileName: 'paired.dart',
        displayDir: 'lib',
        diff: computeUnifiedDiff(original, modified),
        collapsed: false,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 600,
              height: 300,
              child: VirtualizedReviewDiffList(
                files: [reviewFile],
                fontSize: 12.5,
                expandAllHunks: true,
                onToggleFileCollapse: (_) {},
                onOpenFile: (_) {},
                onCopyPath: (_) {},
                onAddLineComment: (uri, _, line, text) {
                  submittedReviewComments.add((uri, line, text));
                },
              ),
            ),
          ),
        ),
      );

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      final oldRowText = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains('old value'),
      );
      final newRowText = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains('new value'),
      );

      await mouse.moveTo(tester.getCenter(oldRowText));
      await tester.pump();

      final oldRow = find.ancestor(of: oldRowText, matching: find.byType(Row)).first;
      await tester.tap(
        find.descendant(of: oldRow, matching: find.byIcon(Symbols.add_rounded)),
      );
      await tester.pump();

      expect(find.byType(TextField), findsOneWidget);

      await mouse.moveTo(tester.getCenter(newRowText));
      await tester.pump();

      final newRow = find.ancestor(of: newRowText, matching: find.byType(Row)).first;
      await tester.tap(
        find.descendant(of: newRow, matching: find.byIcon(Symbols.add_rounded)),
      );
      await tester.pump();

      expect(find.byType(TextField), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'check new line');
      await tester.tap(find.text('Add'));
      await tester.pump();

      expect(submittedReviewComments, [
        ('file:///workspace/paired.dart', 2, 'check new line'),
      ]);
      expect(find.byType(TextField), findsNothing);

      final submittedUnifiedComments = <(int line, String text)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 600,
              height: 300,
              child: UnifiedDiffViewer(
                filePath: 'lib/paired.dart',
                original: original,
                modified: modified,
                fontSize: 12.5,
                onAddLineComment: (line, text) {
                  submittedUnifiedComments.add((line, text));
                },
              ),
            ),
          ),
        ),
      );

      final unifiedOldText = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains('old value'),
      );
      final unifiedNewText = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains('new value'),
      );

      await mouse.moveTo(tester.getCenter(unifiedOldText));
      await tester.pump();

      final unifiedOldRow =
          find.ancestor(of: unifiedOldText, matching: find.byType(Row)).first;
      await tester.tap(
        find.descendant(
          of: unifiedOldRow,
          matching: find.byIcon(Symbols.add_rounded),
        ),
      );
      await tester.pump();

      expect(find.byType(TextField), findsOneWidget);

      await mouse.moveTo(tester.getCenter(unifiedNewText));
      await tester.pump();

      final unifiedNewRow =
          find.ancestor(of: unifiedNewText, matching: find.byType(Row)).first;
      await tester.tap(
        find.descendant(
          of: unifiedNewRow,
          matching: find.byIcon(Symbols.add_rounded),
        ),
      );
      await tester.pump();

      expect(find.byType(TextField), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'unified comment');
      await tester.tap(find.text('Add'));
      await tester.pump();

      expect(submittedUnifiedComments, [(2, 'unified comment')]);
      expect(find.byType(TextField), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'File headers with empty displayDir keep trailing action buttons aligned to the right edge',
    (tester) async {
      final file = ReviewDiffFile(
        uri: 'file:///workspace/README.md',
        filePath: '/workspace/README.md',
        fileName: 'README.md',
        displayDir: '',
        diff: computeUnifiedDiff('a\n', 'b\n'),
        collapsed: false,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 600,
                height: 300,
                child: VirtualizedReviewDiffList(
                  files: [file],
                  fontSize: 12.5,
                  expandAllHunks: true,
                  onToggleFileCollapse: (_) {},
                  onOpenFile: (_) {},
                  onCopyPath: (_) {},
                  onAcceptFile: (_) {},
                  onRevertFile: (_) {},
                  onAddLineComment: (_, _, _, _) {},
                ),
              ),
            ),
          ),
        ),
      );

      final listRect = tester.getRect(find.byType(VirtualizedReviewDiffList));
      final nameRect = tester.getRect(find.text('README.md'));
      final acceptRect = tester.getRect(find.byTooltip('Accept file'));
      final openRect = tester.getRect(find.byTooltip('Open file'));

      expect(listRect.right - openRect.right, lessThanOrEqualTo(20));
      expect(acceptRect.left - nameRect.right, greaterThan(200));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 600,
                height: 300,
                child: UnifiedDiffViewer(
                  filePath: 'README.md',
                  displayDir: '',
                  original: 'a\n',
                  modified: 'b\n',
                  fontSize: 12.5,
                  onOpenFile: () {},
                  onCopyPath: () {},
                ),
              ),
            ),
          ),
        ),
      );

      final viewerRect = tester.getRect(find.byType(UnifiedDiffViewer));
      final unifiedNameRect = tester.getRect(find.text('README.md'));
      final copyRect = tester.getRect(find.byTooltip('Copy path'));
      final unifiedOpenRect = tester.getRect(find.byTooltip('Open file'));

      expect(viewerRect.right - unifiedOpenRect.right, lessThanOrEqualTo(20));
      expect(copyRect.left - unifiedNameRect.right, greaterThan(200));
      expect(tester.takeException(), isNull);

      final longNameFile = ReviewDiffFile(
        uri: 'file:///workspace/very_long_top_level_file.dart',
        filePath: '/workspace/very_long_top_level_file.dart',
        fileName: 'very_long_top_level_${'name_' * 12}file.dart',
        displayDir: '',
        diff: computeUnifiedDiff('a\n', 'b\n'),
        collapsed: false,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                height: 200,
                child: VirtualizedReviewDiffList(
                  files: [longNameFile],
                  fontSize: 12.5,
                  expandAllHunks: true,
                  onToggleFileCollapse: (_) {},
                  onOpenFile: (_) {},
                  onCopyPath: (_) {},
                  onAcceptFile: (_) {},
                  onRevertFile: (_) {},
                  onAddLineComment: (_, _, _, _) {},
                ),
              ),
            ),
          ),
        ),
      );

      final narrowOpenRect = tester.getRect(find.byTooltip('Open file'));
      expect(narrowOpenRect.right, lessThanOrEqualTo(320));
      expect(tester.takeException(), isNull);
    },
  );
}
