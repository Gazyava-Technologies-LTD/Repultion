import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Controller extends HermeticTestController {
  _Controller() : super(backend: FakeNativeBackend());

  @override
  ServerStatus get serverStatus => const ServerStatus(state: 'running', port: 7671);
}

void main() {
  testWidgets('automation tab stays visible and Cancel finishes before disposing the prompt', (
    tester,
  ) async {
    final ctrl = _Controller();
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(
          body: ExtensionsPage(
            controller: ctrl,
            initialTab: 3,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            onBackToChat: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Automation (0)').hitTestable(), findsOneWidget);
    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Prompt / instruction'), 'test');
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('Cancel'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Customizations (0)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Automation (0)'));
    await tester.pumpAndSettle();
    expect(find.text('New').hitTestable(), findsOneWidget);
  });
}
