import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/git_process.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/workspace_page.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Backend extends FakeNativeBackend {
  _Backend(Directory workspace)
    : super(
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: ClientSettings(
          activeWorkspaceUri: workspace.uri.toString(),
          autoStartServer: false,
        ),
      );

  String? vcsWatch;
  Future<void> Function(String)? writeFile;

  @override
  void startStream(
    String id,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'WatchVersionControlState') vcsWatch = id;
  }

  void publishVcs(Directory repo) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': vcsWatch!,
          'payload': {
            'state': {
              'repoPath': repo.path,
              'workingDirectoryChanges': [
                {'path': 'tracked.txt', 'status': 'M'},
              ],
            },
          },
        },
      ),
    );
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) async {
    if (method == 'WriteFile') {
      final write = writeFile;
      if (write == null) {
        throw StateError('The test never saves over an external change');
      }
      await write(body['content'] as String);
    }
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': <String, dynamic>{},
        },
      ),
    );
  }
}

class _Controller extends HermeticTestController {
  _Controller(_Backend backend) : super(backend: backend);

  @override
  Future<List<({String name, bool isCurrent})>> gitListBranches() async => [];

  @override
  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) async => [];

  void refreshOpenedFile(String content) {
    workspaceController.openedFileContent = content;
    notifyListeners();
  }
}

class _EmptyGitProcess extends Fake implements Process {
  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  Future<int> get exitCode async => 0;
}

void main() {
  late Directory workspace;
  late File file;
  late _Backend backend;
  late AgyController ctrl;

  setUp(() async {
    workspace = Directory.systemTemp.createTempSync('agy-editor-discard-');
    file = File.fromUri(workspace.uri.resolve('tracked.txt'));
    addTearDown(() => workspace.deleteSync(recursive: true));
    backend = _Backend(workspace);
    ctrl = _Controller(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(workspace.path);
  });

  Future<void> git(List<String> args) async {
    final result = await Process.run(
      'git',
      args,
      workingDirectory: workspace.path,
      environment: {
        ...hermeticGitEnvironment,
        'HOME': workspace.path,
        'XDG_CONFIG_HOME': workspace.path,
      },
    );
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }

  Future<void> pumpPanel(WidgetTester tester, InspectorTab tab) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: InspectorPanel(
            controller: ctrl,
            activeTab: tab,
            onTabChanged: (_) {},
            onClose: () {},
            onToggleExpandWidth: () {},
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> waitFor(WidgetTester tester, bool Function() condition) async {
    final elapsed = Stopwatch()..start();
    while (!condition() && elapsed.elapsed < const Duration(seconds: 10)) {
      // Let actual filesystem work complete while advancing widget frames.
      await tester.runAsync(() => workspace.stat());
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(condition(), isTrue);
  }

  Future<void> withTrackedFile(
    WidgetTester tester,
    Future<void> Function() body, {
    List<int>? indexBytes,
  }) => withGitProcessStarter(
    () async {
      await tester.runAsync(() async {
        await git(['init', '-q']);
        if (indexBytes == null) {
          file.writeAsStringSync('index');
        } else {
          file.writeAsBytesSync(indexBytes);
        }
        await git(['add', '--', 'tracked.txt']);
        file.writeAsStringSync('unsaved disk change');
        await ctrl.openFile(file.uri.toString());
        backend.publishVcs(workspace);
      });
      await pumpPanel(tester, InspectorTab.git);
      final discard = find.byTooltip('Discard changes');
      expect(discard, findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(discard);
      });
      final prompt = find.text('Discard changes in tracked.txt?');
      await waitFor(tester, () => prompt.evaluate().isNotEmpty);
      expect(prompt, findsOneWidget);
      await body();
    },
    (executable, arguments, {workingDirectory, environment}) async {
      if (arguments.contains('worktree') && arguments.contains('list')) {
        return _EmptyGitProcess();
      }
      return Process.start(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        environment: {
          ...?environment,
          ...hermeticGitEnvironment,
          'HOME': workspace.path,
          'XDG_CONFIG_HOME': workspace.path,
        },
      );
    },
  );

  testWidgets('discard of tracked file asks for confirmation', (tester) async {
    await withTrackedFile(tester, () async {
      expect(file.readAsStringSync(), 'unsaved disk change');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      final undo = find.widgetWithIcon(IconButton, Icons.undo_rounded);
      await waitFor(
        tester,
        () => tester.widget<IconButton>(undo).onPressed != null,
      );
      expect(file.readAsStringSync(), 'unsaved disk change');
    });
  });

  testWidgets(
    'tracked discard refuses bytes that changed during confirmation',
    (tester) async {
      await withTrackedFile(tester, () async {
        const newer = [0x63, 0x61, 0x66, 0xE9, 0x0A];
        file.writeAsBytesSync(newer);
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
        final failure = find.textContaining(
          'File contents changed during discard',
        );
        await waitFor(tester, () => failure.evaluate().isNotEmpty);
        expect(file.readAsBytesSync(), newer);
      });
    },
  );

  testWidgets('confirmed tracked discard refreshes encoding and exact bytes', (
    tester,
  ) async {
    const indexBytes = [0x63, 0x61, 0x66, 0xE9, 0x0A];
    await withTrackedFile(tester, () async {
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      await waitFor(tester, () => ctrl.openedFileReadOnlyEncoding);
      expect(file.readAsBytesSync(), indexBytes);
      expect(ctrl.openedFileContent, 'caf\uFFFD\n');
      expect(ctrl.openedFileDirty, isFalse);
    }, indexBytes: indexBytes);
  });

  Finder codeEditor() => find.byWidgetPredicate(
    (widget) =>
        widget is TextField && widget.controller is CodeEditingController,
  );

  testWidgets('a concurrent save keeps the code editor and caret in sync', (
    tester,
  ) async {
    file.writeAsStringSync('initial');
    await tester.runAsync(() => ctrl.openFile(file.uri.toString()));
    await pumpPanel(tester, InspectorTab.files);
    await tester.tap(find.text('Edit'));
    await tester.pump();
    await tester.enterText(codeEditor(), '\uFEFFfirst');
    expect(ctrl.openedFileContent, '\uFEFFfirst');

    final writeStarted = Completer<void>();
    final releaseWrite = Completer<void>();
    backend.writeFile = (text) async {
      writeStarted.complete();
      await releaseWrite.future;
      file.writeAsStringSync(text);
    };
    await tester.runAsync(() async {
      unawaited(ctrl.saveOpenedFile());
    });
    await waitFor(tester, () => writeStarted.isCompleted);
    await tester.enterText(codeEditor(), '\uFEFF\uFEFFsecond');
    final editor = tester.widget<TextField>(codeEditor()).controller!;
    editor.selection = const TextSelection.collapsed(offset: 4);
    releaseWrite.complete();
    await waitFor(tester, () => !ctrl.savingOpenedFile);

    expect(ctrl.openedFileDirty, isTrue);
    expect(ctrl.openedFileContent, '\uFEFFsecond');
    expect(editor.text, ctrl.openedFileContent);
    expect(editor.selection, const TextSelection.collapsed(offset: 3));

    backend.writeFile = (text) async => file.writeAsStringSync(text);
    await tester.runAsync(() async {
      unawaited(ctrl.saveOpenedFile());
    });
    await waitFor(tester, () => !ctrl.savingOpenedFile);
    expect(file.readAsBytesSync(), utf8.encode('\uFEFF\uFEFFsecond'));
    expect(ctrl.openedFileDirty, isFalse);
    expect(editor.text, '\uFEFFsecond');
  });

  for (final (label, edit, external, displayed) in [
    ('a removed BOM', 'second', '\uFEFFexternal', 'second'),
    ('a second U+FEFF', '\uFEFF\uFEFFsecond', 'external', '\uFEFFsecond'),
  ]) {
    testWidgets('Allow replacing disk version preserves $label', (
      tester,
    ) async {
      file.writeAsStringSync('initial');
      await tester.runAsync(() => ctrl.openFile(file.uri.toString()));
      await pumpPanel(tester, InspectorTab.files);
      await tester.tap(find.text('Edit'));
      await tester.pump();
      await tester.enterText(codeEditor(), '\uFEFFfirst');

      final writes = <String>[];
      final writeStarted = Completer<void>();
      final releaseWrite = Completer<void>();
      backend.writeFile = (text) async {
        writes.add(text);
        writeStarted.complete();
        await releaseWrite.future;
        file.writeAsStringSync(text);
      };
      await tester.runAsync(() async {
        unawaited(ctrl.saveOpenedFile());
      });
      await waitFor(tester, () => writeStarted.isCompleted);
      await tester.enterText(codeEditor(), edit);
      final editor = tester.widget<TextField>(codeEditor()).controller!;
      editor.selection = TextSelection.collapsed(
        offset: 3 + edit.length - displayed.length,
      );
      releaseWrite.complete();
      await waitFor(tester, () => !ctrl.savingOpenedFile);
      expect(file.readAsBytesSync(), utf8.encode('\uFEFFfirst'));
      expect(editor.text, displayed);
      const caret = TextSelection.collapsed(offset: 3);
      expect(editor.selection, caret);

      backend.writeFile = (text) async {
        writes.add(text);
        file.writeAsStringSync(text);
      };
      file.writeAsStringSync(external);
      await tester.runAsync(ctrl.saveOpenedFile);
      await tester.pump();
      expect(ctrl.openedFileConflict, isNotNull);
      await tester.tap(find.text('File changed on disk · Compare'));
      await tester.pump();
      await tester.tap(find.text('Allow replacing disk version'));
      await waitFor(tester, () => ctrl.openedFileConflict == null);
      expect(file.readAsBytesSync(), utf8.encode(external));
      expect(writes, ['\uFEFFfirst']);
      expect(ctrl.openedFileDirty, isTrue);
      expect(editor.text, displayed);
      expect(editor.selection, caret);

      await tester.runAsync(ctrl.saveOpenedFile);
      await tester.pumpAndSettle();
      expect(file.readAsBytesSync(), utf8.encode(edit));
      expect(writes, ['\uFEFFfirst', edit]);
      expect(ctrl.openedFileDirty, isFalse);
      expect(editor.text, displayed);
      expect(editor.selection, caret);
    });
  }

  Future<void> openConflict(WidgetTester tester, {bool editing = false}) async {
    await tester.runAsync(() async {
      file.writeAsStringSync('initial');
      await ctrl.openFile(file.uri.toString());
      ctrl.updateOpenedFileContent('my changes');
      file.writeAsStringSync('external');
      await ctrl.saveOpenedFile();
    });
    await pumpPanel(tester, InspectorTab.files);
    if (editing) {
      await tester.tap(find.text('Edit'));
      await tester.pump();
      expect(codeEditor(), findsOneWidget);
    }
    await tester.tap(find.text('File changed on disk · Compare'));
    await tester.pump();
    expect(find.text('Use disk version'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('Use disk version reloads the newest bytes in read-only mode', (
    tester,
  ) async {
    await openConflict(tester, editing: true);
    const newer = [0x63, 0x61, 0x66, 0xE9, 0x0A];
    file.writeAsBytesSync(newer);
    await tester.runAsync(() => tester.tap(find.text('Use disk version')));
    await waitFor(tester, () => ctrl.openedFileReadOnlyEncoding);
    expect(ctrl.openedFileContent, 'caf\uFFFD\n');
    expect(ctrl.openedFileDirty, isFalse);
    expect(ctrl.openedFileConflict, isNull);
    expect(find.text('Not UTF-8, editing disabled'), findsOneWidget);
    expect(find.text('Edit'), findsNothing);
    expect(codeEditor(), findsNothing);
    expect(file.readAsBytesSync(), newer);
  });

  testWidgets('a conflict dialog cannot discard a different tab', (
    tester,
  ) async {
    await openConflict(tester);
    final other = File.fromUri(workspace.uri.resolve('other.txt'))
      ..writeAsStringSync('other');
    await tester.runAsync(() async {
      await ctrl.openFile(other.uri.toString());
      ctrl.updateOpenedFileContent('another edit');
    });
    await tester.tap(find.text('Use disk version'));
    await tester.pumpAndSettle();
    expect(ctrl.openedFileUri, other.uri.toString());
    expect(ctrl.openedFileContent, 'another edit');
    expect(ctrl.isFileDirty(other.uri.toString()), isTrue);
    expect(ctrl.isFileDirty(file.uri.toString()), isTrue);
    expect(file.readAsStringSync(), 'external');
    expect(other.readAsStringSync(), 'other');
  });

  testWidgets('returning to Files invalidates a previous conflict dialog', (
    tester,
  ) async {
    await openConflict(tester);
    await pumpPanel(tester, InspectorTab.git);
    await pumpPanel(tester, InspectorTab.files);
    await tester.tap(find.text('Use disk version'));
    await tester.pumpAndSettle();
    expect(ctrl.openedFileContent, 'my changes');
    expect(ctrl.openedFileDirty, isTrue);
    expect(file.readAsStringSync(), 'external');
  });

  testWidgets('closing a dirty tab can cancel or discard editor changes', (
    tester,
  ) async {
    final other = File.fromUri(workspace.uri.resolve('other.txt'))
      ..writeAsStringSync('other');
    await tester.runAsync(() async {
      await ctrl.openFile(other.uri.toString());
    });
    await pumpPanel(tester, InspectorTab.files);
    await tester.runAsync(() async {
      file.writeAsStringSync('initial');
      await ctrl.openFile(file.uri.toString());
      ctrl.updateOpenedFileContent('my changes');
    });
    await tester.pump();
    final close = find.byTooltip('Close tracked.txt');
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.text('Discard editor changes in tracked.txt?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(ctrl.openedFileDirty, isTrue);
    await tester.tap(close);
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('Discard')));
    await waitFor(tester, () => ctrl.openedFileUri == other.uri.toString());
    expect(ctrl.isFileDirty(file.uri.toString()), isFalse);
    expect(file.readAsStringSync(), 'initial');
  });

  testWidgets(
    'InspectorPanel same-file refresh preserves dirty edits without breaking BOM shift or View-to-Edit',
    (tester) async {
      file.writeAsStringSync('initial');
      await tester.runAsync(() => ctrl.openFile(file.uri.toString()));
      await pumpPanel(tester, InspectorTab.files);
      await tester.tap(find.text('Edit'));
      await tester.pump();

      await tester.enterText(codeEditor(), '\uFEFFunsaved edit');
      final editor = tester.widget<TextField>(codeEditor()).controller!;
      editor.selection = const TextSelection.collapsed(offset: 4);
      expect(ctrl.openedFileDirty, isTrue);

      (ctrl as _Controller).refreshOpenedFile('another refresh');
      await tester.pump();
      expect(editor.text, '\uFEFFunsaved edit');
      expect(editor.selection, const TextSelection.collapsed(offset: 4));

      (ctrl as _Controller).refreshOpenedFile('unsaved edit');
      await tester.pump();
      expect(editor.text, 'unsaved edit');
      expect(editor.selection, const TextSelection.collapsed(offset: 3));

      await tester.enterText(codeEditor(), '\uFEFFhello');
      editor.selection = const TextSelection.collapsed(offset: 3);
      await tester.tap(find.text('View'));
      await tester.pump();

      final other = File.fromUri(workspace.uri.resolve('other.txt'))
        ..writeAsStringSync('base');
      await tester.runAsync(() async {
        await ctrl.openFile(other.uri.toString());
        ctrl.updateOpenedFileContent('hello');
      });
      await tester.pump();
      expect(ctrl.openedFileDirty, isTrue);

      await tester.tap(find.text('Edit'));
      await tester.pump();
      expect(editor.text, 'hello');
      expect(editor.selection, const TextSelection.collapsed(offset: -1));
    },
  );

  testWidgets(
    'InspectorPanel Replace preserves dirty edits after same-file refresh',
    (tester) async {
      file.writeAsStringSync('initial');
      await tester.runAsync(() => ctrl.openFile(file.uri.toString()));
      await pumpPanel(tester, InspectorTab.files);
      await tester.tap(find.text('Edit'));
      await tester.pump();

      await tester.enterText(codeEditor(), 'unsaved edit');
      final editor = tester.widget<TextField>(codeEditor()).controller!;
      expect(ctrl.openedFileDirty, isTrue);

      (ctrl as _Controller).refreshOpenedFile('another refresh');
      await tester.pump();
      expect(editor.text, 'unsaved edit');

      await tester.tap(find.byTooltip('Find & Replace in file'));
      await tester.pump();
      await tester.enterText(
        find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == 'Find in file…',
        ),
        'edit',
      );
      await tester.enterText(
        find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == 'Replace with…',
        ),
        'patch',
      );
      await tester.pump();

      await tester.tap(find.text('Replace'));
      await tester.pump();
      expect(editor.text, 'unsaved patch');
      expect(ctrl.openedFileContent, 'unsaved patch');
    },
  );

  testWidgets(
    'InspectorPanel View cycle A -> B -> A -> Edit does not shift BOM offset',
    (tester) async {
      file.writeAsStringSync('initial');
      final other = File.fromUri(workspace.uri.resolve('other.txt'))
        ..writeAsStringSync('other');
      await tester.runAsync(() => ctrl.openFile(file.uri.toString()));
      await pumpPanel(tester, InspectorTab.files);
      await tester.tap(find.text('Edit'));
      await tester.pump();

      await tester.enterText(codeEditor(), '\uFEFFhello');
      final editor = tester.widget<TextField>(codeEditor()).controller!;
      editor.selection = const TextSelection.collapsed(offset: 3);

      await tester.tap(find.text('View'));
      await tester.pump();

      await tester.runAsync(() => ctrl.openFile(other.uri.toString()));
      await tester.pump();

      await tester.runAsync(() => ctrl.openFile(file.uri.toString()));
      (ctrl as _Controller).refreshOpenedFile('hello');
      await tester.pump();

      await tester.tap(find.text('Edit'));
      await tester.pump();
      expect(editor.text, 'hello');
      expect(editor.selection, const TextSelection.collapsed(offset: -1));
    },
  );

  testWidgets(
    'switching controllers with the same openedFileUri resets editor sync state',
    (tester) async {
      file.writeAsStringSync('initial');
      final backend2 = _Backend(workspace);
      final ctrl2 = _Controller(backend2);
      addTearDown(ctrl2.dispose);
      await tester.runAsync(() async {
        await ctrl2.initialize();
        await ctrl2.openWorkspace(workspace.path);
        await ctrl.openFile(file.uri.toString());
        await ctrl2.openFile(file.uri.toString());
      });
      ctrl.updateOpenedFileContent('\uFEFFhello');
      ctrl2.updateOpenedFileContent('hello');

      Widget wrapPanel(AgyController controller) => MaterialApp(
        home: Scaffold(
          body: InspectorPanel(
            controller: controller,
            activeTab: InspectorTab.files,
            onTabChanged: (_) {},
            onClose: () {},
            onToggleExpandWidth: () {},
          ),
        ),
      );

      await tester.pumpWidget(wrapPanel(ctrl));
      await tester.pump();
      await tester.tap(find.text('Edit'));
      await tester.pump();
      final panelEditor = tester.widget<TextField>(codeEditor()).controller!;
      panelEditor.selection = const TextSelection.collapsed(offset: 3);

      await tester.pumpWidget(wrapPanel(ctrl2));
      await tester.pump();
      expect(panelEditor.text, 'hello');
      expect(panelEditor.selection, const TextSelection.collapsed(offset: -1));

      await tester.pumpWidget(wrapPanel(ctrl));
      await tester.pump();
      expect(panelEditor.text, '\uFEFFhello');

      Widget wrapWorkspace(AgyController controller) => MaterialApp(
        home: Scaffold(body: WorkspacePage(controller: controller)),
      );

      await tester.pumpWidget(wrapWorkspace(ctrl));
      await tester.pump();
      final wsEditor = tester
          .widget<TextField>(find.widgetWithText(TextField, '\uFEFFhello'))
          .controller!;
      wsEditor.selection = const TextSelection.collapsed(offset: 3);

      await tester.pumpWidget(wrapWorkspace(ctrl2));
      await tester.pump();
      expect(wsEditor.text, 'hello');
      expect(wsEditor.selection, const TextSelection.collapsed(offset: -1));

      await tester.pumpWidget(wrapWorkspace(ctrl));
      await tester.pump();
      expect(wsEditor.text, '\uFEFFhello');
    },
  );
}
