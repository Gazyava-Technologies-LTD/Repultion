import 'package:agy_client/core/models.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/pages/chat/voice_controls.dart';
import 'package:agy_client/ui/pages/settings/general.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _VoiceUiController extends HermeticTestController {
  _VoiceUiController(FakeNativeBackend backend) : super(backend: backend);

  @override
  String? activeCascadeId = 'main-chat';

  @override
  String? splitCascadeId = 'split-chat';

  @override
  ServerStatus get serverStatus =>
      const ServerStatus(state: 'running', port: 9411);

  @override
  List<ChatStep> splitVisibleSteps = const [];

  void emitVoiceState(Map<String, dynamic> event) {
    voiceController.handleVoiceStateEvent(event);
  }

  void emitVoiceModeState(Map<String, dynamic> event) {
    voiceController.handleVoiceModeStateEvent(event);
  }

  void emitVoiceTranscript(Map<String, dynamic> event) {
    voiceController.handleVoiceTranscriptEvent(event);
  }
}

VoiceStatus _voiceStatus({
  bool runtimeInstalled = true,
  bool modelInstalled = true,
}) => VoiceStatus(
  runtimeInstalled: runtimeInstalled,
  runtimeVersion: 'v2.0.4',
  activeModelId: 'giga-am-v4-ru-en',
  activeModelInstalled: modelInstalled,
  models: [
    VoiceModelInfo(
      id: 'giga-am-v4-ru-en',
      displayName: 'GigaAM v4 RU/EN',
      description: 'Offline Russian and English model',
      kind: 'nemo_transducer',
      sizeBytes: 166999918,
      installed: modelInstalled,
      isDefault: true,
    ),
    const VoiceModelInfo(
      id: 'whisper-tiny',
      displayName: 'Whisper Tiny',
      description: 'Compact multilingual model',
      kind: 'whisper',
      sizeBytes: 116204861,
      installed: false,
    ),
  ],
  devices: const [
    VoiceInputDevice(id: 'mic-1', name: 'Studio USB Mic', isDefault: true),
  ],
);

Widget _wrap(
  Widget child, {
  Brightness brightness = Brightness.dark,
  double textScale = 1.0,
  bool disableAnimations = true,
}) => MaterialApp(
  theme: buildAgyTheme(
    brightness: brightness,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: MediaQuery(
    data: MediaQueryData(
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
    ),
    child: Scaffold(body: child),
  ),
);

void main() {
  test('insertTranscriptAtSelection applies smart spacing around cursor', () {
    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);

    insertTranscriptAtSelection(ctrl, 'hello');
    expect(ctrl.text, 'hello');
    expect(ctrl.selection.baseOffset, 5);

    insertTranscriptAtSelection(ctrl, 'world');
    expect(ctrl.text, 'hello world');
    expect(ctrl.selection.baseOffset, 11);

    ctrl.value = const TextEditingValue(
      text: 'foo bar',
      selection: TextSelection.collapsed(offset: 4),
    );
    insertTranscriptAtSelection(ctrl, 'baz');
    expect(ctrl.text, 'foo baz bar');
    expect(ctrl.selection.baseOffset, 7);

    ctrl.value = const TextEditingValue(
      text: 'hello',
      selection: TextSelection.collapsed(offset: 5),
    );
    insertTranscriptAtSelection(ctrl, ', friend!');
    expect(ctrl.text, 'hello, friend!');

    ctrl.value = const TextEditingValue(
      text: 'replace me now',
      selection: TextSelection(baseOffset: 8, extentOffset: 10),
    );
    insertTranscriptAtSelection(ctrl, 'this');
    expect(ctrl.text, 'replace me this now');
    expect(ctrl.selection.baseOffset, 15);
  });

  testWidgets(
    'ChatComposer places mic button right next to Send, records, and cancels on Escape',
    (tester) async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _voiceStatus(),
      );
      final ctrl = _VoiceUiController(backend);
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 720,
            child: ChatComposer(
              controller: ctrl,
              isEmptyDraft: false,
              onOpenPlugins: () {},
              onSend: (_, _) async {},
            ),
          ),
        ),
      );
      await tester.pump();

      final micFinder = find.byType(ComposerVoiceButton);
      final sendFinder = find.byIcon(Symbols.arrow_forward_rounded);
      expect(micFinder, findsOneWidget);
      expect(sendFinder, findsOneWidget);

      final micRect = tester.getRect(micFinder);
      final sendRect = tester.getRect(sendFinder);
      expect(micRect.right, lessThanOrEqualTo(sendRect.left));
      expect((micRect.center.dy - sendRect.center.dy).abs(), lessThan(8));

      await tester.tap(micFinder);
      await tester.pump();
      expect(backend.startVoiceCalls, 1);
      expect(find.text('Done'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(find.text('0:00'), findsOneWidget);

      // Focus composer input and press Escape -> cancels recording.
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(backend.cancelVoiceCalls, 1);
      expect(find.text('Done'), findsNothing);

      // Transcript after cancel is dropped until the next recording starts.
      ctrl.emitVoiceTranscript({'targetKey': 'main', 'text': 'cancelled note'});
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '',
      );

      // Start a new recording and verify transcript insertion writes into composer input.
      await tester.tap(micFinder);
      await tester.pump();
      expect(backend.startVoiceCalls, 2);
      ctrl.emitVoiceTranscript({'targetKey': 'main', 'text': 'voice note'});
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'voice note',
      );
    },
  );

  testWidgets('SplitChatPane places mic button immediately left of Send', (
    tester,
  ) async {
    final backend = FakeNativeBackend(
      supportsVoiceInput: true,
      serverState: 'running',
      initialVoiceStatus: _voiceStatus(),
    );
    final ctrl = _VoiceUiController(backend);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 420,
          height: 540,
          child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
        ),
      ),
    );
    await tester.pump();

    final micRect = tester.getRect(find.byType(ComposerVoiceButton));
    final sendRect = tester.getRect(find.byIcon(Symbols.arrow_forward_rounded));
    expect(micRect.right, lessThanOrEqualTo(sendRect.left));
    expect((micRect.center.dy - sendRect.center.dy).abs(), lessThan(8));
  });

  testWidgets(
    'GeneralSettings Voice Input renders streaming dictation settings with no overflow at 2x scale',
    (tester) async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _voiceStatus(),
      );
      final ctrl = _VoiceUiController(backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      tester.view.physicalSize = const Size(920, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        _wrap(
          SizedBox(width: 420, height: 700, child: GeneralSettings(ctrl)),
          textScale: 2.0,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);

      await tester.scrollUntilVisible(
        find.text('Voice Input'),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      expect(find.text('Voice Input'), findsOneWidget);
      expect(ctrl.settings.voiceEngine, 'antigravity');
      expect(find.text('Local (Offline)'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ComposerVoiceStrip handles recording/interim/transcribing/cancelling/error at narrow 2x scale with reduced motion',
    (tester) async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _voiceStatus(),
      );
      final ctrl = _VoiceUiController(backend);
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 340,
            child: ComposerVoiceStrip(controller: ctrl, targetKey: 'main'),
          ),
          textScale: 2.0,
          disableAnimations: true,
        ),
      );

      // Recording state with live interim transcript has no overflow under reduced motion.
      ctrl.emitVoiceState({
        'type': 'voiceState',
        'state': const VoiceState(
          phase: VoicePhase.recording,
          targetKey: 'main',
          elapsedMs: 3000,
        ).toJson(),
      });
      ctrl.emitVoiceTranscript({
        'targetKey': 'main',
        'text': 'live streaming words',
        'isFinal': false,
      });
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.binding.transientCallbackCount, 0);
      expect(find.text('live streaming words'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(backend.cancelVoiceCalls, 1);

      // Transcribing state uses static icon under reduced motion.
      ctrl.emitVoiceState({
        'type': 'voiceState',
        'state': const VoiceState(
          phase: VoicePhase.transcribing,
          targetKey: 'main',
          statusMessage: 'Transcribing speech…',
        ).toJson(),
      });
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.binding.transientCallbackCount, 0);
      expect(find.text('Transcribing speech…'), findsOneWidget);

      // Cancelling state uses static icon under reduced motion with no overflow.
      ctrl.emitVoiceState({
        'type': 'voiceState',
        'state': const VoiceState(
          phase: VoicePhase.cancelling,
          statusMessage: 'Cancelling…',
        ).toJson(),
      });
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.binding.transientCallbackCount, 0);
      expect(find.text('Cancelling…'), findsOneWidget);

      // Error state renders and dismiss clears it.
      ctrl.emitVoiceState({
        'type': 'voiceState',
        'state': const VoiceState(
          phase: VoicePhase.idle,
          error: 'Microphone access denied.',
        ).toJson(),
      });
      await tester.pump();
      expect(find.text('Microphone access denied.'), findsOneWidget);
      await tester.tap(find.byTooltip('Dismiss error'));
      await tester.pump();
      expect(ctrl.voiceError, isNull);
      expect(find.text('Microphone access denied.'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ChatComposer shows Antigravity Start Voice mode button when empty and switches to Send on text input',
    (tester) async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        supportsVoiceMode: true,
        serverState: 'running',
        initialVoiceStatus: _voiceStatus(),
      );
      final ctrl = _VoiceUiController(backend);
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 680,
            child: ChatComposer(
              controller: ctrl,
              isEmptyDraft: false,
              onOpenPlugins: () {},
              onSend: (_, _) async {},
            ),
          ),
        ),
      );
      await tester.pump();

      // Empty composer shows circular Start Voice mode button right of mic.
      final voiceModeBtn = find.byKey(const ValueKey('btn_voice_mode'));
      expect(voiceModeBtn, findsOneWidget);
      expect(find.byTooltip('Start Voice mode'), findsOneWidget);
      expect(find.byKey(const ValueKey('btn_send')), findsNothing);

      // Entering text switches the slot to the Send button.
      await tester.enterText(find.byType(TextField), 'Hello');
      await tester.pump();
      expect(find.byKey(const ValueKey('btn_send')), findsOneWidget);
      expect(voiceModeBtn, findsNothing);

      // Clearing text restores Start Voice mode; tapping starts session & shows bar.
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      expect(voiceModeBtn, findsOneWidget);

      await tester.tap(voiceModeBtn);
      await tester.pump();
      expect(backend.startVoiceModeCalls, 1);
      expect(find.byKey(const ValueKey('voice_mode_bar')), findsOneWidget);
      expect(find.text('Listening'), findsOneWidget);
      expect(find.text('End'), findsOneWidget);

      // Mute & speed controls work in-bar.
      await tester.tap(find.byKey(const ValueKey('btn_voice_mode_mute')));
      await tester.pump();
      expect(backend.muteVoiceModeCalls, 1);
      expect(find.text('Muted'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('btn_voice_mode_speed')));
      await tester.pump();
      expect(backend.speedVoiceModeCalls, 1);
      expect(find.text('1.25x'), findsOneWidget);

      // Escape ends active Voice mode cleanly.
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(backend.stopVoiceModeCalls, 1);
      expect(find.byKey(const ValueKey('voice_mode_bar')), findsNothing);
    },
  );

  testWidgets(
    'ComposerVoiceModeBar renders cleanly at 340px, 2x text scale, and reduced motion',
    (tester) async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        supportsVoiceMode: true,
        serverState: 'running',
        initialVoiceStatus: _voiceStatus(),
      );
      final ctrl = _VoiceUiController(backend);
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrap(
          SizedBox(width: 340, child: ComposerVoiceModeBar(controller: ctrl)),
          textScale: 2.0,
          disableAnimations: true,
        ),
      );

      ctrl.emitVoiceModeState({
        'type': 'voiceModeState',
        'state': const VoiceModeState(
          phase: VoiceModePhase.speaking,
          cascadeId: 'main-chat',
          agentLevel: 0.72,
          elapsedMs: 14000,
          userTranscript: 'Can you check the build?',
          agentTranscript: 'Checking the latest release build now.',
          playbackSpeed: 1.0,
          generation: 1,
        ).toJson(),
      });
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.binding.transientCallbackCount, 0);
      expect(find.text('Speaking'), findsOneWidget);
      expect(find.text('0:14'), findsOneWidget);
      expect(
        find.text('Checking the latest release build now.'),
        findsOneWidget,
      );

      ctrl.emitVoiceModeState({
        'type': 'voiceModeState',
        'state': const VoiceModeState(
          phase: VoiceModePhase.listening,
          cascadeId: 'main-chat',
          micLevel: 0.45,
          elapsedMs: 16000,
          userTranscript: 'Can you check the build?',
          playbackSpeed: 1.0,
          generation: 2,
        ).toJson(),
      });
      await tester.pump();
      expect(find.text('Listening'), findsOneWidget);
      expect(find.text('Can you check the build?'), findsOneWidget);

      ctrl.emitVoiceModeState({
        'type': 'voiceModeState',
        'state': const VoiceModeState(
          phase: VoiceModePhase.idle,
          error: 'Voice mode access denied.',
          generation: 3,
        ).toJson(),
      });
      await tester.pump();
      expect(find.text('Voice mode access denied.'), findsOneWidget);
      await tester.tap(find.byTooltip('Dismiss Voice mode error'));
      await tester.pump();
      expect(ctrl.voiceModeError, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ChatStepCard strips <voice_instructions> and synthetic wav chip from Voice mode user turns',
    (tester) async {
      const rawVoicePrompt = '''
<voice_instructions>
With <talker_agent_context>, a live voice handles casual chat, sends tasks here, and speaks your reply.
</voice_instructions>
<talker_agent_context>
[2026-12-26T11:49:31-08:00] user: "Проверь, сколько места на диске C."
[2026-12-26T11:49:33-08:00] talker: "Проверяю состояние вашей памяти."
</talker_agent_context>''';

      const step = ChatStep(
        index: 0,
        kind: ChatStepKind.userInput,
        rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
        status: 'CORTEX_STEP_STATUS_DONE',
        text: rawVoicePrompt,
        mediaBase64: [
          PendingAttachment(
            name: 'uploaded_media_1798314574319.wav',
            mimeType: 'audio/wav',
            base64Data: '',
          ),
        ],
      );

      expect(step.voiceUserMessage, isNotNull);
      expect(step.displayUserText, 'Проверь, сколько места на диске C.');
      expect(step.visibleUserMedia, isEmpty);

      await tester.pumpWidget(
        _wrap(
          const SizedBox(
            width: 680,
            child: ChatStepCard(
              step: step,
              codeFontSize: 13.0,
              showThinking: true,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Проверь, сколько места на диске C.'), findsOneWidget);
      expect(find.text('Проверяю состояние вашей памяти.'), findsOneWidget);
      expect(find.byType(VoiceModeIcon), findsOneWidget);
      expect(find.textContaining('<voice_instructions>'), findsNothing);
      expect(find.textContaining('uploaded_media_1798314574319.wav'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
