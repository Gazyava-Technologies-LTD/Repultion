import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/events.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _AutoCreateVoiceBackend extends FakeNativeBackend {
  _AutoCreateVoiceBackend()
    : super(
        supportsVoiceInput: true,
        supportsVoiceMode: true,
        serverState: 'running',
        initialVoiceStatus: _readyStatus(),
      );

  int _seq = 0;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'StartCascade') {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'requestId': requestId,
            'ok': true,
            'data': {'cascadeId': 'auto-conv-${++_seq}'},
          },
        ),
      );
      return;
    }
    super.rpcAsync(requestId, service, method, body);
  }
}

class _VoiceTestController extends HermeticTestController {
  _VoiceTestController(FakeNativeBackend backend) : super(backend: backend);

  @override
  String? activeCascadeId = 'conv-1';

  @override
  String? splitCascadeId = 'split-1';

  void emitVoiceState(Map<String, dynamic> event) {
    voiceController.handleVoiceStateEvent(event);
  }

  void emitVoiceModeState(Map<String, dynamic> event) {
    voiceController.handleVoiceModeStateEvent(event);
  }

  void emitVoiceTranscript(Map<String, dynamic> event) {
    voiceController.handleVoiceTranscriptEvent(event);
  }

  int createdConversationCalls = 0;

  @override
  Future<String?> createNewConversation({String? workspaceUri}) async {
    createdConversationCalls++;
    activeCascadeId = 'created-conv-$createdConversationCalls';
    return activeCascadeId;
  }
}

VoiceStatus _readyStatus() => const VoiceStatus(
  runtimeInstalled: true,
  runtimeVersion: 'v2.0.4',
  activeModelId: 'giga-am-v4-ru-en',
  activeModelInstalled: true,
  models: [
    VoiceModelInfo(
      id: 'giga-am-v4-ru-en',
      displayName: 'GigaAM v4 RU/EN',
      description: 'Offline Russian and English model',
      kind: 'nemo_transducer',
      sizeBytes: 166999918,
      installed: true,
      isDefault: true,
    ),
  ],
  devices: [
    VoiceInputDevice(id: 'mic-1', name: 'Built-in Mic', isDefault: true),
  ],
);

void main() {
  test(
    'ClientSettings voice defaults, copyWith clear flags, and JSON round-trip',
    () {
      const defaults = ClientSettings();
      expect(defaults.voiceEngine, 'antigravity');
      expect(defaults.voiceModelId, 'giga-am-v4-ru-en');
      expect(defaults.voiceLanguage, 'auto');
      expect(defaults.voiceInputDevice, isNull);
      expect(defaults.voiceRuntimePath, isNull);
      expect(
        defaults.voiceApiUrl,
        'https://api.groq.com/openai/v1/audio/transcriptions',
      );
      expect(defaults.voiceApiModel, 'whisper-large-v3-turbo');
      expect(defaults.voiceApiKey, '');

      final legacyDecoded = ClientSettings.fromJson(const {});
      expect(legacyDecoded.voiceEngine, 'antigravity');
      expect(legacyDecoded.voiceModelId, 'giga-am-v4-ru-en');
      expect(legacyDecoded.voiceLanguage, 'auto');

      final custom = defaults.copyWith(
        voiceEngine: 'openai_compatible',
        voiceModelId: 'whisper-small',
        voiceLanguage: 'ru',
        voiceInputDevice: 'mic-usb',
        voiceRuntimePath: '/opt/sherpa/sherpa-onnx-offline',
        voiceApiUrl: 'http://127.0.0.1:8000/v1/audio/transcriptions',
        voiceApiModel: 'whisper-1',
        voiceApiKey: 'test-token-value',
      );
      final roundTrip = ClientSettings.fromJson(custom.toJson());
      expect(roundTrip.voiceEngine, 'antigravity');
      expect(roundTrip.voiceModelId, 'whisper-small');
      expect(roundTrip.voiceLanguage, 'ru');
      expect(roundTrip.voiceInputDevice, 'mic-usb');
      expect(roundTrip.voiceRuntimePath, '/opt/sherpa/sherpa-onnx-offline');
      expect(
        roundTrip.voiceApiUrl,
        'http://127.0.0.1:8000/v1/audio/transcriptions',
      );
      expect(roundTrip.voiceApiModel, 'whisper-1');
      expect(roundTrip.voiceApiKey, 'test-token-value');

      final cleared = roundTrip.copyWith(
        clearVoiceInputDevice: true,
        clearVoiceRuntimePath: true,
      );
      expect(cleared.voiceInputDevice, isNull);
      expect(cleared.voiceRuntimePath, isNull);
    },
  );

  test(
    'VoiceController starts live streaming immediately without local install prompt and delivers interim/final transcripts',
    () async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: const VoiceStatus(
          runtimeInstalled: false,
          activeModelInstalled: false,
        ),
      );
      final ctrl = _VoiceTestController(backend);
      addTearDown(ctrl.dispose);

      final received = <String>[];
      final unregister = ctrl.registerVoiceTranscriptHandler('main', (text) {
        received.add(text);
        return true;
      });
      addTearDown(unregister);

      await ctrl.toggleVoiceInput(targetKey: 'main');
      expect(ctrl.voiceNeedsLocalSetupPrompt, isFalse);
      expect(backend.startVoiceCalls, 1);
      expect(ctrl.voiceState.isRecording, isTrue);

      // Interim transcript updates live preview without committing to composer yet.
      ctrl.emitVoiceTranscript({
        'targetKey': 'main',
        'text': 'hello wor',
        'isFinal': false,
      });
      expect(ctrl.voiceInterimTranscript, 'hello wor');
      expect(received, isEmpty);

      // Final transcript clears interim preview and inserts text.
      ctrl.emitVoiceTranscript({
        'targetKey': 'main',
        'text': 'hello world',
        'isFinal': true,
      });
      expect(ctrl.voiceInterimTranscript, '');
      expect(received, ['hello world']);

      await ctrl.stopVoiceRecording();
      expect(backend.stopVoiceCalls, 1);
      expect(ctrl.voiceState.isTranscribing, isTrue);

      ctrl.cancelVoiceInput();
      expect(backend.cancelVoiceCalls, 1);
      expect(ctrl.voiceState.isIdle, isTrue);
    },
  );

  test('Voice transcript writes to active handler or captured draft after conversation switch', () async {
    final backend = FakeNativeBackend(
      supportsVoiceInput: true,
      serverState: 'running',
      initialVoiceStatus: _readyStatus(),
    );
    final ctrl = _VoiceTestController(backend);
    addTearDown(ctrl.dispose);

    final received = <String>[];
    final unregister = ctrl.registerVoiceTranscriptHandler('main', (text) {
      received.add(text);
      return true;
    });

    await ctrl.toggleVoiceInput(targetKey: 'main');
    ctrl.emitVoiceTranscript({'targetKey': 'main', 'text': 'hello world'});
    ctrl.emitVoiceState({
      'type': 'voiceState',
      'state': const VoiceState(phase: VoicePhase.idle).toJson(),
    });
    expect(received, ['hello world']);

    // Switch conversation while recording -> fallback writes into captured draft with space.
    ctrl.setDraftText('conv-1', 'Draft');
    ctrl.activeCascadeId = 'conv-1';
    await ctrl.toggleVoiceInput(targetKey: 'main');
    ctrl.activeCascadeId = 'conv-2';
    ctrl.emitVoiceTranscript({'targetKey': 'main', 'text': 'dictated text'});
    ctrl.emitVoiceState({
      'type': 'voiceState',
      'state': const VoiceState(phase: VoicePhase.idle).toJson(),
    });
    expect(ctrl.getDraftText('conv-1'), 'Draft dictated text');
    expect(ctrl.getDraftText('conv-2'), '');
    expect(received, ['hello world']);

    // Split conversation switch fallback.
    ctrl.setDraftText('split-1', 'Split', split: true);
    ctrl.splitCascadeId = 'split-1';
    await ctrl.toggleVoiceInput(targetKey: 'split', isSplit: true);
    ctrl.splitCascadeId = 'split-2';
    ctrl.emitVoiceTranscript({'targetKey': 'split', 'text': 'note'});
    ctrl.emitVoiceState({
      'type': 'voiceState',
      'state': const VoiceState(phase: VoicePhase.idle).toJson(),
    });
    expect(ctrl.getDraftText('split-1', split: true), 'Split note');
    expect(ctrl.getDraftText('split-2', split: true), '');

    unregister();
  });

  test(
    'ChangeSlice.voice stays isolated from shellChanges and root listeners',
    () async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _readyStatus(),
      );
      final ctrl = _VoiceTestController(backend);
      addTearDown(ctrl.dispose);

      var voiceTicks = 0;
      var shellTicks = 0;
      var rootTicks = 0;
      ctrl.voiceChanges.addListener(() => voiceTicks++);
      ctrl.shellChanges.addListener(() => shellTicks++);
      ctrl.addListener(() => rootTicks++);

      ctrl.emitVoiceState({
        'type': 'voiceState',
        'state': const VoiceState(
          phase: VoicePhase.recording,
          targetKey: 'main',
          level: 0.65,
          elapsedMs: 1200,
        ).toJson(),
      });

      expect(voiceTicks, 1);
      expect(shellTicks, 0);
      expect(rootTicks, 0);
    },
  );

  test(
    'EventPoller.computePollInterval speeds up when hasActiveVoice is true',
    () {
      final idle = EventPoller.computePollInterval(
        inTray: false,
        activeIsRunning: false,
        hasPendingRpcs: false,
        isStarting: false,
        loadingConversation: false,
        hasTerminals: false,
      );
      final activeVoice = EventPoller.computePollInterval(
        inTray: false,
        activeIsRunning: false,
        hasPendingRpcs: false,
        isStarting: false,
        loadingConversation: false,
        hasTerminals: false,
        hasActiveVoice: true,
      );
      final trayVoice = EventPoller.computePollInterval(
        inTray: true,
        activeIsRunning: false,
        hasPendingRpcs: false,
        isStarting: false,
        loadingConversation: false,
        hasTerminals: false,
        hasActiveVoice: true,
      );
      expect(activeVoice.inMilliseconds, lessThan(idle.inMilliseconds));
      expect(activeVoice.inMilliseconds, 33);
      expect(trayVoice.inMilliseconds, 350);
    },
  );

  test('Rapid toggle, cancel during installing/transcribing, empty transcript, and error clearing', () async {
    final backend = FakeNativeBackend(
      supportsVoiceInput: true,
      serverState: 'running',
      initialVoiceStatus: _readyStatus(),
    );
    final ctrl = _VoiceTestController(backend);
    addTearDown(ctrl.dispose);

    // Empty/whitespace transcript is ignored and does not dirty draft.
    ctrl.setDraftText('conv-1', 'Keep');
    final received = <String>[];
    final unregister = ctrl.registerVoiceTranscriptHandler('main', (text) {
      received.add(text);
      return true;
    });
    await ctrl.toggleVoiceInput(targetKey: 'main');
    ctrl.emitVoiceTranscript({'targetKey': 'main', 'text': '   '});
    expect(received, isEmpty);
    expect(ctrl.getDraftText('conv-1'), 'Keep');

    // Second toggle while recording stops and enters transcribing; third cancels.
    await ctrl.toggleVoiceInput(targetKey: 'main');
    expect(backend.stopVoiceCalls, 1);
    expect(ctrl.voiceState.isTranscribing, isTrue);
    await ctrl.toggleVoiceInput(targetKey: 'main');
    expect(backend.cancelVoiceCalls, 1);
    expect(ctrl.voiceState.isIdle, isTrue);

    // Installing ignores toggleVoiceInput and can be cancelled explicitly.
    await ctrl.installLocalVoiceEngine();
    expect(ctrl.voiceState.isInstalling, isTrue);
    await ctrl.toggleVoiceInput(targetKey: 'main');
    expect(backend.startVoiceCalls, 1);
    ctrl.cancelVoiceInput();
    expect(backend.cancelVoiceCalls, 2);
    expect(ctrl.voiceState.isIdle, isTrue);

    // Error state clears on next toggleVoiceInput.
    ctrl.emitVoiceState({
      'type': 'voiceState',
      'state': const VoiceState(
        phase: VoicePhase.idle,
        error: 'No speech recognized.',
      ).toJson(),
    });
    expect(ctrl.voiceError, 'No speech recognized.');
    await ctrl.toggleVoiceInput(targetKey: 'main');
    expect(ctrl.voiceError, isNull);
    expect(ctrl.voiceState.isRecording, isTrue);
    unregister();
  });

  test('VoicePhase.cancelling parses as active/busy and blocks start/install until idle', () async {
    expect(VoicePhase.parse('cancelling'), VoicePhase.cancelling);
    const cancelling = VoiceState(
      phase: VoicePhase.cancelling,
      statusMessage: 'Cancelling…',
    );
    expect(cancelling.isCancelling, isTrue);
    expect(cancelling.isActive, isTrue);
    expect(cancelling.isIdle, isFalse);
    expect(VoiceState.fromJson(cancelling.toJson()), cancelling);

    final backend = FakeNativeBackend(
      supportsVoiceInput: true,
      serverState: 'running',
      initialVoiceStatus: _readyStatus(),
    );
    final ctrl = _VoiceTestController(backend);
    addTearDown(ctrl.dispose);

    ctrl.emitVoiceState({
      'type': 'voiceState',
      'state': cancelling.toJson(),
    });
    expect(ctrl.voiceState.isCancelling, isTrue);
    expect(ctrl.voiceState.isActive, isTrue);

    await ctrl.toggleVoiceInput(targetKey: 'main');
    await ctrl.installLocalVoiceEngine();
    expect(backend.startVoiceCalls, 0);
    expect(backend.installVoiceCalls, 0);

    ctrl.emitVoiceState({
      'type': 'voiceState',
      'state': const VoiceState(phase: VoicePhase.idle).toJson(),
    });
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.voiceState.isIdle, isTrue);
    expect(ctrl.voiceStatus.localReady, isTrue);
  });

  test('VoiceModeState JSON round-trip and formatting', () {
    const state = VoiceModeState(
      phase: VoiceModePhase.speaking,
      cascadeId: 'conv-42',
      muted: false,
      micLevel: 0.25,
      agentLevel: 0.85,
      elapsedMs: 65000,
      userTranscript: 'Hello there',
      agentTranscript: 'Hi! How can I help?',
      playbackSpeed: 1.25,
      voiceName: 'Aoede',
      generation: 3,
    );
    expect(state.isActive, isTrue);
    expect(state.isSpeaking, isTrue);
    expect(state.formattedDuration, '1:05');
    expect(state.formattedSpeed, '1.25x');
    expect(VoiceModeState.fromJson(state.toJson()), state);
  });

  test('Voice mode auto-creates conversation, toggles mute/speed, and stops dictation', () async {
    final backend = FakeNativeBackend(
      supportsVoiceInput: true,
      supportsVoiceMode: true,
      serverState: 'running',
      initialVoiceStatus: _readyStatus(),
      initialSettings: const ClientSettings(
        voiceLanguage: 'ru',
        voiceModeVoice: 'Aoede',
        voiceModeSpeed: 1.0,
      ),
    );
    final ctrl = _VoiceTestController(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    ctrl.activeCascadeId = null;

    // Start dictation first, then starting Voice mode cancels dictation cleanly.
    await ctrl.toggleVoiceInput(targetKey: 'main');
    expect(ctrl.voiceState.isRecording, isTrue);

    await ctrl.startVoiceMode();
    expect(backend.cancelVoiceCalls, 1);
    expect(ctrl.createdConversationCalls, 1);
    expect(backend.startVoiceModeCalls, 1);
    expect(backend.lastVoiceModeCascadeId, 'created-conv-1');
    expect(backend.lastVoiceModeVoiceName, 'Aoede');
    expect(backend.lastVoiceModeSpeed, 1.0);
    expect(backend.lastVoiceModeLanguage, 'ru');
    expect(ctrl.isVoiceModeActive, isTrue);
    expect(ctrl.voiceModeState.isListening, isTrue);

    ctrl.toggleVoiceModeMute();
    expect(backend.muteVoiceModeCalls, 1);
    expect(ctrl.voiceModeState.muted, isTrue);

    ctrl.cycleVoiceModeSpeed();
    expect(backend.speedVoiceModeCalls, 1);
    expect(ctrl.voiceModeState.playbackSpeed, 1.25);
    expect(ctrl.settings.voiceModeSpeed, 1.25);

    ctrl.stopVoiceMode();
    expect(backend.stopVoiceModeCalls, 1);
    expect(ctrl.isVoiceModeActive, isFalse);

    ctrl.emitVoiceModeState({
      'type': 'voiceModeState',
      'state': const VoiceModeState(
        phase: VoiceModePhase.idle,
        error: 'Voice service unavailable.',
        generation: 99,
      ).toJson(),
    });
    expect(ctrl.voiceModeError, 'Voice service unavailable.');
    ctrl.dismissVoiceModeError();
    expect(ctrl.voiceModeError, isNull);
  });

  test(
    'switching conversations or starting a new draft stops an active Voice mode session',
    () async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        supportsVoiceMode: true,
        serverState: 'running',
        initialVoiceStatus: _readyStatus(),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await ctrl.selectConversation('conv-1');
      await ctrl.startVoiceMode();
      expect(ctrl.isVoiceModeActive, isTrue);
      expect(ctrl.voiceModeState.cascadeId, 'conv-1');

      // Switching to another conversation disconnects Voice mode from conv-1.
      await ctrl.selectConversation('conv-2');
      expect(ctrl.isVoiceModeActive, isFalse);
      expect(backend.stopVoiceModeCalls, 1);

      // Starting a new draft also stops an active Voice mode session.
      await ctrl.startVoiceMode();
      expect(ctrl.isVoiceModeActive, isTrue);
      expect(ctrl.voiceModeState.cascadeId, 'conv-2');
      ctrl.startNewDraft();
      expect(ctrl.isVoiceModeActive, isFalse);
      expect(backend.stopVoiceModeCalls, 2);
    },
  );

  test(
    'starting Voice mode from an empty draft auto-creates and selects a conversation without self-cancelling',
    () async {
      final backend = _AutoCreateVoiceBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      expect(ctrl.activeCascadeId, isNull);
      await ctrl.startVoiceMode();

      expect(ctrl.activeCascadeId, 'auto-conv-1');
      expect(backend.startVoiceModeCalls, 1);
      expect(backend.lastVoiceModeCascadeId, 'auto-conv-1');
      expect(backend.stopVoiceModeCalls, 0);
      expect(ctrl.isVoiceModeActive, isTrue);
      expect(ctrl.voiceModeState.cascadeId, 'auto-conv-1');

      // Switching away after auto-creation still disconnects Voice mode.
      await ctrl.selectConversation('other-conv');
      expect(ctrl.isVoiceModeActive, isFalse);
      expect(backend.stopVoiceModeCalls, 1);
    },
  );

  test(
    'multiple final transcript fragments after Stop stay bound to the captured draft',
    () async {
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _readyStatus(),
      );
      final ctrl = _VoiceTestController(backend);
      addTearDown(ctrl.dispose);

      ctrl.setDraftText('conv-1', 'Base');
      ctrl.activeCascadeId = 'conv-1';
      await ctrl.toggleVoiceInput(targetKey: 'main');
      expect(ctrl.voiceState.isRecording, isTrue);

      // User stops recording (phase -> transcribing) and switches to conv-2.
      await ctrl.stopVoiceRecording();
      expect(ctrl.voiceState.isTranscribing, isTrue);
      ctrl.activeCascadeId = 'conv-2';

      // Multiple final fragments arrive before voiceState returns to idle.
      ctrl.emitVoiceTranscript({
        'targetKey': 'main',
        'text': 'first part',
        'isFinal': true,
      });
      ctrl.emitVoiceTranscript({
        'targetKey': 'main',
        'text': 'second part',
        'isFinal': true,
      });
      ctrl.emitVoiceState({
        'type': 'voiceState',
        'state': VoiceState(
          phase: VoicePhase.idle,
          generation: ctrl.voiceState.generation,
        ).toJson(),
      });

      expect(ctrl.getDraftText('conv-1'), 'Base first part second part');
      expect(ctrl.getDraftText('conv-2'), '');
    },
  );

  test('previewVoicePreset cycles through samples 1..3 and rejects unknown voices', () async {
    final backend = _SoundRecordingBackend();
    final ctrl = _VoiceTestController(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    expect(ctrl.previewVoicePreset(''), isTrue);
    expect(ctrl.previewVoicePreset('Fola'), isTrue);
    expect(ctrl.previewVoicePreset('fola'), isTrue);
    expect(ctrl.previewVoicePreset('Fola'), isTrue);
    expect(ctrl.previewVoicePreset('Arlo'), isTrue);
    expect(ctrl.previewVoicePreset('UnknownVoice'), isFalse);

    expect(
      backend.playedKinds,
      [
        'voice:fola:1',
        'voice:fola:2',
        'voice:fola:3',
        'voice:fola:1',
        'voice:arlo:1',
      ],
    );
  });
}

class _SoundRecordingBackend extends FakeNativeBackend {
  _SoundRecordingBackend() : super(serverState: 'running');

  final List<String> playedKinds = [];

  @override
  bool playNotificationSound(String kind, {double volume = 1.0}) {
    playedKinds.add(kind);
    return true;
  }
}
