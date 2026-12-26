import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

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

  final writes = <String>[];
  List<Map<String, dynamic>> diffs = [];
  List<int>? remoteBytes;
  Completer<void>? readStarted;
  Completer<void>? releaseRead;
  Completer<void>? writeStarted;
  Completer<void>? releaseWrite;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) async {
    final data = <String, dynamic>{};
    switch (method) {
      case 'ReadFile':
        readStarted?.complete();
        await releaseRead?.future;
        if (remoteBytes case final bytes?) {
          data['content'] = base64.encode(bytes);
        }
      case 'WriteFile':
        final text = body['content'] as String;
        writes.add(text);
        writeStarted?.complete();
        await releaseWrite?.future;
        File.fromUri(Uri.parse(body['uri'] as String)).writeAsStringSync(text);
      case 'GetTrajectoryFileDiffs':
        data['diffs'] = diffs;
    }
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': data,
        },
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  late _Backend backend;
  late AgyController ctrl;
  late File file;
  late String uri;
  const latin1Bytes = [0x63, 0x61, 0x66, 0xE9, 0x0A];
  const bom = [0xEF, 0xBB, 0xBF];

  setUp(() async {
    workspace = Directory.systemTemp.createTempSync('agy-editor-encoding-');
    addTearDown(() => workspace.deleteSync(recursive: true));
    backend = _Backend(workspace);
    ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(workspace.path);
    file = File.fromUri(workspace.uri.resolve('sample.txt'));
    uri = file.uri.toString();
  });

  test('saving latin1 file is refused', () async {
    file.writeAsBytesSync(latin1Bytes);
    await ctrl.openFile(uri);
    expect(ctrl.openedFileReadOnlyEncoding, isTrue);
    expect(ctrl.openedFileContent, 'caf\uFFFD\n');
    ctrl.updateOpenedFileContent('cafX\n');
    expect(ctrl.openedFileDirty, isFalse);
    await ctrl.saveOpenedFile();
    expect(file.readAsBytesSync(), latin1Bytes);
    expect(backend.writes, isEmpty);
  });

  test('typing and deleting a character leaves the file clean', () async {
    const orig = 'original\n';
    file.writeAsStringSync(orig);
    await ctrl.openFile(uri);
    ctrl.updateOpenedFileContent('${orig}x');
    expect(ctrl.isFileDirty(uri), isTrue);
    ctrl.updateOpenedFileContent(orig);
    expect(ctrl.isFileDirty(uri), isFalse);
  });

  test('clean comparison and saving preserve the BOM and CRLF', () async {
    const orig = 'first\r\nsecond\r\n';
    file.writeAsBytesSync([...bom, ...utf8.encode(orig)]);
    await ctrl.openFile(uri);
    expect(ctrl.openedFileContent, orig);
    expect(ctrl.openedFileReadOnlyEncoding, isFalse);
    ctrl.updateOpenedFileContent('${orig}x');
    ctrl.updateOpenedFileContent(orig);
    expect(ctrl.isFileDirty(uri), isFalse);
    ctrl.updateOpenedFileContent('changed\r\nsecond\r\n');
    await ctrl.saveOpenedFile();
    expect(file.readAsBytesSync(), [
      ...bom,
      ...utf8.encode('changed\r\nsecond\r\n'),
    ]);
    ctrl.updateOpenedFileContent('other\r\nsecond\r\n');
    ctrl.updateOpenedFileContent('changed\r\nsecond\r\n');
    expect(ctrl.isFileDirty(uri), isFalse);
  });

  test(
    'discardOpenedFileEdits restores disk content and clears dirty',
    () async {
      file.writeAsStringSync('initial');
      await ctrl.openFile(uri);
      ctrl.updateOpenedFileContent('edited');
      file.writeAsStringSync('external');
      await ctrl.saveOpenedFile();
      expect(ctrl.openedFileConflict, isNotNull);
      expect(await ctrl.discardOpenedFileEdits(), isTrue);
      expect(ctrl.openedFileContent, 'external');
      expect(ctrl.openedFileDirty, isFalse);
      expect(ctrl.openedFileConflict, isNull);
      expect(file.readAsStringSync(), 'external');
      expect(backend.writes, isEmpty);
    },
  );

  test('discard keeps edits when disk could not be read', () async {
    file.writeAsStringSync('initial');
    await ctrl.openFile(uri);
    ctrl.updateOpenedFileContent('edited');
    file.deleteSync();
    Directory(file.path).createSync();
    final nested = File('${file.path}${Platform.pathSeparator}keep.txt')
      ..writeAsStringSync('disk');
    expect(await ctrl.discardOpenedFileEdits(), isFalse);
    expect(ctrl.openedFileContent, 'edited');
    expect(ctrl.openedFileDirty, isTrue);
    expect(nested.readAsStringSync(), 'disk');
    expect(backend.writes, isEmpty);
  });

  test('discard cannot apply after an in-flight read changes tabs', () async {
    backend.remoteBytes = utf8.encode('remote');
    await ctrl.openFile(uri);
    ctrl.updateOpenedFileContent('unsaved');
    backend.readStarted = Completer<void>();
    backend.releaseRead = Completer<void>();
    final discard = ctrl.discardOpenedFileEdits();
    await backend.readStarted!.future;
    final second = File.fromUri(workspace.uri.resolve('second.txt'))
      ..writeAsStringSync('local');
    await ctrl.openFile(second.uri.toString());
    ctrl.updateOpenedFileContent('another edit');
    backend.releaseRead!.complete();
    expect(await discard, isFalse);
    expect(ctrl.openedFileUri, second.uri.toString());
    expect(ctrl.openedFileContent, 'another edit');
    expect(ctrl.isFileDirty(uri), isTrue);
    expect(file.existsSync(), isFalse);
    expect(backend.writes, isEmpty);
  });

  test(
    'discard prefers a local file that arrives during the server read',
    () async {
      backend.remoteBytes = utf8.encode('remote');
      await ctrl.openFile(uri);
      ctrl.updateOpenedFileContent('unsaved');
      backend.readStarted = Completer<void>();
      backend.releaseRead = Completer<void>();
      final discard = ctrl.discardOpenedFileEdits();
      await backend.readStarted!.future;
      file.writeAsBytesSync(latin1Bytes);
      backend.releaseRead!.complete();
      expect(await discard, isTrue);
      expect(ctrl.openedFileContent, 'caf\uFFFD\n');
      expect(ctrl.openedFileReadOnlyEncoding, isTrue);
      expect(ctrl.openedFileDirty, isFalse);
      expect(file.readAsBytesSync(), latin1Bytes);
      expect(backend.writes, isEmpty);
    },
  );

  test(
    'a valid comparison does not permit overwriting newer disk bytes',
    () async {
      file.writeAsStringSync('initial');
      await ctrl.openFile(uri);
      ctrl.updateOpenedFileContent('edited');
      file.writeAsStringSync('external');
      await ctrl.saveOpenedFile();
      final conflict = ctrl.openedFileConflict!;
      file.writeAsBytesSync(latin1Bytes);
      ctrl.keepOpenedFileEditsAfterComparison(uri, conflict);
      await ctrl.saveOpenedFile();
      expect(file.readAsBytesSync(), latin1Bytes);
      expect(ctrl.openedFileConflict, isNotNull);
      ctrl.keepOpenedFileEditsAfterComparison(uri, ctrl.openedFileConflict!);
      expect(ctrl.openedFileConflict, isNotNull);
      await ctrl.saveOpenedFile();
      expect(backend.writes, isEmpty);
      expect(file.readAsBytesSync(), latin1Bytes);
    },
  );

  test(
    'typing back to the old base during a write keeps the newer edit',
    () async {
      file.writeAsStringSync('initial');
      await ctrl.openFile(uri);
      ctrl.updateOpenedFileContent('saved');
      backend.writeStarted = Completer<void>();
      backend.releaseWrite = Completer<void>();
      final save = ctrl.saveOpenedFile();
      await backend.writeStarted!.future;
      ctrl.updateOpenedFileContent('initial');
      backend.releaseWrite!.complete();
      await save;
      expect(file.readAsStringSync(), 'saved');
      expect(ctrl.openedFileContent, 'initial');
      expect(ctrl.openedFileDirty, isTrue);
      ctrl.updateOpenedFileContent('saved');
      expect(ctrl.openedFileDirty, isFalse);
    },
  );

  for (final (label, prefix, visiblePrefix) in [
    ('exactly one BOM', '\uFEFF', ''),
    ('a second U+FEFF', '\uFEFF\uFEFF', '\uFEFF'),
    ('the deletion of the BOM', '', ''),
  ]) {
    test('a concurrent save preserves $label in the newer edit', () async {
      file.writeAsStringSync('initial');
      await ctrl.openFile(uri);
      ctrl.updateOpenedFileContent('\uFEFFfirst');
      backend.writeStarted = Completer<void>();
      backend.releaseWrite = Completer<void>();
      final firstSave = ctrl.saveOpenedFile();
      await backend.writeStarted!.future;
      ctrl.updateOpenedFileContent('${prefix}second');
      backend.releaseWrite!.complete();
      await firstSave;
      expect(file.readAsBytesSync(), [...bom, ...utf8.encode('first')]);
      expect(ctrl.openedFileDirty, isTrue);
      final displayed = ctrl.openedFileContent;
      backend.writeStarted = null;
      backend.releaseWrite = null;
      await ctrl.saveOpenedFile();
      expect(file.readAsBytesSync(), utf8.encode('${prefix}second'));
      expect(displayed, '${visiblePrefix}second');
      expect(ctrl.openedFileDirty, isFalse);
    });
  }

  test('a removed BOM stays dirty when the compared text matches', () async {
    file.writeAsStringSync('initial');
    await ctrl.openFile(uri);
    ctrl.updateOpenedFileContent('\uFEFFfirst');
    backend.writeStarted = Completer<void>();
    backend.releaseWrite = Completer<void>();
    final firstSave = ctrl.saveOpenedFile();
    await backend.writeStarted!.future;
    ctrl.updateOpenedFileContent('second');
    backend.releaseWrite!.complete();
    await firstSave;
    backend.writeStarted = null;
    backend.releaseWrite = null;

    final external = utf8.encode('\uFEFFsecond');
    file.writeAsBytesSync(external);
    await ctrl.saveOpenedFile();
    ctrl.keepOpenedFileEditsAfterComparison(uri, ctrl.openedFileConflict!);

    expect(ctrl.openedFileConflict, isNull);
    expect(ctrl.openedFileDirty, isTrue);
    expect(ctrl.openedFileContent, 'second');
    expect(backend.writes, ['\uFEFFfirst']);
    expect(file.readAsBytesSync(), external);
    await ctrl.saveOpenedFile();
    expect(file.readAsBytesSync(), utf8.encode('second'));
    expect(ctrl.openedFileDirty, isFalse);
  });

  test('keeping byte-identical edits clears dirty and hides one BOM', () async {
    file.writeAsStringSync('initial');
    await ctrl.openFile(uri);
    const edited = '\uFEFF\uFEFFsecond';
    ctrl.updateOpenedFileContent(edited);
    file.writeAsStringSync(edited);
    await ctrl.saveOpenedFile();
    ctrl.keepOpenedFileEditsAfterComparison(uri, ctrl.openedFileConflict!);

    expect(ctrl.openedFileConflict, isNull);
    expect(ctrl.openedFileDirty, isFalse);
    expect(ctrl.openedFileContent, '\uFEFFsecond');
    expect(backend.writes, isEmpty);
    expect(file.readAsBytesSync(), utf8.encode(edited));
  });

  Future<FileDiffItem> loadDiff(File target, String original) async {
    backend.diffs = [
      {'uri': target.uri.toString(), 'originalContent': original},
    ];
    await ctrl.selectConversation('editor-audit');
    await ctrl.refreshActiveDiffs();
    return ctrl.activeDiffs.single;
  }

  test('revert of deleted binary file is refused', () async {
    final binary = File.fromUri(workspace.uri.resolve('sample.db'));
    final diff = await loadDiff(binary, '');
    expect(await ctrl.revertFileDiff(diff), isFalse);
    expect(binary.existsSync(), isFalse);
  });

  test('revert of damaged text leaves a newly arrived file intact', () async {
    final diff = await loadDiff(file, 'caf\uFFFD\n');
    expect(await ctrl.revertFileDiff(diff), isFalse);
    expect(file.existsSync(), isFalse);
    file.writeAsBytesSync(latin1Bytes);
    expect(await ctrl.revertFileDiff(diff), isFalse);
    expect(file.readAsBytesSync(), latin1Bytes);
  });
}
