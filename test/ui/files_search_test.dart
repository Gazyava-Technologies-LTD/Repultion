import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector/files.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

final _workspacePath = p.join(Directory.systemTemp.path, 'agy-files-test');
final _workspaceUri = pathToFileUri(_workspacePath);

Map<String, dynamic> _entry(String path, {bool directory = false}) => {
  'uri': pathToFileUri(path),
  'fileType': directory ? 'DIRECTORY' : 'FILE',
};

class _FilesController extends HermeticTestController {
  _FilesController() : super(backend: FakeNativeBackend());

  final searches = <String, Completer<Map<String, dynamic>>>{};
  final directoryRequests = <String>[];
  final pendingDirectoryReads =
      <String, Completer<List<Map<String, dynamic>>>>{};
  final directories = <String, List<Map<String, dynamic>>>{
    _workspaceUri: [_entry(p.join(_workspacePath, 'visible.dart'))],
  };
  Future<void>? lastOpen;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    switch (method) {
      case 'ReadDir':
        final uri = body['uri'] as String;
        directoryRequests.add(uri);
        final pending = pendingDirectoryReads.remove(uri);
        return {
          'entries': pending != null
              ? await pending.future
              : directories[uri] ?? [],
        };
      case 'SearchFiles':
        final search = Completer<Map<String, dynamic>>();
        searches[body['query'] as String] = search;
        return search.future;
      case 'ReadFile':
        return {'content': base64Encode(utf8.encode('Foo. FOO. fooX'))};
    }
    throw UnsupportedError(method);
  }

  @override
  Future<void> openFile(String uri, {bool recordHistory = true}) =>
      lastOpen = super.openFile(uri, recordHistory: recordHistory);
}

Future<void> _pumpFiles(
  WidgetTester tester,
  AgyController controller, {
  double width = double.infinity,
  double textScale = 1,
}) => tester.pumpWidget(
  MaterialApp(
    theme: buildAgyTheme(
      brightness: Brightness.light,
      seedColor: const Color(kAgyDefaultSeedArgb),
    ),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: Scaffold(
      body: SizedBox(
        width: width,
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, child) => InspectorPanel(
            controller: controller,
            activeTab: InspectorTab.files,
            onTabChanged: (_) {},
            onClose: () {},
          ),
        ),
      ),
    ),
  ),
);

Finder _field(String hint) => find.byWidgetPredicate(
  (widget) => widget is TextField && widget.decoration?.hintText == hint,
);

void main() {
  test('Enter on a blank first line inserts a newline at offset zero', () {
    final editor = CodeEditingController(text: '\nhello');
    addTearDown(editor.dispose);
    editor.selection = const TextSelection.collapsed(offset: 0);

    editor.insertNewlineWithAutoIndent();

    expect(editor.text, '\n\nhello');
    expect(editor.selection.baseOffset, 1);
  });

  for (final scale in [1.0, 2.0]) {
    testWidgets('Workspace search aligns text at ${scale}x', (tester) async {
      final controller = _FilesController();
      addTearDown(controller.dispose);
      await _pumpFiles(tester, controller, width: 340, textScale: scale);

      const hint = 'Filter files…';
      final field = _field(hint);
      final icon = find.descendant(
        of: field,
        matching: find.byIcon(Symbols.search_rounded),
      );
      final editable = find.descendant(
        of: field,
        matching: find.byType(EditableText),
      );
      double centerY(Finder finder) => tester.getCenter(finder).dy;

      expect(centerY(find.text(hint)), closeTo(centerY(icon), 1));

      await tester.enterText(field, 'notes');
      await tester.pumpAndSettle();
      final input = tester.widget<EditableText>(editable);
      expect(input.focusNode.hasFocus, isTrue);
      expect(centerY(editable), closeTo(centerY(icon), 1));

      await tester.tap(find.byTooltip('Clear search'));
      await tester.pumpAndSettle();
      expect(input.focusNode.hasFocus, isTrue);
      expect(centerY(find.text(hint)), closeTo(centerY(icon), 1));
      if (scale == 1) {
        expect(tester.getSize(field).height, lessThanOrEqualTo(36));
      }
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.desktop());
  }

  for (final perDirectoryWatch in [false, true]) {
    testWidgets(
      'Workspace tree preserves cached rows and ${perDirectoryWatch ? 'reloads unwatched folders on reopen' : 'retains recursively watched folders until refresh'}',
      (tester) async {
        final previousWatchMode = debugForcePerDirectoryFileWatch;
        debugForcePerDirectoryFileWatch = perDirectoryWatch;
        addTearDown(() => debugForcePerDirectoryFileWatch = previousWatchMode);
        final controller = _FilesController();
        addTearDown(controller.dispose);
        final libPath = p.join(_workspacePath, 'lib');
        final srcPath = p.join(libPath, 'src');
        final libUri = pathToFileUri(libPath);
        final srcUri = pathToFileUri(srcPath);
        final document = p.join(srcPath, 'nested.dart');
        controller.directories.addAll({
          _workspaceUri: [
            _entry(p.join(_workspacePath, 'visible.dart')),
            _entry(libPath, directory: true),
          ],
          libUri: [_entry(srcPath, directory: true)],
          srcUri: [_entry(document)],
        });
        controller.updateClientSettings(
          ClientSettings(activeWorkspaceUri: _workspaceUri),
        );
        controller.startServer();
        await pumpUntilRunning(tester, controller);
        await controller.loadDirectory(_workspaceUri);
        await _pumpFiles(tester, controller, width: 340);
        await tester.pumpAndSettle();
        controller.directoryRequests.clear();

        final lib = find.text('lib');
        final src = find.text('src');
        final documentRow = find.text('nested.dart');
        expect(lib, findsOneWidget);
        final chevron = find.descendant(
          of: find.byKey(ValueKey(libUri)),
          matching: find.byIcon(Symbols.keyboard_arrow_right_rounded),
        );
        final iconSize = tester.widget<Icon>(chevron).size!;
        expect(tester.getSize(chevron), Size.square(iconSize));
        expect(
          tester.getSize(find.byKey(ValueKey(libUri))).height,
          inInclusiveRange(26, 28),
        );
        expect(src, findsNothing);
        await tester.tap(lib);
        await tester.pumpAndSettle();
        expect(src, findsOneWidget);
        await tester.tap(src);
        await tester.pumpAndSettle();
        expect(documentRow, findsOneWidget);
        expect(tester.getTopLeft(src).dx - tester.getTopLeft(lib).dx, 14);
        expect(tester.getTopLeft(documentRow).dx - tester.getTopLeft(src).dx, 14);
        expect(controller.directoryRequests, [libUri, srcUri]);

        await tester.tap(lib);
        await tester.pumpAndSettle();
        expect(src, findsNothing);
        final reopenedRead = Completer<List<Map<String, dynamic>>>();
        if (perDirectoryWatch) {
          controller.pendingDirectoryReads[libUri] = reopenedRead;
        }
        await tester.tap(lib);
        await tester.pump();
        // Existing nested rows are immediately visible, even while the reopened
        // directory refresh is in flight. Its expansion state must be retained.
        expect(documentRow, findsOneWidget);
        expect(controller.directoryRequests, [
          libUri,
          srcUri,
          if (perDirectoryWatch) libUri,
        ]);
        if (perDirectoryWatch) {
          expect(reopenedRead.isCompleted, isFalse);
          expect(find.text('created_while_collapsed.dart'), findsNothing);
          final updated = [
            _entry(srcPath, directory: true),
            _entry(p.join(libPath, 'created_while_collapsed.dart')),
          ];
          controller.directories[libUri] = updated;
          reopenedRead.complete(updated);
          await tester.pumpAndSettle();
          expect(find.text('created_while_collapsed.dart'), findsOneWidget);
          expect(documentRow, findsOneWidget);
        }
        expect(controller.currentDirUri, _workspaceUri);

        await tester.pumpWidget(const SizedBox.shrink());
        await _pumpFiles(tester, controller, width: 340);
        expect(documentRow, findsOneWidget);
        await tester.runAsync(() async {
          await tester.tap(documentRow);
          await controller.lastOpen;
        });
        await tester.pumpAndSettle();
        expect(controller.openedFileUri, pathToFileUri(document));

        controller.directories[libUri] = [
          _entry(p.join(libPath, 'refreshed.dart')),
        ];
        final showSidebar = find.byTooltip('Show file sidebar');
        if (showSidebar.evaluate().isNotEmpty) {
          await tester.tap(showSidebar);
          await tester.pumpAndSettle();
        }
        await tester.tap(find.byTooltip('Refresh workspace files'));
        await tester.pumpAndSettle();
        expect(src, findsNothing);
        await tester.tap(lib);
        await tester.pumpAndSettle();
        expect(find.text('refreshed.dart'), findsOneWidget);
        expect(controller.directoryRequests, [
          libUri,
          srcUri,
          if (perDirectoryWatch) libUri,
          _workspaceUri,
          libUri,
        ]);
        expect(find.text('created_while_collapsed.dart'), findsNothing);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.desktop(),
    );
  }

  testWidgets('A pending folder read cannot repopulate another workspace', (
    tester,
  ) async {
    final controller = _FilesController();
    addTearDown(controller.dispose);
    final oldPath = p.join(_workspacePath, 'lib');
    final oldUri = pathToFileUri(oldPath);
    final newPath = p.join(Directory.systemTemp.path, 'other-files-test');
    final newUri = pathToFileUri(newPath);
    final pending = Completer<List<Map<String, dynamic>>>();
    controller.directories[_workspaceUri] = [_entry(oldPath, directory: true)];
    controller.directories[newUri] = [_entry(p.join(newPath, 'other.dart'))];
    controller.pendingDirectoryReads[oldUri] = pending;
    controller.updateClientSettings(
      ClientSettings(activeWorkspaceUri: _workspaceUri),
    );
    controller.startServer();
    await pumpUntilRunning(tester, controller);
    await controller.loadDirectory(_workspaceUri);
    await _pumpFiles(tester, controller, width: 340, textScale: 2);

    await tester.tap(find.text('lib'));
    await tester.pump();
    expect(find.text('Loading…'), findsOneWidget);
    await controller.openWorkspace(newUri);
    await tester.pumpAndSettle();
    expect(find.text('other.dart'), findsOneWidget);
    pending.complete([_entry(p.join(oldPath, 'stale.dart'))]);
    await tester.pumpAndSettle();
    expect(find.text('stale.dart'), findsNothing);
    expect(find.text('lib'), findsNothing);
    expect(find.text('other.dart'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('Filename search shows and opens the latest workspace results', (
    tester,
  ) async {
    final controller = _FilesController();
    addTearDown(controller.dispose);
    controller.updateClientSettings(
      ClientSettings(activeWorkspaceUri: _workspaceUri),
    );
    controller.startServer();
    await pumpUntilRunning(tester, controller);
    await controller.loadDirectory(_workspaceUri);
    await _pumpFiles(tester, controller);
    expect(find.text('visible.dart'), findsOneWidget);

    final field = _field('Filter files…');
    Future<void> search(String query) async {
      await tester.enterText(field, query);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
    }

    await search('old');
    await search('target');
    final relativePath = p.join('nested', 'target.dart');
    controller.searches['target']!.complete({
      'results': [
        {'path': relativePath},
      ],
    });
    await tester.pump();
    controller.searches['old']!.complete({
      'uris': [pathToFileUri(p.join(_workspacePath, 'old.dart'))],
    });
    await tester.pumpAndSettle();
    expect(find.text(relativePath), findsOneWidget);
    expect(find.text('old.dart'), findsNothing);
    expect(find.text('visible.dart'), findsNothing);

    await tester.runAsync(() async {
      await tester.tap(find.text('target.dart'));
      await controller.lastOpen;
    });
    await tester.pump();
    expect(
      controller.openedFileUri,
      pathToFileUri(p.join(_workspacePath, relativePath)),
    );

    await search('missing');
    controller.searches['missing']!.complete({'files': []});
    await tester.pumpAndSettle();
    expect(find.text('No matching files'), findsOneWidget);

    await tester.enterText(field, '');
    await tester.pump();
    expect(find.text('No matching files'), findsNothing);
    expect(find.text('visible.dart'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.desktop());

  testWidgets(
    'Find, Replace and All use the same literal case-insensitive query',
    (tester) async {
      final controller = _FilesController();
      addTearDown(controller.dispose);
      controller.startServer();
      await pumpUntilRunning(tester, controller);
      await tester.runAsync(
        () => controller.openFile(
          pathToFileUri(p.join(_workspacePath, 'file.dart')),
        ),
      );
      await _pumpFiles(tester, controller);
      await tester.tap(find.text('Edit'));
      await tester.pump();
      await tester.tap(find.byTooltip('Find & Replace in file'));
      await tester.pump();

      await tester.enterText(_field('Find in file…'), 'foo.');
      await tester.enterText(_field('Replace with…'), 'bar');
      await tester.pump();
      expect(find.text('2 hits'), findsOneWidget);

      await tester.tap(find.text('Replace'));
      await tester.pump();
      expect(controller.openedFileContent, 'bar FOO. fooX');
      expect(find.text('1 hits'), findsOneWidget);

      await tester.tap(find.text('All'));
      await tester.pump();
      expect(controller.openedFileContent, 'bar bar fooX');
      expect(find.text('0 hits'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.desktop(),
  );
}
