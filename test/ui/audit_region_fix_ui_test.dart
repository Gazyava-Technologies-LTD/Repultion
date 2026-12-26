import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:agy_client/ui/pages/settings/application.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _release = HubReleaseInfo(version: '2.0.5', executionId: 'fixture');

class _Controller extends HermeticTestController {
  _Controller({
    required FakeNativeBackend backend,
    required String root,
    this._hasPackage = true,
  }) : super(backend: backend, managedBackendsDir: root);

  final bool _hasPackage;

  @override
  BackendUpdateStatus get backendUpdateStatus =>
      super.backendUpdateStatus.copyWith(
        releases: _hasPackage
            ? [_release]
            : const [HubReleaseInfo(version: '2.0.5')],
      );
}

Future<void> _pumpSettings(WidgetTester tester, _Controller controller) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 1700);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  final draft = ApplicationDraft();
  addTearDown(draft.deviceName.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAgyTheme(
        brightness: Brightness.light,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
      home: Scaffold(body: ApplicationSettings(controller, draft)),
    ),
  );
}

Future<File> _fixture() async {
  final root = await Directory.systemTemp.createTemp('agy-reinstall-ui-');
  addTearDown(() => root.delete(recursive: true));
  final version = await Directory(p.join(root.path, _release.version)).create();
  await File(p.join(version.path, 'version.txt'))
      .writeAsString(_release.version);
  return File(p.join(version.path, languageServerBinaryName()))
      .writeAsString('synthetic invalid file');
}

void main() {
  testWidgets(
    'failed signature check on an existing version offers reinstall',
    (tester) async {
      final file = (await tester.runAsync(_fixture))!;
      final controller = _Controller(
        backend: FakeNativeBackend(
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
        root: file.parent.parent.path,
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.debugVerifyInstalledBackend = (path) =>
          verifyLanguageServerSignature(
            path,
            operatingSystem: 'windows',
            runCommand: (_, _, {environment}) async => ProcessResult(
              0,
              0,
              '{"status":"HashMismatch","subject":"O=Google LLC"}',
              '',
            ),
          );
      await _pumpSettings(tester, controller);
      await tester.ensureVisible(find.text('Switch to v2.0.5'));
      await tester.tap(find.text('Switch to v2.0.5'));
      await tester.pump();

      expect(
        controller.lastError,
        contains('Authenticode signature is invalid'),
      );
      expect(find.text('Reinstall v2.0.5'), findsOneWidget);
    },
  );

  testWidgets('patched in place without backup offers reinstall', (
    tester,
  ) async {
    final file = (await tester.runAsync(_fixture))!;
    final controller = _Controller(
      backend: FakeNativeBackend(
        alphaState: 'patched',
        initialSettings: ClientSettings(
          autoStartServer: false,
          languageServerPath: file.path,
        ),
      ),
      root: file.parent.parent.path,
      hasPackage: false,
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    await _pumpSettings(tester, controller);
    final reinstall = find.text('Reinstall v2.0.5');
    expect(reinstall, findsOneWidget);
    await tester.ensureVisible(reinstall);
    await tester.tap(reinstall);
    await tester.pump();

    expect(
      find.text(
        'Cannot reinstall v2.0.5: check updates to load the official package.',
      ),
      findsOneWidget,
    );
  });
}
