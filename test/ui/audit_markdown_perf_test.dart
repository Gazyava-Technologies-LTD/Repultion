import 'package:agy_client/core/services/desktop.dart'
    show debugExternalUriLauncher;
import 'package:agy_client/core/models.dart' show SidecarStatusItem;
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/plugin_chat_widgets.dart';
import 'package:agy_client/ui/widgets/rich_renderers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_controller.dart';

class _SidecarController extends HermeticTestController {
  _SidecarController(String id)
    : sidecarItems = [SidecarStatusItem(sidecarId: id)];

  @override
  List<SidecarStatusItem> sidecarItems;
}

void main() {
  setUp(clearMarkdownBlockCache);
  tearDown(clearMarkdownBlockCache);

  test('unclosed brackets parse within budget', () {
    final sw = Stopwatch()..start();
    parseInlineForTest('[' * 20000);
    parseInlineForTest(List.filled(4000, '[a](b').join());
    expect(sw.elapsedMilliseconds, lessThan(200));
  });

  test('mermaid line of 20k letters lays out within budget', () {
    final sw = Stopwatch()..start();
    parseMermaidForTest('graph TD\n${'A' * 20000}');
    expect(sw.elapsedMilliseconds, lessThan(200));
  });

  test('links stay on one line and cap each part at 2048 characters', () {
    final atLimit = '[${'a' * 2048}](${'b' * 2048})';
    expect(parseInlineForTest(atLimit).single, isA<WidgetSpan>());
    for (final source in [
      '[${'a' * 2049}](b)',
      '[a](${'b' * 2049})',
      '[a\nb](c)',
      '[a](b c)',
      '[a](b(c)',
    ]) {
      final span = parseInlineForTest(source).single;
      expect(span, isA<TextSpan>());
      expect(span.toPlainText(), source);
    }
  });

  testWidgets('balanced parentheses stay in the rendered link target', (
    tester,
  ) async {
    const target = 'https://en.wikipedia.org/wiki/Foo_(bar_(baz))';
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: AgyMarkdownView(data: '**[Article]($target)**.')),
      ),
    );
    expect(tester.widget<Tooltip>(find.byType(Tooltip)).message, target);
    expect(find.text('Article'), findsOneWidget);
  });

  testWidgets('cached spans use each view theme, controller and callback', (
    tester,
  ) async {
    final first = _SidecarController('dash');
    final second = _SidecarController('dash/settings');
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    final calls = <(String, String, String)>[];
    const firstKey = Key('first');
    const secondKey = Key('second');
    const data = '`sample` [Board](sidecar://dash/settings/team)';
    final dark = ThemeData(brightness: Brightness.dark);

    Widget app({bool updated = false}) => MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            AgyMarkdownView(
              key: firstKey,
              data: data,
              controller: first,
              onOpenSidecar: (id, path) =>
                  calls.add((updated ? 'updated' : 'first', id, path)),
            ),
            Theme(
              data: updated ? dark : ThemeData.light(),
              child: AgyMarkdownView(
                key: secondKey,
                data: data,
                controller: second,
                codeFontSize: updated ? 15 : 12.5,
                onOpenSidecar: (id, path) => calls.add(('second', id, path)),
              ),
            ),
          ],
        ),
      ),
    );

    List<InlineSpan> spans(Key key) {
      final paragraph = find.descendant(
        of: find.byKey(key),
        matching: find.byWidgetPredicate(
          (widget) => widget is Text && widget.textSpan != null,
        ),
      );
      return (tester.widget<Text>(paragraph).textSpan! as TextSpan).children!;
    }

    Finder pill(Key key) => find.descendant(
      of: find.byKey(key),
      matching: find.byType(InlineSidecarPill),
    );

    await tester.pumpWidget(app());
    final cached = spans(firstKey);
    expect(spans(secondKey), same(cached));
    expect(
      tester.widget<InlineSidecarPill>(pill(firstKey)).controller,
      same(first),
    );
    expect(
      tester.widget<InlineSidecarPill>(pill(secondKey)).controller,
      same(second),
    );
    await tester.tap(pill(firstKey));
    await tester.tap(pill(secondKey));

    first.sidecarItems = const [SidecarStatusItem(sidecarId: 'dash/settings')];
    await tester.pumpWidget(app(updated: true));
    expect(spans(firstKey), same(cached));
    final code = spans(secondKey).first as TextSpan;
    expect(code.style!.color, dark.colorScheme.primary);
    expect(code.style!.fontSize, 14.5);
    await tester.tap(pill(firstKey));
    expect(calls, [
      ('first', 'dash', '/settings/team'),
      ('second', 'dash/settings', '/team'),
      ('updated', 'dash/settings', '/team'),
    ]);

    expect(markdownBlockCacheEntryCount, 1);
    expect(markdownBlockCacheBytes, greaterThan(0));
    clearMarkdownBlockCache();
    expect(markdownBlockCacheEntryCount, 0);
    expect(markdownBlockCacheBytes, 0);
    await tester.pumpWidget(app(updated: true));
    expect(spans(firstKey), isNot(same(cached)));
  });

  test('Mermaid skips long lines and keeps valid edges on other lines', () {
    final atLimit = 'A --> ${'B' * (4096 - 6)}';
    final graph = parseMermaidForTest(
      'graph TD\n${atLimit}B\n$atLimit\nB --> C',
    );
    expect(graph.edges.map((edge) => edge.from), ['A', 'B']);
    expect(graph.edges.first.to.length, 4096 - 6);
  });

  test('Mermaid keeps edges after a standalone node on the same line', () {
    final graph = parseMermaidForTest(
      'flowchart TD\nA; B --> C\nD[One; Two] -->|x;y| E; F --> G',
    );
    expect(graph.edges.map((edge) => (edge.from, edge.to, edge.label)), [
      ('B', 'C', ''),
      ('D', 'E', 'x;y'),
      ('F', 'G', ''),
    ]);
    expect(graph.nodes.singleWhere((node) => node.id == 'D').label, 'One; Two');
  });

  testWidgets(
    'formatted links launch the full target with delimiter characters',
    (tester) async {
      const target = 'https://example.test/dir_(x*y**z~~q)';
      final opened = <String>[];
      debugExternalUriLauncher = (uri) async {
        opened.add(uri.toString());
        return true;
      };
      addTearDown(() => debugExternalUriLauncher = null);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: AgyMarkdownView(
              data:
                  '[Plain]($target) *[Italic]($target)* '
                  '**[Bold]($target)** ~~[Strike]($target)~~',
            ),
          ),
        ),
      );
      for (final label in ['Plain', 'Italic', 'Bold', 'Strike']) {
        final link = find.widgetWithText(InkWell, label);
        expect(link, findsOneWidget);
        await tester.tap(link);
      }
      expect(
        tester.widget<Text>(find.text('Italic')).style!.fontStyle,
        FontStyle.italic,
      );
      expect(opened, List.filled(4, target));
    },
  );
}
