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
    final sw = Stopwatch()..start();
    for (var end = 20; end < doc.length; end += 20) {
      ticks++;
      parseBlocksForTest(doc.substring(0, end), streaming: true);
    }
    ticks++;
    final streamedBlocks = parseBlocksForTest(doc, streaming: true);
    sw.stop();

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
    expect(sw.elapsedMilliseconds, lessThan(1000));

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

  testWidgets('markdown links and pills use stable (target, label) keys', (
    tester,
  ) async {
    const linkTarget = 'https://example.test/docs';
    const linkLabel = 'Docs';
    const data = '[Docs]($linkTarget) and [Docs]($linkTarget)';

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: AgyMarkdownView(data: data, isStreaming: true)),
      ),
    );
    expect(
      find.byKey(const ValueKey<(String, String)>((linkTarget, linkLabel))),
      findsNWidgets(2),
    );
    expect(tester.takeException(), isNull);
  });

  test(
    'base64 image key is computed once per string identity and large images are cached',
    () {
      // 1. Small payload: FNV key computed once per string identity.
      final small = _makeLargePayload(64 * 1024, 3);
      final s1 = decodeBase64Cached(small);
      for (var i = 0; i < 9; i++) {
        expect(decodeBase64Cached(small), same(s1));
      }
      expect(base64KeyComputeCount, 1);
      expect(base64DecodeCount, 1);

      // 2. Large payloads (> 3 MiB): multiple images stay cached with zero FNV scans.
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

      // 3. Eviction clears oldest large image when exceeding byte limit (32 MiB).
      for (var i = 0; i < 4; i++) {
        decodeAttachmentBase64Cached(
          PendingAttachment(
            name: 'big$i.png',
            mimeType: 'image/png',
            base64Data: _makeLargePayload(8 * _mib, 20 + i),
          ),
        );
      }
      expect(largeAttachmentCacheBytes, lessThanOrEqualTo(32 * _mib));
      expect(decodeAttachmentBase64Cached(att1), isNot(same(a1)));

      // 4. Explicit clear empties the large attachment cache.
      clearBase64DecodeCache();
      expect(largeAttachmentCacheEntryCount, 0);
      expect(largeAttachmentCacheBytes, 0);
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
