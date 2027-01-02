import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/services/git_process.dart';
import 'package:agy_client/ui/widgets/code/highlighting.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

Map<String, String> _hermeticGitEnv() => {
  'GIT_CONFIG_GLOBAL': '/dev/null',
  'GIT_CONFIG_NOSYSTEM': '1',
  'GIT_TERMINAL_PROMPT': '0',
  'PATH': Platform.environment['PATH'] ?? '',
};

Future<ProcessResult> _runGit(String workDir, List<String> args) =>
    Process.run(
      'git',
      args,
      workingDirectory: workDir,
      environment: _hermeticGitEnv(),
    );

void main() {
  setUp(() {
    clearSyntaxLineCache();
    resetDebugHighlightLineTokenizeCount();
  });

  testWidgets('typing in a 2000-line file re-highlights only changed lines', (
    tester,
  ) async {
    final lines = List<String>.generate(
      2000,
      (i) => 'final item$i = $i; // line $i',
    );
    final ctrl = CodeEditingController(
      text: lines.join('\n'),
      language: 'dart',
    );
    addTearDown(ctrl.dispose);

    const style = TextStyle(fontSize: 13);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: Brightness.dark),
        home: Scaffold(
          body: TextField(controller: ctrl, style: style, maxLines: null),
        ),
      ),
    );
    final context = tester.element(find.byType(TextField));
    final resolvedStyle =
        tester.widget<EditableText>(find.byType(EditableText)).style;

    TextSpan build() => ctrl.buildTextSpan(
      context: context,
      style: resolvedStyle,
      withComposing: true,
    );

    // Initial full highlight of 2000 unique lines (cached from pumpWidget).
    final initial = build();
    expect(initial.toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 2000);

    // Evict everything from the shared global LRU (diffs / viewer / markdown).
    for (var i = 0; i < 2500; i++) {
      highlightCodeLineCached(
        'final unrelated$i = $i;',
        brightness: Brightness.dark,
        baseStyle: style,
        language: 'dart',
      );
    }

    // 1. Single-character edit on one line must tokenize ONLY that 1 line.
    resetDebugHighlightLineTokenizeCount();
    final edited = List<String>.from(lines);
    edited[1000] = 'final item1000 = 9001; // line 1000';
    ctrl.text = edited.join('\n');
    final afterEdit = build();
    expect(afterEdit.toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 1);

    // Verify surrounding lines keep keyword highlighting.
    final editPlain = afterEdit.toPlainText();
    expect(editPlain, contains('final item999 = 999; // line 999'));
    expect(editPlain, contains('final item1000 = 9001; // line 1000'));
    expect(editPlain, contains('final item1001 = 1001; // line 1001'));

    // 2. Inserting a full line shifts indices cleanly and only tokenizes the new line.
    resetDebugHighlightLineTokenizeCount();
    final inserted = List<String>.from(edited)
      ..insert(500, 'final insertedLine = 42;');
    ctrl.text = inserted.join('\n');
    final afterInsert = build();
    expect(afterInsert.toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 1);
    expect(
      afterInsert.toPlainText().split('\n')[500],
      'final insertedLine = 42;',
    );
    expect(
      afterInsert.toPlainText().split('\n')[501],
      'final item500 = 500; // line 500',
    );
    expect(
      afterInsert.toPlainText().split('\n')[1001],
      'final item1000 = 9001; // line 1000',
    );

    // 3. Deleting a full line shifts indices back cleanly without re-tokenizing other lines.
    resetDebugHighlightLineTokenizeCount();
    final deleted = List<String>.from(inserted)..removeAt(500);
    ctrl.text = deleted.join('\n');
    final afterDelete = build();
    expect(afterDelete.toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 0);
    expect(
      afterDelete.toPlainText().split('\n')[500],
      'final item500 = 500; // line 500',
    );
    expect(
      afterDelete.toPlainText().split('\n')[1000],
      'final item1000 = 9001; // line 1000',
    );

    // 4. Splitting a line in the middle re-tokenizes only the 2 resulting lines.
    resetDebugHighlightLineTokenizeCount();
    final splitLines = List<String>.from(deleted);
    splitLines[750] = 'final splitA = 1;\nfinal splitB = 2;';
    ctrl.text = splitLines.join('\n');
    final afterSplit = build();
    expect(afterSplit.toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 2);

    // 5. Joining two lines back re-tokenizes only the 1 joined line.
    resetDebugHighlightLineTokenizeCount();
    final joinedLines = List<String>.from(deleted);
    joinedLines[750] = 'final splitA = 1; final splitB = 2;';
    ctrl.text = joinedLines.join('\n');
    final afterJoin = build();
    expect(afterJoin.toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 1);

    // 6. Very long line degrades safely without throwing and preserves text.
    final hugeLine = 'final x = "${'a' * 5000}";';
    final longSpan = highlightCodeLine(
      hugeLine,
      brightness: Brightness.dark,
      baseStyle: style,
      language: 'dart',
    );
    expect(longSpan.length, 1);
    expect(longSpan.single.text, hugeLine);

    // 7. Very large document degrades safely and search highlighting still works.
    resetDebugHighlightLineTokenizeCount();
    final bigDoc = List<String>.generate(
      11000,
      (i) => 'final huge$i = $i;',
    ).join('\n');
    ctrl.text = bigDoc;
    ctrl.searchQuery = 'huge500';
    final bigSpan = build();
    expect(bigSpan.toPlainText(), bigDoc);
    expect(debugHighlightLineTokenizeCount, 0);
    expect(
      bigSpan.children?.any((s) => (s as TextSpan).style?.backgroundColor != null),
      isTrue,
    );

    // 8. Clear search and verify empty file, 1-char file, CRLF, undo/redo,
    // duplicate middle-line edits, and config invalidation.
    ctrl.searchQuery = '';
    ctrl.clearRenderCache();
    ctrl.text = '';
    resetDebugHighlightLineTokenizeCount();
    expect(build().toPlainText(), '');
    expect(debugHighlightLineTokenizeCount, 0);

    ctrl.text = 'a';
    resetDebugHighlightLineTokenizeCount();
    expect(build().toPlainText(), 'a');
    expect(debugHighlightLineTokenizeCount, 1);

    // CRLF line endings stay exact across single-line edits.
    ctrl.text = 'final c0 = 0;\r\nfinal c1 = 1;\r\nfinal c2 = 2;\r\n';
    expect(build().toPlainText(), ctrl.text);
    resetDebugHighlightLineTokenizeCount();
    ctrl.text = 'final c0 = 0;\r\nfinal c1 = 9;\r\nfinal c2 = 2;\r\n';
    expect(build().toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 1);

    // Undo / redo via value = ... keeps spans accurate and incremental.
    final prevValue = ctrl.value;
    final nextValue = prevValue.copyWith(
      text: 'final c0 = 0;\r\nfinal c1 = 42;\r\nfinal c2 = 2;\r\n',
    );
    resetDebugHighlightLineTokenizeCount();
    ctrl.value = nextValue;
    expect(build().toPlainText(), nextValue.text);
    expect(debugHighlightLineTokenizeCount, 1);
    resetDebugHighlightLineTokenizeCount();
    ctrl.value = prevValue;
    expect(build().toPlainText(), prevValue.text);
    expect(debugHighlightLineTokenizeCount, 1);

    // Inserting and deleting duplicate lines in the middle.
    ctrl.text = 'final dup = 1;\nfinal dup = 1;\nfinal end = 2;';
    expect(build().toPlainText(), ctrl.text);
    resetDebugHighlightLineTokenizeCount();
    ctrl.text = 'final dup = 1;\nfinal dup = 1;\nfinal dup = 1;\nfinal end = 2;';
    expect(build().toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 1);
    resetDebugHighlightLineTokenizeCount();
    ctrl.text = 'final dup = 1;\nfinal dup = 1;\nfinal end = 2;';
    expect(build().toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 0);

    // Changing language, fontSize, brightness, or clearRenderCache invalidates cache.
    ctrl.language = 'python';
    resetDebugHighlightLineTokenizeCount();
    expect(build().toPlainText(), ctrl.text);
    expect(debugHighlightLineTokenizeCount, 3);

    resetDebugHighlightLineTokenizeCount();
    ctrl.buildTextSpan(
      context: context,
      style: resolvedStyle.copyWith(fontSize: 18),
      withComposing: true,
    );
    expect(debugHighlightLineTokenizeCount, 3);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: Brightness.light),
        home: Scaffold(
          body: TextField(controller: ctrl, style: style, maxLines: null),
        ),
      ),
    );
    final lightContext = tester.element(find.byType(TextField));
    final lightStyle =
        tester.widget<EditableText>(find.byType(EditableText)).style;
    resetDebugHighlightLineTokenizeCount();
    ctrl.clearRenderCache();
    ctrl.buildTextSpan(
      context: lightContext,
      style: lightStyle,
      withComposing: true,
    );
    expect(debugHighlightLineTokenizeCount, 3);
  });

  test('workspace grep preserves literal POSIX backslashes in filenames', () async {
    final dir = Directory.systemTemp.createTempSync('agy_ws_grep_backslash_');
    final plainDir = Directory.systemTemp.createTempSync('agy_ws_plain_backslash_');
    addTearDown(() {
      dir.deleteSync(recursive: true);
      plainDir.deleteSync(recursive: true);
    });
    final init = await _runGit(dir.path, ['init', '-q']);
    expect(init.exitCode, 0, reason: init.stderr.toString());

    for (final root in [dir, plainDir]) {
      const name = r'lib\demo.dart';
      final file = File(p.join(root.path, name));
      await file.writeAsString('final Needle = 1;\n');
      final hits = await withGitProcessStarter(
        () => grepWorkspaceFiles(root.path, 'Needle'),
        (exe, args, {workingDirectory, environment}) => Process.start(
          exe,
          args,
          workingDirectory: workingDirectory,
          environment: {...?environment, ..._hermeticGitEnv()},
        ),
      );
      expect(hits, hasLength(1));
      expect(hits.single.relativePath, name);
      expect(hits.single.filePath, file.path);
      expect(await File(hits.single.filePath).exists(), isTrue);
      expect(hits.single.lineNumber, 1);
    }
  }, skip: Platform.isWindows ? 'Backslash is a Windows path separator' : false);

  test('workspace grep runs off the ui isolate and respects gitignore', () async {
    final gitDir = Directory.systemTemp.createTempSync('agy_ws_grep_git_');
    final plainDir = Directory.systemTemp.createTempSync('agy_ws_grep_plain_');
    addTearDown(() {
      if (gitDir.existsSync()) gitDir.deleteSync(recursive: true);
      if (plainDir.existsSync()) plainDir.deleteSync(recursive: true);
    });

    // --- 1. Git repository setup ---
    final initRes = await _runGit(gitDir.path, ['init', '-q']);
    expect(initRes.exitCode, 0, reason: initRes.stderr.toString());

    File(p.join(gitDir.path, '.gitignore')).writeAsStringSync(
      'ignored.dart\nignored_dir/\n',
    );
    File(p.join(gitDir.path, 'tracked.dart')).writeAsStringSync(
      'class NeedleSym {}\n'
      'final flagHit = "--flag-needle -e";\n'
      'final call1 = NeedleSym();\n',
    );
    File(p.join(gitDir.path, 'alpha.dart')).writeAsStringSync(
      'class NeedleSym {}\n',
    );
    File(p.join(gitDir.path, 'untracked.dart')).writeAsStringSync(
      'final u = NeedleSym();\n',
    );
    File(p.join(gitDir.path, 'ignored.dart')).writeAsStringSync(
      'final secret = NeedleSym();\n'
      'final onlyInIgnored = "OnlyIgnoredToken";\n',
    );
    Directory(p.join(gitDir.path, 'ignored_dir')).createSync();
    File(p.join(gitDir.path, 'ignored_dir', 'hidden.dart')).writeAsStringSync(
      'final hidden = NeedleSym();\n',
    );
    File(p.join(gitDir.path, 'binary.dart')).writeAsBytesSync(
      utf8.encode('NeedleSym\u0000binary_payload\n'),
    );

    final addRes = await _runGit(gitDir.path, [
      'add',
      '.gitignore',
      'tracked.dart',
      'alpha.dart',
      'binary.dart',
    ]);
    expect(addRes.exitCode, 0, reason: addRes.stderr.toString());

    // Capture exact git invocation args via zone starter spy.
    final recordedArgs = <List<String>>[];
    final hits = await withGitProcessStarter(
      () => grepWorkspaceFiles(gitDir.path, 'NeedleSym'),
      (exe, args, {workingDirectory, environment}) {
        recordedArgs.add(args);
        return Process.start(
          exe,
          args,
          workingDirectory: workingDirectory,
          environment: {...?environment, ..._hermeticGitEnv()},
        );
      },
    );

    expect(recordedArgs, isNotEmpty, reason: 'Expected git grep invocation');
    final grepArgs = recordedArgs.first;
    expect(grepArgs, containsAll(['grep', '-n', '-I', '--untracked']));

    final relPaths = hits.map((h) => h.relativePath).toSet();
    expect(relPaths, containsAll(['tracked.dart', 'alpha.dart', 'untracked.dart']));
    expect(relPaths, isNot(contains('ignored.dart')));
    expect(relPaths, isNot(contains('ignored_dir/hidden.dart')));
    expect(relPaths, isNot(contains('binary.dart')));

    // Exit code 1 (valid git repo, 0 matches) must NOT fall back and leak ignored files.
    final ignoredOnly = await withGitProcessStarter(
      () => grepWorkspaceFiles(gitDir.path, 'OnlyIgnoredToken'),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(ignoredOnly, isEmpty);

    // Flag-like queries (--flag-needle and -e) must be matched literally.
    final dashFlagHits = await withGitProcessStarter(
      () => grepWorkspaceFiles(gitDir.path, '--flag-needle'),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(dashFlagHits, hasLength(1));
    expect(dashFlagHits.single.relativePath, 'tracked.dart');

    final dashEHits = await withGitProcessStarter(
      () => grepWorkspaceFiles(gitDir.path, '-e'),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(dashEHits.any((h) => h.relativePath == 'tracked.dart'), isTrue);

    // maxHits limit.
    final capped = await withGitProcessStarter(
      () => grepWorkspaceFiles(gitDir.path, 'NeedleSym', maxHits: 2),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(capped.length, 2);

    // Stale / cancelled query returns empty.
    var active = false;
    final cancelled = await withGitProcessStarter(
      () => grepWorkspaceFiles(
        gitDir.path,
        'NeedleSym',
        isCurrent: () => active,
      ),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(cancelled, isEmpty);

    // definitionsOnly is stably sorted by (isDefinition desc, relativePath asc, lineNumber asc).
    final defs = await withGitProcessStarter(
      () => grepWorkspaceFiles(
        gitDir.path,
        'NeedleSym',
        definitionsOnly: true,
      ),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(defs.map((h) => h.relativePath).toList(), [
      'alpha.dart',
      'tracked.dart',
    ]);
    expect(defs.every((h) => h.isDefinition), isTrue);

    // --- 2. Non-git directory fallback (Isolate.run) ---
    Directory(p.join(plainDir.path, 'sub')).createSync();
    File(p.join(plainDir.path, 'z_file.dart')).writeAsStringSync(
      'class PlainSym {}\n',
    );
    File(p.join(plainDir.path, 'sub', 'a_file.dart')).writeAsStringSync(
      'class PlainSym {}\nfinal ref = PlainSym();\n',
    );
    File(p.join(plainDir.path, 'bin_file.dart')).writeAsBytesSync(
      utf8.encode('PlainSym\u0000binary_data\n'),
    );

    final fallbackDefs = await withGitProcessStarter(
      () => grepWorkspaceFiles(
        plainDir.path,
        'PlainSym',
        definitionsOnly: true,
      ),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(fallbackDefs.map((h) => h.relativePath).toList(), [
      'sub/a_file.dart',
      'z_file.dart',
    ]);

    final fallbackAll = await withGitProcessStarter(
      () => grepWorkspaceFiles(plainDir.path, 'PlainSym'),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(fallbackAll.map((h) => h.relativePath).toSet(), {
      'sub/a_file.dart',
      'z_file.dart',
    });
    expect(fallbackAll.length, 3);

    final fallbackCapped = await withGitProcessStarter(
      () => grepWorkspaceFiles(plainDir.path, 'PlainSym', maxHits: 1),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(fallbackCapped.length, 1);

    // --- 3. Windows separator, colon-in-filename, and absolute path parsing ---
    final winHit = parseGitGrepLine(
      r'sub\dir\a.dart' '\x0042\x00  final x = 1;\r',
      r'C:\repo',
      windows: true,
    );
    expect(winHit, isNotNull);
    expect(winHit!.relativePath, 'sub/dir/a.dart');
    expect(winHit.filePath, r'C:\repo\sub\dir\a.dart');
    expect(winHit.lineNumber, 42);
    expect(winHit.lineText, 'final x = 1;');

    final colonHit = parseGitGrepLine(
      'sub/a:b.dart\x0043\x00final y = 2;',
      '/repo',
      windows: false,
    );
    expect(colonHit!.relativePath, 'sub/a:b.dart');
    expect(colonHit.filePath, '/repo/sub/a:b.dart');

    // --- 4. Queries with newline, CR, or NUL return [] without spawning git ---
    for (final badQuery in ['foo\nbar', 'foo\rbar', 'foo\x00bar']) {
      var spawned = false;
      final badHits = await withGitProcessStarter(
        () => grepWorkspaceFiles(gitDir.path, badQuery),
        (exe, args, {workingDirectory, environment}) {
          spawned = true;
          return Process.start(
            exe,
            args,
            workingDirectory: workingDirectory,
            environment: {...?environment, ..._hermeticGitEnv()},
          );
        },
      );
      expect(badHits, isEmpty, reason: 'Query $badQuery should return []');
      expect(
        spawned,
        isFalse,
        reason: 'Query $badQuery must not spawn git grep',
      );
    }

    final absHit = parseGitGrepLine(
      '/abs/path/file.dart\x007\x00final a = 1;',
      gitDir.path,
      windows: false,
    );
    expect(absHit, isNotNull);
    expect(absHit!.filePath, '/abs/path/file.dart');

    // --- 5. Cancellation mid-stream (isCurrent flips false after first hit) ---
    var currentChecks = 0;
    final cancelledMidStream = await withGitProcessStarter(
      () => grepWorkspaceFiles(
        gitDir.path,
        'NeedleSym',
        isCurrent: () {
          currentChecks++;
          // Allow initial checks and first hit, cancel on next record.
          return currentChecks <= 4;
        },
      ),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(cancelledMidStream, isEmpty);
    expect(currentChecks, greaterThan(4));

    // --- 6. Non-UTF-8 text bytes in both git grep and Isolate.run fallback ---
    final latinBytes = <int>[
      ...utf8.encode('final nonUtf8 = "NonUtf8Token '),
      0xFF,
      0xFE,
      ...utf8.encode('";\n'),
    ];
    File(p.join(gitDir.path, 'latin.dart')).writeAsBytesSync(latinBytes);
    final gitNonUtf8 = await withGitProcessStarter(
      () => grepWorkspaceFiles(gitDir.path, 'NonUtf8Token'),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(gitNonUtf8, hasLength(1));
    expect(gitNonUtf8.single.relativePath, 'latin.dart');

    File(p.join(plainDir.path, 'latin.dart')).writeAsBytesSync(latinBytes);
    final fallbackNonUtf8 = await withGitProcessStarter(
      () => grepWorkspaceFiles(plainDir.path, 'NonUtf8Token'),
      (exe, args, {workingDirectory, environment}) => Process.start(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: {...?environment, ..._hermeticGitEnv()},
      ),
    );
    expect(fallbackNonUtf8, hasLength(1));
    expect(fallbackNonUtf8.single.relativePath, 'latin.dart');
  });
}
