import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/candidates.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_controller.dart';

class _MentionsTestController extends HermeticTestController {
  @override
  String? openedFileUri;

  @override
  String openedFileContent = '';

  @override
  List<WorkspaceEntry> dirEntries = const [];

  @override
  TerminalSession? activeTerminal;

  @override
  VcsState vcsState = const VcsState();

  @override
  List<FileDiffItem> activeDiffs = const [];

  @override
  List<ConversationSummary> conversations = const [];

  @override
  String? activeCascadeId;

  @override
  List<CustomizationItem> rules = const [];

  @override
  List<CustomizationItem> skills = const [];

  @override
  List<McpServerItem> mcpServers = const [];

  @override
  ServerStatus get serverStatus =>
      const ServerStatus(state: 'running', port: 7671);
}

String _buildLargeFile({
  int totalLines = 200000,
  Map<int, String> lineOverrides = const {},
}) {
  final buf = StringBuffer();
  for (var i = 0; i < totalLines; i++) {
    buf.writeln(
      lineOverrides[i] ?? 'final valueLine_$i = "padding payload line $i";',
    );
  }
  return buf.toString();
}

void main() {
  setUp(resetMentionCandidatesCache);
  tearDown(resetMentionCandidatesCache);

  test('mention candidates on 200k-line file stay under 20 ms', () {
    final ctrl = _MentionsTestController()
      ..openedFileUri = 'file:///repo/huge.dart'
      ..openedFileContent = _buildLargeFile(
        totalLines: 200000,
        lineOverrides: {
          10: 'class EarlySymbol {}',
          4999: 'class BoundarySymbol {}',
          5000: 'class JustPastLimitSymbol {}',
          199999: 'class LateTargetSymbol {}',
        },
      );
    addTearDown(ctrl.dispose);

    // First call populates the symbol cache and caps symbol scanning at 5000 lines.
    final first = matchingMentions(ctrl, 'symbol:LateTarget');
    expect(first, isEmpty);
    expect(debugLastMentionSymbolLinesScanned, 5000);
    expect(debugLastMentionSymbolLinesScanned, lessThanOrEqualTo(5000));

    // Populate the base-items cache once (avoids timing one-time JIT init of
    // non-symbol paths) and confirm symbol scanning is not repeated.
    final third = matchingMentions(ctrl, 'early');
    expect(debugLastMentionSymbolLinesScanned, 0);
    expect(third.map((m) => m.label), contains('EarlySymbol'));

    // Second and subsequent calls with the same content must hit cache (< 20 ms).
    final sw = Stopwatch()..start();
    final second = matchingMentions(ctrl, 'symbol:Early');
    final scanAfterSecond = debugLastMentionSymbolLinesScanned;
    final boundary = matchingMentions(ctrl, 'symbol:Boundary');
    final pastLimit = matchingMentions(ctrl, 'symbol:JustPastLimit');
    final fourth = matchingMentions(ctrl, 'early');
    final scanAfterFourth = debugLastMentionSymbolLinesScanned;
    sw.stop();

    expect(scanAfterSecond, 0);
    expect(scanAfterFourth, 0);
    expect(second.map((m) => m.label), ['EarlySymbol']);
    expect(boundary.map((m) => m.label), ['BoundarySymbol']);
    expect(pastLimit, isEmpty);
    expect(fourth.map((m) => m.label), contains('EarlySymbol'));
    expect(sw.elapsedMilliseconds, lessThan(20));

    // File with zero definitions still scans at most 5000 lines and caches.
    final emptyDefsContent = _buildLargeFile(totalLines: 200000);
    ctrl.openedFileContent = emptyDefsContent;
    expect(matchingMentions(ctrl, 'symbol:Missing'), isEmpty);
    expect(debugLastMentionSymbolLinesScanned, 5000);

    final swNoDefs = Stopwatch()..start();
    expect(matchingMentions(ctrl, 'symbol:Missing'), isEmpty);
    expect(debugLastMentionSymbolLinesScanned, 0);
    expect(matchingMentions(ctrl, 'git').first.label, 'git');
    expect(debugLastMentionSymbolLinesScanned, 0);
    swNoDefs.stop();
    expect(swNoDefs.elapsedMilliseconds, lessThan(20));
  });

  test('mention cache invalidates when sources or filters change', () {
    final ctrl = _MentionsTestController()
      ..openedFileUri = 'file:///repo/a.dart'
      ..openedFileContent = [
        for (var i = 0; i < 15; i++) 'class Filler$i {}',
        'class AlphaSymbol {}',
      ].join('\n');
    addTearDown(ctrl.dispose);

    // @symbol: reaches symbols beyond the first 12 declarations.
    final symMatches = matchingMentions(ctrl, 'symbol:Alpha');
    expect(symMatches.map((m) => m.label), ['AlphaSymbol']);
    expect(symMatches.single.subtitle, 'a.dart:16');
    expect(debugLastMentionSymbolLinesScanned, 16);

    // Non-@symbol: query must not return stale symbol-only results or rescan.
    final gitMatches = matchingMentions(ctrl, 'git');
    expect(gitMatches.first.label, 'git');
    expect(debugLastMentionSymbolLinesScanned, 0);

    // Changing openedFileUri with the same content string must update paths.
    ctrl.openedFileUri = 'file:///repo/b.dart';
    final renamedMatches = matchingMentions(ctrl, 'symbol:Alpha');
    expect(renamedMatches.single.subtitle, 'b.dart:16');
    expect(renamedMatches.single.insertText, '@/repo/b.dart#L16 AlphaSymbol');
    expect(debugLastMentionSymbolLinesScanned, 16);

    // Changing openedFileContent must invalidate cached symbols.
    ctrl.openedFileContent = 'class BetaSymbol {}\n';
    expect(matchingMentions(ctrl, 'symbol:Alpha'), isEmpty);
    expect(debugLastMentionSymbolLinesScanned, 1);
    expect(
      matchingMentions(ctrl, 'symbol:Beta').map((m) => m.label),
      ['BetaSymbol'],
    );
    expect(debugLastMentionSymbolLinesScanned, 0);

    // Mutating dirEntries in place must invalidate cached entries without rescanning symbols.
    final entries = <WorkspaceEntry>[
      const WorkspaceEntry(
        uri: 'file:///repo/first.dart',
        name: 'first.dart',
        isDirectory: false,
      ),
    ];
    ctrl.dirEntries = entries;
    expect(matchingMentions(ctrl, 'first.dart').first.label, 'first.dart');
    expect(debugLastMentionSymbolLinesScanned, 0);
    entries.add(
      const WorkspaceEntry(
        uri: 'file:///repo/second.dart',
        name: 'second.dart',
        isDirectory: false,
      ),
    );
    expect(matchingMentions(ctrl, 'second.dart').first.label, 'second.dart');
    expect(debugLastMentionSymbolLinesScanned, 0);

    // Changing activeTerminal output (including large output) invalidates snippet without rescanning symbols.
    final hugeTermOutput = [
      for (var i = 0; i < 50000; i++) 'term line $i padding text',
      'TAIL_MARKER_ONE',
    ].join('\n');
    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Shell',
      output: hugeTermOutput,
    );
    final termFirst = matchingMentions(ctrl, 'terminal').first;
    expect(termFirst.insertText, contains('TAIL_MARKER_ONE'));
    expect(debugLastMentionSymbolLinesScanned, 0);

    ctrl.activeTerminal = TerminalSession(
      terminalId: 't1',
      title: 'Shell',
      output: '$hugeTermOutput\nTAIL_MARKER_TWO',
    );
    final termSecond = matchingMentions(ctrl, 'terminal').first;
    expect(termSecond.insertText, contains('TAIL_MARKER_TWO'));
    expect(debugLastMentionSymbolLinesScanned, 0);

    // Passing updated workspaceFiles invalidates base items.
    final wsFirst = matchingMentions(
      ctrl,
      'widget.dart',
      workspaceFiles: const ['file:///repo/lib/widget.dart'],
    );
    expect(wsFirst.map((m) => m.label), contains('widget.dart'));
    expect(debugLastMentionSymbolLinesScanned, 0);
    final wsSecond = matchingMentions(ctrl, 'widget.dart');
    expect(wsSecond.map((m) => m.label), isNot(contains('widget.dart')));
    expect(debugLastMentionSymbolLinesScanned, 0);

    // Changing terminal title and clearing activeTerminal invalidate cache.
    ctrl.activeTerminal = const TerminalSession(
      terminalId: 't1',
      title: 'Renamed Shell',
      output: 'hi',
    );
    final termRenamed = matchingMentions(ctrl, 'terminal').first;
    expect(termRenamed.subtitle, contains('Renamed Shell'));
    ctrl.activeTerminal = null;
    final termCleared = matchingMentions(ctrl, 'terminal').first;
    expect(termCleared.insertText, '@terminal');
    expect(termCleared.subtitle, 'Include active terminal output');

    // Updating vcsState (ref, staged, working) invalidates @git candidate.
    ctrl.vcsState = const VcsState(
      currentRef: 'main',
      stagedChanges: [VcsChangeItem(path: 'lib/a.dart', status: 'M', staged: true)],
      workingChanges: [VcsChangeItem(path: 'lib/b.dart', status: 'M')],
    );
    final gitWithVcs = matchingMentions(ctrl, 'git').first;
    expect(gitWithVcs.subtitle, 'Branch: main (staged: 1, modified: 1)');
    expect(gitWithVcs.insertText, contains('lib/a.dart'));
    expect(gitWithVcs.insertText, contains('lib/b.dart'));
    ctrl.vcsState = const VcsState(
      currentRef: 'dev',
      stagedChanges: [VcsChangeItem(path: 'lib/a.dart', status: 'M', staged: true)],
      workingChanges: [VcsChangeItem(path: 'lib/b.dart', status: 'M')],
    );
    expect(matchingMentions(ctrl, 'git').first.subtitle, contains('Branch: dev'));

    // activeDiffs invalidation.
    ctrl.activeDiffs = const [
      FileDiffItem(uri: 'file:///repo/changed.dart'),
    ];
    expect(
      matchingMentions(ctrl, 'changed.dart').map((m) => m.category),
      contains('Modified'),
    );

    // conversations and activeCascadeId invalidation.
    ctrl.conversations = const [
      ConversationSummary(
        cascadeId: 'c1',
        trajectoryId: 'tr1',
        title: 'Chat One',
      ),
      ConversationSummary(
        cascadeId: 'c2',
        trajectoryId: 'tr2',
        title: 'Chat Two',
      ),
    ];
    ctrl.activeCascadeId = 'c1';
    expect(matchingMentions(ctrl, 'Chat One'), isEmpty);
    expect(matchingMentions(ctrl, 'Chat Two').map((m) => m.label), ['Chat Two']);
    ctrl.activeCascadeId = 'c2';
    expect(matchingMentions(ctrl, 'Chat One').map((m) => m.label), ['Chat One']);
    expect(matchingMentions(ctrl, 'Chat Two'), isEmpty);

    // rules, skills, and mcpServers invalidation.
    ctrl.rules = const [
      CustomizationItem(kind: 'rule', name: 'strict_lint'),
    ];
    expect(
      matchingMentions(ctrl, 'strict_lint').map((m) => m.category),
      ['Rule'],
    );
    ctrl.skills = const [
      CustomizationItem(kind: 'skill', name: 'release_helper'),
    ];
    expect(
      matchingMentions(ctrl, 'release_helper').map((m) => m.category),
      ['Skill'],
    );
    ctrl.mcpServers = const [
      McpServerItem(name: 'docs_mcp', status: 'connected'),
    ];
    expect(
      matchingMentions(ctrl, 'docs_mcp').map((m) => m.insertText),
      ['@mcp:docs_mcp'],
    );
    expect(debugLastMentionSymbolLinesScanned, 0);
  });

  test('terminal tail snippet matches trim semantics and preserves surrogates', () {
    final ctrl = _MentionsTestController();
    addTearDown(ctrl.dispose);

    String snippetFor(String output) {
      ctrl.activeTerminal = TerminalSession(
        terminalId: 't1',
        title: 'Shell',
        output: output,
      );
      final insertText = matchingMentions(ctrl, 'terminal').first.insertText;
      if (insertText == '@terminal') return '';
      expect(insertText, startsWith('```terminal\n'));
      expect(insertText, endsWith('\n```'));
      return insertText.substring(
        '```terminal\n'.length,
        insertText.length - '\n```'.length,
      );
    }

    expect(snippetFor(''), '');
    expect(snippetFor('   \r\n\t  \n  '), '');
    expect(snippetFor('line1\r\nline2\r\n'), 'line1\r\nline2');

    // Leading newline + indentation before line 1 of a 40-line tail is trimmed.
    final fortyLines = [
      for (var i = 1; i <= 40; i++) 'line$i',
    ];
    final leadingBlank = '\n  ${fortyLines.join('\n')}';
    expect(snippetFor(leadingBlank), fortyLines.join('\n'));

    // 45 leading newlines before hello reduce to just hello.
    expect(snippetFor('${'\n' * 45}hello'), 'hello');

    // Non-whitespace line before the 40-line tail preserves indentation on line 1.
    final fortyOneLines = 'a\n  ${fortyLines.join('\n')}';
    expect(snippetFor(fortyOneLines), '  ${fortyLines.join('\n')}');

    // Leading whitespace before the 64 KiB boundary is still trimmed.
    expect(snippetFor('   \n   ${'a' * 65530}'), 'a' * 65530);

    // Surrogate pair straddling the 64 KiB cut is not split.
    final emojiCut = snippetFor('${'a' * 100}😀${'a' * 65535}');
    expect(emojiCut, 'a' * 65535);
    expect(emojiCut.codeUnits.first, isNot(inInclusiveRange(0xDC00, 0xDFFF)));

    // Single 2 MiB line without newlines is capped cleanly to 64 KiB.
    final sw = Stopwatch()..start();
    final longLine = snippetFor('x' * (2 * 1024 * 1024));
    sw.stop();
    expect(longLine.length, 64 * 1024);
    expect(sw.elapsedMilliseconds, lessThan(100));
  });

  test('isMentionCandidatesCacheValid handles case and source changes', () {
    final ctrl = _MentionsTestController()
      ..openedFileUri = 'file:///repo/a.dart'
      ..openedFileContent = 'class AlphaSymbol {}\n';
    addTearDown(ctrl.dispose);

    expect(isMentionCandidatesCacheValid(ctrl, null), isFalse);
    expect(isMentionCandidatesCacheValid(ctrl, 'symbol:Alpha'), isFalse);

    matchingMentions(ctrl, 'symbol:Alpha');
    expect(isMentionCandidatesCacheValid(ctrl, 'symbol:Alpha'), isTrue);
    expect(isMentionCandidatesCacheValid(ctrl, 'SYMBOL:ALPHA'), isTrue);
    expect(isMentionCandidatesCacheValid(ctrl, 'symbol:Beta'), isFalse);
    expect(isMentionCandidatesCacheValid(ctrl, 'Alpha'), isFalse);

    matchingMentions(ctrl, 'Alpha');
    expect(isMentionCandidatesCacheValid(ctrl, 'ALPHA'), isTrue);
    expect(
      isMentionCandidatesCacheValid(
        ctrl,
        'alpha',
        workspaceFiles: const ['file:///repo/other.dart'],
      ),
      isFalse,
    );

    ctrl.openedFileUri = 'file:///repo/b.dart';
    expect(isMentionCandidatesCacheValid(ctrl, 'ALPHA'), isFalse);

    matchingMentions(ctrl, 'ALPHA');
    expect(isMentionCandidatesCacheValid(ctrl, 'alpha'), isTrue);
    resetMentionCandidatesCache();
    expect(isMentionCandidatesCacheValid(ctrl, 'alpha'), isFalse);
  });

  testWidgets('key handler recomputes mentions when query changes before build', (
    tester,
  ) async {
    final ctrl = _MentionsTestController()
      ..dirEntries = const [
        WorkspaceEntry(
          uri: 'file:///repo/alpha.dart',
          name: 'alpha.dart',
          isDirectory: false,
        ),
        WorkspaceEntry(
          uri: 'file:///repo/foobar.dart',
          name: 'foobar.dart',
          isDirectory: false,
        ),
      ];
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.dark,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: SizedBox(
            width: 720,
            child: ChatComposer(
              controller: ctrl,
              isEmptyDraft: false,
              onOpenPlugins: () {},
              onSend: (_, _) async {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byType(EditableText));
    await tester.pump();

    final textCtrl = tester.widget<TextField>(find.byType(TextField)).controller!;
    // Build once with @al so the previous build's matches point to alpha.dart.
    textCtrl.value = const TextEditingValue(
      text: '@al',
      selection: TextSelection.collapsed(offset: 3),
    );
    await tester.pump();

    // Update text to @fo and immediately send Tab BEFORE pumping a new frame.
    textCtrl.value = const TextEditingValue(
      text: '@fo',
      selection: TextSelection.collapsed(offset: 3),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(textCtrl.text, '@/repo/foobar.dart ');

    // Also exercise the _resolveMentionMatches cache-hit path (same query as last build).
    textCtrl.value = const TextEditingValue(
      text: '@.dart',
      selection: TextSelection.collapsed(offset: 6),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(textCtrl.text, '@/repo/foobar.dart ');
  });
}
