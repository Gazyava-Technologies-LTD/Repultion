enum VoicePhase {
  idle,
  recording,
  transcribing,
  installing,
  cancelling;

  static VoicePhase parse(String? raw) => switch (raw) {
    'recording' => VoicePhase.recording,
    'transcribing' => VoicePhase.transcribing,
    'installing' => VoicePhase.installing,
    'cancelling' => VoicePhase.cancelling,
    _ => VoicePhase.idle,
  };
}

class VoiceState {
  const VoiceState({
    this.phase = VoicePhase.idle,
    this.targetKey,
    this.level = 0.0,
    this.elapsedMs = 0,
    this.progress = 0.0,
    this.statusMessage,
    this.error,
    this.generation = 0,
  });

  final VoicePhase phase;
  final String? targetKey;
  final double level;
  final int elapsedMs;
  final double progress;
  final String? statusMessage;
  final String? error;
  final int generation;

  bool get isIdle => phase == VoicePhase.idle;
  bool get isRecording => phase == VoicePhase.recording;
  bool get isTranscribing => phase == VoicePhase.transcribing;
  bool get isInstalling => phase == VoicePhase.installing;
  bool get isCancelling => phase == VoicePhase.cancelling;
  bool get isActive => !isIdle;

  String get formattedDuration {
    final totalSeconds = (elapsedMs ~/ 1000).clamp(0, 36000);
    final minutes = totalSeconds ~/ 60;
    final seconds = (totalSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  factory VoiceState.fromJson(Map<String, dynamic> json) {
    final rawGeneration = (json['generation'] as num?)?.toInt() ?? 0;
    return VoiceState(
      phase: VoicePhase.parse(json['phase']?.toString()),
      targetKey: json['targetKey'] as String?,
      level: ((json['level'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0),
      elapsedMs: ((json['elapsedMs'] as num?)?.toInt() ?? 0).clamp(0, 86400000),
      progress: ((json['progress'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0),
      statusMessage: json['statusMessage'] as String?,
      error: json['error'] as String?,
      generation: rawGeneration < 0 ? 0 : rawGeneration,
    );
  }

  Map<String, dynamic> toJson() => {
    'phase': phase.name,
    'targetKey': targetKey,
    'level': level,
    'elapsedMs': elapsedMs,
    'progress': progress,
    'statusMessage': statusMessage,
    'error': error,
    'generation': generation,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VoiceState &&
          other.phase == phase &&
          other.targetKey == targetKey &&
          other.level == level &&
          other.elapsedMs == elapsedMs &&
          other.progress == progress &&
          other.statusMessage == statusMessage &&
          other.error == error &&
          other.generation == generation;

  @override
  int get hashCode => Object.hash(
    phase,
    targetKey,
    level,
    elapsedMs,
    progress,
    statusMessage,
    error,
    generation,
  );
}

class VoiceTranscript {
  const VoiceTranscript({
    required this.targetKey,
    required this.text,
    this.isFinal = true,
    this.generation = 0,
  });

  final String targetKey;
  final String text;
  final bool isFinal;
  final int generation;

  factory VoiceTranscript.fromJson(Map<String, dynamic> json) {
    final rawGeneration = (json['generation'] as num?)?.toInt() ?? 0;
    return VoiceTranscript(
      targetKey: json['targetKey']?.toString() ?? '',
      text: json['text']?.toString() ?? '',
      isFinal: json['isFinal'] != false,
      generation: rawGeneration < 0 ? 0 : rawGeneration,
    );
  }

  Map<String, dynamic> toJson() => {
    'targetKey': targetKey,
    'text': text,
    'isFinal': isFinal,
    'generation': generation,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VoiceTranscript &&
          other.targetKey == targetKey &&
          other.text == text &&
          other.isFinal == isFinal &&
          other.generation == generation;

  @override
  int get hashCode => Object.hash(targetKey, text, isFinal, generation);
}

class VoiceInputDevice {
  const VoiceInputDevice({
    required this.id,
    required this.name,
    this.isDefault = false,
  });

  final String id;
  final String name;
  final bool isDefault;

  factory VoiceInputDevice.fromJson(Map<String, dynamic> json) =>
      VoiceInputDevice(
        id: json['id']?.toString() ?? '',
        name: json['name']?.toString() ?? '',
        isDefault: json['isDefault'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'isDefault': isDefault,
  };
}

class VoiceModelInfo {
  const VoiceModelInfo({
    required this.id,
    required this.displayName,
    required this.description,
    required this.kind,
    required this.sizeBytes,
    this.installed = false,
    this.isDefault = false,
  });

  final String id;
  final String displayName;
  final String description;
  final String kind;
  final int sizeBytes;
  final bool installed;
  final bool isDefault;

  String get sizeLabel {
    final mb = sizeBytes / (1024 * 1024);
    if (mb >= 1000) {
      return '${(mb / 1024).toStringAsFixed(1)} GB';
    }
    return '${mb.round()} MB';
  }

  factory VoiceModelInfo.fromJson(Map<String, dynamic> json) => VoiceModelInfo(
    id: json['id']?.toString() ?? '',
    displayName: json['displayName']?.toString() ?? '',
    description: json['description']?.toString() ?? '',
    kind: json['kind']?.toString() ?? 'nemo_transducer',
    sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
    installed: json['installed'] as bool? ?? false,
    isDefault: json['isDefault'] as bool? ?? false,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'displayName': displayName,
    'description': description,
    'kind': kind,
    'sizeBytes': sizeBytes,
    'installed': installed,
    'isDefault': isDefault,
  };
}

class VoiceStatus {
  const VoiceStatus({
    this.runtimeInstalled = false,
    this.runtimePath,
    this.runtimeVersion = 'v2.0.4',
    this.activeModelId = 'giga-am-v4-ru-en',
    this.activeModelInstalled = false,
    this.models = const [],
    this.devices = const [],
    this.state = const VoiceState(),
  });

  final bool runtimeInstalled;
  final String? runtimePath;
  final String runtimeVersion;
  final String activeModelId;
  final bool activeModelInstalled;
  final List<VoiceModelInfo> models;
  final List<VoiceInputDevice> devices;
  final VoiceState state;

  bool get localReady => runtimeInstalled && activeModelInstalled;

  factory VoiceStatus.fromJson(Map<String, dynamic> json) => VoiceStatus(
    runtimeInstalled: json['runtimeInstalled'] as bool? ?? false,
    runtimePath: json['runtimePath'] as String?,
    runtimeVersion: json['runtimeVersion']?.toString() ?? 'v2.0.4',
    activeModelId: json['activeModelId']?.toString() ?? 'giga-am-v4-ru-en',
    activeModelInstalled: json['activeModelInstalled'] as bool? ?? false,
    models: (json['models'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(VoiceModelInfo.fromJson)
        .toList(),
    devices: (json['devices'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(VoiceInputDevice.fromJson)
        .toList(),
    state: json['state'] is Map<String, dynamic>
        ? VoiceState.fromJson(json['state'] as Map<String, dynamic>)
        : const VoiceState(),
  );

  Map<String, dynamic> toJson() => {
    'runtimeInstalled': runtimeInstalled,
    'runtimePath': runtimePath,
    'runtimeVersion': runtimeVersion,
    'activeModelId': activeModelId,
    'activeModelInstalled': activeModelInstalled,
    'models': [for (final m in models) m.toJson()],
    'devices': [for (final d in devices) d.toJson()],
    'state': state.toJson(),
  };
}

/// Official Antigravity 2.0 Voice Mode preset with tone description and
/// 3 embedded audio preview samples (`voices/<name>_<1..3>.mp3`).
class VoicePresetOption {
  const VoicePresetOption({
    required this.name,
    required this.tone,
  });

  final String name;
  final String tone;
}

const List<VoicePresetOption> kVoiceModePresets = <VoicePresetOption>[
  VoicePresetOption(name: 'Fola', tone: 'Clear and friendly'),
  VoicePresetOption(name: 'Arlo', tone: 'Confident and clear'),
  VoicePresetOption(name: 'Cleo', tone: 'Warm and engaging'),
  VoicePresetOption(name: 'Finn', tone: 'Warm and approachable'),
  VoicePresetOption(name: 'Gero', tone: 'Clear and friendly'),
  VoicePresetOption(name: 'Lora', tone: 'Clear and friendly'),
  VoicePresetOption(name: 'Neno', tone: 'Deep and velvety'),
  VoicePresetOption(name: 'Olin', tone: 'Light and precise'),
  VoicePresetOption(name: 'Tari', tone: 'Confident and clear'),
];

bool isOfficialVoicePreset(String name) {
  final target = name.trim().toLowerCase();
  if (target.isEmpty) return true;
  return kVoiceModePresets.any((p) => p.name.toLowerCase() == target);
}

/// Official Antigravity 2.0 prebuilt voice choices (`(value, displayName)`).
const List<(String, String)> kVoiceModeVoices = <(String, String)>[
  ('', 'Default (Fola)'),
  ('Fola', 'Fola'),
  ('Arlo', 'Arlo'),
  ('Cleo', 'Cleo'),
  ('Finn', 'Finn'),
  ('Gero', 'Gero'),
  ('Lora', 'Lora'),
  ('Neno', 'Neno'),
  ('Olin', 'Olin'),
  ('Tari', 'Tari'),
];

const List<double> kVoiceModeSpeeds = <double>[1.0, 1.25, 1.5];

enum VoiceModePhase {
  idle,
  connecting,
  listening,
  speaking,
  retrying,
  stopping;

  static VoiceModePhase parse(String? raw) => switch (raw) {
    'connecting' => VoiceModePhase.connecting,
    'listening' => VoiceModePhase.listening,
    'speaking' => VoiceModePhase.speaking,
    'retrying' => VoiceModePhase.retrying,
    'stopping' => VoiceModePhase.stopping,
    _ => VoiceModePhase.idle,
  };
}

class VoiceModeState {
  const VoiceModeState({
    this.phase = VoiceModePhase.idle,
    this.cascadeId,
    this.muted = false,
    this.micLevel = 0.0,
    this.agentLevel = 0.0,
    this.elapsedMs = 0,
    this.userTranscript,
    this.agentTranscript,
    this.statusMessage,
    this.error,
    this.playbackSpeed = 1.0,
    this.voiceName,
    this.generation = 0,
  });

  final VoiceModePhase phase;
  final String? cascadeId;
  final bool muted;
  final double micLevel;
  final double agentLevel;
  final int elapsedMs;
  final String? userTranscript;
  final String? agentTranscript;
  final String? statusMessage;
  final String? error;
  final double playbackSpeed;
  final String? voiceName;
  final int generation;

  bool get isIdle => phase == VoiceModePhase.idle;
  bool get isConnecting => phase == VoiceModePhase.connecting;
  bool get isListening => phase == VoiceModePhase.listening;
  bool get isSpeaking => phase == VoiceModePhase.speaking;
  bool get isRetrying => phase == VoiceModePhase.retrying;
  bool get isStopping => phase == VoiceModePhase.stopping;
  bool get isActive => !isIdle;

  String get formattedDuration {
    final totalSeconds = (elapsedMs ~/ 1000).clamp(0, 36000);
    final minutes = totalSeconds ~/ 60;
    final seconds = (totalSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  String get formattedSpeed {
    if ((playbackSpeed - playbackSpeed.roundToDouble()).abs() < 0.01) {
      return '${playbackSpeed.toStringAsFixed(1)}x';
    }
    return '${playbackSpeed.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), '')}x';
  }

  factory VoiceModeState.fromJson(Map<String, dynamic> json) {
    final rawGeneration = (json['generation'] as num?)?.toInt() ?? 0;
    final rawSpeed = (json['playbackSpeed'] as num?)?.toDouble() ?? 1.0;
    return VoiceModeState(
      phase: VoiceModePhase.parse(json['phase']?.toString()),
      cascadeId: json['cascadeId'] as String?,
      muted: json['muted'] as bool? ?? false,
      micLevel: ((json['micLevel'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0),
      agentLevel: ((json['agentLevel'] as num?)?.toDouble() ?? 0.0).clamp(
        0.0,
        1.0,
      ),
      elapsedMs: ((json['elapsedMs'] as num?)?.toInt() ?? 0).clamp(0, 86400000),
      userTranscript: json['userTranscript'] as String?,
      agentTranscript: json['agentTranscript'] as String?,
      statusMessage: json['statusMessage'] as String?,
      error: json['error'] as String?,
      playbackSpeed: rawSpeed.isFinite ? rawSpeed.clamp(0.5, 2.5) : 1.0,
      voiceName: json['voiceName'] as String?,
      generation: rawGeneration < 0 ? 0 : rawGeneration,
    );
  }

  Map<String, dynamic> toJson() => {
    'phase': phase.name,
    'cascadeId': cascadeId,
    'muted': muted,
    'micLevel': micLevel,
    'agentLevel': agentLevel,
    'elapsedMs': elapsedMs,
    'userTranscript': userTranscript,
    'agentTranscript': agentTranscript,
    'statusMessage': statusMessage,
    'error': error,
    'playbackSpeed': playbackSpeed,
    'voiceName': voiceName,
    'generation': generation,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VoiceModeState &&
          other.phase == phase &&
          other.cascadeId == cascadeId &&
          other.muted == muted &&
          other.micLevel == micLevel &&
          other.agentLevel == agentLevel &&
          other.elapsedMs == elapsedMs &&
          other.userTranscript == userTranscript &&
          other.agentTranscript == agentTranscript &&
          other.statusMessage == statusMessage &&
          other.error == error &&
          other.playbackSpeed == playbackSpeed &&
          other.voiceName == voiceName &&
          other.generation == generation;

  @override
  int get hashCode => Object.hash(
    phase,
    cascadeId,
    muted,
    micLevel,
    agentLevel,
    elapsedMs,
    userTranscript,
    agentTranscript,
    statusMessage,
    error,
    playbackSpeed,
    voiceName,
    generation,
  );
}

class NarrationState {
  const NarrationState({
    this.active = false,
    this.sessionId = '',
    this.ready = false,
    this.complete = false,
    this.audioChunksReceived = 0,
    this.lastAudioBase64 = '',
  });

  final bool active;
  final String sessionId;
  final bool ready;
  final bool complete;
  final int audioChunksReceived;
  final String lastAudioBase64;

  NarrationState copyWith({
    bool? active,
    String? sessionId,
    bool? ready,
    bool? complete,
    int? audioChunksReceived,
    String? lastAudioBase64,
  }) => NarrationState(
    active: active ?? this.active,
    sessionId: sessionId ?? this.sessionId,
    ready: ready ?? this.ready,
    complete: complete ?? this.complete,
    audioChunksReceived: audioChunksReceived ?? this.audioChunksReceived,
    lastAudioBase64: lastAudioBase64 ?? this.lastAudioBase64,
  );
}

class VoiceCallDebugSession {
  const VoiceCallDebugSession({
    required this.sessionId,
    this.status = '',
    this.startedAt = '',
    this.endedAt = '',
    this.summary = '',
  });

  final String sessionId;
  final String status;
  final String startedAt;
  final String endedAt;
  final String summary;

  factory VoiceCallDebugSession.fromJson(Map<String, dynamic> json) =>
      VoiceCallDebugSession(
        sessionId: (json['sessionId'] ?? json['id'] ?? '').toString().trim(),
        status: (json['status'] ?? json['state'] ?? '').toString().trim(),
        startedAt: (json['startedAt'] ?? json['createdAt'] ?? '')
            .toString()
            .trim(),
        endedAt: (json['endedAt'] ?? '').toString().trim(),
        summary: (json['summary'] ?? json['error'] ?? json['details'] ?? '')
            .toString()
            .trim(),
      );
}
