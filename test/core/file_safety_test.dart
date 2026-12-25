import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _SafetyBackend extends FakeNativeBackend {
  _SafetyBackend(Directory root)
    : super(
        serverState: 'running',
        initialSettings: ClientSettings(
          autoStartServer: false,
          activeWorkspaceUri: root.uri.toString(),
        ),
      );

  final watches = <String>[];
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
      watches.add(id);
    }
  }

  void publishWorkingChange(String id, Directory repo, String relPath) {
    events.add(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': id,
          'payload': {
            'state': {
              'repoPath': repo.path,
              'workingDirectoryChanges': [
                {'path': relPath},
              ],
            },
          },
        },
      ),
    );
  }
}

class _Controller extends HermeticTestController {
  _Controller(Directory root) : this._(_SafetyBackend(root));

  _Controller._(this.safetyBackend) : super(backend: safetyBackend);

  final _SafetyBackend safetyBackend;
  final writes = <String>[];
  final writing = Completer<void>();
  final responses = <String, Completer<Map<String, dynamic>>>{};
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
        final delayed = responses[body['conversationId']];
        if (delayed != null) return delayed.future;
        return {'diffs': diffs};
      case 'ReadFile':
        return {
          'content': base64Encode(
            File.fromUri(Uri.parse(body['uri'] as String)).readAsBytesSync(),
          ),
        };
      case 'WriteFile':
        writes.add(body['content'] as String);
        await writing.future;
        File.fromUri(Uri.parse(body['uri'] as String))
            .writeAsStringSync(body['content'] as String);
        return {};
      default:
        return {};
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Controller ctrl;
  File file(String name) => File(p.join(root.path, name));
  Future<void> git(List<String> args) async {
    final res = await Process.run(
      'git',
      args,
      workingDirectory: root.path,
      environment: hermeticGitEnvironment,
    );
    expect(res.exitCode, 0, reason: res.stderr.toString());
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('agy-files-');
    ctrl = _Controller(root);
    await ctrl.initialize();
  });
  tearDown(() {
    ctrl.dispose();
    root.deleteSync(recursive: true);
  });

  group('Git', () {
    setUp(() async {
      await git(['init', '-q']);
      await git(['config', 'core.autocrlf', 'false']);
      for (final name in ['doc[1].txt', 'doc1.txt']) {
        file(name).writeAsStringSync('  original\n');
      }
      await git(['add', '.']);
      await git([
        '-c',
        'user.name=Test',
        '-c',
        'user.email=test@example.invalid',
        '-c',
        'commit.gpgsign=false',
        'commit',
        '-qm',
        'base',
      ]);
      file('doc[1].txt').writeAsStringSync('first');
      file('doc1.txt').writeAsStringSync('second');
    });

    test(
      'tracked path replaced by a directory never loses its children',
      () async {
        final target = file('doc1.txt')..deleteSync();
        Directory(target.path).createSync();
        final child = file('doc1.txt/nested/keep.txt')
          ..createSync(recursive: true)
          ..writeAsStringSync('only copy');
        final result = await ctrl.gitDiscardFile('doc1.txt');
        expect(
          child.existsSync(),
          isTrue,
          reason: 'checkout removed an untracked tree',
        );
        expect(child.readAsStringSync(), 'only copy');
        expect(result.ok, isFalse);
      },
    );

    test('discard refuses non-regular index entries even with a regular file on disk', () async {
      final revParse = await Process.run(
        'git',
        ['rev-parse', 'HEAD:doc1.txt'],
        workingDirectory: root.path,
        environment: hermeticGitEnvironment,
      );
      expect(revParse.exitCode, 0, reason: revParse.stderr.toString());
      final oid = revParse.stdout.toString().trim();
      await git([
        'update-index',
        '--add',
        '--cacheinfo',
        '120000,$oid,doc1.txt',
      ]);
      final result = await ctrl.gitDiscardFile('doc1.txt');
      expect(result.ok, isFalse);
      expect(file('doc1.txt').readAsStringSync(), 'second');
    });

    test(
      'a different tracked file arriving during the index check survives',
      () async {
        final result = await ctrl.gitDiscardFile(
          'doc1.txt',
          debugBeforeIndexCheck: () {
            file('doc1.txt').renameSync(file('original').path);
            file('doc1.txt').writeAsStringSync('replacement');
          },
        );
        expect(result.ok, isFalse);
        expect(file('doc1.txt').readAsStringSync(), 'replacement');
      },
    );

    test('a tracked in-place rewrite during discard survives', () async {
      final candidate = file('doc1.txt');
      final time = candidate.lastModifiedSync();
      final result = await ctrl.gitDiscardFile(
        'doc1.txt',
        debugBeforeIndexCheck: () {
          candidate.writeAsStringSync('edited');
          candidate.setLastModifiedSync(time);
        },
      );
      expect(result.ok, isFalse);
      expect(candidate.readAsStringSync(), 'edited');
    });

    test('discard restores a missing tracked file', () async {
      final candidate = file('doc1.txt')..deleteSync();
      final result = await ctrl.gitDiscardFile('doc1.txt');
      expect(result.ok, isTrue, reason: result.output);
      expect(candidate.readAsStringSync(), '  original\n');
    });

    for (final change in ['rewritten', 'replaced', 'staged', 'ignored']) {
      test(
        'untracked file $change during confirmation remains and reports failure',
        () async {
          final candidate = file('new')..writeAsStringSync('old');
          final time = candidate.lastModifiedSync();
          final result = await ctrl.gitDiscardFile(
            'new',
            confirmDelete: () async {
              switch (change) {
                case 'staged':
                  await git(['add', 'new']);
                case 'ignored':
                  file('.gitignore').writeAsStringSync('new\n');
                case 'rewritten':
                  candidate.writeAsStringSync('new');
                  candidate.setLastModifiedSync(time);
                case 'replaced':
                  candidate.renameSync(file('moved').path);
                  candidate.writeAsStringSync('old');
                  candidate.setLastModifiedSync(time);
              }
              return true;
            },
          );
          expect(result.ok, isFalse);
          expect(
            candidate.readAsStringSync(),
            change == 'rewritten' ? 'new' : 'old',
          );
        },
      );
    }

    test(
      'discard synchronizes a clean editor with the index, not HEAD',
      () async {
        final f = file('doc1.txt');
        await git(['add', 'doc1.txt']);
        f.writeAsStringSync('different on disk');
        await ctrl.openFile(f.path);
        expect((await ctrl.gitDiscardFile('doc1.txt')).ok, isTrue);
        expect(ctrl.openedFileContent, 'second');
        expect(ctrl.openedFileSizeBytes, 6);
        expect(ctrl.openedFileDirty, isFalse);
      },
    );

    test('discard closes the deleted file in the editor', () async {
      final f = file('note')..writeAsStringSync('temporary');
      await ctrl.openFile(f.path);
      expect(
        (await ctrl.gitDiscardFile('note', confirmDelete: () async => true)).ok,
        isTrue,
      );
      expect(ctrl.openedFileUri, isNull);
      expect(ctrl.openedFileContent, isEmpty);
    });

    test('an edit during discard survives confirmation', () async {
      final f = file('note')..writeAsStringSync('stored');
      await ctrl.openFile(f.path);
      final result = await ctrl.gitDiscardFile(
        'note',
        confirmDelete: () async {
          ctrl.updateOpenedFileContent('keep editing');
          return true;
        },
      );
      expect(result.ok, isFalse);
      expect(ctrl.openedFileContent, 'keep editing');
      expect(ctrl.openedFileDirty, isTrue);
      expect(f.readAsStringSync(), 'stored');
    });

    test('discard is literal and HEAD retains whitespace', () async {
      final head = await Process.run(
        'git',
        ['show', 'HEAD:doc[1].txt'],
        workingDirectory: root.path,
        environment: hermeticGitEnvironment,
      );
      expect(head.exitCode, 0, reason: head.stderr.toString());
      expect(head.stdout, '  original\n');
      await ctrl.openWorkspace(root.path);
      await pumpUntil(() => ctrl.safetyBackend.watches.isNotEmpty);
      ctrl.safetyBackend.publishWorkingChange(
        ctrl.safetyBackend.watches.last,
        root,
        'doc[1].txt',
      );
      await pumpUntil(
        () => ctrl.vcsState.workingChanges.any((c) => c.path == 'doc[1].txt'),
      );
      final diff = await ctrl.gitChangeDiff(
        ctrl.vcsState,
        const VcsChangeItem(path: 'doc[1].txt', status: 'M'),
      );
      expect(diff, isNotNull);
      expect(utf8.decode(diff!.original!), '  original\n');
      expect(utf8.decode(diff.modified!), 'first');
      final result = await ctrl.gitDiscardFile('doc[1].txt');
      expect(result.ok, isTrue, reason: result.output);
      expect(file('doc[1].txt').readAsStringSync(), '  original\n');
      expect(file('doc1.txt').readAsStringSync(), 'second');
    });

    test('checkout failures never trigger deletion', () async {
      file('.git/index.lock').createSync();
      expect(
        (await ctrl.gitDiscardFile(
          'doc1.txt',
          confirmDelete: () async => true,
        )).ok,
        isFalse,
      );
      expect(file('doc1.txt').readAsStringSync(), 'second');
    });

    test(
      'discard refuses a file replaced by a directory during confirmation',
      () async {
        final extra = file('note')..writeAsStringSync('new');
        final nested = file('note/nested');
        final result = await ctrl.gitDiscardFile(
          'note',
          confirmDelete: () async {
            extra.deleteSync();
            Directory(extra.path).createSync();
            nested.writeAsStringSync('keep');
            return true;
          },
        );
        expect(result.ok, isFalse);
        expect(nested.readAsStringSync(), 'keep');
      },
    );

    test('untracked files need explicit confirmation', () async {
      final extra = file('note.txt')..writeAsStringSync('new');
      expect((await ctrl.gitDiscardFile('note.txt')).ok, isFalse);
      expect(extra.existsSync(), isTrue);
      expect(
        (await ctrl.gitDiscardFile(
          'note.txt',
          confirmDelete: () async => true,
        )).ok,
        isTrue,
      );
      expect(extra.existsSync(), isFalse);
    });

    test('review revert refuses while a working-tree git operation is busy', () async {
      final f = file('doc1.txt')..writeAsStringSync('agent');
      ctrl.diffs = [
        {
          'uri': f.uri.toString(),
          'originalContent': '  original\n',
          'modifiedContent': 'agent',
        },
      ];
      await ctrl.openWorkspace(root.path);
      await ctrl.selectConversation('A');
      await ctrl.refreshActiveDiffs();
      final diff = ctrl.activeDiffs.single;

      final gitOp = ctrl.gitCreateBranch('busy-revert-check');
      expect(ctrl.gitWorkingTreeBusy, isTrue);
      expect(await ctrl.revertFileDiff(diff), isFalse);
      expect(ctrl.lastError, contains('Git operation'));
      expect(f.readAsStringSync(), 'agent');

      await gitOp;
      expect(ctrl.gitWorkingTreeBusy, isFalse);
      expect(identical(diff, ctrl.activeDiffs.single), isFalse);
      expect(await ctrl.revertFileDiff(diff), isTrue);
      expect(f.readAsStringSync(), '  original\n');
    });
  });

  test(
    'tabs keep edits and a delayed save cannot clear subsequent edits',
    () async {
      final a = file('a')..writeAsStringSync('A');
      final b = file('b')..writeAsStringSync('B');
      await ctrl.openFile(a.path);
      ctrl.updateOpenedFileContent('A1');
      final saving = ctrl.saveOpenedFile();
      ctrl.updateOpenedFileContent('A2');
      await ctrl.openFile(b.path);
      ctrl.updateOpenedFileContent('B1');
      ctrl.writing.complete();
      await saving;
      expect(ctrl.openedFileDirty, isTrue);
      expect(ctrl.openedFileContent, 'B1');
      await ctrl.openFile(a.path);
      expect(ctrl.openedFileContent, 'A2');
      expect(ctrl.openedFileDirty, isTrue);
      await ctrl.saveOpenedFile();
      expect(ctrl.writes, ['A1', 'A2']);
      expect(ctrl.openedFileDirty, isFalse);
      expect(ctrl.isFileDirty(b.uri.toString()), isTrue);
    },
  );

  test(
    'out-of-order responses cannot replace another conversation’s review',
    () async {
      for (final id in ['A', 'B']) {
        ctrl.responses[id] = Completer();
        await ctrl.selectConversation(id);
      }
      for (final id in ['B', 'A']) {
        ctrl.responses[id]!.complete({
          'diffs': [
            {'uri': id},
          ],
        });
        await Future<void>.delayed(Duration.zero);
      }
      expect(ctrl.activeDiffs.single.uri, 'B');
    },
  );

  Future<FileDiffItem> loadDiff(File f, {bool created = false}) async {
    ctrl.diffs = [
      {
        'uri': f.uri.toString(),
        'modifiedContent': 'agent',
        if (created) 'isNewFile': true,
      },
    ];
    await ctrl.selectConversation('A');
    await ctrl.refreshActiveDiffs();
    return ctrl.activeDiffs.single;
  }

  test('a valid hunk revert updates both the file and clean editor', () async {
    final f = file('doc')..writeAsStringSync('agent');
    final diff = await loadDiff(f);
    await ctrl.openFile(f.path);
    expect(await ctrl.revertFileDiff(diff, patched: 'patched'), isTrue);
    expect(f.readAsStringSync(), 'patched');
    expect(ctrl.openedFileContent, 'patched');
    expect(ctrl.openedFileDirty, isFalse);
  });

  test('revert distinguishes empty files from explicit creation', () async {
    final f = file('empty')..writeAsStringSync('agent');
    expect(await ctrl.revertFileDiff(await loadDiff(f)), isTrue);
    expect(f.readAsStringSync(), '');
    f.writeAsStringSync('agent');
    expect(await ctrl.revertFileDiff(await loadDiff(f, created: true)), isTrue);
    expect(f.existsSync(), isFalse);
  });

  test(
    'review rejects changed files, dirty buffers and stale snapshots',
    () async {
      final f = file('doc')..writeAsStringSync('agent');
      final stale = await loadDiff(f);
      await ctrl.selectConversation('B');
      expect(await ctrl.revertFileDiff(stale), isFalse);
      final diff = await loadDiff(f);
      f.writeAsStringSync('external');
      expect(await ctrl.revertFileDiff(diff, patched: 'patched'), isFalse);
      expect(f.readAsStringSync(), 'external');
      f.writeAsStringSync('agent');
      await ctrl.openFile(f.path);
      ctrl.updateOpenedFileContent('unsaved');
      expect(await ctrl.revertFileDiff(diff), isFalse);
      expect(f.readAsStringSync(), 'agent');
      expect(ctrl.openedFileContent, 'unsaved');
    },
  );

  test(
    'review revert refuses symlink targets, symlinked parent directories, and workspace escapes',
    () async {
      final outside = Directory.systemTemp.createTempSync('agy-outside-');
      addTearDown(() => outside.deleteSync(recursive: true));

      final secret = File(p.join(outside.path, 'secret.txt'))
        ..writeAsStringSync('agent');
      final linkFile = Link(p.join(root.path, 'link.txt'))
        ..createSync(secret.path);
      ctrl.diffs = [
        {
          'uri': File(linkFile.path).uri.toString(),
          'originalContent': 'orig',
          'modifiedContent': 'agent',
        },
        {
          'uri': File(linkFile.path).uri.toString(),
          'originalContent': '',
          'modifiedContent': 'agent',
          'isNewFile': true,
        },
      ];
      await ctrl.openWorkspace(root.path);
      await ctrl.selectConversation('A');
      await ctrl.refreshActiveDiffs();
      expect(await ctrl.revertFileDiff(ctrl.activeDiffs.first), isFalse);
      expect(await ctrl.revertFileDiff(ctrl.activeDiffs.last), isFalse);
      expect(secret.readAsStringSync(), 'agent');
      expect(FileSystemEntity.isLinkSync(linkFile.path), isTrue);

      final missingOutside = File(p.join(outside.path, 'created-via-link.txt'));
      final brokenLink = Link(p.join(root.path, 'broken.txt'))
        ..createSync(missingOutside.path);
      ctrl.diffs = [
        {
          'uri': File(brokenLink.path).uri.toString(),
          'originalContent': 'restored',
          'modifiedContent': '',
        },
      ];
      await ctrl.refreshActiveDiffs();
      expect(await ctrl.revertFileDiff(ctrl.activeDiffs.single), isFalse);
      expect(missingOutside.existsSync(), isFalse);

      final linkedDir = Link(p.join(root.path, 'linked-dir'))
        ..createSync(outside.path);
      final nestedOutside = File(p.join(outside.path, 'nested.txt'))
        ..writeAsStringSync('agent');
      ctrl.diffs = [
        {
          'uri': File(p.join(linkedDir.path, 'nested.txt')).uri.toString(),
          'originalContent': 'orig',
          'modifiedContent': 'agent',
        },
      ];
      await ctrl.refreshActiveDiffs();
      expect(await ctrl.revertFileDiff(ctrl.activeDiffs.single), isFalse);
      expect(nestedOutside.readAsStringSync(), 'agent');

      final escaped = File(p.join(outside.path, 'escaped.txt'))
        ..writeAsStringSync('agent');
      ctrl.diffs = [
        {
          'uri': escaped.uri.toString(),
          'originalContent': 'orig',
          'modifiedContent': 'agent',
        },
        {
          'uri': '${root.uri}../${p.basename(outside.path)}/escaped.txt',
          'originalContent': 'orig',
          'modifiedContent': 'agent',
        },
      ];
      await ctrl.refreshActiveDiffs();
      expect(await ctrl.revertFileDiff(ctrl.activeDiffs.first), isFalse);
      expect(await ctrl.revertFileDiff(ctrl.activeDiffs.last), isFalse);
      expect(escaped.readAsStringSync(), 'agent');
    },
  );

  test(
    'revertReviewHunkContent deletes a 1-hunk newly created file while preserving empty files and multi-hunk edits',
    () async {
      final created = file('created.txt')..writeAsStringSync('line 1\nline 2');
      final existingEmpty = file('empty-existing.txt')
        ..writeAsStringSync('line 1\nline 2');
      final multiOriginal = List<String>.generate(12, (i) => 'line $i').join('\n');
      final multiModified = [
        'changed 0',
        for (var i = 1; i < 11; i++) 'line $i',
        'changed 11',
      ].join('\n');
      final multi = file('multi.txt')..writeAsStringSync(multiModified);

      ctrl.diffs = [
        {
          'uri': created.uri.toString(),
          'originalContent': '',
          'modifiedContent': 'line 1\nline 2',
          'isNewFile': true,
        },
        {
          'uri': existingEmpty.uri.toString(),
          'originalContent': '',
          'modifiedContent': 'line 1\nline 2',
          'isNewFile': false,
        },
        {
          'uri': multi.uri.toString(),
          'originalContent': multiOriginal,
          'modifiedContent': multiModified,
          'isNewFile': false,
        },
      ];
      await ctrl.openWorkspace(root.path);
      await ctrl.selectConversation('A');
      await ctrl.refreshActiveDiffs();

      final createdDiff = ctrl.activeDiffs[0];
      final createdPatched = revertReviewHunkContent(createdDiff, 0);
      expect(createdPatched, isNull);
      expect(
        await ctrl.revertFileDiff(createdDiff, patched: createdPatched),
        isTrue,
      );
      expect(created.existsSync(), isFalse);

      final emptyDiff = ctrl.activeDiffs[1];
      final emptyPatched = revertReviewHunkContent(emptyDiff, 0);
      expect(emptyPatched, '');
      expect(
        await ctrl.revertFileDiff(emptyDiff, patched: emptyPatched),
        isTrue,
      );
      expect(existingEmpty.existsSync(), isTrue);
      expect(existingEmpty.readAsStringSync(), '');

      final multiDiff = ctrl.activeDiffs[2];
      final multiPatched = revertReviewHunkContent(multiDiff, 0);
      expect(multiPatched, isNotNull);
      expect(
        await ctrl.revertFileDiff(multiDiff, patched: multiPatched),
        isTrue,
      );
      expect(multi.readAsStringSync(), contains('line 0'));
      expect(multi.readAsStringSync(), contains('changed 11'));
    },
  );

  testWidgets(
    'InspectorPanel onRevertHunk deletes a 1-hunk newly created file from disk',
    (tester) async {
      final created = file('panel-created.txt')
        ..writeAsStringSync('first line\nsecond line');
      ctrl.diffs = [
        {
          'uri': created.uri.toString(),
          'originalContent': '',
          'modifiedContent': 'first line\nsecond line',
          'isNewFile': true,
        },
      ];
      await ctrl.openWorkspace(root.path);
      await ctrl.selectConversation('A');
      await ctrl.refreshActiveDiffs();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 700,
              height: 600,
              child: ListenableBuilder(
                listenable: ctrl,
                builder: (_, _) => InspectorPanel(
                  controller: ctrl,
                  activeTab: InspectorTab.diffs,
                  onTabChanged: (_) {},
                  onClose: () {},
                  onToggleExpandWidth: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final list = tester.widget<VirtualizedReviewDiffList>(
        find.byType(VirtualizedReviewDiffList),
      );
      list.onRevertHunk!(created.uri.toString(), 0);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(created.existsSync(), isTrue);

      list.onRevertHunk!(created.uri.toString(), 0);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Revert'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 200 && created.existsSync() && ctrl.lastError == null; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }

      expect(created.existsSync(), isFalse, reason: 'lastError=${ctrl.lastError}');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      ctrl.dispose();
    },
  );
}
