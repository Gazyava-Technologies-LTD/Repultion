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
  });
}
