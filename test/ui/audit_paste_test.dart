import 'dart:convert';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/attachments.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _PasteAuditBackend extends FakeNativeBackend {
  _PasteAuditBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  Map<String, dynamic> clipboard = const {'kind': 'none'};
  int syncClipboardCalls = 0;
  int asyncClipboardCalls = 0;

  @override
  Map<String, dynamic> readClipboardMedia() {
    syncClipboardCalls++;
    return clipboard;
  }

  @override
  Future<Map<String, dynamic>> readClipboardMediaAsync() async {
    asyncClipboardCalls++;
    return clipboard;
  }
}

class _PasteTestController extends HermeticTestController {
  _PasteTestController({required super.backend});

  @override
  Future<void> refreshWslDistros() async {}
}

Widget _wrapComposer(AgyController controller) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(
    body: Align(
      alignment: Alignment.bottomCenter,
      child: SizedBox(
        width: 720,
        child: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => ChatComposer(
            controller: controller,
            isEmptyDraft: false,
            onOpenPlugins: () {},
            onSend: (text, atts) =>
                controller.sendMessage(text, attachments: atts),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets(
    'ctrl+v does not call synchronous clipboard ffi on the ui isolate',
    (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': 'pasted plain text'};
        }
        if (call.method == 'Clipboard.hasStrings') {
          return <String, dynamic>{'value': true};
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final backend = _PasteAuditBackend()..clipboard = const {'kind': 'none'};
      final ctrl = _PasteTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pumpWidget(_wrapComposer(ctrl));
      await tester.pump();

      await tester.tap(find.byType(EditableText));
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      try {
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }
      await tester.pump();
      await tester.pump();

      expect(backend.syncClipboardCalls, 0);
      expect(backend.asyncClipboardCalls, 1);
      final editable = tester.widget<EditableText>(find.byType(EditableText));
      expect(editable.controller.text, 'pasted plain text');
      expect(ctrl.getDraftAttachments(null), isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets('pasted image over attachment limit is rejected', (tester) async {
    final backend = _PasteAuditBackend();
    final ctrl = _PasteTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await tester.pumpWidget(_wrapComposer(ctrl));
    await tester.pump();

    await tester.tap(find.byType(EditableText));
    await tester.pump();

    final oversizedBytes = Uint8List(kMaxAttachmentBytes + 1024 * 1024);
    backend.clipboard = {
      'kind': 'image',
      'mimeType': 'image/png',
      'base64Data': base64Encode(oversizedBytes),
    };

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    try {
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    }
    await tester.pump();
    await tester.pump();

    expect(ctrl.getDraftAttachments(null), isEmpty);
    expect(ctrl.lastError, isNotNull);
    expect(ctrl.lastError, contains('16.0 MB'));
    expect(ctrl.lastError, contains('15 MB'));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
