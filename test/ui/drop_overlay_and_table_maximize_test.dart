import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _DropTestController extends HermeticTestController {
  _DropTestController({required super.backend});

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'GetAuthStatus') {
      return {
        'authResult': {'hasValidAuth': true},
      };
    }
    if (method == 'GetCascadeModelConfigData') {
      return {'clientModelConfigs': const <dynamic>[]};
    }
    return const {};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget wrap(Widget child, {Locale locale = const Locale('en')}) => MaterialApp(
    locale: locale,
    supportedLocales: supportedUiLocales,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: Scaffold(body: Center(child: child)),
  );

  group('Drag-and-drop Upload to Agent overlay', () {
    testWidgets(
      'shows Upload to Agent overlay on onDragStateChanged and clears on leave or drop',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _DropTestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        await tester.pumpWidget(
          wrap(
            SizedBox(
              width: 640,
              child: ChatComposer(
                controller: ctrl,
                isEmptyDraft: false,
                onOpenPlugins: () {},
                onSend: (_, _) async {},
              ),
            ),
          ),
        );

        AnimatedOpacity overlay() => tester.widget<AnimatedOpacity>(
          find.byKey(const ValueKey('composer_drop_overlay')),
        );

        expect(overlay().opacity, 0.0);

        const codec = StandardMethodCodec();
        Future<void> sendDropCall(String method, Object? args) async {
          final msg = codec.encodeMethodCall(MethodCall(method, args));
          await tester.runAsync(() async {
            await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
              'agy_client/drop',
              msg,
              (_) {},
            );
            await Future<void>.delayed(const Duration(milliseconds: 50));
          });
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
        }

        // Drag enters window -> Upload to Agent overlay appears.
        await sendDropCall('onDragStateChanged', true);
        expect(overlay().opacity, 1.0);
        expect(find.text('Upload to Agent'), findsOneWidget);

        // Drag leaves window -> overlay fades out.
        await sendDropCall('onDragStateChanged', false);
        expect(overlay().opacity, 0.0);

        // Drag enters again, then drops a real file -> overlay clears and file attaches.
        final tempDir = Directory.systemTemp.createTempSync('agy_drop_test_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final noteFile = File(
          '${tempDir.path}${Platform.pathSeparator}note.txt',
        );
        noteFile.writeAsStringSync('hello drop');

        await sendDropCall('onDragStateChanged', true);
        expect(overlay().opacity, 1.0);

        await sendDropCall('onFilesDropped', [noteFile.path]);
        await tester.runAsync(() async {
          final deadline = DateTime.now().add(const Duration(seconds: 2));
          while (ctrl.getDraftAttachments(null).isEmpty &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(overlay().opacity, 0.0);
        expect(ctrl.getDraftAttachments(null).single.name, 'note.txt');
        expect(find.byTooltip('note.txt'), findsOneWidget);
      },
    );
  });

  group('Markdown table Maximize Width with links', () {
    testWidgets(
      'Maximize Width dialog renders file:// links and all columns without ErrorWidget',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final openedFiles = <String>[];
        const tableMd = '''
| Трек | Вокал (`UVR-MDX-NET-Voc_FT`, DirectML) | Пословный align (`WAV2VEC2`, CPU) | Слов | `avg_score` | Низкая уверенность (`<0.25`) |
| --- | --- | --- | --- | --- | --- |
| [13. Poppy - new way out [E].flac](file:///C:/music/track1.flac) | 12.4s | 4.2s | 312 | 0.91 | 2 |
| [02. Demo Track.flac](file:///C:/music/track2.flac) | 10.1s | 3.8s | 240 | 0.94 | 1 |
''';

        await tester.pumpWidget(
          wrap(
            SizedBox(
              width: 720,
              child: AgyMarkdownView(
                data: tableMd,
                onOpenFile: openedFiles.add,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(ErrorWidget), findsNothing);
        expect(find.text('13. Poppy - new way out [E].flac'), findsOneWidget);
        expect(find.text('0.91'), findsOneWidget);

        // Hover over the table to reveal the floating toolbar, then open Maximize Width.
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(tester.getCenter(find.byType(Table)));
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('Maximize Width'));
        await tester.pumpAndSettle();

        final dialogFinder = find.byType(Dialog);
        expect(dialogFinder, findsOneWidget);
        expect(find.byType(ErrorWidget), findsNothing);

        // Every cell (including file:// links in col 1 and values in cols 2..6)
        // must render inside the dialog.
        expect(
          find.descendant(
            of: dialogFinder,
            matching: find.text('13. Poppy - new way out [E].flac'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: dialogFinder, matching: find.text('12.4s')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: dialogFinder, matching: find.text('0.91')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: dialogFinder,
            matching: find.text('02. Demo Track.flac'),
          ),
          findsOneWidget,
        );

        // Tapping a file link inside the Maximize Width dialog works.
        await tester.tap(
          find.descendant(
            of: dialogFinder,
            matching: find.text('13. Poppy - new way out [E].flac'),
          ),
        );
        await tester.pumpAndSettle();
        expect(openedFiles, ['file:///C:/music/track1.flac']);
      },
    );
  });
}
