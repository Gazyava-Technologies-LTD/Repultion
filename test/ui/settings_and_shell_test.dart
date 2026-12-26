import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/main.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

Future<void> _openApplicationSettings(WidgetTester tester, AgyController ctrl) async {
  tester.view.physicalSize = const Size(1280, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  await ctrl.initialize();
  await tester.pumpWidget(AgyClientApp(controller: ctrl));
  await tester.pump(const Duration(milliseconds: 100));

  await tester.tap(find.text('Settings'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));

  await tester.tap(find.text('Application'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('Settings search filters navigation entries accurately', (tester) async {
    final fake = FakeNativeBackend(
      initialSettings: const ClientSettings(autoStartServer: false),
    );
    final ctrl = createHermeticController(backend: fake);

    await _openApplicationSettings(tester, ctrl);

    final searchField = find.descendant(
      of: find.byType(SettingsPage),
      matching: find.byType(EditableText),
    );
    expect(searchField, findsWidgets);
    await tester.enterText(searchField.first, 'theme');
    await tester.pump();
    expect(find.text('Appearance'), findsOneWidget);
    expect(find.text('Browser'), findsNothing);

    await tester.enterText(searchField.first, '');
    await tester.pump();
    expect(find.text('Browser'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('Backends folder and Binary path show folder icon and Reset when customized',
      (tester) async {
    final fake = FakeNativeBackend(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        managedBackendsDir: r'D:\MyBackends',
        languageServerPath: r'D:\MyBackends\language_server.exe',
      ),
    );
    final ctrl = createHermeticController(backend: fake);

    await _openApplicationSettings(tester, ctrl);
    expect(find.text('Backends folder'), findsOneWidget);
    expect(find.text(r'D:\MyBackends'), findsOneWidget);
    expect(find.text('Binary path'), findsOneWidget);
    expect(find.byTooltip('Select folder'), findsOneWidget);
    expect(find.byTooltip('Select binary'), findsOneWidget);
    expect(find.text('Reset'), findsNWidgets(2));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  group('Region fix UI states in Settings -> Application', () {
    testWidgets('shows start vs restart verb based on server state', (tester) async {
      final fake = FakeNativeBackend(
        alphaState: 'unpatched',
        serverState: 'stopped',
        initialSettings: const ClientSettings(
          autoStartServer: false,
          alphaChannelOverride: true,
        ),
      );
      final ctrl = createHermeticController(backend: fake);

      await _openApplicationSettings(tester, ctrl);
      expect(find.text('Region fix (experimental)'), findsOneWidget);
      expect(
        find.text('Inactive on disk (0) — start server to apply region fix (1).'),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('shows external patch notice when patched without backup', (tester) async {
      final fake = FakeNativeBackend(
        alphaState: 'patched',
        canRestore: false,
        serverState: 'running',
        initialSettings: const ClientSettings(
          autoStartServer: false,
          alphaChannelOverride: false,
        ),
      );
      final ctrl = createHermeticController(backend: fake);

      await _openApplicationSettings(tester, ctrl);
      expect(find.text('Region fix (experimental)'), findsOneWidget);
      expect(
        find.text(
          'Active on disk (1) — patched externally without backup; switch to a clean version to revert to 0.',
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  group('Prevent sleep visibility (DT-17)', () {
    for (final platform in [TargetPlatform.linux, TargetPlatform.macOS]) {
      testWidgets('hidden on ${platform.name}', (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final fake = FakeNativeBackend(
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = createHermeticController(backend: fake);

        await _openApplicationSettings(tester, ctrl);
        expect(find.text('Auto-start language_server'), findsOneWidget);
        expect(find.text('Prevent sleep'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        debugDefaultTargetPlatformOverride = null;
      });
    }

    testWidgets('visible on Windows with Repultion subtitle', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final fake = FakeNativeBackend(
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = createHermeticController(backend: fake);

      await _openApplicationSettings(tester, ctrl);
      expect(find.text('Prevent sleep'), findsOneWidget);
      expect(
        find.text(
          'Uses OS sleep lock (SetThreadExecutionState) while Repultion is running.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('AgyClient'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
