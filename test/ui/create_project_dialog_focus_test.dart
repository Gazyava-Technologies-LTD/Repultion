import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/create_project_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('Project name keeps its outline on focus in $brightness', (
      tester,
    ) async {
      final controller = createHermeticController(
        backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
      );
      addTearDown(controller.dispose);
      final theme = buildAgyTheme(
        brightness: brightness,
        seedColor: const Color(kAgyDefaultSeedArgb),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showCreateProjectDialog(
                  context: context,
                  controller: controller,
                  pickFolder: () async => '/demo/SampleProject',
                ),
                child: const Text('Open dialog'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open dialog'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add Folder'));
      await tester.pumpAndSettle();

      Future<void> checkFocusedOutline() async {
        final field = find.byType(TextField);
        await tester.tap(field);
        await tester.pumpAndSettle();

        final decorator = tester.widget<InputDecorator>(
          find.descendant(of: field, matching: find.byType(InputDecorator)),
        );
        expect(decorator.isFocused, isTrue);
        expect(decorator.decoration.enabledBorder, isA<OutlineInputBorder>());
        expect(decorator.decoration.focusedBorder, isA<OutlineInputBorder>());
        final enabled =
            decorator.decoration.enabledBorder! as OutlineInputBorder;
        final focused =
            decorator.decoration.focusedBorder! as OutlineInputBorder;
        expect(focused.borderRadius, enabled.borderRadius);
        expect(focused.borderRadius.topLeft.x, greaterThan(0));
        expect(focused.borderSide.style, BorderStyle.solid);
        expect(focused.borderSide.width, greaterThan(0));
        expect(focused.borderSide.color, theme.colorScheme.primary);
      }

      await checkFocusedOutline();
      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      await checkFocusedOutline();
      expect(tester.takeException(), isNull);
    });
  }
}
