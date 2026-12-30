import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Backend extends FakeNativeBackend {
  _Backend(Directory workspace)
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

  void publishVcs(String id, Directory repo, {bool includeRepoPath = true}) {
    events.add(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': id,
          'payload': {
            'state': {
              if (includeRepoPath) 'repoPath': repo.path,
              'stagedChanges': [
                {'path': 'same.txt'},
              ],
              'workingDirectoryChanges': [
                {'path': 'same.txt'},
              ],
            },
          },
        },
      ),
    );
  }
}

class _Controller extends HermeticTestController {
  _Controller(_Backend backend) : super(backend: backend);

  final directories = <String, Completer<Map<String, dynamic>>>{};
  final serverFiles = <String, String>{};
  final writes = <String>[];
  Completer<void>? releaseWrite;
  Completer<void>? holdCommit;
  bool failCommit = false;
  bool throwFromGitCommit = false;
  Future<({List<int>? original, List<int>? modified})?>? lastGitDiff;
  List<Map<String, dynamic>> diffs = [];

  @override
  Future<bool> gitCommit(String message) async {
    if (throwFromGitCommit) throw StateError('unexpected commit throw');
    return super.gitCommit(message);
  }

  @override
  Future<List<({String name, bool isCurrent})>> gitListBranches() async => [];

  @override
  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) async => [];

  @override
  Future<({List<int>? original, List<int>? modified})?> gitChangeDiff(
    VcsState snapshot,
    VcsChangeItem change,
  ) {
    final request = super.gitChangeDiff(snapshot, change);
    lastGitDiff = request;
    return request;
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    switch (method) {
      case 'ReadDir':
        final pending = directories[body['uri']];
        if (pending != null) return pending.future;
      case 'ReadFile':
        final serverText = serverFiles[body['uri']];
        if (serverText != null) {
          return {'content': base64Encode(utf8.encode(serverText))};
        }
        return {
          'content': base64Encode(
            File.fromUri(Uri.parse(body['uri'] as String)).readAsBytesSync(),
          ),
        };
      case 'WriteFile':
        final text = body['content'] as String;
        writes.add(text);
        await releaseWrite?.future;
        final uri = body['uri'] as String;
        if (serverFiles.containsKey(uri)) {
          serverFiles[uri] = text;
        } else {
          File.fromUri(Uri.parse(uri)).writeAsStringSync(text);
        }
      case 'GetTrajectoryFileDiffs':
        return {'diffs': diffs};
      case 'GitCommit':
        await holdCommit?.future;
        if (failCommit) throw StateError('commit rejected');
        return {};
    }
    return {};
  }
}

void _git(Directory dir, List<String> args) {
  final result = Process.runSync(
    'git',
    [
      '-c',
      'user.name=Test',
      '-c',
      'user.email=test@example.invalid',
      '-c',
      'commit.gpgsign=false',
      ...args,
    ],
    workingDirectory: dir.path,
    environment: hermeticGitEnvironment,
  );
  expect(result.exitCode, 0, reason: result.stderr.toString());
}

File _file(Directory repo, [String name = 'same.txt']) =>
    File('${repo.path}${Platform.pathSeparator}$name');
String _uri(Directory repo) => pathToFileUri(repo.path);

void _initGit(Directory repo, String contents) {
  _git(repo, ['init', '-q', '--initial-branch=main']);
  _git(repo, ['config', 'core.autocrlf', 'false']);
  _file(repo).writeAsStringSync(contents);
  _git(repo, ['add', '--', 'same.txt']);
  _git(repo, ['commit', '-qm', 'initial']);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Directory a;
  late Directory b;
  late _Backend backend;
  late _Controller controller;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('agy-git-editor-');
    a = Directory('${root.path}${Platform.pathSeparator}a')..createSync();
    b = Directory('${root.path}${Platform.pathSeparator}b')..createSync();
    backend = _Backend(a);
    controller = _Controller(backend);
    await controller.initialize();
    await controller.openWorkspace(a.path);
  });

  tearDown(() {
    controller.dispose();
    root.deleteSync(recursive: true);
  });

  Future<void> pumpPanel(
    WidgetTester tester,
    InspectorTab tab, {
    double width = 700,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => InspectorPanel(
                controller: controller,
                activeTab: tab,
                onTabChanged: (_) {},
                onClose: () {},
                onToggleExpandWidth: () {},
              ),
            ),
          ),
        ),
      ),
    ),
  );

  test('late directory reads and previous watchers cannot replace the active workspace', () async {
    backend.publishVcs(backend.watches.last.id, a);
    await pumpUntil(() => controller.vcsState.repoPath == a.path);
    final oldSnapshot = controller.vcsState;
    expect(oldSnapshot.repoPath, a.path);
    final oldWatch = backend.watches.last.id;
    controller.directories[_uri(a)] = Completer();
    controller.directories[_uri(b)] = Completer();
    final first = controller.openWorkspace(a.path);
    final second = controller.openWorkspace(b.path);
    expect(controller.vcsState.workingChanges, isEmpty);
    controller.directories[_uri(b)]!.complete({
      'entries': [
        {'uri': _file(b, 'B.txt').uri.toString()},
      ],
    });
    await second;
    controller.directories[_uri(a)]!.complete({
      'entries': [
        {'uri': _file(a, 'A.txt').uri.toString()},
      ],
    });
    await first;
    backend.publishVcs(oldWatch, a);
    await pumpUntil(() => backend.events.isEmpty);
    await Future<void>.delayed(Duration.zero);
    expect(controller.dirEntries.single.name, 'B.txt');
    expect(controller.currentDirUri, _uri(b));
    expect(backend.watches.last.workspace, _uri(b));
    expect(controller.vcsState.workingChanges, isEmpty);

    _initGit(b, 'B index');
    _file(b).writeAsStringSync('only copy in B');
    final discard = await controller.gitDiscardFile(
      'same.txt',
      snapshot: oldSnapshot,
    );
    expect(discard.ok, isFalse);
    expect(_file(b).readAsStringSync(), 'only copy in B');
  });

  test('staged changes compare HEAD to index and unstaged changes compare index to disk', () async {
    _initGit(a, 'HEAD\n');
    _file(a).writeAsStringSync('STAGED\n');
    _git(a, ['add', '--', 'same.txt']);
    _file(a).writeAsStringSync('WORKING\n');
    backend.publishVcs(backend.watches.last.id, a);
    await pumpUntil(
      () =>
          controller.vcsState.stagedChanges.isNotEmpty &&
          controller.vcsState.workingChanges.isNotEmpty,
    );
    final snapshot = controller.vcsState;
    final staged = await controller.gitChangeDiff(
      snapshot,
      snapshot.stagedChanges.single,
    );
    final unstaged = await controller.gitChangeDiff(
      snapshot,
      snapshot.workingChanges.single,
    );
    expect(utf8.decode(staged!.original!), 'HEAD\n');
    expect(utf8.decode(staged.modified!), 'STAGED\n');
    expect(utf8.decode(unstaged!.original!), 'STAGED\n');
    expect(utf8.decode(unstaged.modified!), 'WORKING\n');
  });

  test('checkout refreshes a clean editor and external changes protect dirty edits', () async {
    _initGit(a, 'main\n');
    _git(a, ['checkout', '-qb', 'other']);
    final file = _file(a)..writeAsStringSync('other\n');
    _git(a, ['commit', '-qam', 'other']);
    _git(a, ['checkout', '-q', 'main']);
    await controller.openFile(file.path);
    expect((await controller.gitCheckoutBranch('other')).ok, isTrue);
    expect(controller.openedFileContent, 'other\n');

    file.writeAsStringSync('external\n');
    controller.updateOpenedFileContent('other\ntyped\n');
    await controller.saveOpenedFile();
    expect(controller.writes, isEmpty);
    expect(file.readAsStringSync(), 'external\n');
    expect(controller.openedFileContent, 'other\ntyped\n');
    expect(controller.openedFileDirty, isTrue);
    final comparison = controller.openedFileConflict!;
    expect(utf8.decode(comparison.disk!), 'external\n');

    controller.keepOpenedFileEditsAfterComparison(
      controller.openedFileUri!,
      comparison,
    );
    file.writeAsStringSync('another edit\n');
    await controller.saveOpenedFile();
    expect(controller.writes, isEmpty);
    expect(file.readAsStringSync(), 'another edit\n');
  });

  test(
    'a pending save stays with its file when the workspace and tab change',
    () async {
      final first = _file(a)..writeAsStringSync('A');
      final second = _file(b)..writeAsStringSync('B');
      await controller.openFile(first.path);
      controller.releaseWrite = Completer<void>();
      controller.updateOpenedFileContent('A1');
      final save = controller.saveOpenedFile();
      controller.updateOpenedFileContent('A2');

      await controller.openWorkspace(b.path);
      await controller.openFile(second.path);
      controller.updateOpenedFileContent('B1');
      controller.releaseWrite!.complete();
      await save;

      expect(first.readAsStringSync(), 'A1');
      expect(second.readAsStringSync(), 'B');
      expect(controller.openedFileContent, 'B1');
      expect(controller.openedFileDirty, isTrue);
      await controller.openWorkspace(a.path);
      await controller.openFile(first.path);
      expect(controller.openedFileContent, 'A2');
      expect(controller.openedFileConflict, isNull);
      await controller.saveOpenedFile();
      expect(first.readAsStringSync(), 'A2');
    },
  );

  test(
    'switching away and back invalidates a pending discard confirmation',
    () async {
      _initGit(a, 'A');
      final candidate = _file(a, 'untracked.txt')..writeAsStringSync('keep');
      final confirmation = Completer<bool>();
      final waitingForConfirmation = Completer<void>();
      final discard = controller.gitDiscardFile(
        'untracked.txt',
        confirmDelete: () {
          waitingForConfirmation.complete();
          return confirmation.future;
        },
      );
      await waitingForConfirmation.future;
      await controller.openWorkspace(b.path);
      await controller.openWorkspace(a.path);
      await controller.openFile(candidate.path);
      confirmation.complete(true);
      expect((await discard).ok, isFalse);
      expect(candidate.readAsStringSync(), 'keep');
      expect(controller.openedFileContent, 'keep');
    },
  );

  test(
    'a dirty buffer survives reopening after checkout changed its disk base',
    () async {
      _initGit(a, 'main');
      _git(a, ['checkout', '-qb', 'other']);
      final first = _file(a)..writeAsStringSync('other');
      _git(a, ['commit', '-qam', 'other']);
      _git(a, ['checkout', '-q', 'main']);
      final second = _file(a, 'another.txt')..writeAsStringSync('another');
      await controller.openFile(first.path);
      controller.updateOpenedFileContent('mine');
      await controller.openFile(second.path);
      expect((await controller.gitCheckoutBranch('other')).ok, isTrue);
      await controller.openFile(first.path);
      expect(controller.openedFileContent, 'mine');
      expect(utf8.decode(controller.openedFileConflict!.disk!), 'other');
      await controller.saveOpenedFile();
      expect(controller.writes, isEmpty);
      expect(first.readAsStringSync(), 'other');
    },
  );

  test(
    'retargeting a symlink to a file with equal bytes blocks Save',
    () async {
      final first = _file(a)..writeAsStringSync('same');
      final second = _file(a, 'second.txt')..writeAsStringSync('same');
      final link = Link('${a.path}/link.txt')..createSync(first.path);
      await controller.openFile(link.path);
      controller.updateOpenedFileContent('draft');
      link.updateSync(second.path);
      await controller.saveOpenedFile();
      expect(controller.writes, isEmpty);
      expect(controller.openedFileConflict, isNotNull);
      expect(first.readAsStringSync(), 'same');
      expect(second.readAsStringSync(), 'same');
    },
    skip: Platform.isWindows ? 'Requires POSIX symlink semantics' : false,
  );

  test('server-only files are checked against the current server bytes before Save', () async {
    final file = _file(a);
    final uri = pathToFileUri(file.path);
    controller.serverFiles[uri] = 'server original';
    await controller.openFile(uri);
    expect(controller.openedFileContent, 'server original');
    controller.updateOpenedFileContent('my first edit');
    await controller.saveOpenedFile();
    expect(controller.serverFiles[uri], 'my first edit');
    expect(file.existsSync(), isFalse);

    controller.serverFiles[uri] = 'external remote edit';
    controller.updateOpenedFileContent('my next edit');
    await controller.saveOpenedFile();
    expect(controller.writes, ['my first edit']);
    expect(controller.serverFiles[uri], 'external remote edit');
    expect(controller.openedFileContent, 'my next edit');
    expect(
      utf8.decode(controller.openedFileConflict!.disk!),
      'external remote edit',
    );
  });

  testWidgets('the Staged and Changes rows open their corresponding diff', (
    tester,
  ) async {
    _initGit(a, 'HEAD');
    _file(a).writeAsStringSync('STAGED');
    _git(a, ['add', '--', 'same.txt']);
    _file(a).writeAsStringSync('WORKING');
    backend.publishVcs(backend.watches.last.id, a, includeRepoPath: false);
    await tester.runAsync(
      () => pumpUntil(
        () =>
            controller.vcsState.stagedChanges.isNotEmpty &&
            controller.vcsState.workingChanges.isNotEmpty,
      ),
    );
    await pumpPanel(tester, InspectorTab.git);

    Future<void> tapChangeRow(int index) async {
      await tester.runAsync(() async {
        final row = find.text('same.txt').at(index);
        await tester.ensureVisible(row);
        await tester.tap(row);
        await controller.lastGitDiff;
      });
      await tester.pump();
    }

    await tapChangeRow(0);
    expect(find.text('STAGED'), findsOneWidget);
    expect(find.text('WORKING'), findsNothing);
    await tester.tap(find.byIcon(Symbols.close_rounded).last);
    await tester.pump();
    await tapChangeRow(1);
    expect(find.text('WORKING'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a file line comment stays with the chat where it was started', (
    tester,
  ) async {
    final file = _file(a)..writeAsStringSync('first line');
    await tester.runAsync(() async {
      await controller.selectConversation('first');
      await controller.openFile(file.path);
    });
    controller.setDraftText('first', 'Explain this');
    controller.setDraftText('second', 'Other draft');
    await pumpPanel(tester, InspectorTab.files);
    await tester.tap(find.byTooltip('Comment on line 1'));
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, 'Comment on line 1 for agent…'),
      'why here?',
    );
    await tester.runAsync(() => controller.selectConversation('second'));
    await tester.pump();
    await tester.tap(find.text('Add'));
    await tester.pump();
    expect(
      controller.getDraftText('first'),
      'Explain this\n@${file.path}#L1 why here?',
    );
    expect(controller.getDraftText('second'), 'Other draft');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a cleared full-text search never shows old matches', (
    tester,
  ) async {
    _file(a).writeAsStringSync('needle\n');
    await pumpPanel(tester, InspectorTab.files);
    await tester.tap(
      find.byTooltip('Filename search (click for full-text grep)'),
    );
    await tester.pump();
    final finder = find.widgetWithText(
      TextField,
      'Grep text across workspace…',
    );
    await tester.enterText(finder, 'needle');
    final field = tester.widget<TextField>(finder);
    await tester.runAsync(() async {
      field.onSubmitted!('needle');
      field.controller!.clear();
      field.onChanged!('');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    expect(find.text('same.txt:1'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Ctrl+S saves the focused editor and Ctrl+F focuses file search',
    (tester) async {
      final file = _file(a)..writeAsStringSync('original');
      await tester.runAsync(() => controller.openFile(file.path));
      await pumpPanel(tester, InspectorTab.files);
      await tester.tap(find.text('Edit'));
      await tester.pump();
      final editor = find.byWidgetPredicate(
        (widget) =>
            widget is TextField && widget.controller is CodeEditingController,
      );
      await tester.enterText(editor, 'edited');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await pumpWidgetUntil(tester, () => controller.writes.isNotEmpty);
      expect(file.readAsStringSync(), 'edited');
      expect(controller.writes, ['edited']);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      final findField = tester.widget<TextField>(
        find.widgetWithText(TextField, 'Find in file…'),
      );
      expect(findField.focusNode!.hasFocus, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Review fits 340 px and image Revert requires a binary snapshot',
    (tester) async {
      final image = _file(a, 'picture.png');
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==',
      );
      image.writeAsBytesSync(png);
      final longName = _file(
        a,
        'a-long-file-name-that-would-overflow-in-a-narrow-review-panel.txt',
      );
      longName.writeAsStringSync('new\n');
      controller.diffs = [
        {'uri': image.uri.toString(), 'hasModelEdited': true},
        {
          'uri': longName.uri.toString(),
          'originalContent': 'old\n',
          'modifiedContent': 'new\n',
        },
      ];
      await tester.runAsync(() async {
        await controller.selectConversation('review');
        await controller.refreshActiveDiffs();
      });
      await pumpPanel(tester, InspectorTab.diffs, width: 340);
      await pumpWidgetUntil(
        tester,
        () =>
            tester
                .widget<VisualImageDiffCard>(find.byType(VisualImageDiffCard))
                .afterBytes !=
            null,
      );
      final card = tester.widget<VisualImageDiffCard>(
        find.byType(VisualImageDiffCard),
      );
      expect(card.beforeUnavailable, isTrue);
      expect(card.afterBytes, png);
      expect(card.onRevertFile, isNull);
      expect(
        await tester.runAsync(
          () => controller.revertFileDiff(controller.activeDiffs.first),
        ),
        isFalse,
      );
      expect(image.readAsBytesSync(), png);

      await tester.tap(find.byTooltip('Expand all lines'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    '_runWorkingTreeGit ignores stale completions and preserves newer workspace busy ownership after switching workspaces',
    () async {
      _initGit(a, 'A');
      _initGit(b, 'B');
      final bFile = _file(b)..writeAsStringSync('B edited');
      final pullA = Completer<({bool ok, String output})>();
      final pullB = Completer<({bool ok, String output})>();
      final firstPullEntered = Completer<void>();
      controller.debugGitRootRunner = (path) async {
        // Make a workspace switch before the Git runner observable.
        await Future<void>.delayed(Duration.zero);
        return ProcessResult(0, 0, '$path\n', '');
      };
      var calls = 0;
      controller.debugGitRunner = (_, _) {
        if (calls++ == 0) {
          firstPullEntered.complete();
          return pullA.future;
        }
        return pullB.future;
      };

      final firstPull = controller.gitPull();
      expect(controller.gitWorkingTreeBusy, isTrue);
      await firstPullEntered.future;

      await controller.openWorkspace(b.path);
      expect(controller.gitWorkingTreeBusy, isFalse);
      await controller.openFile(bFile.path);

      final secondPull = controller.gitPull();
      expect(controller.gitWorkingTreeBusy, isTrue);

      pullA.complete((ok: true, output: 'pulled a'));
      expect((await firstPull).ok, isFalse);
      expect(controller.gitWorkingTreeBusy, isTrue);
      expect(controller.openedFileContent, 'B edited');

      pullB.complete((ok: true, output: 'pulled b'));
      expect((await secondPull).ok, isTrue);
      expect(controller.gitWorkingTreeBusy, isFalse);
      expect(calls, 2);
    },
  );

  test(
    'gitChangeDiff refuses files reached through a symlinked parent directory',
    () async {
      _initGit(a, 'HEAD\n');
      final outside = Directory('${root.path}/outside')..createSync();
      File('${outside.path}/secret.txt').writeAsStringSync('secret-contents');
      Link('${a.path}/linked-dir').createSync(outside.path);
      backend.publishVcs(backend.watches.last.id, a);
      await pumpUntil(
        () =>
            controller.vcsState.stagedChanges.isNotEmpty &&
            controller.vcsState.workingChanges.isNotEmpty,
      );

      final diff = await controller.gitChangeDiff(
        controller.vcsState,
        const VcsChangeItem(path: 'linked-dir/secret.txt', status: 'M'),
      );
      expect(diff, isNull);
    },
    skip: Platform.isWindows ? 'Requires POSIX symlink semantics' : false,
  );

  testWidgets(
    '_showQuickCommitDialog resets committing state and reports errors when gitCommit fails or throws',
    (tester) async {
      final doc = _file(a)..writeAsStringSync('new\n');
      controller.diffs = [
        {
          'uri': doc.uri.toString(),
          'originalContent': 'old\n',
          'modifiedContent': 'new\n',
        },
      ];
      await tester.runAsync(() async {
        await controller.selectConversation('review');
        await controller.refreshActiveDiffs();
      });
      await pumpPanel(tester, InspectorTab.diffs);
      await tester.pump();

      await tester.tap(find.text('Commit'));
      await tester.pump();
      expect(find.text('Commit Changes'), findsOneWidget);

      final message = find.widgetWithText(TextField, 'Enter commit message…');
      await tester.enterText(message, 'fix: handle commit errors');
      await tester.pump();
      final input = tester.widget<InputDecorator>(
        find.descendant(of: message, matching: find.byType(InputDecorator)),
      );
      expect(input.isFocused, isTrue);
      expect(
        input.decoration.focusedBorder?.borderSide.color,
        Theme.of(tester.element(message)).colorScheme.primary,
      );
      controller.failCommit = true;
      controller.holdCommit = Completer<void>();

      final dialogCommit = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(FilledButton),
      );
      final dialogCancel = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(TextButton, 'Cancel'),
      );
      await tester.tap(dialogCommit);
      await tester.pump();
      expect(tester.widget<TextButton>(dialogCancel).onPressed, isNull);

      controller.holdCommit!.complete();
      await tester.pump();
      expect(find.text('Commit Changes'), findsOneWidget);
      expect(tester.widget<TextButton>(dialogCancel).onPressed, isNotNull);
      expect(find.textContaining('commit rejected'), findsOneWidget);

      controller.holdCommit = null;
      controller.failCommit = false;
      controller.throwFromGitCommit = true;
      await tester.tap(dialogCommit);
      await tester.pump();
      expect(find.text('Commit Changes'), findsOneWidget);
      expect(tester.widget<TextButton>(dialogCancel).onPressed, isNotNull);
      expect(find.textContaining('unexpected commit throw'), findsOneWidget);

      controller.throwFromGitCommit = false;
      await tester.tap(dialogCommit);
      await tester.pump();
      expect(find.text('Commit Changes'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'InspectorPanel syncs _editorCtrl across opened file switches via controller listener outside build()',
    (tester) async {
      final first = _file(a, 'first.dart')..writeAsStringSync('first content');
      final second = _file(a, 'second.py')..writeAsStringSync('second content');
      await tester.runAsync(() => controller.openFile(first.path));
      await pumpPanel(tester, InspectorTab.files);
      await tester.tap(find.text('Edit'));
      await tester.pump();

      TextField editorField() => tester.widget<TextField>(
        find.byWidgetPredicate(
          (widget) =>
              widget is TextField && widget.controller is CodeEditingController,
        ),
      );

      expect(editorField().controller!.text, 'first content');
      expect(
        (editorField().controller as CodeEditingController).language,
        'dart',
      );

      await tester.runAsync(() => controller.openFile(second.path));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(editorField().controller!.text, 'second content');
      expect(
        (editorField().controller as CodeEditingController).language,
        'python',
      );

      first.writeAsStringSync('reloaded first');
      await tester.runAsync(() => controller.openFile(first.path));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(editorField().controller!.text, 'reloaded first');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => controller.openFile(second.path));
      expect(tester.takeException(), isNull);
    },
  );
}
