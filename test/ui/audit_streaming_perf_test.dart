import 'dart:convert';
import 'dart:typed_data';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _mib = 1024 * 1024;

String _makeLargePayload(int byteCount, int marker) {
  final bytes = Uint8List(byteCount)..[1] = marker;
  return base64Encode(bytes);
}

// Valid 1x1 PNG padded with a trailing comment-like chunk is unnecessary for
// decode cache tests; Image.memory checks the decoded Uint8List identity.
String _buildRich30KbMarkdown() {
  final buf = StringBuffer();
  var section = 0;
  while (buf.length < 30 * 1024) {
    section++;
    buf
      ..writeln('## Section $section')
      ..writeln()
      ..writeln('##### Subheading five ($section)')
      ..writeln('###### Subheading six ($section)')
      ..writeln()
      ..writeln(
        'Paragraph $section with **bold**, *italic*, `code`, '
        'escaped \\| pipe, and [Link $section](https://example.test/s/$section).',
      )
      ..writeln()
      ..writeln('- Bullet A$section')
      ..writeln('  continuation A$section')
      ..writeln('+ Bullet B$section')
      ..writeln('1) Ordered $section')
      ..writeln('2. Nested host $section')
      ..writeln('   ```dart')
      ..writeln('   final nested$section = $section;')
      ..writeln('   ```')
      ..writeln('- [ ] Todo $section')
      ..writeln('- [x] Done $section')
      ..writeln()
      ..writeln('````md')
      ..writeln('```dart')
      ..writeln('void nestedFence$section() {}')
      ..writeln('```')
      ..writeln('````')
      ..writeln()
      ..writeln('~~~text')
      ..writeln('```python')
      ..writeln('still inside $section')
      ..writeln('~~~')
      ..writeln()
      ..writeln('| Expr | Note |')
      ..writeln('| --- | --- |')
      ..writeln('| `a | b` | x \\| y |')
      ..writeln()
      ..writeln('> Quote line 1 ($section)')
      ..writeln('>')
      ..writeln('> Quote line 2 ($section)')
      ..writeln()
      ..writeln(r'$$')
      ..writeln('x_$section = \\frac{1}{2}')
      ..writeln(r'$$')
      ..writeln()
      ..writeln('---')
      ..writeln();
  }
  return buf.toString();
}

void _expectBlocksEqual(List<dynamic> actual, List<dynamic> expected) {
  expect(actual.length, expected.length);
  for (var i = 0; i < expected.length; i++) {
    final a = actual[i];
    final e = expected[i];
    expect(a.kind, e.kind, reason: 'block $i kind');
    expect(a.text, e.text, reason: 'block $i text');
    expect(a.language, e.language, reason: 'block $i language');
    expect(a.level, e.level, reason: 'block $i level');
    expect(a.prefix, e.prefix, reason: 'block $i prefix');
    expect(a.indentLevel, e.indentLevel, reason: 'block $i indentLevel');
    expect(a.tableRows, equals(e.tableRows), reason: 'block $i tableRows');
    expect(a.taskChecked, e.taskChecked, reason: 'block $i taskChecked');
  }
}

void main() {
  setUp(() {
    clearBase64DecodeCache();
    resetBase64DebugCounters();
    clearMarkdownBlockCache();
    resetMarkdownParseDebugCounters();
  });

  tearDown(() {
    clearBase64DecodeCache();
    resetBase64DebugCounters();
    clearMarkdownBlockCache();
    resetMarkdownParseDebugCounters();
  });

  testWidgets('messages over 32 KB are cached', (tester) async {
    final doc = 'Paragraph line with text.\n\n' * 1500; // ~40 KB
    expect(doc.length, greaterThan(32768));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: AgyMarkdownView(data: doc)),
        ),
      ),
    );
    expect(markdownBlockCacheEntryCount, 1);
    expect(markdownBlockCacheBytes, greaterThan(0));
    expect(markdownFullParseCount, 1);

    // Second build with identical >32 KB message must hit cache without re-parsing.
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            key: const ValueKey('second'),
            child: AgyMarkdownView(data: doc),
          ),
        ),
      ),
    );
    expect(markdownBlockCacheEntryCount, 1);
    expect(markdownFullParseCount, 1);
  });

  testWidgets('streaming parse reuses completed blocks', (tester) async {
    final doc = _buildRich30KbMarkdown();
    expect(doc.length, greaterThanOrEqualTo(30 * 1024));

    final expectedBlocks = parseBlocksForTest(doc, streaming: false);
    final completedCount = expectedBlocks.length;
    clearMarkdownBlockCache();
    resetMarkdownParseDebugCounters();

    var ticks = 0;
    for (var end = 20; end < doc.length; end += 20) {
      ticks++;
      parseBlocksForTest(doc.substring(0, end), streaming: true);
    }
    ticks++;
    final streamedBlocks = parseBlocksForTest(doc, streaming: true);

    _expectBlocksEqual(streamedBlocks, expectedBlocks);
    expect(markdownFullParseCount, 1);
    expect(markdownCompletedBlocksReusedCount, greaterThan(completedCount));
    // Naive O(N^2) parsing would create ~completedCount * ticks / 2 blocks.
    final naiveUpperEstimate = (completedCount * ticks) ~/ 4;
    expect(markdownBlocksParsedCount, lessThan(naiveUpperEstimate));
    expect(
      markdownBlocksParsedCount,
      lessThanOrEqualTo(completedCount * 2 + ticks * 3),
    );

    // Finishing the stream promotes blocks to the regular cache without a full re-parse.
    final parsesBeforeFinish = markdownFullParseCount;
    final finishedBlocks = parseBlocksForTest(doc, streaming: false);
    _expectBlocksEqual(finishedBlocks, expectedBlocks);
    expect(markdownFullParseCount, parsesBeforeFinish);
    expect(markdownStreamingCacheEntryCount, 0);
    expect(markdownBlockCacheEntryCount, 1);
  });

  test('incremental streaming matches full parse across CRLF splits', () {
    final crlfDoc =
        '# Title\r\n\r\n'
        'Para 1\r\nline 2\r\n\r\n'
        '- Item 1\r\n  cont 1\r\n'
        '- Item 2\r\n\r\n'
        '  ```dart\r\n  final a = 1;\r\n  ```\r\n\r\n'
        '| A | B |\r\n| --- | --- |\r\n| 1 | 2 |\r\n\r\n'
        '> Q1\r\n>\r\n> Q2\r\n\r\n'
        'Final line';
    final expected = parseBlocksForTest(crlfDoc, streaming: false);
    clearMarkdownBlockCache();

    // Stream 1 char at a time so every \r\n is split between \r and \n.
    for (var end = 1; end < crlfDoc.length; end++) {
      parseBlocksForTest(crlfDoc.substring(0, end), streaming: true);
    }
    _expectBlocksEqual(parseBlocksForTest(crlfDoc, streaming: true), expected);
  });

  test('incremental streaming handles closing fence info string, middle edits, branches, and trailing CR', () {
    // 1. Closing fence line with an info string does not prematurely close block.
    const fenceWithInfo =
        '```text\n```python\nprint(1)\nstill inside\n```\n\nAfter';
    final expectedFence = parseBlocksForTest(fenceWithInfo, streaming: false);
    clearMarkdownBlockCache();
    resetMarkdownParseDebugCounters();
    for (var end = 1; end < fenceWithInfo.length; end++) {
      parseBlocksForTest(fenceWithInfo.substring(0, end), streaming: true);
    }
    final streamedFence = parseBlocksForTest(fenceWithInfo, streaming: true);
    _expectBlocksEqual(streamedFence, expectedFence);
    expect(streamedFence.first.kind, 'code');
    expect(streamedFence.first.language, 'text');
    expect(streamedFence.first.text, '```python\nprint(1)\nstill inside');

    // 2. Editing or rolling back a line in the middle triggers a full re-parse.
    clearMarkdownBlockCache();
    resetMarkdownParseDebugCounters();
    const initialDoc = '# Head\n\nMiddle line\n\nTail line';
    const editedDoc = '# Head\n\nEdited middle\n\nTail line';
    final editedExpected = parseBlocksForTest(editedDoc, streaming: false);
    clearMarkdownBlockCache();
    resetMarkdownParseDebugCounters();
    parseBlocksForTest(initialDoc, streaming: true);
    final parsesBeforeEdit = markdownFullParseCount;
    final editedStreamed = parseBlocksForTest(editedDoc, streaming: true);
    _expectBlocksEqual(editedStreamed, editedExpected);
    expect(markdownFullParseCount, parsesBeforeEdit + 1);

    // 3. Two simultaneous streams sharing a committed prefix do not mutate each other.
    clearMarkdownBlockCache();
    resetMarkdownParseDebugCounters();
    const streamA1 = '# Shared\n\nAlpha';
    const streamB1 = '# Shared\n\nBeta';
    const streamA2 = '# Shared\n\nAlpha more';
    const streamB2 = '# Shared\n\nBeta more';
    parseBlocksForTest(streamA1, streaming: true);
    parseBlocksForTest(streamB1, streaming: true);
    expect(markdownStreamingCacheEntryCount, 2);
    expect(markdownFullParseCount, 1);
    final parsedA2 = parseBlocksForTest(streamA2, streaming: true);
    final parsedB2 = parseBlocksForTest(streamB2, streaming: true);
    expect(markdownFullParseCount, 1);
    _expectBlocksEqual(parsedA2, parseBlocksForTest(streamA2, streaming: false));
    _expectBlocksEqual(parsedB2, parseBlocksForTest(streamB2, streaming: false));

    // 4. Trailing lone \r matches between streaming and non-streaming.
    for (final sample in const [
      'Hello\r',
      '# Title\r\n\r\nBody\r',
      '```text\ncode\r',
    ]) {
      clearMarkdownBlockCache();
      final full = parseBlocksForTest(sample, streaming: false);
      clearMarkdownBlockCache();
      final inc = parseBlocksForTest(sample, streaming: true);
      _expectBlocksEqual(inc, full);
    }
  });

  testWidgets('incremental streaming preserves Foo_(bar) links and task Semantics', (
    tester,
  ) async {
    const wikiUrl = 'https://en.wikipedia.org/wiki/Foo_(bar)';
    const wikiDoc = '# Intro\n\nSee [Wiki]($wikiUrl) for details.';
    for (var end = 5; end <= wikiDoc.length; end += 5) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AgyMarkdownView(
              data: wikiDoc.substring(0, end),
              isStreaming: true,
            ),
          ),
        ),
      );
    }
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: AgyMarkdownView(data: wikiDoc, isStreaming: true)),
      ),
    );
    expect(tester.widget<Tooltip>(find.byType(Tooltip)).message, wikiUrl);

    final handle = tester.ensureSemantics();
    try {
      const taskDoc = '- [ ] Todo item\n- [x] Done item\n';
      final lines = taskDoc.split('\n');
      final buf = StringBuffer();
      for (final line in lines) {
        buf.writeln(line);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AgyMarkdownView(data: buf.toString(), isStreaming: true),
            ),
          ),
        );
      }
      expect(
        find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.checked == false,
        ),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.checked == true,
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    } finally {
      handle.dispose();
    }
  });

  testWidgets(
    'markdown links use stable (target, label, occurrence) keys on WidgetSpan child',
    (tester) async {
      const linkTarget = 'https://example.test/docs';
      const linkLabel = 'Docs';
      const dupData = '[Docs]($linkTarget) and **[Docs]($linkTarget)**';

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: AgyMarkdownView(data: dupData, isStreaming: true)),
        ),
      );
      expect(
        find.byKey(
          const ValueKey<(String, String, int)>((linkTarget, linkLabel, 0)),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey<(String, String, int)>((linkTarget, linkLabel, 1)),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      // Verify WidgetSpan.child itself carries the key (not an inner widget).
      final richText = tester.widget<RichText>(find.byType(RichText).first);
      final spanKeys = <Key?>[];
      richText.text.visitChildren((span) {
        if (span is WidgetSpan) spanKeys.add(span.child.key);
        return true;
      });
      expect(spanKeys, const [
        ValueKey<(String, String, int)>((linkTarget, linkLabel, 0)),
        ValueKey<(String, String, int)>((linkTarget, linkLabel, 1)),
      ]);

      // Append, prepend, and reorder links while streaming.
      const urlA = 'https://example.test/a';
      const urlB = 'https://example.test/b';
      const keyA = ValueKey<(String, String, int)>((urlA, 'Alpha', 0));
      const keyB = ValueKey<(String, String, int)>((urlB, 'Beta', 0));

      Widget view(String md, {required bool streaming}) => MaterialApp(
        home: Scaffold(
          body: AgyMarkdownView(data: md, isStreaming: streaming),
        ),
      );

      await tester.pumpWidget(view('[Beta]($urlB)', streaming: true));
      final betaElement = tester.element(find.byKey(keyB));

      // Appending preserves the element at slot 0.
      await tester.pumpWidget(
        view('[Beta]($urlB) [Alpha]($urlA)', streaming: true),
      );
      expect(tester.element(find.byKey(keyB)), same(betaElement));
      expect(find.byKey(keyA), findsOneWidget);

      // Prepending replaces slot 0 cleanly instead of reusing Beta's element for Alpha.
      await tester.pumpWidget(
        view('[Alpha]($urlA) [Beta]($urlB)', streaming: true),
      );
      expect(tester.element(find.byKey(keyA)), isNot(same(betaElement)));
      expect(
        tester
            .widget<Tooltip>(
              find.descendant(of: find.byKey(keyA), matching: find.byType(Tooltip)),
            )
            .message,
        urlA,
      );
      expect(
        tester
            .widget<Tooltip>(
              find.descendant(of: find.byKey(keyB), matching: find.byType(Tooltip)),
            )
            .message,
        urlB,
      );
      expect(tester.takeException(), isNull);

      // Transition isStreaming: true -> false reuses committed blocks/elements without full re-parse.
      clearMarkdownBlockCache();
      resetMarkdownParseDebugCounters();
      const transitionDoc = '# Top\n\nCommitted [Beta]($urlB)\n\nTail [Alpha]($urlA)';
      await tester.pumpWidget(view(transitionDoc, streaming: true));
      expect(markdownStreamingCacheEntryCount, 1);
      expect(markdownBlockCacheEntryCount, 0);
      final parsesBeforeFinish = markdownFullParseCount;
      final committedBetaBefore = tester.element(find.byKey(keyB));

      await tester.pumpWidget(view(transitionDoc, streaming: false));
      expect(markdownStreamingCacheEntryCount, 0);
      expect(markdownBlockCacheEntryCount, 1);
      expect(markdownFullParseCount, parsesBeforeFinish);
      expect(markdownBlockCacheBytes, lessThanOrEqualTo(2 * _mib));
      expect(tester.element(find.byKey(keyB)), same(committedBetaBefore));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'streaming cache bounds total bytes and skips caching unstable tail inline spans',
    (tester) async {
      // Growing single paragraph (unstable tail only) must not populate inlineSpans.
      final buf = StringBuffer();
      for (var i = 0; i < 60; i++) {
        buf.write('token$i ');
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AgyMarkdownView(data: buf.toString(), isStreaming: true),
            ),
          ),
        );
      }
      expect(markdownStreamingInlineSpanCount, 0);
      expect(markdownStreamingCacheBytes, lessThanOrEqualTo(4 * _mib));

      // Many large streaming documents stay within the 4 MiB total cap.
      clearMarkdownBlockCache();
      for (var i = 0; i < 10; i++) {
        final largeDoc = 'Section $i\n\n${'word ' * 100000}\n\nTail $i';
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: AgyMarkdownView(data: largeDoc, isStreaming: true),
              ),
            ),
          ),
        );
        expect(markdownStreamingCacheBytes, lessThanOrEqualTo(4 * _mib));
        expect(markdownStreamingCacheEntryCount, lessThanOrEqualTo(8));
      }

      clearMarkdownBlockCache();
      expect(markdownStreamingCacheEntryCount, 0);
      expect(markdownStreamingCacheBytes, 0);
    },
  );

  test(
    'base64 image key is computed once per string identity and large images are cached',
    () {
      // 1. Small payload: FNV key computed once per string identity, max 2 aliases per key.
      final small1 = _makeLargePayload(64 * 1024, 3);
      final small2 = _makeLargePayload(64 * 1024, 3);
      final small3 = _makeLargePayload(64 * 1024, 3);
      final s1 = decodeBase64Cached(small1);
      for (var i = 0; i < 9; i++) {
        expect(decodeBase64Cached(small1), same(s1));
      }
      expect(base64KeyComputeCount, 1);
      expect(base64DecodeCount, 1);
      expect(decodeBase64Cached(small2), same(s1));
      expect(decodeBase64Cached(small3), same(s1));
      expect(base64KeyComputeCount, 3);
      // small2 and small3 remain cached; small1 was evicted by alias cap (2).
      expect(decodeBase64Cached(small2), same(s1));
      expect(decodeBase64Cached(small3), same(s1));
      expect(base64KeyComputeCount, 3);
      expect(decodeBase64Cached(small1), same(s1));
      expect(base64KeyComputeCount, 4);

      // Small cache string retention stays capped at 8 MiB across 3 MiB payloads.
      clearBase64DecodeCache();
      for (var i = 0; i < 4; i++) {
        final copyA = _makeLargePayload(3 * _mib, 40 + i);
        final copyB = _makeLargePayload(3 * _mib, 40 + i);
        decodeBase64Cached(copyA);
        decodeBase64Cached(copyB);
        expect(base64DecodeCacheBytes, lessThanOrEqualTo(8 * _mib));
        expect(base64KeyStringBytes, lessThanOrEqualTo(8 * _mib));
      }

      // 2. Large payloads (> 3 MiB): multiple images stay cached with zero FNV scans.
      clearBase64DecodeCache();
      resetBase64DebugCounters();
      final payload1 = _makeLargePayload(3 * _mib + 512 * 1024, 7);
      final payload2 = _makeLargePayload(3 * _mib + 512 * 1024, 9);
      final att1 = PendingAttachment(
        name: 'one.png',
        mimeType: 'image/png',
        base64Data: payload1,
      );
      final att1SameString = PendingAttachment(
        name: 'one-copy.png',
        mimeType: 'image/png',
        base64Data: payload1,
      );
      final att2 = PendingAttachment(
        name: 'two.png',
        mimeType: 'image/png',
        base64Data: payload2,
      );

      final a1 = decodeAttachmentBase64Cached(att1);
      final a2 = decodeAttachmentBase64Cached(att1);
      final a3 = decodeAttachmentBase64Cached(att1SameString);
      final b1 = decodeAttachmentBase64Cached(att2);
      final b2 = decodeAttachmentBase64Cached(att2);
      final a4 = decodeAttachmentBase64Cached(att1);

      expect(a1, isNotNull);
      expect(a2, same(a1));
      expect(a3, same(a1));
      expect(a4, same(a1));
      expect(b1, isNotNull);
      expect(b2, same(b1));
      expect(b1, isNot(same(a1)));
      expect(base64KeyComputeCount, 0);
      expect(base64DecodeCount, 2);
      expect(largeAttachmentCacheEntryCount, 2);
      expect(largeAttachmentCacheBytes, 7 * _mib);
      expect(
        largeAttachmentCacheBytes + largeAttachmentSourceBytes,
        lessThanOrEqualTo(40 * _mib),
      );

      // 3. Eviction clears oldest large image when exceeding total cap (40 MiB decoded + source).
      for (var i = 0; i < 4; i++) {
        decodeAttachmentBase64Cached(
          PendingAttachment(
            name: 'big$i.png',
            mimeType: 'image/png',
            base64Data: _makeLargePayload(8 * _mib, 20 + i),
          ),
        );
        expect(
          largeAttachmentCacheBytes + largeAttachmentSourceBytes,
          lessThanOrEqualTo(40 * _mib),
        );
      }
      expect(largeAttachmentCacheBytes, lessThanOrEqualTo(32 * _mib));
      expect(decodeAttachmentBase64Cached(att1), isNot(same(a1)));

      // A single 15 MiB image (15 MiB decoded + 20 MiB base64) still fits within 40 MiB.
      clearBase64DecodeCache();
      resetBase64DebugCounters();
      final att15 = PendingAttachment(
        name: 'max.png',
        mimeType: 'image/png',
        base64Data: _makeLargePayload(15 * _mib, 77),
      );
      final m1 = decodeAttachmentBase64Cached(att15);
      final m2 = decodeAttachmentBase64Cached(att15);
      expect(m2, same(m1));
      expect(base64DecodeCount, 1);
      expect(
        largeAttachmentCacheBytes + largeAttachmentSourceBytes,
        lessThanOrEqualTo(40 * _mib),
      );

      // 4. Explicit clear empties both caches and string byte counters.
      clearBase64DecodeCache();
      expect(base64KeyStringBytes, 0);
      expect(largeAttachmentCacheEntryCount, 0);
      expect(largeAttachmentCacheBytes, 0);
      expect(largeAttachmentSourceBytes, 0);
    },
  );

  testWidgets('ChatStepCard reuses decoded bytes for >3 MiB attachment', (
    tester,
  ) async {
    final payload = _makeLargePayload(3 * _mib + 256 * 1024, 11);
    final att = PendingAttachment(
      name: 'large.png',
      mimeType: 'image/png',
      base64Data: payload,
    );
    final step = ChatStep(
      index: 0,
      kind: ChatStepKind.userInput,
      rawType: 'USER_INPUT',
      status: 'DONE',
      text: 'See image',
      mediaBase64: [att],
    );

    Widget buildCard(String label) => MaterialApp(
      home: Scaffold(
        body: ChatStepCard(
          key: ValueKey(label),
          step: step,
          showThinking: false,
          codeFontSize: 12.5,
        ),
      ),
    );

    resetBase64DebugCounters();
    await tester.pumpWidget(buildCard('first'));
    expect(base64DecodeCount, 1);
    expect(base64KeyComputeCount, 0);

    await tester.pumpWidget(buildCard('second'));
    expect(base64DecodeCount, 1);
    expect(base64KeyComputeCount, 0);
  });
}
