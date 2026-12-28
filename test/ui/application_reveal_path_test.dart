import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/settings/application.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

void main() {
  testWidgets(
    'ApplicationSettings reveal buttons handle existing paths, missing dirs, spaces, and launch errors asynchronously',
    (tester) async {
      late Directory tempDir;
      late Directory spacedDir;
      late String missingSubDir;
      late File binaryFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('agy-reveal-test-');
        spacedDir = Directory(p.join(tempDir.path, 'my backends folder'));
        await spacedDir.create();
        missingSubDir = p.join(spacedDir.path, 'nested', 'missing');
        binaryFile = File(p.join(spacedDir.path, 'language server.exe'));
        await binaryFile.writeAsBytes([1, 2, 3, 4]);
      });
      addTearDown(() async {
        debugExternalProcessStarter = null;
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final launched = <({String exe, List<String> args})>[];
      var throwOnLaunch = false;
      debugExternalProcessStarter =
          (exe, args, {mode = ProcessStartMode.normal}) async {
            launched.add((exe: exe, args: List<String>.from(args)));
            if (throwOnLaunch) {
              throw const ProcessException('opener', [], 'spawn failed', 2);
            }
          };

      final backend = FakeNativeBackend(
        nativeLoaded: false,
        initialSettings: ClientSettings(
          autoStartServer: false,
          managedBackendsDir: missingSubDir,
          languageServerPath: binaryFile.path,
        ),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final draft = ApplicationDraft();
      addTearDown(draft.deviceName.dispose);

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 900,
            height: 700,
            child: ApplicationSettings(ctrl, draft),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final scrollable = find.byType(Scrollable).first;

      Future<void> waitForLaunches(int count) async {
        for (var i = 0; i < 40 && launched.length < count; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump();
        }
      }

      // 1. Missing backends folder falls back to existing parent with spaces.
      final backendsBtn = find.byKey(const ValueKey('btn_open_backends_folder'));
      await tester.scrollUntilVisible(backendsBtn, 200, scrollable: scrollable);
      await tester.pump();
      await tester.tap(backendsBtn);
      await waitForLaunches(1);
      expect(launched, hasLength(1));
      expect(launched.single.args.join(' '), contains(spacedDir.path));

      // 2. Existing binary file reveals the binary with spaces in its name
      //    (or its parent folder via xdg-open on Linux).
      final binaryBtn = find.byKey(const ValueKey('btn_reveal_binary_path'));
      await tester.scrollUntilVisible(binaryBtn, 200, scrollable: scrollable);
      await tester.pump();
      await tester.tap(binaryBtn);
      await waitForLaunches(2);
      expect(launched, hasLength(2));
      final expectedBinaryTarget =
          (Platform.isWindows || Platform.isMacOS)
              ? binaryFile.path
              : spacedDir.path;
      expect(launched.last.args.join(' '), contains(expectedBinaryTarget));

      // 3. Launch error is caught cleanly without uncaught exception.
      throwOnLaunch = true;
      await tester.tap(backendsBtn);
      await waitForLaunches(3);
      expect(launched, hasLength(3));
      expect(tester.takeException(), isNull);
    },
  );
}
