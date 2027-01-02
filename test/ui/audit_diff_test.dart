import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _VcsBackend extends FakeNativeBackend {
  _VcsBackend(Directory workspace)
    : super(
        serverState: 'running',
        initialSettings: ClientSettings(
          activeWorkspaceUri: pathToFileUri(workspace.path),
          autoStartServer: false,
        ),
      );

  final watches = <({String id, String workspace})>[];
  final events = <CoreEvent>[];

  @override
  List<CoreEvent> pollEvents() {
    final queued = [...super.pollEvents(), ...events];
    events.clear();
    return queued;
  }

  @override
  void startStream(
    String id,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'WatchVersionControlState') {
      watches.add((id: id, workspace: body['workspaceUri'] as String));
    }
  }

  void publishVcs(
    String id,
    Directory repo, {
    List<String> staged = const [],
    List<String> working = const [],
  }) {
    events.add(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': id,
          'payload': {
            'state': {
              'repoPath': repo.path,
              'stagedChanges': [
                for (final path in staged) {'path': path},
              ],
              'workingDirectoryChanges': [
                for (final path in working) {'path': path},
              ],
            },
          },
        },
      ),
    );
  }
}

class _DiffController extends HermeticTestController {
  _DiffController(FakeNativeBackend backend) : super(backend: backend);

  List<Map<String, dynamic>> diffs = [];

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    switch (method) {
      case 'GetTrajectoryFileDiffs':
        return {'diffs': diffs};
      case 'ReadFile':
        return {
          'content': base64Encode(
            File.fromUri(Uri.parse(body['uri'] as String)).readAsBytesSync(),
          ),
        };
      default:
        return {};
    }
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  String reason = 'condition was not met in time',
}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      fail('Timed out after $timeout: $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> _pumpReview(
  WidgetTester tester,
  _DiffController controller,
) => tester.pumpWidget(
  MaterialApp(
    home: Scaffold(
      body: SizedBox(
        width: 800,
        height: 600,
        child: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => InspectorPanel(
            controller: controller,
            activeTab: InspectorTab.diffs,
            onTabChanged: (_) {},
            onClose: () {},
          ),
        ),
      ),
    ),
  ),
);

Future<void> _runGit(Directory repo, List<String> args) async {
  final res = await Process.run(
    'git',
    args,
    workingDirectory: repo.path,
    environment: hermeticGitEnvironment,
  );
  expect(res.exitCode, 0, reason: 'git $args failed: ${res.stderr}');
}

Future<List<int>> _gitStdoutBytes(Directory repo, List<String> args) async {
  final res = await Process.run(
    'git',
    args,
    workingDirectory: repo.path,
    environment: hermeticGitEnvironment,
    stdoutEncoding: null,
  );
  expect(res.exitCode, 0, reason: 'git $args failed: ${res.stderr}');
  return res.stdout as List<int>;
}

void main() {
  test(
    'crlf working copy vs lf index shows only changed line',
    () async {
      final repo = Directory.systemTemp.createTempSync('agy-audit-diff-eol-');
      addTearDown(() => repo.deleteSync(recursive: true));

      await _runGit(repo, ['init', '-q']);
      await _runGit(repo, ['config', 'core.autocrlf', 'true']);

      final mainFile = File(p.join(repo.path, 'f.txt'))
        ..writeAsBytesSync(utf8.encode('l1\r\nl2\r\nl3\r\n'));
      final nonAsciiFile = File(p.join(repo.path, 'привет', 'café.txt'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(utf8.encode('a\r\nb\r\nc\r\n'));
      final renameSrc = File(p.join(repo.path, 'old.txt'))
        ..writeAsBytesSync(utf8.encode('r1\r\nr2\r\n'));

      await _runGit(repo, ['add', '.']);
      await _runGit(repo, [
        '-c',
        'user.name=Test',
        '-c',
        'user.email=test@example.invalid',
        '-c',
        'commit.gpgsign=false',
        'commit',
        '-qm',
        'init',
      ]);

      // Confirm index holds LF while working copy holds CRLF.
      expect(utf8.decode(await _gitStdoutBytes(repo, ['show', ':f.txt'])), 'l1\nl2\nl3\n');

      mainFile.writeAsBytesSync(utf8.encode('l1\r\nl2-changed\r\nl3\r\n'));
      nonAsciiFile.writeAsBytesSync(utf8.encode('a\r\nb-changed\r\nc\r\n'));
      await _runGit(repo, ['mv', 'old.txt', 'renamed.txt']);
      expect(renameSrc.existsSync(), isFalse);

      final backend = _VcsBackend(repo);
      final ctrl = _DiffController(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.openWorkspace(repo.path);
      await _waitUntil(() => backend.watches.isNotEmpty, reason: 'VCS watch registered');

      backend.publishVcs(
        backend.watches.last.id,
        repo,
        staged: ['renamed.txt'],
        working: ['f.txt', 'привет/café.txt'],
      );
      await _waitUntil(
        () => ctrl.vcsState.workingChanges.length == 2,
        reason: 'VCS state delivered',
      );

      final snapshot = ctrl.vcsState;
      final unstaged = await ctrl.gitChangeDiff(
        snapshot,
        const VcsChangeItem(path: 'f.txt', status: 'M'),
      );
      expect(unstaged, isNotNull);
      final diff = computeUnifiedDiff(
        utf8.decode(unstaged!.original!),
        utf8.decode(unstaged.modified!),
      );
      expect(diff.addedCount, 1);
      expect(diff.removedCount, 1);

      final nonAscii = await ctrl.gitChangeDiff(
        snapshot,
        const VcsChangeItem(path: 'привет/café.txt', status: 'M'),
      );
      expect(nonAscii, isNotNull);
      final nonAsciiDiff = computeUnifiedDiff(
        utf8.decode(nonAscii!.original!),
        utf8.decode(nonAscii.modified!),
      );
      expect(nonAsciiDiff.addedCount, 1);
      expect(nonAsciiDiff.removedCount, 1);

      // Rename destination is readable from the index with CRLF filters applied.
      final renamed = await ctrl.gitChangeDiff(
        snapshot,
        const VcsChangeItem(path: 'renamed.txt', status: 'R', staged: true),
      );
      expect(renamed, isNotNull);
      expect(renamed!.original, isNull);
      expect(utf8.decode(renamed.modified!), 'r1\r\nr2\r\n');

      // HEAD:old.txt also uses filters via _gitBlob in gitChangeDiff.
      final headOld = await ctrl.gitChangeDiff(
        snapshot,
        const VcsChangeItem(path: 'old.txt', status: 'D', staged: true),
      );
      expect(utf8.decode(headOld!.original!), 'r1\r\nr2\r\n');
    },
  );

  test('new file with trailing newline counts its real lines', () {
    final added = computeUnifiedDiff('', 'a\nb\n');
    expect(added.addedCount, 2);
    expect(added.removedCount, 0);
    expect(added.rawRows, hasLength(2));

    final deleted = computeUnifiedDiff('a\nb\n', '');
    expect(deleted.addedCount, 0);
    expect(deleted.removedCount, 2);
    expect(deleted.rawRows, hasLength(2));

    // revertComputedHunk preserves trailing newline accurately on both ends.
    final addedHunks = extractDiffHunks(added);
    expect(revertComputedHunk(added, addedHunks.single), '');

    final deletedHunks = extractDiffHunks(deleted);
    expect(revertComputedHunk(deleted, deletedHunks.single), 'a\nb\n');

    final keepTrailing = computeUnifiedDiff(
      'a\nb\nc\nd\ne\n',
      'A\nb\nc\nd\ne\n',
    );
    expect(
      revertComputedHunk(keepTrailing, extractDiffHunks(keepTrailing).single),
      'a\nb\nc\nd\ne\n',
    );

    final keepNoTrailing = computeUnifiedDiff(
      'a\nb\nc\nd\ne',
      'A\nb\nc\nd\ne',
    );
    expect(
      revertComputedHunk(
        keepNoTrailing,
        extractDiffHunks(keepNoTrailing).single,
      ),
      'a\nb\nc\nd\ne',
    );

    final restoreTrailingOnLastHunk = computeUnifiedDiff('a\nb\n', 'a\nb\nc');
    expect(
      revertComputedHunk(
        restoreTrailingOnLastHunk,
        extractDiffHunks(restoreTrailingOnLastHunk).single,
      ),
      'a\nb\n',
    );

    final omitTrailingOnLastHunk = computeUnifiedDiff('a\nb', 'a\nb\nc\n');
    expect(
      revertComputedHunk(
        omitTrailingOnLastHunk,
        extractDiffHunks(omitTrailingOnLastHunk).single,
      ),
      'a\nb',
    );

    final keepModTrailingOnFirstHunk = computeUnifiedDiff(
      'a\nb\nc\nd\ne',
      'A\nb\nc\nd\ne\n',
    );
    final separateEofHunks = extractDiffHunks(keepModTrailingOnFirstHunk);
    expect(separateEofHunks, hasLength(2));
    expect(
      revertComputedHunk(keepModTrailingOnFirstHunk, separateEofHunks.first),
      'a\nb\nc\nd\ne\n',
    );
    expect(
      revertComputedHunk(keepModTrailingOnFirstHunk, separateEofHunks.last),
      'A\nb\nc\nd\ne',
    );
  });

  test('repeated body with three edits gives three small hunks', () {
    final origLines = <String>[
      'first_old',
      ...List.filled(199, 'same'),
      'mid_old',
      ...List.filled(200, 'same'),
      'last_old',
    ];
    final modLines = <String>[
      'first_new',
      ...List.filled(199, 'same'),
      'mid_new',
      ...List.filled(200, 'same'),
      'last_new',
    ];
    expect(origLines, hasLength(402));
    expect(modLines, hasLength(402));

    final diff = computeUnifiedDiff(origLines.join('\n'), modLines.join('\n'));
    expect(diff.addedCount, lessThanOrEqualTo(3));
    expect(diff.removedCount, lessThanOrEqualTo(3));
    final hunks = extractDiffHunks(diff);
    expect(hunks, hasLength(3));
    for (final h in hunks) {
      expect(h.addedCount, 1);
      expect(h.removedCount, 1);
    }
  });

  test('word highlight never splits a surrogate pair', () {
    final emojiDiff = computeUnifiedDiff('a 😀 b', 'a 😁 b');
    final rem = emojiDiff.rawRows.singleWhere((r) => r.kind == DiffRowKind.removed);
    final add = emojiDiff.rawRows.singleWhere((r) => r.kind == DiffRowKind.added);
    expect(rem.changedStart, isNotNull);
    expect(rem.changedEnd, isNotNull);
    expect(rem.text.substring(rem.changedStart!, rem.changedEnd!), '😀');
    expect(add.text.substring(add.changedStart!, add.changedEnd!), '😁');

    // Also guard the suffix edge when two different supplementary chars share a low surrogate.
    const s1 = 'a \u{10000} b';
    const s2 = 'a \u{10400} b';
    final lowShared = computeUnifiedDiff(s1, s2);
    final rem2 = lowShared.rawRows.singleWhere((r) => r.kind == DiffRowKind.removed);
    final add2 = lowShared.rawRows.singleWhere((r) => r.kind == DiffRowKind.added);
    expect(rem2.changedStart, isNotNull);
    expect(rem2.changedEnd, isNotNull);
    expect(rem2.text.substring(rem2.changedStart!, rem2.changedEnd!), '\u{10000}');
    expect(add2.text.substring(add2.changedStart!, add2.changedEnd!), '\u{10400}');
  });

  testWidgets('comment on removed line is marked as original line', (tester) async {
    final root = Directory.systemTemp.createTempSync('agy-audit-diff-comment-');
    addTearDown(() => root.deleteSync(recursive: true));
    final file = File(p.join(root.path, 'sample.txt'))
      ..writeAsStringSync('keep\nadded line\nbottom\n');

    final backend = FakeNativeBackend(
      serverState: 'running',
      initialSettings: ClientSettings(
        autoStartServer: false,
        activeWorkspaceUri: root.uri.toString(),
      ),
    );
    final ctrl = _DiffController(backend);
    addTearDown(ctrl.dispose);
    ctrl.diffs = [
      {
        'uri': file.uri.toString(),
        'originalContent': 'keep\nremoved line\nbottom\n',
        'modifiedContent': 'keep\nadded line\nbottom\n',
      },
    ];
    await tester.runAsync(() async {
      await ctrl.initialize();
      await ctrl.openWorkspace(root.path);
      await ctrl.selectConversation('conv-comment');
      await ctrl.refreshActiveDiffs();
    });

    await _pumpReview(tester, ctrl);
    await tester.pump();

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    final remText = find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText().contains('removed line'),
    );
    await mouse.moveTo(tester.getCenter(remText));
    await tester.pump();
    final remRow = find.ancestor(of: remText, matching: find.byType(Row)).first;
    await tester.tap(find.descendant(of: remRow, matching: find.byIcon(Symbols.add_rounded)));
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'why removed?');
    await tester.tap(find.text('Add'));
    await tester.pump();

    final draftAfterRemoved = ctrl.getDraftText(ctrl.activeCascadeId);
    expect(draftAfterRemoved, contains('(original line 2)'));
    expect(draftAfterRemoved, isNot(contains('#L2')));
    expect(draftAfterRemoved, contains('why removed?'));

    final addText = find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText().contains('added line'),
    );
    await mouse.moveTo(tester.getCenter(addText));
    await tester.pump();
    final addRow = find.ancestor(of: addText, matching: find.byType(Row)).first;
    await tester.tap(find.descendant(of: addRow, matching: find.byIcon(Symbols.add_rounded)));
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'check added');
    await tester.tap(find.text('Add'));
    await tester.pump();

    final draftAfterAdded = ctrl.getDraftText(ctrl.activeCascadeId);
    expect(draftAfterAdded, contains('#L2 check added'));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('revert hunk with stale index is refused and asks for confirmation', (tester) async {
    final root = Directory.systemTemp.createTempSync('agy-audit-diff-revert-');
    addTearDown(() => root.deleteSync(recursive: true));
    final file = File(p.join(root.path, 'doc.txt'))
      ..writeAsStringSync('new-0\nkeep\n');

    final item = FileDiffItem(
      uri: file.uri.toString(),
      originalContent: 'old-0\nkeep\n',
      modifiedContent: 'new-0\nkeep\n',
    );
    expect(() => revertReviewHunkContent(item, 99), throwsRangeError);
    expect(() => revertReviewHunkContent(item, -1), throwsRangeError);

    final backend = FakeNativeBackend(
      serverState: 'running',
      initialSettings: ClientSettings(
        autoStartServer: false,
        activeWorkspaceUri: root.uri.toString(),
      ),
    );
    final ctrl = _DiffController(backend);
    addTearDown(ctrl.dispose);
    ctrl.diffs = [
      {
        'uri': file.uri.toString(),
        'originalContent': 'old-0\nkeep\n',
        'modifiedContent': 'new-0\nkeep\n',
      },
    ];
    await tester.runAsync(() async {
      await ctrl.initialize();
      await ctrl.openWorkspace(root.path);
      await ctrl.selectConversation('conv-revert');
      await ctrl.refreshActiveDiffs();
    });

    await _pumpReview(tester, ctrl);
    await tester.pump();

    final list = tester.widget<VirtualizedReviewDiffList>(
      find.byType(VirtualizedReviewDiffList),
    );

    // Stale/out-of-range hunk index must refuse without writing or showing success.
    list.onRevertHunk!(file.uri.toString(), 99);
    await tester.pumpAndSettle();
    expect(file.readAsStringSync(), 'new-0\nkeep\n');
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('Reverted hunk'), findsNothing);
    expect(find.textContaining('out of date'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();

    // Valid hunk index asks for confirmation before modifying the file.
    list.onRevertHunk!(file.uri.toString(), 0);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(file.readAsStringSync(), 'new-0\nkeep\n');

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(file.readAsStringSync(), 'new-0\nkeep\n');

    list.onRevertHunk!(file.uri.toString(), 0);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Revert'));
    await tester.pumpAndSettle();
    final sw = Stopwatch()..start();
    while (find.textContaining('Reverted hunk 1').evaluate().isEmpty &&
        sw.elapsed < const Duration(seconds: 10)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(file.readAsStringSync(), 'old-0\nkeep\n');
    expect(find.textContaining('Reverted hunk 1'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  test(
    'Issue 35: mixed text and EOF changes keep a visible, independent marker',
    () {
      for (final (original, modified, revertedText, revertedEof, markerKind)
          in [
        (
          'before\nlast\n',
          'after\nlast',
          'before\nlast',
          'after\nlast\n',
          DiffRowKind.added,
        ),
        (
          'before\nlast',
          'after\nlast\n',
          'before\nlast\n',
          'after\nlast',
          DiffRowKind.removed,
        ),
      ]) {
        final diff = computeUnifiedDiff(original, modified);
        expect(diff.addedCount, 1);
        expect(diff.removedCount, 1);
        final marker = diff.rawRows.singleWhere((row) => row.isNoNewlineMarker);
        expect(marker.kind, markerKind);
        expect(marker.text, r'\ No newline at end of file');
        expect(marker.changedStart, isNull);
        expect(marker.changedEnd, isNull);
        expect(diff.buildVisibleRows().last.isNoNewlineMarker, isTrue);
        final hunks = extractDiffHunks(diff);
        expect(hunks, hasLength(2));
        expect(hunks.last.addedCount, 0);
        expect(hunks.last.removedCount, 0);
        expect(revertComputedHunk(diff, hunks.first), revertedText);
        expect(revertComputedHunk(diff, hunks.last), revertedEof);
      }

      final combinedLastLine = computeUnifiedDiff('before\n', 'after');
      expect(combinedLastLine.addedCount, 1);
      expect(combinedLastLine.removedCount, 1);
      expect(combinedLastLine.rawRows.last.isNoNewlineMarker, isTrue);
      expect(
        revertComputedHunk(
          combinedLastLine,
          extractDiffHunks(combinedLastLine).single,
        ),
        'before\n',
      );
    },
  );

  test('trailing newline only diff produces visible revertible hunk', () {
    final removedNl = computeUnifiedDiff('a\nb\n', 'a\nb');
    expect(removedNl.addedCount, 0);
    expect(removedNl.removedCount, 0);
    expect(removedNl.rawRows.any((r) => r.isNoNewlineMarker), isTrue);
    expect(
      removedNl.rawRows.singleWhere((r) => r.isNoNewlineMarker).text,
      r'\ No newline at end of file',
    );
    final remHunks = extractDiffHunks(removedNl);
    expect(remHunks, hasLength(1));
    expect(revertComputedHunk(removedNl, remHunks.single), 'a\nb\n');
    expect(
      revertReviewHunkContent(
        const FileDiffItem(
          uri: 'file:///workspace/nl.txt',
          originalContent: 'a\nb\n',
          modifiedContent: 'a\nb',
        ),
        0,
      ),
      'a\nb\n',
    );

    final addedNl = computeUnifiedDiff('a\nb', 'a\nb\n');
    expect(addedNl.addedCount, 0);
    expect(addedNl.removedCount, 0);
    expect(addedNl.rawRows.any((r) => r.isNoNewlineMarker), isTrue);
    final addHunks = extractDiffHunks(addedNl);
    expect(addHunks, hasLength(1));
    expect(revertComputedHunk(addedNl, addHunks.single), 'a\nb');
    expect(
      revertReviewHunkContent(
        const FileDiffItem(
          uri: 'file:///workspace/nl.txt',
          originalContent: 'a\nb',
          modifiedContent: 'a\nb\n',
        ),
        0,
      ),
      'a\nb',
    );

    final emptyToNewline = computeUnifiedDiff('', '\n');
    expect(emptyToNewline.addedCount, 1);
    expect(emptyToNewline.removedCount, 0);
    expect(extractDiffHunks(emptyToNewline), hasLength(1));
    expect(
      revertComputedHunk(
        emptyToNewline,
        extractDiffHunks(emptyToNewline).single,
      ),
      '',
    );

    final newlineToEmpty = computeUnifiedDiff('\n', '');
    expect(newlineToEmpty.addedCount, 0);
    expect(newlineToEmpty.removedCount, 1);
    expect(extractDiffHunks(newlineToEmpty), hasLength(1));
    expect(
      revertComputedHunk(
        newlineToEmpty,
        extractDiffHunks(newlineToEmpty).single,
      ),
      '\n',
    );
  });

  test('myers budget overflow falls back without dropping lines', () {
    // Each line appears twice so Patience finds zero unique anchors,
    // m*n = 90000 > 30000, and edit distance = 600 > 512.
    final orig = List.generate(300, (i) => 'orig_${i % 150}');
    final mod = List.generate(300, (i) => 'mod_${i % 150}');
    final diff = computeUnifiedDiff(orig.join('\n'), mod.join('\n'));
    expect(diff.removedCount, 300);
    expect(diff.addedCount, 300);
    expect(
      diff.rawRows
          .where((r) => r.kind == DiffRowKind.removed)
          .map((r) => r.text)
          .toList(),
      orig,
    );
    expect(
      diff.rawRows
          .where((r) => r.kind == DiffRowKind.added)
          .map((r) => r.text)
          .toList(),
      mod,
    );
  });

  test('empty and out-of-range hunks throw RangeError in revertReviewHunkContent', () {
    const unchanged = FileDiffItem(
      uri: 'file:///workspace/same.txt',
      originalContent: 'same\n',
      modifiedContent: 'same\n',
    );
    const changed = FileDiffItem(
      uri: 'file:///workspace/changed.txt',
      originalContent: 'old\n',
      modifiedContent: 'new\n',
    );
    expect(() => revertReviewHunkContent(unchanged, 0), throwsRangeError);
    expect(() => revertReviewHunkContent(changed, -1), throwsRangeError);
    expect(() => revertReviewHunkContent(changed, 5), throwsRangeError);
  });

  test('word highlight preserves surrogate pairs at start, end, and adjacent', () {
    final cases = [
      (a: '😀 end', b: '😁 end', remExp: '😀', addExp: '😁'),
      (a: 'start 😀', b: 'start 😁', remExp: '😀', addExp: '😁'),
      (a: '😀😀', b: '😀😁', remExp: '😀', addExp: '😁'),
    ];
    for (final c in cases) {
      final diff = computeUnifiedDiff(c.a, c.b);
      final rem = diff.rawRows.singleWhere((r) => r.kind == DiffRowKind.removed);
      final add = diff.rawRows.singleWhere((r) => r.kind == DiffRowKind.added);
      expect(rem.changedStart, isNotNull, reason: '${c.a} vs ${c.b}');
      expect(rem.changedEnd, isNotNull, reason: '${c.a} vs ${c.b}');
      expect(rem.text.substring(rem.changedStart!, rem.changedEnd!), c.remExp);
      expect(add.text.substring(add.changedStart!, add.changedEnd!), c.addExp);
    }
  });

  testWidgets('UnifiedDiffViewer labels removed line comment as original line', (tester) async {
    final removedComments = <(int, String)>[];
    final regularComments = <(int, String)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 600,
            height: 300,
            child: UnifiedDiffViewer(
              filePath: 'lib/sample.dart',
              original: 'keep\nold line\nbottom\n',
              modified: 'keep\nnew line\nbottom\n',
              fontSize: 12.5,
              onAddLineComment: (line, text) => regularComments.add((line, text)),
              onAddRemovedLineComment: (line, text) =>
                  removedComments.add((line, text)),
            ),
          ),
        ),
      ),
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    final remText = find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText().contains('old line'),
    );
    await mouse.moveTo(tester.getCenter(remText));
    await tester.pump();
    final remRow = find.ancestor(of: remText, matching: find.byType(Row)).first;
    await tester.tap(
      find.descendant(of: remRow, matching: find.byIcon(Symbols.add_rounded)),
    );
    await tester.pump();

    expect(
      find.text('Comment on original line 2 for agent…'),
      findsOneWidget,
    );
    await tester.enterText(find.byType(TextField), 'why gone?');
    await tester.tap(find.text('Add'));
    await tester.pump();

    expect(removedComments, [(2, 'why gone?')]);
    expect(regularComments, isEmpty);
  });
}
