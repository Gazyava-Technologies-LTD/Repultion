import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/cluster/worktrees.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/controllers/workspace.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/test_controller.dart';

Widget _wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

class _ObservedImageFile implements File {
  _ObservedImageFile(this._file);

  final File _file;
  final pendingStat = Completer<FileStat>();
  int statCalls = 0;
  int lengthCalls = 0;

  @override
  String get path => _file.path;

  @override
  Future<FileStat> stat() {
    statCalls++;
    return pendingStat.future;
  }

  @override
  Future<int> length() async {
    lengthCalls++;
    return 0;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _unsafePaths = [
  r'\\host.invalid\share\a.png',
  '//host.invalid/share/a.png',
  r'/\host.invalid/share/a.png',
  r'\/host.invalid/share/a.png',
  '%2f%5chost.invalid/share/a.png',
  'file://host.invalid/share/b.png',
  'file:////host.invalid/share/b.png',
  'file:///%5chost.invalid/share/b.png',
  'file:///%2Fhost.invalid/share/b.png',
  'file://localhost/%2fhost.invalid/share/b.png',
  '/tmp/a\u0000.png',
  'file:///C:/a\u0000.png',
  'file:///C:/a%00.png',
  r'\\?\C:\photo.png',
];

File _temporaryImage(int size, {String name = 'preview.png'}) {
  final directory = Directory.systemTemp.createTempSync('agy-md-image-');
  addTearDown(() => directory.deleteSync(recursive: true));
  final file = File(p.join(directory.path, name));
  final handle = file.openSync(mode: FileMode.write);
  try {
    handle.truncateSync(size);
  } finally {
    handle.closeSync();
  }
  return file;
}

void main() {
  test('unc and file-host image paths are rejected', () {
    for (final path in _unsafePaths) {
      expect(resolveMarkdownImagePath(path), isNull, reason: path);
    }
    expect(resolveMarkdownImagePath('file:///C:/x.png'), isNotNull);
    expect(resolveMarkdownImagePath('images/relative.png'), isNull);
  });

  test('file URI conversion only accepts local authorities and paths', () {
    for (final path in _unsafePaths) {
      expect(fileUriToPath(path, windows: false), isEmpty, reason: path);
      expect(fileUriToPath(path, windows: true), isEmpty, reason: path);
    }
    expect(fileUriToPath(r'C:\folder\NUL.png', windows: true), isEmpty);
    expect(fileUriToPath('file:///C:/folder/COM1.png', windows: true), isEmpty);
    expect(
      fileUriToPath(r'C:\folder\legal.png', windows: true),
      r'C:\folder\legal.png',
    );
    expect(
      fileUriToPath('file://user@localhost/tmp/x', windows: true),
      isEmpty,
    );
    expect(fileUriToPath('file://localhost:81/tmp/x', windows: false), isEmpty);
    expect(
      fileUriToPath('file://localhost/tmp/a%20b%ZZ.png', windows: false),
      '/tmp/a b%ZZ.png',
    );
    expect(
      fileUriToPath('file://LOCALHOST/C:/a%20b%ZZ.png', windows: true),
      r'C:\a b%ZZ.png',
    );
  });

  test(
    'inspector and local image checks reject unsafe paths before file I/O',
    () async {
      final controller = createHermeticController();
      addTearDown(controller.dispose);
      final accesses = <String>[];
      Never rejectAccess(String description) {
        accesses.add(description);
        throw StateError(description);
      }

      await IOOverrides.runZoned(
        () async {
          for (final path in _unsafePaths) {
            expect(await checkLocalImageFile(path), isNull, reason: path);
            await controller.openFile(path);
            expect(WorkspaceController.fileKey(path), path);
          }
        },
        createFile: (path) => rejectAccess('File($path)'),
        createDirectory: (path) => rejectAccess('Directory($path)'),
        getCurrentDirectory: () => rejectAccess('Directory.current'),
      );
      expect(accesses, isEmpty);
      expect(controller.openedFileUri, isNull);
    },
  );

  test('worktrees reject unsafe roots before invoking Git', () async {
    final worktrees = GitWorktrees(
      (args) async => fail('Unexpected Git $args'),
    );
    for (final path in _unsafePaths) {
      await expectLater(worktrees.resolveGitTopLevel(path), throwsStateError);
    }
  });

  test('file link with host is not opened', () async {
    String? opened;
    for (final path in _unsafePaths) {
      final ok = await launchSafeMarkdownLink(
        path,
        onOpenFile: (p) => opened = p,
        launcher: (uri) => fail('Unexpected external URL $uri'),
      );
      expect(ok, isFalse, reason: path);
      expect(opened, isNull, reason: path);
    }
    const localUri = 'file://localhost/C:/50%off.txt';
    expect(
      await launchSafeMarkdownLink(
        '$localUri#L5',
        onOpenFile: (p) => opened = p,
      ),
      isTrue,
    );
    expect(opened, localUri);
  });

  testWidgets('percent sign in file link does not break the message', (
    t,
  ) async {
    await t.pumpWidget(
      _wrap(const AgyMarkdownView(data: 'Hello [main](file:///C:/a%ZZ.dart)')),
    );
    expect(t.takeException(), isNull);
    expect(find.textContaining('Hello', findRichText: true), findsOneWidget);
    expect(find.byTooltip('C:/a%ZZ.dart'), findsOneWidget);
  });

  testWidgets('local image larger than limit shows placeholder', (t) async {
    final file = _temporaryImage(15 * 1024 * 1024 + 1);
    final stat = file.statSync();
    final observed = _ObservedImageFile(file);
    final source = file.uri.toString();

    await IOOverrides.runZoned(
      () async {
        await t.pumpWidget(_wrap(AgyMarkdownView(data: '![Large]($source)')));
        expect(find.byType(Image), findsNothing);
        expect(observed.statCalls, 1);
        observed.pendingStat.complete(stat);
        await t.pump();
        expect(find.byIcon(Symbols.broken_image_rounded), findsOneWidget);
        expect(find.byType(Image), findsNothing);
        expect(observed.lengthCalls, 0);
      },
      createFile: (path) {
        expect(path, file.path);
        return observed;
      },
    );
  });

  test(
    'local preview accepts a regular file at the limit and rejects directories',
    () async {
      expect(kMaxMarkdownLocalImageBytes, 15 * 1024 * 1024);
      final file = _temporaryImage(kMaxMarkdownLocalImageBytes);
      expect((await checkLocalImageFile(file.path))?.path, file.path);
      expect(await checkLocalImageFile(file.parent.path), isNull);
    },
  );

  test('native file path and file URI preserve a literal %00', () async {
    final file = _temporaryImage(1, name: 'literal%00.png');
    final controller = createHermeticController();
    addTearDown(controller.dispose);
    final uri = file.uri.toString();

    for (final source in [file.path, uri]) {
      expect(fileUriToPath(source), file.path, reason: source);
      expect(resolveMarkdownImagePath(source), file.path, reason: source);
      expect(
        (await checkLocalImageFile(source))?.path,
        file.path,
        reason: source,
      );
      await controller.openFile(source);
      expect(controller.openedFileUri, uri, reason: source);
      expect(controller.openedFileSizeBytes, 1, reason: source);
    }
  });

  testWidgets('Markdown previews a file with a literal %00 in its name', (
    t,
  ) async {
    final file = _temporaryImage(1, name: 'literal%00.png');
    final stat = file.statSync();

    for (final source in [file.uri.toString(), file.path]) {
      final observed = _ObservedImageFile(file);
      await IOOverrides.runZoned(
        () async {
          await t.pumpWidget(
            _wrap(AgyMarkdownView(data: '![Preview]($source)')),
          );
          expect(observed.statCalls, 1, reason: source);
          observed.pendingStat.complete(stat);
          await t.pump();
          expect(find.byType(Image), findsOneWidget, reason: source);
          await t.pumpWidget(const SizedBox.shrink());
        },
        createFile: (path) {
          expect(path, file.path);
          return observed;
        },
      );
    }
  });

  testWidgets('oversized attachment cannot load in thumbnail or lightbox', (
    t,
  ) async {
    final file = _temporaryImage(15 * 1024 * 1024 + 1);
    final observed = _ObservedImageFile(file)
      ..pendingStat.complete(file.statSync());

    await IOOverrides.runZoned(
      () async {
        await t.pumpWidget(
          _wrap(
            ChatStepCard(
              step: ChatStep(
                index: 1,
                kind: ChatStepKind.userInput,
                rawType: 'USER_INPUT',
                status: 'DONE',
                mediaBase64: [
                  PendingAttachment(
                    name: 'Large',
                    mimeType: 'image/png',
                    base64Data: '',
                    filePath: file.path,
                  ),
                ],
              ),
              showThinking: false,
              codeFontSize: 13,
            ),
          ),
        );
        await t.pump();
        expect(find.byType(Image), findsNothing);
        expect(find.byIcon(Symbols.broken_image_rounded), findsOneWidget);
        await t.tap(find.byType(ChatImagePreview));
        await t.pumpAndSettle();
        expect(find.byType(Dialog), findsNothing);
        expect(observed.statCalls, 2);
        expect(observed.lengthCalls, 0);
      },
      createFile: (path) {
        expect(path, file.path);
        return observed;
      },
    );
  });
}
