import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _app(String data) => MaterialApp(
  home: Scaffold(
    body: SingleChildScrollView(child: AgyMarkdownView(data: data)),
  ),
);

void main() {
  setUp(clearMarkdownBlockCache);
  tearDown(clearMarkdownBlockCache);

  testWidgets('markdown parser handles llm output', (tester) async {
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

    Future<void> pumpMd(String data) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(_app(data));
    }

    // 1. 4-backtick fence containing nested ```dart fence
    const nestedFence =
        '````md\n```dart\nvoid main() {}\n```\nafter\n````';
    await pumpMd(nestedFence);
    expect(find.text('md'), findsOneWidget);
    expect(find.text('`md'), findsNothing);
    expect(find.text('Copy'), findsOneWidget);
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, '```dart\nvoid main() {}\n```\nafter');

    // 2. Closing fence line with info string inside code does not close block
    const infoInsideFence =
        '```text\n```python\nprint(1)\nstill inside\n```';
    await pumpMd(infoInsideFence);
    expect(find.text('text'), findsOneWidget);
    expect(find.text('Copy'), findsOneWidget);
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, '```python\nprint(1)\nstill inside');

    // 3. Pipe inside inline code in table cell stays in one cell
    await pumpMd('| Expr | Note |\n| --- | --- |\n| `a | b` | or |');
    final pipeTable = tester.widget<Table>(find.byType(Table));
    expect(pipeTable.children[1].children, hasLength(2));
    expect(find.text('a | b', findRichText: true), findsOneWidget);

    // 4. Link with balanced parentheses keeps full target (Task 1.6 regression)
    const wikiUrl = 'https://en.wikipedia.org/wiki/Foo_(bar)';
    await pumpMd('[Wiki]($wikiUrl)');
    expect(tester.widget<Tooltip>(find.byType(Tooltip)).message, wikiUrl);

    // 5a. List item continuation stays inside the same list item
    await pumpMd('1. First\n   continued');
    expect(find.textContaining('continued', findRichText: true), findsOneWidget);
    expect(
      find.ancestor(
        of: find.textContaining('continued', findRichText: true),
        matching: find.byType(Row),
      ),
      findsOneWidget,
    );

    // 5b. Code block inside list copies without list indentation
    await pumpMd('1. First\n   ```dart\n   final x = 1;\n   ```');
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, 'final x = 1;');

    // 6a. Tilde fence ~~~
    await pumpMd('~~~bash\necho hi\n~~~');
    expect(find.text('bash'), findsOneWidget);
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, 'echo hi');

    // 6b. Escaped pipe \| in table and prose
    await pumpMd(
      '| Col A | Col B |\n| --- | --- |\n| x \\| y | z |\n\nfoo \\| bar',
    );
    final escapedTable = tester.widget<Table>(find.byType(Table));
    expect(escapedTable.children[1].children, hasLength(2));
    expect(find.text('x | y', findRichText: true), findsOneWidget);
    expect(find.text('foo | bar', findRichText: true), findsOneWidget);

    // 6c. Headings ##### and ######
    await pumpMd('##### Level five\n\n###### Level six');
    expect(find.text('Level five', findRichText: true), findsOneWidget);
    expect(find.text('Level six', findRichText: true), findsOneWidget);

    // 6d. Empty blockquote line >
    await pumpMd('> first line\n>\n> second line');
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.decoration is BoxDecoration &&
            (w.decoration! as BoxDecoration).border is Border,
      ),
      findsOneWidget,
    );
    expect(find.text('>', findRichText: true), findsNothing);

    // 6e. Ordered list with ) delimiter
    await pumpMd('1) Alpha\n2) Beta');
    expect(find.text('1)'), findsOneWidget);
    expect(find.text('2)'), findsOneWidget);

    // 6f. Unordered list with + marker
    await pumpMd('+ Plus item');
    expect(find.text('•'), findsOneWidget);
    expect(find.text('Plus item', findRichText: true), findsOneWidget);

    // 6g. Task list items - [ ] and - [x]
    await pumpMd('- [ ] Todo item\n- [x] Done item');
    expect(find.byIcon(Symbols.check_box_outline_blank_rounded), findsOneWidget);
    expect(find.byIcon(Symbols.check_box_rounded), findsOneWidget);
    expect(find.text('Todo item', findRichText: true), findsOneWidget);
    expect(find.text('Done item', findRichText: true), findsOneWidget);

    // 6h. Inline markdown link containing nested balanced brackets like [E]
    const bracketedLink =
        '[13. Poppy - new way out [E].flac](file:///D:/Media/Music/Navidrome%20Void/13.%20Poppy%20-%20new%20way%20out%20%5BE%5D.flac)';
    await pumpMd('Track: $bracketedLink, done.');
    expect(
      find.text('13. Poppy - new way out [E].flac', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('file:///D:/Media', findRichText: true), findsNothing);

    // 6i. 6-column table with file:// links and code headers keeps unbreakable
    // tokens intact instead of crushing column 0 or splitting avg_score.
    await pumpMd(
      '| Трек | Вокал (`UVR-MDX-NET-Voc_FT`, DirectML) | Пословный align (`WAV2VEC2`, CPU) | Слов | `avg_score` | Низкая уверенность (<0.25) |\n'
      '| :--- | :---: | :---: | :---: | :---: | :---: |\n'
      '| [in_the_end.elrc](file:///D:/Media/Music/Linkin%20Park/in_the_end.elrc) | **17 с** | **11.4 с** | 380 | `0.590` | 89 / 380 |\n'
      '| [victimized_remix.elrc](file:///D:/Media/Music/Linkin%20Park/victimized_remix.elrc) | **13 с** | **9.1 с** | 258 | `0.197` | 185 / 258 (**72%**) |\n',
    );
    expect(find.byType(Table), findsOneWidget);
    final fileCell = find.text('victimized_remix.elrc', findRichText: true);
    expect(fileCell, findsOneWidget);
    expect(tester.getSize(fileCell).height, lessThan(36));
    final avgHeader = find.text('avg_score', findRichText: true);
    expect(avgHeader, findsOneWidget);
    expect(tester.getSize(avgHeader).height, lessThan(36));

    // 6j. ```markdown block defaults to rendered Preview and toggles to Raw
    const mdFence = '```markdown\n## Title\n- item with `code`\n```';
    await pumpMd(mdFence);
    expect(find.text('Preview'), findsOneWidget);
    expect(find.text('Raw'), findsOneWidget);
    expect(find.text('Title', findRichText: true), findsOneWidget);
    expect(find.text('## Title', findRichText: true), findsNothing);

    await tester.tap(find.text('Raw'));
    await tester.pump();
    expect(find.textContaining('## Title', findRichText: true), findsOneWidget);

    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, '## Title\n- item with `code`');

    // 6k. HTML <sub> and <sup> render cleanly with inner inline code while
    // literal tags inside backticks stay untouched.
    await pumpMd(
      '<sub>Не проверялось: с `ref_ui/` и `git log`.</sub>\n\n'
      'Formula H<sub>2</sub>O and x<sup>2</sup>, literal `<sub>tag</sub>`.',
    );
    expect(find.textContaining('<sub>Не', findRichText: true), findsNothing);
    expect(find.textContaining('</sub>', findRichText: true), findsOneWidget);
    expect(find.textContaining('Не проверялось:', findRichText: true), findsOneWidget);
    expect(find.textContaining('ref_ui/', findRichText: true), findsOneWidget);
    expect(find.textContaining('git log', findRichText: true), findsOneWidget);
    expect(find.textContaining('<sub>tag</sub>', findRichText: true), findsOneWidget);
    expect(find.textContaining('<sup>', findRichText: true), findsNothing);

    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
