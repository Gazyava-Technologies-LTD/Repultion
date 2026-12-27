class ServerStatus {
  const ServerStatus({
    this.state = 'stopped',
    this.port = 0,
    this.pid,
    this.binaryPath,
    this.baseUrl,
    this.lastError,
  });

  final String state; // stopped | starting | running | error
  final int port;
  final int? pid;
  final String? binaryPath;
  final String? baseUrl;
  final String? lastError;

  bool get isRunning => state == 'running' && port > 0;
  bool get isStarting => state == 'starting';
  bool get isError => state == 'error';

  bool sameRunningProcess(ServerStatus? other) =>
      isRunning && other != null && other.isRunning && pid == other.pid && port == other.port;

  factory ServerStatus.fromJson(Map<String, dynamic> json) => ServerStatus(
        state: json['state'] as String? ?? 'stopped',
        port: (json['port'] as num?)?.toInt() ?? 0,
        pid: (json['pid'] as num?)?.toInt(),
        binaryPath: json['binaryPath'] as String?,
        baseUrl: json['baseUrl'] as String?,
        lastError: json['lastError'] as String?,
      );
}

class RemoteControlInfo {
  const RemoteControlInfo({
    this.enabled = false,
    this.instanceId = '',
    this.companionOrigin = '',
  });

  final bool enabled;
  final String instanceId;
  final String companionOrigin;

  String get companionLink {
    if (companionOrigin.isEmpty) return '';
    if (instanceId.isEmpty) return companionOrigin;
    final base = companionOrigin.endsWith('/')
        ? companionOrigin.substring(0, companionOrigin.length - 1)
        : companionOrigin;
    return '$base/?instance=$instanceId';
  }

  factory RemoteControlInfo.fromJson(Map<String, dynamic> json) =>
      RemoteControlInfo(
        enabled: json['enabled'] as bool? ?? false,
        instanceId: json['instanceId'] as String? ?? '',
        companionOrigin: json['companionOrigin'] as String? ?? '',
      );
}

class CloudEnvironmentInfo {
  const CloudEnvironmentInfo({
    this.capsuleId = '',
    this.providerType = 'capsule',
    this.tags = const [],
    this.isDefault = false,
    this.connectionState = '',
  });

  final String capsuleId;

  /// Provider variant returned by `EnvironmentInfo.provider`: `'capsule'` or `'ace'`.
  final String providerType;
  final List<String> tags;
  final bool isDefault;
  final String connectionState;

  bool get isCapsule => providerType == 'capsule' && capsuleId.isNotEmpty;
  bool get isAce => providerType == 'ace';

  String get displayLabel {
    if (isCapsule) return capsuleId;
    if (isAce) return 'ACE Cloud';
    return capsuleId.isNotEmpty ? capsuleId : 'Cloud';
  }

  factory CloudEnvironmentInfo.fromJson(Map<String, dynamic> json) {
    final cap = json['capsule'] as Map<String, dynamic>?;
    final hasAce = json['ace'] is Map<String, dynamic>;
    final capsuleId = cap?['capsuleId']?.toString() ?? '';
    final providerType = capsuleId.isNotEmpty
        ? 'capsule'
        : (hasAce ? 'ace' : '');
    final rawTags = cap?['tags'] as List<dynamic>? ?? const [];
    return CloudEnvironmentInfo(
      capsuleId: capsuleId,
      providerType: providerType,
      tags: [
        for (final tag in rawTags)
          if (tag.toString().isNotEmpty) tag.toString(),
      ],
      isDefault: json['isDefault'] as bool? ?? false,
      connectionState: json['connectionState']?.toString() ?? '',
    );
  }
}
