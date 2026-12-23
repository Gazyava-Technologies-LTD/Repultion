import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/pages/chat/voice_controls.dart';
import 'package:agy_client/ui/pages/settings/general.dart';
import 'package:agy_client/ui/shell/navigation.dart';
import 'package:agy_client/ui/theme.dart';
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
      final sendFinder = find.byIcon(Icons.arrow_forward_rounded);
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
    final sendRect = tester.getRect(find.byIcon(Icons.arrow_forward_rounded));
    expect(micRect.right, lessThanOrEqualTo(sendRect.left));
    expect((micRect.center.dy - sendRect.center.dy).abs(), lessThan(8));
  });

  testWidgets(
    'GeneralSettings Voice Input switches local/API, hides secret key, and has no overflow at 2x scale',
    (tester) async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _voiceStatus(
          runtimeInstalled: false,
          modelInstalled: false,
        ),
        initialSettings: const ClientSettings(
          voiceApiKey: 'super-secret-token',
        ),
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
      expect(find.text('Install'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Switch to API mode and ensure raw API key is never rendered.
      await tester.scrollUntilVisible(
        find.text('API'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('API'));
      await tester.pump();
      await tester.tap(find.text('API'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(ctrl.settings.voiceEngine, 'openai_compatible');
      expect(find.text('Configured'), findsOneWidget);
      expect(find.textContaining('super-secret-token'), findsNothing);
      expect(find.text('Groq'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Return to Local mode and trigger install.
      await tester.scrollUntilVisible(
        find.text('Local (Offline)'),
        -150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('Local (Offline)'));
      await tester.pump();
      await tester.tap(find.text('Local (Offline)'));
      await tester.pump();
      await tester.scrollUntilVisible(
        find.text('Install'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('Install'));
      await tester.pump();
      await tester.tap(find.text('Install'));
      await tester.pump();
      expect(backend.installVoiceCalls, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ComposerVoiceStrip handles installing/transcribing/error/setup prompt at narrow 2x scale with reduced motion',
    (tester) async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _voiceStatus(
          runtimeInstalled: false,
          modelInstalled: false,
        ),
      );
      final ctrl = _VoiceUiController(backend);
      addTearDown(ctrl.dispose);

      var settingsOpened = 0;
      await tester.pumpWidget(
        _wrap(
          _FakeShellHost(
            onOpenSettings: () => settingsOpened++,
            child: SizedBox(
              width: 340,
              child: ComposerVoiceStrip(controller: ctrl, targetKey: 'main'),
            ),
          ),
          textScale: 2.0,
          disableAnimations: true,
        ),
      );

      // Indeterminate installing state has 0 repeating animations under reduced motion.
      ctrl.emitVoiceState({
        'type': 'voiceState',
        'state': const VoiceState(
          phase: VoicePhase.installing,
          progress: 0.0,
          statusMessage: 'Downloading speech engine…',
        ).toJson(),
      });
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.binding.transientCallbackCount, 0);
      expect(find.textContaining('Downloading speech engine'), findsOneWidget);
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

      // Setup prompt resolves ancestor ShellNavigation.openSettings().
      await ctrl.toggleVoiceInput(targetKey: 'main');
      await tester.pump();
      expect(ctrl.voiceNeedsLocalSetupPrompt, isTrue);
      expect(find.text('Settings'), findsOneWidget);
      await tester.tap(find.text('Settings'));
      await tester.pump();
      expect(settingsOpened, 1);
      expect(ctrl.voiceNeedsLocalSetupPrompt, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
}

class _FakeShellHost extends StatefulWidget {
  const _FakeShellHost({required this.onOpenSettings, required this.child});

  final VoidCallback onOpenSettings;
  final Widget child;

  @override
  State<_FakeShellHost> createState() => _FakeShellHostState();
}

class _FakeShellHostState extends State<_FakeShellHost> with ShellNavigation {
  @override
  Future<void> openSettings({bool openAccount = false}) async {
    widget.onOpenSettings();
  }

  @override
  Widget build(BuildContext context) => widget.child;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
