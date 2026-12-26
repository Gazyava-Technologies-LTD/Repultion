import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Controller extends HermeticTestController {
  _Controller(FakeNativeBackend backend, File geminiConfigFile)
    : super(
        backend: backend,
        geminiConfigFile: geminiConfigFile,
        watchSettings: true,
      );

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'a window adopts shared preferences while preserving its account and workspace',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'agy-settings-sync-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      const active = AccountProfile(
        id: 'existing',
        appDataDir: 'antigravity',
        isolated: true,
        email: 'existing@example.com',
      );
      final backend = FakeNativeBackend(
        initialSettings: const ClientSettings(
          autoStartServer: false,
          activeAccountId: 'existing',
          activeWorkspaceUri: 'file:///local',
          accounts: [active],
        ),
      );
      final controller = _Controller(
        backend,
        File(p.join(directory.path, 'config.json')),
      );
      final watcher = StreamController<FileSystemEvent>.broadcast();
      addTearDown(watcher.close);
      controller.debugSettingsWatcher = (_) => watcher.stream;
      await controller.initialize(dataDir: directory.path);
      try {
        backend.saveClientSettings(
          const ClientSettings(
            autoStartServer: false,
            activeWorkspaceUri: 'file:///other',
            accounts: [active],
            themeMode: 'dark',
            notifyTaskComplete: false,
          ),
        );

        watcher.add(
          FileSystemModifyEvent(
            p.join(directory.path, 'client_settings.json'),
            false,
            false,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        expect(controller.settings.themeMode, 'dark');
        expect(controller.settings.notifyTaskComplete, isFalse);
        expect(controller.activeAccount.id, 'existing');
        expect(controller.settings.activeWorkspaceUri, 'file:///local');
        expect(backend.startServerCalls, 0);
      } finally {
        controller.dispose();
      }
    },
  );

  test(
    'Gemini edits preserve invalid existing documents and displayed settings',
    () async {
      final directory = Directory.systemTemp.createTempSync('agy-gemini-test-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File(p.join(directory.path, 'config.json'));
      final controller = createHermeticController(
        backend: FakeNativeBackend(nativeLoaded: false),
        geminiConfigFile: file,
      );
      addTearDown(controller.dispose);

      for (final raw in [
        '{"keep":"present","userSettings":',
        '[]',
        '{"userSettings":false}',
        '{"userSettings":{"useAiCredits":"true"}}',
      ]) {
        file.writeAsStringSync(raw);
        await controller.updateGeminiUserSettings(
          const GeminiUserSettings(useAiCredits: true),
        );
        expect(file.readAsStringSync(), raw);
        expect(controller.geminiUserSettings.useAiCredits, isFalse);
        expect(controller.lastError, contains('Failed to save'));
      }
    },
  );

  test('Gemini settings from two windows merge their edits', () async {
    final directory = Directory.systemTemp.createTempSync('agy-gemini-test-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File(p.join(directory.path, 'config.json'))
      ..writeAsStringSync('{"keep":24,"userSettings":{"unknown":true}}');
    final controllers = List.generate(
      2,
      (_) => createHermeticController(
        backend: FakeNativeBackend(nativeLoaded: false),
        geminiConfigFile: file,
      ),
    );
    for (final controller in controllers) {
      addTearDown(controller.dispose);
      await controller.loadGeminiUserSettings();
    }

    await controllers.first.updateGeminiUserSettings(
      controllers.first.geminiUserSettings.copyWith(useAiCredits: true),
    );
    await controllers.last.updateGeminiUserSettings(
      controllers.last.geminiUserSettings.copyWith(enableTerminalSandbox: true),
    );

    expect(jsonDecode(file.readAsStringSync()), {
      'keep': 24,
      'userSettings': {
        'unknown': true,
        'useAiCredits': true,
        'enableTerminalSandbox': true,
      },
    });
    await controllers.first.loadGeminiUserSettings();
    expect(controllers.first.geminiUserSettings.enableTerminalSandbox, isTrue);
  });
}
