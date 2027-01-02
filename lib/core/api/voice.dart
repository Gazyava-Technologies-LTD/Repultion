import 'dart:async';

import 'package:flutter/foundation.dart';

import '../controllers/voice.dart';
import '../models.dart';

mixin VoiceApi {
  @protected
  VoiceController get voiceController;

  VoiceStatus get voiceStatus => voiceController.status;

  VoiceState get voiceState => voiceController.state;

  bool get voiceStatusLoaded => voiceController.statusLoaded;

  bool get voiceLoadingStatus => voiceController.loadingStatus;

  bool get voiceNeedsLocalSetupPrompt => voiceController.needsLocalSetupPrompt;

  String? get voiceSetupPromptTargetKey => voiceController.setupPromptTargetKey;

  String? get voiceError => voiceController.activeError;

  String get voiceInterimTranscript => voiceController.liveInterimText;

  VoidCallback registerVoiceTranscriptHandler(
    String targetKey,
    VoiceTranscriptHandler handler,
  ) => voiceController.registerTranscriptHandler(targetKey, handler);

  Future<void> refreshVoiceStatus() => voiceController.refreshVoiceStatus();

  Future<void> toggleVoiceInput({
    String targetKey = 'main',
    bool isSplit = false,
  }) =>
      voiceController.toggleVoiceInput(targetKey: targetKey, isSplit: isSplit);

  Future<void> stopVoiceRecording() => voiceController.stopVoiceRecording();

  void cancelVoiceInput() => voiceController.cancelVoiceInput();

  Future<void> installLocalVoiceEngine({String? modelId}) =>
      voiceController.installLocalVoiceEngine(modelId: modelId);

  Future<bool> deleteLocalVoiceModel(String modelId) =>
      voiceController.deleteLocalVoiceModel(modelId);

  void dismissVoicePrompt() => voiceController.dismissVoicePrompt();

  void dismissVoiceError() => voiceController.dismissVoiceError();

  bool get supportsVoiceMode => voiceController.supportsVoiceMode;

  VoiceModeState get voiceModeState => voiceController.voiceModeState;

  bool get isVoiceModeActive => voiceController.isVoiceModeActive;

  String? get voiceModeError => voiceController.activeVoiceModeError;

  Future<void> toggleVoiceMode() => voiceController.toggleVoiceMode();

  Future<void> startVoiceMode() => voiceController.startVoiceMode();

  void stopVoiceMode() => voiceController.stopVoiceMode();

  void toggleVoiceModeMute() => voiceController.toggleVoiceModeMute();

  void setVoiceModeSpeed(double speed) =>
      voiceController.setVoiceModeSpeed(speed);

  void cycleVoiceModeSpeed() => voiceController.cycleVoiceModeSpeed();

  bool previewVoicePreset(String voiceName) =>
      voiceController.previewVoicePreset(voiceName);

  void dismissVoiceModeError() => voiceController.dismissVoiceModeError();

  NarrationState get narrationState => voiceController.narrationState;

  bool startNarration({required String userText}) =>
      voiceController.startNarration(userText: userText);

  Future<bool> sendNarrationTurn({
    String? sessionId,
    required String text,
    String role = 'user',
    bool turnComplete = true,
  }) => voiceController.sendNarrationTurn(
    sessionId: sessionId,
    text: text,
    role: role,
    turnComplete: turnComplete,
  );

  Future<bool> endNarration({String? sessionId}) =>
      voiceController.endNarration(sessionId: sessionId);

  Future<List<VoiceCallDebugSession>> getVoiceCallDebug({String? cascadeId}) =>
      voiceController.getVoiceCallDebug(cascadeId: cascadeId);
}
