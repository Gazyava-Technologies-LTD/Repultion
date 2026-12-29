import 'package:agy_client/ui/pages/chat/composer.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _wrap(Widget child) => MaterialApp(
  home: Scaffold(body: Center(child: child)),
);

void main() {
  testWidgets('secondary click on queued send offers send immediately', (
    tester,
  ) async {
    var queued = 0;
    var immediate = 0;
    await tester.pumpWidget(
      _wrap(
        ComposerSendButton(
          generating: true,
          hasContent: true,
          sendImmediately: false,
          useCtrlEnter: false,
          onCancel: () {},
          onSubmit: () => queued++,
          onSubmitImmediately: () => immediate++,
        ),
      ),
    );
    final button = find.byKey(const ValueKey('btn_queue'));
    expect(button, findsOneWidget);

    await tester.tap(button, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('btn_send_menu_now')));
    await tester.pumpAndSettle();
    expect(immediate, 1);
    expect(queued, 0);

    await tester.tap(button, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('btn_send_menu_queue')));
    await tester.pumpAndSettle();
    expect(queued, 1);

    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(queued, 2);
  });

  testWidgets('no send-now menu when nothing would be queued', (tester) async {
    await tester.pumpWidget(
      _wrap(
        ComposerSendButton(
          generating: false,
          hasContent: true,
          sendImmediately: false,
          useCtrlEnter: false,
          onCancel: () {},
          onSubmit: () {},
          onSubmitImmediately: () {},
        ),
      ),
    );
    await tester.tap(
      find.byKey(const ValueKey('btn_send')),
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('btn_send_menu_now')), findsNothing);
  });
}
