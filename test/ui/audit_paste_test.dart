import 'dart:async';
import 'dart:convert';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/attachments.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_composer_shortcuts.dart';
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
  Completer<Map<String, dynamic>>? pendingClipboard;

  @override
  Map<String, dynamic> readClipboardMedia() {
    syncClipboardCalls++;
    return clipboard;
  }

  @override
  Future<Map<String, dynamic>> readClipboardMediaAsync() async {
    asyncClipboardCalls++;
    final gate = pendingClipboard;
    if (gate != null) {
      return gate.future;
    }
    return clipboard;
  }
}

class _PasteTestController extends HermeticTestController {
  _PasteTestController({required super.backend});

  @override
  Future<void> refreshWslDistros() async {}

  void switchActiveAccountForTest(String accountId) {
    updateClientSettings(settings.copyWith(activeAccountId: accountId));
    conversationState.conversationAccountRevision++;
  }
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

  testWidgets(
    'native Win+V paste bridge attaches clipboard image immediately and deduplicates Ctrl+V',
    (tester) async {
      final pngBytes = Uint8List.fromList([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      ]);
      final backend = _PasteAuditBackend()
        ..clipboard = {
          'kind': 'image',
          'mimeType': 'image/png',
          'base64Data': base64Encode(pngBytes),
        };
      final ctrl = _PasteTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pumpWidget(_wrapComposer(ctrl));
      await tester.pump();

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final codec = const StandardMethodCodec();

      // Unfocused composer ignores native paste triggers.
      await messenger.handlePlatformMessage(
        NativePasteBridge.channel.name,
        codec.encodeMethodCall(const MethodCall('onNativePaste')),
        (_) {},
      );
      await tester.pump();
      expect(backend.asyncClipboardCalls, 0);
      expect(ctrl.getDraftAttachments(null), isEmpty);

      // Focus input and simulate Win+V native paste followed immediately by
      // synthetic Ctrl+V within the dedupe window.
      await tester.tap(find.byType(EditableText));
      await tester.pump();

      await messenger.handlePlatformMessage(
        NativePasteBridge.channel.name,
        codec.encodeMethodCall(const MethodCall('onNativePaste')),
        (_) {},
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      try {
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }
      await tester.pump();
      await tester.pump();

      expect(backend.asyncClipboardCalls, 1);
      expect(ctrl.getDraftAttachments(null), hasLength(1));
      expect(ctrl.getDraftAttachments(null).single.mimeType, 'image/png');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'PasteTextIntent action attaches clipboard image instead of dropping it',
    (tester) async {
      final pngBytes = Uint8List.fromList([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x01, 0x02, 0x03, 0x04,
      ]);
      final backend = _PasteAuditBackend()
        ..clipboard = {
          'kind': 'image',
          'mimeType': 'image/png',
          'base64Data': base64Encode(pngBytes),
        };
      final ctrl = _PasteTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pumpWidget(_wrapComposer(ctrl));
      await tester.pump();

      await tester.tap(find.byType(EditableText));
      await tester.pump();

      final editableContext = tester.element(find.byType(EditableText));
      Actions.invoke(
        editableContext,
        const PasteTextIntent(SelectionChangedCause.toolbar),
      );
      await tester.pump();
      await tester.pump();

      expect(backend.asyncClipboardCalls, 1);
      expect(ctrl.getDraftAttachments(null), hasLength(1));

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

  testWidgets(
    'double ctrl+v during in-flight clipboard read pastes text only once',
    (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': 'once'};
        }
        if (call.method == 'Clipboard.hasStrings') {
          return <String, dynamic>{'value': true};
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final gate = Completer<Map<String, dynamic>>();
      final backend = _PasteAuditBackend()..pendingClipboard = gate;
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
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }
      expect(backend.asyncClipboardCalls, 1);

      gate.complete(const {'kind': 'none'});
      await tester.pump();
      await tester.pump();

      final editable = tester.widget<EditableText>(find.byType(EditableText));
      expect(editable.controller.text, 'once');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'losing focus during async clipboard read skips plain text paste',
    (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': 'should not paste'};
        }
        if (call.method == 'Clipboard.hasStrings') {
          return <String, dynamic>{'value': true};
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final gate = Completer<Map<String, dynamic>>();
      final backend = _PasteAuditBackend()..pendingClipboard = gate;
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

      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();

      gate.complete(const {'kind': 'none'});
      await tester.pump();
      await tester.pump();

      final editable = tester.widget<EditableText>(find.byType(EditableText));
      expect(editable.controller.text, isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'account switch on null->null draft during async clipboard read drops pasted image',
    (tester) async {
      final gate = Completer<Map<String, dynamic>>();
      final backend = _PasteAuditBackend()..pendingClipboard = gate;
      final ctrl = _PasteTestController(backend: backend);
      ctrl.switchActiveAccountForTest('acc-a');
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

      expect(ctrl.activeCascadeId, isNull);
      ctrl.switchActiveAccountForTest('acc-b');
      expect(ctrl.activeCascadeId, isNull);

      gate.complete({
        'kind': 'image',
        'mimeType': 'image/png',
        'base64Data': base64Encode([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
      });
      await tester.pump();
      await tester.pump();

      expect(ctrl.getDraftAttachments(null), isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'native Win+V paste bridge attaches clipboard image immediately and deduplicates Ctrl+V',
    (tester) async {
      final pngBytes = Uint8List.fromList([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      ]);
      final backend = _PasteAuditBackend()
        ..clipboard = {
          'kind': 'image',
          'mimeType': 'image/png',
          'base64Data': base64Encode(pngBytes),
        };
      final ctrl = _PasteTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pumpWidget(_wrapComposer(ctrl));
      await tester.pump();

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final codec = const StandardMethodCodec();

      // Unfocused composer ignores native paste triggers.
      await messenger.handlePlatformMessage(
        NativePasteBridge.channel.name,
        codec.encodeMethodCall(const MethodCall('onNativePaste')),
        (_) {},
      );
      await tester.pump();
      expect(backend.asyncClipboardCalls, 0);
      expect(ctrl.getDraftAttachments(null), isEmpty);

      // Focus input and simulate Win+V native paste followed immediately by
      // synthetic Ctrl+V within the dedupe window.
      await tester.tap(find.byType(EditableText));
      await tester.pump();

      await messenger.handlePlatformMessage(
        NativePasteBridge.channel.name,
        codec.encodeMethodCall(const MethodCall('onNativePaste')),
        (_) {},
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      try {
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }
      await tester.pump();
      await tester.pump();

      expect(backend.asyncClipboardCalls, 1);
      expect(ctrl.getDraftAttachments(null), hasLength(1));
      expect(ctrl.getDraftAttachments(null).single.mimeType, 'image/png');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'PasteTextIntent action attaches clipboard image instead of dropping it',
    (tester) async {
      final pngBytes = Uint8List.fromList([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x01, 0x02, 0x03, 0x04,
      ]);
      final backend = _PasteAuditBackend()
        ..clipboard = {
          'kind': 'image',
          'mimeType': 'image/png',
          'base64Data': base64Encode(pngBytes),
        };
      final ctrl = _PasteTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await tester.pumpWidget(_wrapComposer(ctrl));
      await tester.pump();

      await tester.tap(find.byType(EditableText));
      await tester.pump();

      final editableContext = tester.element(find.byType(EditableText));
      Actions.invoke(
        editableContext,
        const PasteTextIntent(SelectionChangedCause.toolbar),
      );
      await tester.pump();
      await tester.pump();

      expect(backend.asyncClipboardCalls, 1);
      expect(ctrl.getDraftAttachments(null), hasLength(1));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  test('cancel during async voice start discards recording and cancels backend', () async {
    final startGate = Completer<VoiceState>();
    final backend = _AsyncVoiceCancelBackend(startGate);
    final ctrl = _PasteTestController(backend: backend);
    addTearDown(ctrl.dispose);

    final startFuture = ctrl.toggleVoiceInput(targetKey: 'main');
    await Future<void>.delayed(Duration.zero);

    ctrl.cancelVoiceInput();
    expect(backend.cancelVoiceCalls, 1);

    startGate.complete(
      const VoiceState(
        phase: VoicePhase.recording,
        targetKey: 'main',
        generation: 2,
      ),
    );
    await startFuture;

    expect(ctrl.voiceState.isRecording, isFalse);
    expect(ctrl.voiceState.isIdle, isTrue);
    expect(backend.cancelVoiceCalls, 2);
  });
}

class _AsyncVoiceCancelBackend extends FakeNativeBackend {
  _AsyncVoiceCancelBackend(this.startGate)
    : super(
        nativeLoaded: false,
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: const VoiceStatus(
          runtimeInstalled: true,
          activeModelId: 'giga-am-v4-ru-en',
          activeModelInstalled: true,
        ),
      );

  final Completer<VoiceState> startGate;

  @override
  Future<VoiceState> startVoiceRecordingAsync({String targetKey = 'main'}) {
    startVoiceCalls++;
    return startGate.future;
  }

  @override
  VoiceState cancelVoiceInput() {
    cancelVoiceCalls++;
    return const VoiceState(phase: VoicePhase.idle, generation: 1);
  }
}
