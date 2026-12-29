import '../models.dart';

enum HarnessMode { swarm, autoSplit, customSlices, broadcast }

enum HarnessWorkspaceMode { readOnly, gitWorktree, sharedWorkspace }

enum HarnessPhase {
  idle,
  booting,
  preflight,
  decomposing,
  awaitingPlanApproval,
  running,
  failover,
  synthesizing,
  completed,
  cancelled,
  error,
}

enum HarnessNodeRunStatus {
  idle,
  booting,
  queued,
  running,
  waiting,
  completed,
  failed,
  cancelled,
  timedOut,
  skipped,
}

enum HarnessRunOutcome { success, partial, failed, timedOut, cancelled }

class HarnessToolActivity {
  const HarnessToolActivity({
    required this.stepIndex,
    required this.kind,
    required this.title,
    this.subtitle = '',
    this.isRunning = false,
    this.waitingForInteraction = false,
  });

  final int stepIndex;
  final ChatStepKind kind;
  final String title;
  final String subtitle;
  final bool isRunning;
  final bool waitingForInteraction;
}

class ClusterSwarmMessage {
  const ClusterSwarmMessage({
    required this.id,
    required this.author,
    required this.authorLabel,
    required this.body,
    required this.timestamp,
    this.mentions = const [],
    this.profileId,
    this.round = 0,
    this.isSystem = false,
  });

  final String id;
  final String author;
  final String authorLabel;
  final String body;
  final DateTime timestamp;
  final List<String> mentions;
  final String? profileId;
  final int round;
  final bool isSystem;

  Map<String, dynamic> toJson() => {
    'id': id,
    'author': author,
    'authorLabel': authorLabel,
    'body': body,
    'timestamp': timestamp.toIso8601String(),
    if (mentions.isNotEmpty) 'mentions': mentions,
    if (profileId != null) 'profileId': profileId,
    if (round > 0) 'round': round,
    if (isSystem) 'isSystem': true,
  };

  factory ClusterSwarmMessage.fromJson(Map<String, dynamic> json) =>
      ClusterSwarmMessage(
        id: json['id']?.toString() ?? '',
        author: json['author']?.toString() ?? '',
        authorLabel: json['authorLabel']?.toString() ?? '',
        body: json['body']?.toString() ?? '',
        timestamp:
            DateTime.tryParse(json['timestamp']?.toString() ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        mentions: (json['mentions'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .where((s) => s.isNotEmpty)
            .toList(),
        profileId: json['profileId']?.toString(),
        round: (json['round'] as num?)?.toInt() ?? 0,
        isSystem: json['isSystem'] == true,
      );
}

class HarnessSlice {
  const HarnessSlice({
    required this.profileId,
    required this.accountLabel,
    this.rosterName = '',
    this.email = '',
    this.planTier = '',
    required this.title,
    required this.prompt,
    this.modelOverride,
    this.status = HarnessNodeRunStatus.idle,
    this.cascadeId,
    this.trajectoryId,
    this.outputText = '',
    this.thinkingText = '',
    this.stepCount = 0,
    this.recentTools = const [],
    this.pendingInteractionStep,
    this.worktreePath,
    this.worktreeBranch,
    this.worktreeDiffStat,
    this.worktreeMerged = false,
    this.reassignedFrom,
    this.executedByProfileId,
    this.error,
    this.interactionError,
    this.startedAt,
    this.finishedAt,
  });

  final String profileId;
  final String accountLabel;
  final String rosterName;
  final String email;
  final String planTier;
  final String title;
  final String prompt;
  final String? modelOverride;
  final HarnessNodeRunStatus status;
  final String? cascadeId;
  final String? trajectoryId;
  final String outputText;
  final String thinkingText;
  final int stepCount;
  final List<HarnessToolActivity> recentTools;
  final ChatStep? pendingInteractionStep;
  final String? worktreePath;
  final String? worktreeBranch;
  final String? worktreeDiffStat;
  final bool worktreeMerged;
  final String? reassignedFrom;
  final String? executedByProfileId;
  final String? error;
  final String? interactionError;
  final DateTime? startedAt;
  final DateTime? finishedAt;

  String get effectiveProfileId => executedByProfileId ?? profileId;

  Duration? get elapsed {
    final start = startedAt;
    if (start == null) return null;
    final end = finishedAt ?? DateTime.now();
    final diff = end.difference(start);
    return diff.isNegative ? Duration.zero : diff;
  }

  Map<String, dynamic> toHistoryJson() => {
    'profileId': profileId,
    'accountLabel': accountLabel,
    if (rosterName.isNotEmpty) 'rosterName': rosterName,
    'email': email,
    'planTier': planTier,
    'title': title,
    'prompt': prompt,
    'status': status.name,
    'cascadeId': cascadeId,
    'trajectoryId': trajectoryId,
    'outputText': outputText,
    'stepCount': stepCount,
    'worktreeBranch': worktreeBranch,
    'worktreeDiffStat': worktreeDiffStat,
    'worktreeMerged': worktreeMerged,
    'reassignedFrom': reassignedFrom,
    'executedByProfileId': executedByProfileId,
    'error': error,
    'startedAt': startedAt?.toIso8601String(),
    'finishedAt': finishedAt?.toIso8601String(),
  };

  factory HarnessSlice.fromHistoryJson(Map<String, dynamic> json) {
    final statusName = json['status']?.toString() ?? 'completed';
    final status = HarnessNodeRunStatus.values.firstWhere(
      (s) => s.name == statusName,
      orElse: () => HarnessNodeRunStatus.completed,
    );
    return HarnessSlice(
      profileId: json['profileId']?.toString() ?? '',
      accountLabel: json['accountLabel']?.toString() ?? '',
      rosterName: json['rosterName']?.toString() ?? '',
      email: json['email']?.toString() ?? '',
      planTier: json['planTier']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      prompt: json['prompt']?.toString() ?? '',
      status: status,
      cascadeId: json['cascadeId']?.toString(),
      trajectoryId: json['trajectoryId']?.toString(),
      outputText: json['outputText']?.toString() ?? '',
      stepCount: (json['stepCount'] as num?)?.toInt() ?? 0,
      worktreeBranch: json['worktreeBranch']?.toString(),
      worktreeDiffStat: json['worktreeDiffStat']?.toString(),
      worktreeMerged: json['worktreeMerged'] == true,
      reassignedFrom: json['reassignedFrom']?.toString(),
      executedByProfileId: json['executedByProfileId']?.toString(),
      error: json['error']?.toString(),
      startedAt: DateTime.tryParse(json['startedAt']?.toString() ?? ''),
      finishedAt: DateTime.tryParse(json['finishedAt']?.toString() ?? ''),
    );
  }

  HarnessSlice copyWith({
    String? rosterName,
    String? title,
    String? prompt,
    String? modelOverride,
    bool clearModelOverride = false,
    HarnessNodeRunStatus? status,
    String? cascadeId,
    bool clearCascadeId = false,
    String? trajectoryId,
    bool clearTrajectoryId = false,
    String? outputText,
    String? thinkingText,
    int? stepCount,
    List<HarnessToolActivity>? recentTools,
    ChatStep? pendingInteractionStep,
    bool clearPendingInteraction = false,
    String? worktreePath,
    String? worktreeBranch,
    String? worktreeDiffStat,
    bool clearWorktreePath = false,
    bool clearWorktreeBranch = false,
    bool clearWorktreeDiffStat = false,
    bool? worktreeMerged,
    String? reassignedFrom,
    bool clearReassignedFrom = false,
    String? executedByProfileId,
    String? error,
    bool clearError = false,
    String? interactionError,
    bool clearInteractionError = false,
    DateTime? startedAt,
    DateTime? finishedAt,
    bool clearFinishedAt = false,
  }) {
    return HarnessSlice(
      profileId: profileId,
      accountLabel: accountLabel,
      rosterName: rosterName ?? this.rosterName,
      email: email,
      planTier: planTier,
      title: title ?? this.title,
      prompt: prompt ?? this.prompt,
      modelOverride: clearModelOverride
          ? null
          : (modelOverride ?? this.modelOverride),
      status: status ?? this.status,
      cascadeId: clearCascadeId ? null : (cascadeId ?? this.cascadeId),
      trajectoryId: clearTrajectoryId
          ? null
          : (trajectoryId ?? this.trajectoryId),
      outputText: outputText ?? this.outputText,
      thinkingText: thinkingText ?? this.thinkingText,
      stepCount: stepCount ?? this.stepCount,
      recentTools: recentTools ?? this.recentTools,
      pendingInteractionStep: clearPendingInteraction
          ? null
          : (pendingInteractionStep ?? this.pendingInteractionStep),
      worktreePath: clearWorktreePath
          ? null
          : worktreePath ?? this.worktreePath,
      worktreeBranch: clearWorktreeBranch
          ? null
          : worktreeBranch ?? this.worktreeBranch,
      worktreeDiffStat: clearWorktreeDiffStat
          ? null
          : (worktreeDiffStat ?? this.worktreeDiffStat),
      worktreeMerged: worktreeMerged ?? this.worktreeMerged,
      reassignedFrom: clearReassignedFrom
          ? null
          : (reassignedFrom ?? this.reassignedFrom),
      executedByProfileId: executedByProfileId ?? this.executedByProfileId,
      error: clearError ? null : (error ?? this.error),
      interactionError: clearInteractionError
          ? null
          : (interactionError ?? this.interactionError),
      startedAt: startedAt ?? this.startedAt,
      finishedAt: clearFinishedAt ? null : (finishedAt ?? this.finishedAt),
    );
  }
}

class HarnessRunRecord {
  const HarnessRunRecord({
    required this.id,
    required this.timestamp,
    this.finishedAt,
    required this.mode,
    required this.workspaceMode,
    required this.prompt,
    required this.phase,
    required this.slices,
    this.boardMessages = const [],
    this.synthesizedOutput = '',
    this.error,
    this.outcome,
  });

  final String id;
  final DateTime timestamp;
  final DateTime? finishedAt;
  final HarnessMode mode;
  final HarnessWorkspaceMode workspaceMode;
  final String prompt;
  final HarnessPhase phase;
  final List<HarnessSlice> slices;
  final List<ClusterSwarmMessage> boardMessages;
  final String synthesizedOutput;
  final String? error;
  final HarnessRunOutcome? outcome;

  Map<String, dynamic> toJson() => {
    'id': id,
    'timestamp': timestamp.toIso8601String(),
    if (finishedAt != null) 'finishedAt': finishedAt!.toIso8601String(),
    'mode': mode.name,
    'workspaceMode': workspaceMode.name,
    'prompt': prompt,
    'phase': phase.name,
    'synthesizedOutput': synthesizedOutput,
    'error': error,
    'outcome': outcome?.name,
    'slices': slices.map((s) => s.toHistoryJson()).toList(),
    if (boardMessages.isNotEmpty)
      'boardMessages': boardMessages.map((m) => m.toJson()).toList(),
  };

  factory HarnessRunRecord.fromJson(Map<String, dynamic> json) {
    final modeName = json['mode']?.toString() ?? 'swarm';
    final wsModeName = json['workspaceMode']?.toString() ?? 'gitWorktree';
    final phaseName = json['phase']?.toString() ?? 'completed';
    return HarnessRunRecord(
      id: json['id']?.toString() ?? '',
      timestamp:
          DateTime.tryParse(json['timestamp']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
      finishedAt: DateTime.tryParse(json['finishedAt']?.toString() ?? ''),
      mode: HarnessMode.values.firstWhere(
        (m) => m.name == modeName,
        orElse: () => HarnessMode.swarm,
      ),
      workspaceMode: HarnessWorkspaceMode.values.firstWhere(
        (m) => m.name == wsModeName,
        orElse: () => HarnessWorkspaceMode.gitWorktree,
      ),
      prompt: json['prompt']?.toString() ?? '',
      phase: HarnessPhase.values.firstWhere(
        (p) => p.name == phaseName,
        orElse: () => HarnessPhase.completed,
      ),
      synthesizedOutput: json['synthesizedOutput']?.toString() ?? '',
      error: json['error']?.toString(),
      outcome: HarnessRunOutcome.values
          .where((o) => o.name == json['outcome'])
          .firstOrNull,
      slices: (json['slices'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(HarnessSlice.fromHistoryJson)
          .toList(),
      boardMessages: (json['boardMessages'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(ClusterSwarmMessage.fromJson)
          .toList(),
    );
  }
}
