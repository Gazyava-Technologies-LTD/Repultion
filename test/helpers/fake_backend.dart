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
    this.supportsVoiceMode = false,
    VoiceStatus? initialVoiceStatus,
    VoiceModeState? initialVoiceModeState,
    ClientSettings? initialSettings,
  }) : voiceStatus = initialVoiceStatus ?? const VoiceStatus(),
       voiceModeState = initialVoiceModeState ?? const VoiceModeState(),
       _storedSettings = initialSettings ?? const ClientSettings();

  final bool nativeLoaded;
  String alphaState;
  bool canRestore;
  String serverState;
  @override
  final bool supportsEventWakeup;
  @override
  bool supportsVoiceInput;
  @override
  bool supportsVoiceMode;
  VoiceStatus voiceStatus;
  VoiceModeState voiceModeState;
  int startVoiceCalls = 0;
  int stopVoiceCalls = 0;
  int cancelVoiceCalls = 0;
  int installVoiceCalls = 0;
  int deleteModelCalls = 0;
  int startVoiceModeCalls = 0;
  int stopVoiceModeCalls = 0;
  int muteVoiceModeCalls = 0;
  int speedVoiceModeCalls = 0;
  String? lastVoiceTargetKey;
  String? lastInstalledModelId;
  String? lastDeletedModelId;
  String? lastVoiceModeCascadeId;
  String? lastVoiceModeVoiceName;
  double? lastVoiceModeSpeed;
  String? lastVoiceModeLanguage;
  VoiceState Function(String targetKey)? onStartVoice;
  VoiceState Function()? onStopVoice;
  VoiceState Function()? onCancelVoice;
  VoiceState Function(String? modelId)? onInstallVoice;
  bool Function(String modelId)? onDeleteVoiceModel;
  VoidCallback? eventWakeup;
  ClientSettings _storedSettings;
  int startServerCalls = 0;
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
  ClientSettings saveClientSettingsChanges(
    ClientSettings previous,
    ClientSettings next,
  ) {
    final document = Map<String, dynamic>.from(_storedSettings.toJson());
    final beforeMap = previous.toJson();
    final afterMap = next.toJson();
    var hasChanges = false;
    var accountsChanged = false;
    for (final entry in afterMap.entries) {
      if (_jsonEquals(beforeMap[entry.key], entry.value)) continue;
      hasChanges = true;
      if (entry.key == 'accounts') accountsChanged = true;
      document[entry.key] = switch (entry.key) {
        'accounts' => _mergeAccounts(
          document['accounts'] as List<dynamic>?,
          beforeMap['accounts'] as List<dynamic>,
          entry.value as List<dynamic>,
        ),
        'recentWorkspaces' => _mergeRecentWorkspaces(
          _storedSettings.recentWorkspaces,
          previous.recentWorkspaces,
          next.recentWorkspaces,
        ),
        _ => entry.value,
      };
    }
    if (!hasChanges) return _storedSettings;
    var merged = ClientSettings.fromJson(document);
    if (!accountsChanged) {
      merged = merged.copyWith(accounts: _storedSettings.accounts);
    }
    if (merged.activeAccountId != 'default' &&
        !merged.accounts.any((a) => a.id == merged.activeAccountId)) {
      merged = merged.copyWith(activeAccountId: 'default');
    }
    _storedSettings = merged;
    return _storedSettings;
  }

  static const int _maxRecentWorkspaces = 12;

  static List<String> _mergeRecentWorkspaces(
    List<String> disk,
    List<String> before,
    List<String> after,
  ) {
    final keptAfter = <String>[];
    for (final uri in after) {
      if ((!before.contains(uri) || disk.contains(uri)) &&
          !keptAfter.contains(uri)) {
        keptAfter.add(uri);
      }
    }

    final firstSharedDiskIdx = disk.indexWhere(keptAfter.contains);
    final frontFromDisk = <String>[];
    final trailingFromDisk = <String>[];
    for (var idx = 0; idx < disk.length; idx++) {
      final uri = disk[idx];
      if (before.contains(uri) ||
          keptAfter.contains(uri) ||
          frontFromDisk.contains(uri) ||
          trailingFromDisk.contains(uri)) {
        continue;
      }
      if (firstSharedDiskIdx != -1 && idx < firstSharedDiskIdx) {
        frontFromDisk.add(uri);
      } else {
        trailingFromDisk.add(uri);
      }
    }

    final firstBeforeIdx = keptAfter.indexWhere(before.contains);
    final insertAt = firstBeforeIdx == -1 ? keptAfter.length : firstBeforeIdx;

    final merged = <String>[
      ...keptAfter.sublist(0, insertAt),
      ...frontFromDisk,
      ...keptAfter.sublist(insertAt),
      ...trailingFromDisk,
    ];

    while (merged.length > _maxRecentWorkspaces) {
      final evictIdx = merged.lastIndexWhere(before.contains);
      if (evictIdx != -1) {
        merged.removeAt(evictIdx);
      } else {
        merged.removeLast();
      }
    }
    return merged;
  }

  static List<Map<String, dynamic>> _mergeAccounts(
    List<dynamic>? current,
    List<dynamic> before,
    List<dynamic> after,
  ) {
    final accounts = <Map<String, dynamic>>[
      for (final entry in current ?? const [])
        Map<String, dynamic>.from(entry as Map<String, dynamic>),
    ];
    final beforeMaps = [
      for (final entry in before) entry as Map<String, dynamic>,
    ];
    final afterMaps = [
      for (final entry in after) entry as Map<String, dynamic>,
    ];

    accounts.removeWhere(
      (entry) =>
          beforeMaps.any((old) => old['id'] == entry['id']) &&
          !afterMaps.any((next) => next['id'] == entry['id']),
    );

    for (final next in afterMaps) {
      final oldIdx = beforeMaps.indexWhere((old) => old['id'] == next['id']);
      final old = oldIdx == -1 ? null : beforeMaps[oldIdx];
      if (old != null && _jsonEquals(old, next)) continue;

      final savedIdx = accounts.indexWhere((saved) => saved['id'] == next['id']);
      if (savedIdx != -1) {
        final saved = accounts[savedIdx];
        for (final entry in next.entries) {
          if (old == null || !_jsonEquals(old[entry.key], entry.value)) {
            saved[entry.key] = entry.value;
          }
        }
      } else if (old == null) {
        accounts.add(Map<String, dynamic>.from(next));
      }
    }

    final beforeCommonIds = [
      for (final entry in beforeMaps)
        if (afterMaps.any((next) => next['id'] == entry['id'])) entry['id'],
    ];
    final afterCommonIds = [
      for (final entry in afterMaps)
        if (beforeMaps.any((old) => old['id'] == entry['id'])) entry['id'],
    ];
    if (!_jsonEquals(beforeCommonIds, afterCommonIds)) {
      final reordered = <Map<String, dynamic>>[];
      for (final next in afterMaps) {
        final pos = accounts.indexWhere((entry) => entry['id'] == next['id']);
        if (pos != -1) {
          reordered.add(accounts.removeAt(pos));
        }
      }
      reordered.addAll(accounts);
      return reordered;
    }
    return accounts;
  }

  static bool _jsonEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_jsonEquals(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key) ||
            !_jsonEquals(entry.value, b[entry.key])) {
          return false;
        }
      }
      return true;
    }
    return a == b;
  }

  int _startGeneration = 0;
  bool autoCompleteServerStart = true;
  final Map<CoreEvent, int> _pendingStartGens = Map<CoreEvent, int>.identity();

  @override
  ServerStatus getServerStatus() => ServerStatus(
        state: serverState,
        port: serverState == 'running' ? 7671 : 0,
        pid: serverState == 'running' ? 4242 : null,
      );

  @override
  ServerStatus stopServerAsync() {
    stopServerAsyncCalls++;
    _startGeneration++;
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
    final gen = ++_startGeneration;
    lastStartedBinaryPath = binaryPath;
    serverState = 'starting';
    if (autoCompleteServerStart) {
      final event = CoreEvent(
        type: 'serverStatus',
        raw: const {
          'type': 'serverStatus',
          'status': {'state': 'running', 'port': 7671, 'pid': 4242},
        },
      );
      _pendingStartGens[event] = gen;
      enqueueEvent(event);
    }
  }

  @override
  List<CoreEvent> pollEvents() {
    final events = super.pollEvents();
    if (_pendingStartGens.isEmpty) return events;
    final out = <CoreEvent>[];
    for (final event in events) {
      final gen = _pendingStartGens.remove(event);
      if (gen == null) {
        out.add(event);
        continue;
      }
      if (gen != _startGeneration) continue;
      serverState = 'running';
      out.add(event);
    }
    return out;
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

  @override
  VoiceModeState getVoiceModeStatus() => voiceModeState;

  @override
  VoiceModeState startVoiceMode({
    required String cascadeId,
    String? voiceName,
    double? playbackSpeed,
    int? planModel,
    String? language,
  }) {
    startVoiceModeCalls++;
    lastVoiceModeCascadeId = cascadeId;
    lastVoiceModeVoiceName = voiceName;
    lastVoiceModeSpeed = playbackSpeed;
    lastVoiceModeLanguage = language;
    if (!supportsVoiceMode) {
      throw StateError('Voice mode is not supported by this native library.');
    }
    voiceModeState = VoiceModeState(
      phase: VoiceModePhase.listening,
      cascadeId: cascadeId,
      playbackSpeed: playbackSpeed ?? 1.0,
      voiceName: voiceName,
      generation: voiceModeState.generation + 1,
    );
    return voiceModeState;
  }

  @override
  VoiceModeState stopVoiceMode() {
    stopVoiceModeCalls++;
    voiceModeState = VoiceModeState(
      phase: VoiceModePhase.idle,
      playbackSpeed: voiceModeState.playbackSpeed,
      voiceName: voiceModeState.voiceName,
      generation: voiceModeState.generation + 1,
    );
    return voiceModeState;
  }

  @override
  VoiceModeState setVoiceModeMuted(bool muted) {
    muteVoiceModeCalls++;
    voiceModeState = VoiceModeState(
      phase: voiceModeState.phase,
      cascadeId: voiceModeState.cascadeId,
      muted: muted,
      micLevel: muted ? 0.0 : voiceModeState.micLevel,
      agentLevel: voiceModeState.agentLevel,
      elapsedMs: voiceModeState.elapsedMs,
      userTranscript: voiceModeState.userTranscript,
      agentTranscript: voiceModeState.agentTranscript,
      statusMessage: voiceModeState.statusMessage,
      playbackSpeed: voiceModeState.playbackSpeed,
      voiceName: voiceModeState.voiceName,
      generation: voiceModeState.generation,
    );
    return voiceModeState;
  }

  @override
  VoiceModeState setVoiceModeSpeed(double speed) {
    speedVoiceModeCalls++;
    lastVoiceModeSpeed = speed;
    voiceModeState = VoiceModeState(
      phase: voiceModeState.phase,
      cascadeId: voiceModeState.cascadeId,
      muted: voiceModeState.muted,
      micLevel: voiceModeState.micLevel,
      agentLevel: voiceModeState.agentLevel,
      elapsedMs: voiceModeState.elapsedMs,
      userTranscript: voiceModeState.userTranscript,
      agentTranscript: voiceModeState.agentTranscript,
      statusMessage: voiceModeState.statusMessage,
      playbackSpeed: speed,
      voiceName: voiceModeState.voiceName,
      generation: voiceModeState.generation,
    );
    return voiceModeState;
  }
}
