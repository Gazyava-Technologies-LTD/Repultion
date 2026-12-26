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
