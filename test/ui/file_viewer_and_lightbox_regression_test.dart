import 'dart:io';
import 'dart:typed_data';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/image_lightbox.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

// 1x1 transparent PNG
final _kOnePxPng = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

void main() {
  testWidgets(
    'Inspector Files shows opened filename only once and Close button actually closes the image',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('agy_img_close_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final imgFile = File('${tmp.path}/preview_settings_memrova.png')
        ..writeAsBytesSync(_kOnePxPng);

      final backend = FakeNativeBackend(
        serverState: 'running',
        initialSettings: ClientSettings(
          autoStartServer: false,
          activeWorkspaceUri: tmp.uri.toString(),
        ),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await tester.runAsync(() => ctrl.openFile(imgFile.uri.toString()));
      expect(ctrl.openedFileUri, isNotNull);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: SizedBox(
              width: 900,
              height: 680,
              child: InspectorPanel(
                controller: ctrl,
                activeTab: InspectorTab.files,
                onTabChanged: (_) {},
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Filename appears once (in editor toolbar), NOT duplicated in header + tab bar + toolbar.
      expect(
        find.text('preview_settings_memrova.png'),
        findsOneWidget,
      );

      // Clicking the close button closes the last open image file completely.
      final closeBtn = find.byTooltip('Close preview_settings_memrova.png');
      expect(closeBtn, findsOneWidget);
      await tester.tap(closeBtn);
      await tester.pumpAndSettle();

      expect(ctrl.openedFileUri, isNull);
      expect(find.text('preview_settings_memrova.png'), findsNothing);
    },
  );

  testWidgets(
    'showImageLightboxDialog renders with transparent Dialog backdrop and closes on button tap',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showImageLightboxDialog(
                  context,
                  title: 'pasted_vertical.png',
                  bytes: _kOnePxPng,
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      final dialog = tester.widget<Dialog>(find.byType(Dialog));
      expect(dialog.backgroundColor, Colors.transparent);
      expect(dialog.elevation, 0);
      expect(find.text('pasted_vertical.png'), findsOneWidget);

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
    },
  );
}
