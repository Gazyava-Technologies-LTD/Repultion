import 'parsing.dart';
import 'project.dart';

String? extractTrajectoryId(Object? payload) {
  if (payload is! Map) return null;
  String? nonEmpty(Object? value) {
    final trimmed = value?.toString().trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  final direct = nonEmpty(payload['trajectoryId'] ?? payload['trajectory_id']);
  if (direct != null) return direct;
  for (final key in const [
    'mainTrajectoryUpdate',
    'trajectory',
    'cascadeTrajectory',
    'trajectoryMetadata',
  ]) {
    final nested = payload[key];
    if (nested is Map) {
      final found = extractTrajectoryId(nested);
      if (found != null) return found;
    }
  }
  return null;
}

/// Sidebar status indicator for a conversation.
/// Priority: waitingForUser > generating > backgroundTask > draft > none.
enum ConversationIndicator {
  generating,
  backgroundTask,
  waitingForUser,
  draft,
  none,
}

/// Battle Mode / Best-of-N metadata attached to a parent conversation.
class BattleModeInfo {
  const BattleModeInfo({
    this.childrenConversationIds = const [],
    this.winningConversationId = '',
    this.endType = '',
    this.battleId = '',
    this.startStepIndex,
    this.endStepIndex,
  });

  final List<String> childrenConversationIds;
  final String winningConversationId;
  final String endType;
  final String battleId;
  final int? startStepIndex;
  final int? endStepIndex;

  bool get isActive {
    if (childrenConversationIds.isEmpty) return false;
    if (winningConversationId.isNotEmpty) return false;
    final upper = endType.trim().toUpperCase();
    return upper.isEmpty || upper == '0' || upper.contains('UNSPECIFIED');
  }

  static BattleModeInfo? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final rawChildren =
        raw['childrenConversationIds'] ?? raw['children_conversation_ids'];
    final children = <String>[
      if (rawChildren is List)
        for (final item in rawChildren)
          if (item != null && item.toString().trim().isNotEmpty)
            item.toString().trim(),
    ];
    final winner =
        (raw['winningConversationId'] ?? raw['winning_conversation_id'] ?? '')
            .toString()
            .trim();
    final endType = (raw['endType'] ?? raw['end_type'] ?? '').toString().trim();
    final battleId = (raw['battleId'] ?? raw['battle_id'] ?? '')
        .toString()
        .trim();
    if (children.isEmpty && winner.isEmpty && battleId.isEmpty) return null;
    return BattleModeInfo(
      childrenConversationIds: List<String>.unmodifiable(children),
      winningConversationId: winner,
      endType: endType,
      battleId: battleId,
      startStepIndex:
          (raw['startStepIndex'] ?? raw['start_step_index'] as num?)?.toInt(),
      endStepIndex:
          (raw['endStepIndex'] ?? raw['end_step_index'] as num?)?.toInt(),
    );
  }
}

class ConversationSummary {
  const ConversationSummary({
    required this.cascadeId,
    required this.trajectoryId,
    required this.title,
    this.snippet = '',
    this.workspaceName = '',
    this.stepCount = 0,
    this.status = '',
    this.lastModifiedTime,
    this.createdTime,
    this.workspaceUris = const [],
    this.notFullyIdle = false,
    this.waitingStepCount = 0,
    this.backgroundTaskCount = 0,
    this.hasRunningSubagents = false,
    this.pinned = false,
    this.starred = false,
    this.archived = false,
    this.isCloud = false,
    this.projectId = '',
    this.parentConversationId = '',
    this.isSubagent = false,
    this.trajectoryType = '',
    this.latestExecutorTerminationReason = '',
    this.battleModeInfo,
  });

  final String cascadeId;
  final String trajectoryId;
  final String title;
  final String snippet;
  final String workspaceName;
  final int stepCount;
  final String status;
  final DateTime? lastModifiedTime;
  final DateTime? createdTime;
  final List<String> workspaceUris;
  final bool notFullyIdle;
  final int waitingStepCount;
  final int backgroundTaskCount;
  final bool hasRunningSubagents;
  final bool pinned;
  final bool starred;
  final bool archived;
  final bool isCloud;
  final String projectId;
  final String parentConversationId;
  final bool isSubagent;
  final String trajectoryType;
  final String latestExecutorTerminationReason;
  final BattleModeInfo? battleModeInfo;

  /// True for child subagent trajectories (`image-generator`, `research`,
  /// `browser`, `swarm`) and internal helper trajectories (`/btw`, commit msg,
  /// brain update) that Antigravity 2.0 hides from the sidebar.
  bool get isHiddenFromSidebar {
    if (archived || isSubagent || parentConversationId.isNotEmpty) return true;
    final t = trajectoryType.toUpperCase();
    if (t.isNotEmpty &&
        !t.contains('CASCADE') &&
        !t.contains('UNSPECIFIED') &&
        !t.contains('USER_MAINLINE')) {
      return true;
    }
    if (isInternalAntigravityPath(workspaceName) ||
        isInternalAntigravityPath(projectId) ||
        workspaceUris.any(isInternalAntigravityPath)) {
      return true;
    }
    return false;
  }

  bool get isRunning =>
      status.contains('RUNNING') ||
      status.contains('CANCELING') ||
      status.contains('CANCELLING') ||
      notFullyIdle ||
      hasRunningSubagents;

  /// True when the agent itself is actively generating or running a turn,
  /// distinguishing active generation from idle conversations with only
  /// background tasks still running.
  bool get isActivelyGenerating {
    final upper = status.trim().toUpperCase();
    if (upper.contains('RUNNING') ||
        upper.contains('CANCELING') ||
        upper.contains('CANCELLING') ||
        upper.contains('PENDING') ||
        upper.contains('STARTING') ||
        upper.contains('RESUMING') ||
        upper.contains('STOPPING') ||
        upper.contains('FINISHING')) {
      return true;
    }
    if (hasRunningSubagents) return true;
    if (notFullyIdle && backgroundTaskCount == 0) return true;
    return false;
  }

  bool get isWaitingForUser =>
      status.contains('WAITING') || waitingStepCount > 0;

  String get shortAgeLabel {
    final dt = lastModifiedTime ?? createdTime;
    if (dt == null) return '';
    final diff = DateTime.now().toUtc().difference(dt.toUtc());
    if (diff.isNegative || diff.inMinutes < 1) return 'now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m';
    if (diff.inHours < 24) return '${diff.inHours}h';
    if (diff.inDays < 30) return '${diff.inDays}d';
    final months = (diff.inDays / 30).floor().clamp(1, 99);
    return '${months}mo';
  }

  factory ConversationSummary.fromSearchResult(Map<String, dynamic> json) {
    final id = json['cascadeId']?.toString() ?? '';
    final rawTitle = (json['title'] as String?)?.trim() ?? '';
    final snippet = (json['snippet'] as String?)?.trim() ?? '';
    return ConversationSummary(
      cascadeId: id,
      trajectoryId: extractTrajectoryId(json) ?? id,
      title: rawTitle.isNotEmpty
          ? rawTitle
          : (snippet.isNotEmpty ? snippet : 'Conversation'),
      snippet: snippet,
      workspaceName: (json['workspaceName'] as String?)?.trim() ?? '',
      lastModifiedTime: parseTimestamp(json['lastModifiedTime']),
      isCloud: json['cloud'] == true ||
          json['isCloud'] == true ||
          json['remoteControlDetails'] != null,
      projectId: json['projectId']?.toString() ?? '',
    );
  }

  factory ConversationSummary.fromMapEntry(String id, Map<String, dynamic> json) {
    final workspaces = <String>[];
    final rawWs = json['workspaces'] as List<dynamic>? ?? const [];
    for (final w in rawWs) {
      if (w is Map<String, dynamic>) {
        final uri = w['workspaceFolderAbsoluteUri'] ??
            w['uri'] ??
            w['gitRootAbsoluteUri'];
        if (uri != null && uri.toString().isNotEmpty) {
          workspaces.add(uri.toString());
        }
      }
    }
    final ann = json['annotations'] as Map<String, dynamic>?;
    final annTitle = (ann?['title'] as String?)?.trim() ?? '';
    final summary = (json['summary'] as String?)?.trim() ?? '';
    final effectiveTitle = annTitle.isNotEmpty
        ? annTitle
        : (summary.isNotEmpty ? summary : 'New Conversation');
    final wsName = workspaces.isNotEmpty ? shortFileName(workspaces.first) : '';
    final trajMeta = json['trajectoryMetadata'] as Map<String, dynamic>?;
    final projId = trajMeta?['projectId']?.toString() ??
        json['projectId']?.toString() ??
        '';
    final parentConvId = trajMeta?['parentConversationId']?.toString().trim() ??
        json['parentConversationId']?.toString().trim() ??
        '';
    final isSubagent = parentConvId.isNotEmpty ||
        trajMeta?['subagentSpec'] != null ||
        json['subagentSpec'] != null;
    final trajType = json['trajectoryType']?.toString().trim() ?? '';
    final terminationReason =
        (json['latestExecutorTerminationReason'] ??
                json['latest_executor_termination_reason'] ??
                trajMeta?['latestExecutorTerminationReason'] ??
                '')
            .toString()
            .trim();
    final isCloud = json['cloud'] == true ||
        json['cloudOptions'] != null ||
        json['remoteControlDetails'] != null ||
        json['isCloud'] == true;
    return ConversationSummary(
      cascadeId: id,
      trajectoryId: extractTrajectoryId(json) ?? id,
      title: effectiveTitle,
      workspaceName: wsName,
      stepCount: (json['stepCount'] as num?)?.toInt() ?? 0,
      status: json['status']?.toString() ?? '',
      lastModifiedTime: parseTimestamp(json['lastModifiedTime']),
      createdTime: parseTimestamp(json['createdTime']),
      workspaceUris: workspaces,
      notFullyIdle: json['notFullyIdle'] == true,
      waitingStepCount: (json['waitingSteps'] as List<dynamic>? ?? const []).length,
      backgroundTaskCount: (json['backgroundTaskCount'] as num?)?.toInt() ?? 0,
      hasRunningSubagents: json['hasRunningSubagents'] == true,
      pinned: ann?['pinned'] == true,
      starred: ann?['starred'] == true,
      archived: ann?['archived'] == true,
      isCloud: isCloud,
      projectId: projId,
      parentConversationId: parentConvId,
      isSubagent: isSubagent,
      trajectoryType: trajType,
      latestExecutorTerminationReason: terminationReason,
      battleModeInfo: BattleModeInfo.fromJson(
        json['battleModeInfo'] ?? json['battle_mode_info'],
      ),
    );
  }

  ConversationSummary copyWith({
    String? trajectoryId,
    String? title,
    String? snippet,
    String? workspaceName,
    int? stepCount,
    String? status,
    DateTime? lastModifiedTime,
    DateTime? createdTime,
    List<String>? workspaceUris,
    bool? notFullyIdle,
    int? waitingStepCount,
    int? backgroundTaskCount,
    bool? hasRunningSubagents,
    bool? pinned,
    bool? starred,
    bool? archived,
    bool? isCloud,
    String? projectId,
    String? parentConversationId,
    bool? isSubagent,
    String? trajectoryType,
    String? latestExecutorTerminationReason,
    BattleModeInfo? battleModeInfo,
  }) => ConversationSummary(
    cascadeId: cascadeId,
    trajectoryId: trajectoryId ?? this.trajectoryId,
    title: title ?? this.title,
    snippet: snippet ?? this.snippet,
    workspaceName: workspaceName ?? this.workspaceName,
    stepCount: stepCount ?? this.stepCount,
    status: status ?? this.status,
    lastModifiedTime: lastModifiedTime ?? this.lastModifiedTime,
    createdTime: createdTime ?? this.createdTime,
    workspaceUris: workspaceUris ?? this.workspaceUris,
    notFullyIdle: notFullyIdle ?? this.notFullyIdle,
    waitingStepCount: waitingStepCount ?? this.waitingStepCount,
    backgroundTaskCount: backgroundTaskCount ?? this.backgroundTaskCount,
    hasRunningSubagents: hasRunningSubagents ?? this.hasRunningSubagents,
    pinned: pinned ?? this.pinned,
    starred: starred ?? this.starred,
    archived: archived ?? this.archived,
    isCloud: isCloud ?? this.isCloud,
    projectId: projectId ?? this.projectId,
    parentConversationId: parentConversationId ?? this.parentConversationId,
    isSubagent: isSubagent ?? this.isSubagent,
    trajectoryType: trajectoryType ?? this.trajectoryType,
    latestExecutorTerminationReason:
        latestExecutorTerminationReason ?? this.latestExecutorTerminationReason,
    battleModeInfo: battleModeInfo ?? this.battleModeInfo,
  );
}

/// Capabilities of an active conversation, matching Antigravity 2.0
/// `remoteConversationCapabilities` (`ref_ui/main.js`).
class ConversationCapabilities {
  const ConversationCapabilities({
    this.fork = true,
    this.sideQuestion = true,
    this.conversationMentions = true,
    this.pluginMentions = true,
    this.subagentMessaging = true,
    this.revealInFileManager = true,
    this.extensions = true,
    this.connectors = true,
    this.terminal = true,
    this.browserSubagent = true,
    this.localPaths = true,
    this.voice = true,
    this.orchestratorModels = true,
    this.queuedMessageReordering = true,
    this.agentSelection = true,
    this.fileAttachments = true,
  });

  final bool fork;
  final bool sideQuestion;
  final bool conversationMentions;
  final bool pluginMentions;
  final bool subagentMessaging;
  final bool revealInFileManager;
  final bool extensions;
  final bool connectors;
  final bool terminal;
  final bool browserSubagent;
  final bool localPaths;
  final bool voice;
  final bool orchestratorModels;
  final bool queuedMessageReordering;
  final bool agentSelection;
  final bool fileAttachments;

  static const ConversationCapabilities local = ConversationCapabilities();

  static const ConversationCapabilities cloud = ConversationCapabilities(
    fork: false,
    sideQuestion: false,
    conversationMentions: false,
    pluginMentions: false,
    subagentMessaging: false,
    revealInFileManager: false,
    extensions: false,
    connectors: false,
    terminal: true,
    browserSubagent: false,
    localPaths: false,
    voice: false,
    orchestratorModels: false,
    queuedMessageReordering: false,
    agentSelection: false,
    fileAttachments: true,
  );
}
