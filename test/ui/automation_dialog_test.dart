import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Controller extends HermeticTestController {
  _Controller() : super(backend: FakeNativeBackend());

  final sentMessages = <String>[];

  @override
  Future<void> sendMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) async {
    sentMessages.add(text);
  }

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

  testWidgets(
    'cron validation rejects invalid fields before scheduling (issue #31)',
    (tester) async {
      final ctrl = _Controller();
      addTearDown(ctrl.dispose);
      var navigations = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ExtensionsPage(
              controller: ctrl,
              initialTab: 3,
              sidebarCollapsed: false,
              onToggleSidebar: () {},
              onBackToChat: () => navigations++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('New'));
      await tester.pumpAndSettle();
      final cron = find.widgetWithText(TextField, 'Cron schedule (5-field)');
      final prompt = find.widgetWithText(TextField, 'Prompt / instruction');
      final create = find.text('Create via /schedule');
      await tester.enterText(prompt, 'test');

      for (final invalid in [
        '60 25 * * 1',
        '60 9 * * 1',
        '0 24 * * 1',
        '0 9 0 * 1',
        '0 9 * 13 1',
        '0 9 * * 8',
        '*/0 9 * * 1',
        '0 9 * * 5-1',
        '0 9 * * 1,',
        '0 9 * * ? ',
        '0 9 * *',
      ]) {
        await tester.enterText(cron, invalid);
        await tester.tap(create);
        await tester.pumpAndSettle();
        expect(
          find.text('New Scheduled Automation'),
          findsOneWidget,
          reason: invalid,
        );
        expect(
          find.text(
            'Enter a valid 5-field cron expression (e.g. 0 9 * * 1-5).',
          ),
          findsOneWidget,
          reason: invalid,
        );
        expect(ctrl.sentMessages, isEmpty, reason: invalid);
        expect(navigations, 0, reason: invalid);
      }

      await tester.enterText(cron, '0 9 * * 1-5');
      await tester.tap(create);
      await tester.pumpAndSettle();
      expect(find.text('New Scheduled Automation'), findsNothing);
      expect(ctrl.sentMessages, ['/schedule 0 9 * * 1-5 test']);
      expect(navigations, 1);

      await tester.tap(find.text('New'));
      await tester.pumpAndSettle();
      await tester.enterText(cron, '0,59 0-23/2 1-31 1,12 0-7');
      await tester.enterText(prompt, 'boundary test');
      await tester.tap(create);
      await tester.pumpAndSettle();
      expect(
        ctrl.sentMessages.last,
        '/schedule 0,59 0-23/2 1-31 1,12 0-7 boundary test',
      );
      expect(navigations, 2);
      expect(tester.takeException(), isNull);
    },
  );
}
