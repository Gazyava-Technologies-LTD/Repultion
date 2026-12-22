import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter/foundation.dart' show VoidCallback;

class FakeNativeBackend extends MockAgyCoreBackend {
  FakeNativeBackend({
    this.nativeLoaded = true,
    this.alphaState = 'unpatched',
    this.canRestore = false,
    this.serverState = 'stopped',
    this.supportsEventWakeup = false,
    this.supportsVoiceInput = false,
    VoiceStatus? initialVoiceStatus,
    ClientSettings? initialSettings,
  }) : voiceStatus = initialVoiceStatus ?? const VoiceStatus(),
       _storedSettings = initialSettings ?? const ClientSettings();

  final bool nativeLoaded;
  String alphaState;
  bool canRestore;
  String serverState;
  @override
  final bool supportsEventWakeup;
  @override
  bool supportsVoiceInput;
  VoiceStatus voiceStatus;
  int startVoiceCalls = 0;
  int stopVoiceCalls = 0;
  int cancelVoiceCalls = 0;
  int installVoiceCalls = 0;
  int deleteModelCalls = 0;
  String? lastVoiceTargetKey;
  String? lastInstalledModelId;
  String? lastDeletedModelId;
  VoiceState Function(String targetKey)? onStartVoice;
  VoiceState Function()? onStopVoice;
  VoiceState Function()? onCancelVoice;
  VoiceState Function(String? modelId)? onInstallVoice;
  bool Function(String modelId)? onDeleteVoiceModel;
  VoidCallback? eventWakeup;
  ClientSettings _storedSettings;
  int startServerCalls = 0;
  int stopServerCalls = 0;
  int stopServerAsyncCalls = 0;
  String? lastStartedBinaryPath;
  String? initializedDataDir;

  @override
  bool get isNativeLoaded => nativeLoaded;

  @override
  bool hasPendingEvents() => !supportsEventWakeup || hasQueuedEvents;

  @override
  void setEventWakeup(VoidCallback? onWakeup) {
    eventWakeup = onWakeup;
    if (hasQueuedEvents) onWakeup?.call();
  }

  @override
  void enqueueEvent(CoreEvent event) {
    final wasEmpty = !hasQueuedEvents;
    super.enqueueEvent(event);
    if (wasEmpty) eventWakeup?.call();
  }

  void enqueueEvents(Iterable<CoreEvent> events, {bool wakeup = true}) {
    final wasEmpty = !hasQueuedEvents;
    for (final event in events) {
      super.enqueueEvent(event);
    }
    if (wakeup && wasEmpty && hasQueuedEvents) eventWakeup?.call();
  }

  @override
  ClientSettings init({String? dataDir}) {
    initializedDataDir = dataDir;
    return _storedSettings;
  }

  @override
  ClientSettings getClientSettings() => _storedSettings;

  @override
  ClientSettings saveClientSettings(ClientSettings settings) {
    _storedSettings = settings;
    return _storedSettings;
  }

  @override
  ServerStatus getServerStatus() => ServerStatus(
        state: serverState,
        port: serverState == 'running' ? 7671 : 0,
        pid: serverState == 'running' ? 4242 : null,
      );

  @override
  ServerStatus stopServer() {
    stopServerCalls++;
    serverState = 'stopped';
    return getServerStatus();
  }

  @override
  ServerStatus stopServerAsync() {
    stopServerAsyncCalls++;
    serverState = 'stopped';
    return getServerStatus();
  }

  @override
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  }) {
    startServerCalls++;
    lastStartedBinaryPath = binaryPath;
    serverState = 'running';
  }

  @override
  Map<String, dynamic> getAlphaGateState() => {
        'state': alphaState,
        'canRestore': canRestore,
      };

  @override
  VoiceStatus getVoiceStatus() => voiceStatus;

  @override
  VoiceState startVoiceRecording({String targetKey = 'main'}) {
    startVoiceCalls++;
    lastVoiceTargetKey = targetKey;
    if (onStartVoice != null) return onStartVoice!(targetKey);
    if (!supportsVoiceInput) {
      throw StateError('Voice input is not supported by this native library.');
    }
    final next = VoiceState(phase: VoicePhase.recording, targetKey: targetKey);
    voiceStatus = _copyVoiceStatusWithState(voiceStatus, next);
    return next;
  }

  @override
  VoiceState stopVoiceRecording() {
    stopVoiceCalls++;
    if (onStopVoice != null) return onStopVoice!();
    final next = VoiceState(
      phase: VoicePhase.transcribing,
      targetKey: voiceStatus.state.targetKey ?? 'main',
    );
    voiceStatus = _copyVoiceStatusWithState(voiceStatus, next);
    return next;
  }

  @override
  VoiceState cancelVoiceInput() {
    cancelVoiceCalls++;
    if (onCancelVoice != null) return onCancelVoice!();
    const next = VoiceState();
    voiceStatus = _copyVoiceStatusWithState(voiceStatus, next);
    return next;
  }

  @override
  VoiceState installLocalVoice({String? modelId}) {
    installVoiceCalls++;
    lastInstalledModelId = modelId;
    if (onInstallVoice != null) return onInstallVoice!(modelId);
    final next = VoiceState(
      phase: VoicePhase.installing,
      targetKey: 'main',
      progress: 0.25,
      statusMessage: 'Downloading speech runtime',
    );
    voiceStatus = _copyVoiceStatusWithState(voiceStatus, next);
    return next;
  }

  @override
  bool deleteLocalVoiceModel(String modelId) {
    deleteModelCalls++;
    lastDeletedModelId = modelId;
    if (onDeleteVoiceModel != null) return onDeleteVoiceModel!(modelId);
    voiceStatus = VoiceStatus(
      runtimeInstalled: voiceStatus.runtimeInstalled,
      runtimePath: voiceStatus.runtimePath,
      runtimeVersion: voiceStatus.runtimeVersion,
      activeModelId: voiceStatus.activeModelId,
      activeModelInstalled:
          modelId == voiceStatus.activeModelId
              ? false
              : voiceStatus.activeModelInstalled,
      models: [
        for (final m in voiceStatus.models)
          VoiceModelInfo(
            id: m.id,
            displayName: m.displayName,
            description: m.description,
            kind: m.kind,
            sizeBytes: m.sizeBytes,
            installed: m.id == modelId ? false : m.installed,
            isDefault: m.isDefault,
          ),
      ],
      devices: voiceStatus.devices,
      state: voiceStatus.state,
    );
    return true;
  }

  static VoiceStatus _copyVoiceStatusWithState(
    VoiceStatus base,
    VoiceState next,
  ) => VoiceStatus(
    runtimeInstalled: base.runtimeInstalled,
    runtimePath: base.runtimePath,
    runtimeVersion: base.runtimeVersion,
    activeModelId: base.activeModelId,
    activeModelInstalled: base.activeModelInstalled,
    models: base.models,
    devices: base.devices,
    state: next,
  );
}
