import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'agy_controller.dart';
import 'agy_ffi.dart';
import 'diag_reporter.dart';
import 'models.dart';

enum HarnessMode {
  autoSplit,
  customSlices,
  broadcast,
}

enum HarnessWorkspaceMode {
  readOnly,
  gitWorktree,
  sharedWorkspace,
}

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
}

enum HarnessRunOutcome { success, partial, failed, timedOut, cancelled }

class _HarnessTurnCancelled implements Exception {
  const _HarnessTurnCancelled();

  @override
  String toString() => 'Cascade cancelled';
}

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

class HarnessSlice {
  const HarnessSlice({
    required this.profileId,
    required this.accountLabel,
    this.email = '',
    this.planTier = '',
    required this.title,
    required this.prompt,
    this.modelOverride,
    this.status = HarnessNodeRunStatus.idle,
    this.cascadeId,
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
    this.startedAt,
    this.finishedAt,
  });

  final String profileId;
  final String accountLabel;
  final String email;
  final String planTier;
  final String title;
  final String prompt;
  final String? modelOverride;
  final HarnessNodeRunStatus status;
  final String? cascadeId;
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
  final DateTime? startedAt;
  final DateTime? finishedAt;

  String get effectiveProfileId => executedByProfileId ?? profileId;

  Duration? get elapsed {
    final start = startedAt;
    if (start == null) return null;
    final end = finishedAt ?? DateTime.now();
    return end.difference(start);
  }

  Map<String, dynamic> toHistoryJson() => {
        'profileId': profileId,
        'accountLabel': accountLabel,
        'email': email,
        'planTier': planTier,
        'title': title,
        'prompt': prompt,
        'status': status.name,
        'cascadeId': cascadeId,
        'outputText': outputText,
        'stepCount': stepCount,
        'worktreeBranch': worktreeBranch,
        'worktreeDiffStat': worktreeDiffStat,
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
      email: json['email']?.toString() ?? '',
      planTier: json['planTier']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      prompt: json['prompt']?.toString() ?? '',
      status: status,
      cascadeId: json['cascadeId']?.toString(),
      outputText: json['outputText']?.toString() ?? '',
      stepCount: (json['stepCount'] as num?)?.toInt() ?? 0,
      worktreeBranch: json['worktreeBranch']?.toString(),
      worktreeDiffStat: json['worktreeDiffStat']?.toString(),
      reassignedFrom: json['reassignedFrom']?.toString(),
      executedByProfileId: json['executedByProfileId']?.toString(),
      error: json['error']?.toString(),
      startedAt: DateTime.tryParse(json['startedAt']?.toString() ?? ''),
      finishedAt: DateTime.tryParse(json['finishedAt']?.toString() ?? ''),
    );
  }

  HarnessSlice copyWith({
    String? title,
    String? prompt,
    String? modelOverride,
    bool clearModelOverride = false,
    HarnessNodeRunStatus? status,
    String? cascadeId,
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
    bool? worktreeMerged,
    String? reassignedFrom,
    String? executedByProfileId,
    String? error,
    bool clearError = false,
    DateTime? startedAt,
    DateTime? finishedAt,
  }) {
    return HarnessSlice(
      profileId: profileId,
      accountLabel: accountLabel,
      email: email,
      planTier: planTier,
      title: title ?? this.title,
      prompt: prompt ?? this.prompt,
      modelOverride: clearModelOverride
          ? null
          : (modelOverride ?? this.modelOverride),
      status: status ?? this.status,
      cascadeId: cascadeId ?? this.cascadeId,
      outputText: outputText ?? this.outputText,
      thinkingText: thinkingText ?? this.thinkingText,
      stepCount: stepCount ?? this.stepCount,
      recentTools: recentTools ?? this.recentTools,
      pendingInteractionStep: clearPendingInteraction
          ? null
          : (pendingInteractionStep ?? this.pendingInteractionStep),
      worktreePath: clearWorktreePath ? null : worktreePath ?? this.worktreePath,
      worktreeBranch: clearWorktreeBranch ? null : worktreeBranch ?? this.worktreeBranch,
      worktreeDiffStat: worktreeDiffStat ?? this.worktreeDiffStat,
      worktreeMerged: worktreeMerged ?? this.worktreeMerged,
      reassignedFrom: reassignedFrom ?? this.reassignedFrom,
      executedByProfileId: executedByProfileId ?? this.executedByProfileId,
      error: clearError ? null : (error ?? this.error),
      startedAt: startedAt ?? this.startedAt,
      finishedAt: finishedAt ?? this.finishedAt,
    );
  }
}

class HarnessRunRecord {
  const HarnessRunRecord({
    required this.id,
    required this.timestamp,
    required this.mode,
    required this.workspaceMode,
    required this.prompt,
    required this.phase,
    required this.slices,
    this.synthesizedOutput = '',
    this.error,
    this.outcome,
  });

  final String id;
  final DateTime timestamp;
  final HarnessMode mode;
  final HarnessWorkspaceMode workspaceMode;
  final String prompt;
  final HarnessPhase phase;
  final List<HarnessSlice> slices;
  final String synthesizedOutput;
  final String? error;
  final HarnessRunOutcome? outcome;

  Map<String, dynamic> toJson() => {
        'id': id,
        'timestamp': timestamp.toIso8601String(),
        'mode': mode.name,
        'workspaceMode': workspaceMode.name,
        'prompt': prompt,
        'phase': phase.name,
        'synthesizedOutput': synthesizedOutput,
        'error': error,
        'outcome': outcome?.name,
        'slices': slices.map((s) => s.toHistoryJson()).toList(),
      };

  factory HarnessRunRecord.fromJson(Map<String, dynamic> json) {
    final modeName = json['mode']?.toString() ?? 'autoSplit';
    final wsModeName = json['workspaceMode']?.toString() ?? 'readOnly';
    final phaseName = json['phase']?.toString() ?? 'completed';
    return HarnessRunRecord(
      id: json['id']?.toString() ?? '',
      timestamp: DateTime.tryParse(json['timestamp']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
      mode: HarnessMode.values.firstWhere(
        (m) => m.name == modeName,
        orElse: () => HarnessMode.autoSplit,
      ),
      workspaceMode: HarnessWorkspaceMode.values.firstWhere(
        (m) => m.name == wsModeName,
        orElse: () => HarnessWorkspaceMode.readOnly,
      ),
      prompt: json['prompt']?.toString() ?? '',
      phase: HarnessPhase.values.firstWhere(
        (p) => p.name == phaseName,
        orElse: () => HarnessPhase.completed,
      ),
      synthesizedOutput: json['synthesizedOutput']?.toString() ?? '',
      error: json['error']?.toString(),
      outcome: HarnessRunOutcome.values.where((o) => o.name == json['outcome']).firstOrNull,
      slices: (json['slices'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(HarnessSlice.fromHistoryJson)
          .toList(),
    );
  }
}

typedef GitCommandRunner = Future<({int exitCode, String stdout, String stderr})>
    Function(List<String> args);

Future<({int exitCode, String stdout, String stderr})> _defaultGitRunner(
  List<String> args,
) async {
  final res = await Process.run('git', args);
  return (
    exitCode: res.exitCode,
    stdout: res.stdout?.toString() ?? '',
    stderr: res.stderr?.toString() ?? '',
  );
}

/// Returns true when a node error looks transient/rate-limited/timed-out and
/// should be automatically reassigned to another healthy node in the cluster.
bool isFailoverEligibleError(String error) {
  final lower = error.toLowerCase();
  return lower.contains('429') ||
      lower.contains('resource_exhausted') ||
      lower.contains('resource exhausted') ||
      lower.contains('quota') ||
      lower.contains('rate limit') ||
      lower.contains('too many requests') ||
      lower.contains('overloaded') ||
      lower.contains('timed out') ||
      lower.contains('timeoutexception') ||
      lower.contains('503') ||
      lower.contains('unavailable');
}

/// Parses structured sub-tasks produced by the coordinator account during
/// Auto-Split decomposition. Handles raw JSON, fenced JSON, numbered sections,
/// and guarantees exactly [targetCount] usable slices.
List<({String title, String prompt})> parseDecomposedSlices(
  String rawResponse,
  int targetCount,
  String fallbackPrompt,
) {
  if (targetCount <= 0) return const [];
  final trimmed = rawResponse.trim();
  final parsed = <({String title, String prompt})>[];

  // 1. Try JSON array (raw or inside a ```json ... ``` fence).
  if (trimmed.isNotEmpty) {
    final fenceMatch = RegExp(
      r'```(?:json)?\s*([\s\S]*?)```',
      caseSensitive: false,
    ).firstMatch(trimmed);
    final candidates = <String>[
      if (fenceMatch != null && fenceMatch.group(1) != null)
        fenceMatch.group(1)!.trim(),
      trimmed,
    ];
    for (final candidate in candidates) {
      final start = candidate.indexOf('[');
      final end = candidate.lastIndexOf(']');
      if (start == -1 || end <= start) continue;
      try {
        final decoded = jsonDecode(candidate.substring(start, end + 1));
        if (decoded is List) {
          for (var i = 0; i < decoded.length; i++) {
            final item = decoded[i];
            if (item is Map) {
              final title =
                  (item['title'] ?? item['name'] ?? 'Part ${i + 1}')
                      .toString()
                      .trim();
              final prompt =
                  (item['prompt'] ?? item['task'] ?? item['instruction'] ?? '')
                      .toString()
                      .trim();
              if (prompt.isNotEmpty) {
                parsed.add((
                  title: title.isEmpty ? 'Part ${i + 1}' : title,
                  prompt: prompt,
                ));
              }
            } else if (item is String && item.trim().isNotEmpty) {
              parsed.add((title: 'Part ${i + 1}', prompt: item.trim()));
            }
          }
          if (parsed.isNotEmpty) break;
        }
      } catch (e) {
        reportCaughtError('HARNESS_PARSE_JSON', e, null, 'DEBUG');
      }
    }
  }

  // 2. Fallback: numbered items ("1. **Title**: prompt" or "1) ...").
  if (parsed.isEmpty && trimmed.isNotEmpty) {
    final itemHeaderRe = RegExp(r'^\s*(?:#{1,4}\s*)?\d+[.)]\s+(.+)$');
    String? currentHead;
    final currentBody = <String>[];
    void flushSection() {
      final head = (currentHead ?? '').replaceAll('**', '').trim();
      final body = currentBody.join('\n').trim();
      if (head.isEmpty && body.isEmpty) return;
      final colonIdx = head.indexOf(':');
      if (body.isEmpty && colonIdx > 0 && colonIdx < head.length - 1) {
        parsed.add((
          title: head.substring(0, colonIdx).trim(),
          prompt: head.substring(colonIdx + 1).trim(),
        ));
      } else {
        parsed.add((
          title: head.isNotEmpty ? head : 'Part ${parsed.length + 1}',
          prompt: body.isNotEmpty ? '$head\n\n$body' : head,
        ));
      }
    }

    for (final line in trimmed.split('\n')) {
      final m = itemHeaderRe.firstMatch(line);
      if (m != null) {
        flushSection();
        currentHead = m.group(1);
        currentBody.clear();
      } else if (currentHead != null) {
        currentBody.add(line);
      }
    }
    flushSection();
  }

  // 3. Normalize to exact targetCount.
  if (parsed.length > targetCount) {
    return parsed.sublist(0, targetCount);
  }
  while (parsed.length < targetCount) {
    final idx = parsed.length + 1;
    parsed.add((
      title: 'Part $idx of $targetCount',
      prompt:
          'You are worker node $idx of $targetCount in a parallel compute cluster. '
          'Focus on a distinct angle/part ($idx/$targetCount) of the following request '
          'and provide concrete, thorough findings:\n\n$fallbackPrompt',
    ));
  }
  return parsed;
}

String buildDecompositionPrompt(
  String userPrompt,
  List<AccountProfile> selectedAccounts, {
  String workspaceContext = '',
  HarnessWorkspaceMode workspaceMode = HarnessWorkspaceMode.readOnly,
}) {
  final n = selectedAccounts.length;
  final labels = selectedAccounts
      .asMap()
      .entries
      .map((e) => '${e.key + 1}. ${e.value.displayTitle}')
      .join('\n');
  final modeGuidance = switch (workspaceMode) {
    HarnessWorkspaceMode.readOnly =>
      '- Workers run in READ-ONLY audit/research mode: do not ask workers to edit files; assign distinct modules/angles for inspection.\n',
    HarnessWorkspaceMode.gitWorktree =>
      '- Each worker runs in its own isolated git worktree branch: assign disjoint files/modules to avoid merge conflicts.\n',
    HarnessWorkspaceMode.sharedWorkspace =>
      '- Workers share the workspace directory: assign completely non-overlapping files/areas so edits never collide.\n',
  };
  final contextSection = workspaceContext.trim().isNotEmpty
      ? '\nRepository / Workspace Context:\n${workspaceContext.trim()}\n'
      : '';

  return 'Split the following user request into exactly $n independent, '
      'non-overlapping sub-tasks so that $n parallel worker agents can solve '
      'them simultaneously and their outputs can be merged into one final answer.\n\n'
      'Worker nodes ($n):\n$labels\n'
      '$contextSection\n'
      'Rules:\n'
      '- Reply ONLY with a valid JSON array of exactly $n objects.\n'
      '- Each object must have keys "title" (short 2-6 word label) and "prompt" '
      '(self-contained actionable prompt for that worker).\n'
      '$modeGuidance'
      '- Keep the same language as the user request.\n'
      '- Do not wrap the JSON with extra commentary.\n\n'
      'User request:\n$userPrompt';
}

String buildSynthesisPrompt(
  String originalPrompt,
  List<HarnessSlice> slices,
) {
  final buf = StringBuffer()
    ..writeln(
      'You are the coordinator of a multi-account compute cluster. '
      'Below are the parallel worker outputs for the user request. '
      'Synthesize them into one clear, cohesive, non-redundant final answer '
      'in the same language as the original request.',
    )
    ..writeln()
    ..writeln('Original request:')
    ..writeln(originalPrompt)
    ..writeln();

  for (var i = 0; i < slices.length; i++) {
    final s = slices[i];
    final reassigned =
        s.reassignedFrom != null ? ' (reassigned from ${s.reassignedFrom})' : '';
    buf.writeln(
      '--- Worker ${i + 1}: ${s.accountLabel} (${s.title}) [${s.status.name}]$reassigned ---',
    );
    if (s.worktreeBranch != null && s.worktreeDiffStat != null) {
      buf.writeln('Git worktree branch: ${s.worktreeBranch}');
      buf.writeln('Diff summary:\n${s.worktreeDiffStat}');
    }
    if (s.status == HarnessNodeRunStatus.completed &&
        s.outputText.trim().isNotEmpty) {
      buf.writeln(s.outputText.trim());
    } else if (s.error != null && s.error!.isNotEmpty) {
      buf.writeln('(Failed: ${s.error})');
    } else {
      buf.writeln('(No output)');
    }
    buf.writeln();
  }
  return buf.toString();
}

/// Orchestrates multiple signed-in Repultion account profiles as one unified
/// parallel compute block (one isolated `language_server` worker per profile).
class AccountHarnessOrchestrator extends ChangeNotifier {
  AccountHarnessOrchestrator(
    this._controller, {
    this.historyFileOverride,
    GitCommandRunner? gitRunner,
  }) : _gitRunner = gitRunner ?? _defaultGitRunner {
    _loadHistoryFromDisk();
  }

  static const int maxHistoryEntries = 15;

  final AgyController _controller;
  final File? historyFileOverride;
  final GitCommandRunner _gitRunner;

  final Set<String> _selectedProfileIds = <String>{};
  bool _selectionInitialized = false;
  final Map<String, String> _customPrompts = <String, String>{};
  final Map<String, String?> _nodeModelOverrides = <String, String?>{};

  HarnessMode _mode = HarnessMode.autoSplit;
  HarnessWorkspaceMode _workspaceMode = HarnessWorkspaceMode.readOnly;
  bool _reviewPlanBeforeRun = false;
  bool _includeWorkspaceContext = true;
  bool _autoFailover = true;
  /// `0` = off, `-1` = immediately after run, `> 0` = minutes of idle time.
  int _autoSleepMinutes = 5;

  HarnessPhase _phase = HarnessPhase.idle;
  HarnessRunOutcome? _outcome;
  HarnessWorkspaceMode _runWorkspaceMode = HarnessWorkspaceMode.readOnly;
  String? _runWorkspaceUri;
  String _currentPrompt = '';
  List<HarnessSlice> _slices = const [];
  List<String> _preflightNotes = const [];
  String _synthesizedOutput = '';
  String? _runError;
  DateTime? _runStartedAt;
  DateTime? _runFinishedAt;
  int _runSeq = 0;
  bool _cancelRequested = false;
  bool _disposed = false;
  ({String profileId, String cascadeId})? _coordinator;
  String? _decompositionError;
  int? _worktreeRunId;
  final _worktrees = <int, Map<String, ({String repo, String path, String branch, bool removed})>>{};
  final _worktreePreparations = <int, Future<void>>{};
  final _cleaningWorktreeRuns = <int>{};
  final _mergingWorktreeRuns = <int>{};
  final Set<String> _activeStreams = <String>{};
  final Map<String, Completer<String>> _activeTurnCompleters = {};
  Timer? _idleSleepTimer;
  List<HarnessRunRecord> _runHistory = const [];

  HarnessMode get mode => _mode;
  HarnessWorkspaceMode get workspaceMode => _workspaceMode;
  bool get reviewPlanBeforeRun => _reviewPlanBeforeRun;
  bool get includeWorkspaceContext => _includeWorkspaceContext;
  bool get autoFailover => _autoFailover;
  int get autoSleepMinutes => _autoSleepMinutes;
  HarnessPhase get phase => _phase;
  HarnessRunOutcome? get outcome => _outcome;
  String get currentPrompt => _currentPrompt;
  List<HarnessSlice> get slices => List.unmodifiable(_slices);
  List<String> get preflightNotes => List.unmodifiable(_preflightNotes);
  String get synthesizedOutput => _synthesizedOutput;
  String? get runError => _runError;
  DateTime? get runStartedAt => _runStartedAt;
  DateTime? get runFinishedAt => _runFinishedAt;
  List<HarnessRunRecord> get runHistory => List.unmodifiable(_runHistory);

  bool get isRunning =>
      _phase == HarnessPhase.booting ||
      _phase == HarnessPhase.preflight ||
      _phase == HarnessPhase.decomposing ||
      _phase == HarnessPhase.running ||
      _phase == HarnessPhase.failover ||
      _phase == HarnessPhase.synthesizing;

  bool get hasActiveWorktrees => _worktrees.isNotEmpty || _worktreePreparations.isNotEmpty;

  List<AccountProfile> get availableAccounts => _controller.accounts;

  Set<String> get selectedProfileIds {
    _ensureDefaultSelection();
    final validIds = availableAccounts.map((a) => a.id).toSet();
    return _selectedProfileIds.where(validIds.contains).toSet();
  }

  List<AccountProfile> get selectedAccounts {
    final selected = selectedProfileIds;
    return availableAccounts.where((a) => selected.contains(a.id)).toList();
  }

  int get onlineSelectedCount {
    var count = 0;
    for (final acc in selectedAccounts) {
      if (_controller.poolWorkerStatusFor(acc.id).isRunning) {
        count++;
      }
    }
    return count;
  }

  String customPromptFor(String profileId) => _customPrompts[profileId] ?? '';
  String? modelOverrideFor(String profileId) => _nodeModelOverrides[profileId];

  void _ensureDefaultSelection() {
    if (_selectionInitialized || availableAccounts.isEmpty) return;
    _selectionInitialized = true;
    for (final acc in availableAccounts) {
      _selectedProfileIds.add(acc.id);
    }
  }

  void setMode(HarnessMode next) {
    if (_mode == next) return;
    _mode = next;
    notifyListeners();
  }

  void setWorkspaceMode(HarnessWorkspaceMode next) {
    if (_workspaceMode == next) return;
    _workspaceMode = next;
    notifyListeners();
  }

  void setReviewPlanBeforeRun(bool value) {
    if (_reviewPlanBeforeRun == value) return;
    _reviewPlanBeforeRun = value;
    notifyListeners();
  }

  void setIncludeWorkspaceContext(bool value) {
    if (_includeWorkspaceContext == value) return;
    _includeWorkspaceContext = value;
    notifyListeners();
  }

  void setAutoFailover(bool value) {
    if (_autoFailover == value) return;
    _autoFailover = value;
    notifyListeners();
  }

  void setAutoSleepMinutes(int minutes) {
    if (_autoSleepMinutes == minutes) return;
    _autoSleepMinutes = minutes;
    if (!isRunning) {
      _scheduleAutoSleepIfNeeded();
    }
    notifyListeners();
  }

  void toggleProfileSelected(String profileId) {
    _ensureDefaultSelection();
    if (_selectedProfileIds.contains(profileId)) {
      _selectedProfileIds.remove(profileId);
    } else {
      _selectedProfileIds.add(profileId);
    }
    notifyListeners();
  }

  void selectAllProfiles() {
    _selectionInitialized = true;
    _selectedProfileIds
      ..clear()
      ..addAll(availableAccounts.map((a) => a.id));
    notifyListeners();
  }

  void setCustomPrompt(String profileId, String value) {
    _customPrompts[profileId] = value;
  }

  void setNodeModelOverride(String profileId, String? modelId) {
    if (modelId == null || modelId.isEmpty) {
      _nodeModelOverrides.remove(profileId);
    } else {
      _nodeModelOverrides[profileId] = modelId;
    }
    notifyListeners();
  }

  void updatePlannedSlice(int index, {String? title, String? prompt}) {
    if (index < 0 || index >= _slices.length) return;
    final next = List<HarnessSlice>.of(_slices);
    next[index] = next[index].copyWith(title: title, prompt: prompt);
    _slices = next;
    notifyListeners();
  }

  Future<void> powerOnSelectedNodes() async {
    if (_disposed) return;
    _idleSleepTimer?.cancel();
    final targets = selectedAccounts;
    if (targets.isEmpty) return;
    await Future.wait([
      for (final acc in targets) _ensureNodeRunning(acc.id),
    ]);
    if (_disposed) return;
    _scheduleAutoSleepIfNeeded();
    notifyListeners();
  }

  Future<void> powerOnNode(String profileId) async {
    if (_disposed) return;
    _idleSleepTimer?.cancel();
    await _ensureNodeRunning(profileId);
    if (_disposed) return;
    _scheduleAutoSleepIfNeeded();
    notifyListeners();
  }

  void powerOffNode(String profileId) {
    if (profileId == _controller.activeAccount.id) return;
    _controller.stopPoolWorker(profileId);
    notifyListeners();
  }

  void powerOffAllPoolNodes() {
    _idleSleepTimer?.cancel();
    _controller.stopAllPoolWorkers();
    notifyListeners();
  }

  void _scheduleAutoSleepIfNeeded() {
    _idleSleepTimer?.cancel();
    if (_disposed || _autoSleepMinutes == 0 || isRunning) return;
    final hasExtraWorkers = _controller.poolWorkerStatuses.values
        .any((s) => s.isRunning || s.isStarting);
    if (!hasExtraWorkers) return;

    if (_autoSleepMinutes < 0) {
      _controller.logDiag(
        'INFO',
        'POOL',
        'Auto-sleeping pool workers immediately after cluster run',
      );
      _controller.stopAllPoolWorkers();
      return;
    }
    _idleSleepTimer = Timer(Duration(minutes: _autoSleepMinutes), () {
      if (isRunning) return;
      final stillHasWorkers = _controller.poolWorkerStatuses.values
          .any((s) => s.isRunning || s.isStarting);
      if (!stillHasWorkers) return;
      _controller.logDiag(
        'INFO',
        'POOL',
        'Auto-sleeping idle pool workers after ${_autoSleepMinutes}m',
      );
      _controller.stopAllPoolWorkers();
      notifyListeners();
    });
  }

  Future<bool> _ensureNodeRunning(
    String profileId, {
    bool Function()? isCancelled,
  }) async {
    if (_disposed || isCancelled?.call() == true) return false;
    final current = _controller.poolWorkerStatusFor(profileId);
    final isProbe = _controller.isQuotaProbeWorker(profileId);
    if (current.isRunning && !isProbe) return true;
    if ((isProbe || !current.isStarting) &&
        _controller.startPoolWorker(profileId).isError) {
      return false;
    }

    final deadline = DateTime.now().add(const Duration(seconds: 35));
    while (DateTime.now().isBefore(deadline)) {
      if (_disposed || isCancelled?.call() == true) return false;
      if (!availableAccounts.any((account) => account.id == profileId)) return false;
      final st = _controller.poolWorkerStatusFor(profileId);
      if (st.isRunning && !_controller.isQuotaProbeWorker(profileId)) return true;
      if (st.isError) return false;
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    return _controller.poolWorkerStatusFor(profileId).isRunning &&
        !_controller.isQuotaProbeWorker(profileId);
  }

  /// Pre-flight checks auth status and model quota for a running worker before
  /// splitting the task. Returns `null` when healthy, or a failure reason.
  Future<String?> _preflightCheckNode(
    String profileId, {
    String? modelId,
    required bool Function() isCancelled,
  }) async {
    if (isCancelled()) return null;
    try {
      final authResp = await _controller.poolRpc(
        profileId,
        'GetAuthStatus',
        const {},
        kLanguageServerService,
        const Duration(seconds: 6),
      );
      if (authResp.isNotEmpty) {
        final rawStatus = authResp['authStatus'] is Map<String, dynamic>
            ? authResp['authStatus'] as Map<String, dynamic>
            : authResp;
        final hasExplicitInvalid = rawStatus['hasValidAuth'] == false ||
            rawStatus['needsLogin'] == true;
        if (hasExplicitInvalid) {
          final uiMsg = rawStatus['uiMessage']?.toString().trim() ?? '';
          return uiMsg.isNotEmpty
              ? 'Auth required: $uiMsg'
              : 'Not signed in — open this profile to sign in';
        }
      }
    } catch (e) {
      reportCaughtError('HARNESS_PREFLIGHT_AUTH', e, null, 'DEBUG');
    }

    if (isCancelled()) return null;
    try {
      final quotaResp = await _controller.readPreflightQuota(profileId);
      final rawGroups = quotaResp['groups'] as List<dynamic>? ?? const [];
      final groups = rawGroups
          .whereType<Map<String, dynamic>>()
          .map(QuotaSummaryGroup.fromJson)
          .where((g) => g.buckets.isNotEmpty)
          .toList();
      if (groups.isNotEmpty) {
        final target = (modelId ?? '').toLowerCase();
        final relevant = groups.where((g) {
          if (target.isEmpty) return true;
          final label = g.displayName.toLowerCase();
          if (target.contains('claude') || target.contains('gpt')) {
            return label.contains('claude') || label.contains('gpt');
          }
          if (target.contains('gemini')) {
            return label.contains('gemini');
          }
          return true;
        }).toList();
        final checked = relevant.isNotEmpty ? relevant : groups;
        final allExhausted = checked.every(
          (g) => g.buckets.every((b) => b.remainingFraction <= 0.0),
        );
        if (allExhausted) {
          return 'Quota exhausted for selected model';
        }
      }
    } catch (e) {
      reportCaughtError('HARNESS_PREFLIGHT_QUOTA', e, null, 'DEBUG');
    }
    return null;
  }

  /// Builds a concise repository/workspace summary injected into the
  /// Auto-Split decomposition prompt so the lead assigns real, disjoint modules.
  String buildWorkspaceContextSummary() {
    if (!_includeWorkspaceContext) return '';
    final wsUri = _controller.settings.activeWorkspaceUri;
    if (wsUri == null || wsUri.isEmpty) return '';
    final fsPath = fileUriToPath(wsUri);
    final buf = StringBuffer()..writeln('Workspace: $fsPath');

    final entries = _controller.dirEntries.take(24).toList();
    if (entries.isNotEmpty) {
      final names = entries
          .map((e) => e.isDirectory ? '${e.name}/' : e.name)
          .join(', ');
      buf.writeln('Top-level entries: $names');
    }
    final opened = _controller.openedFileUri;
    if (opened != null && opened.isNotEmpty) {
      buf.writeln('Active file: ${fileUriToPath(opened)}');
    }
    final diffs = _controller.activeDiffs;
    if (diffs.isNotEmpty) {
      final changed = diffs
          .take(15)
          .map((d) => p.basename(fileUriToPath(d.uri)))
          .join(', ');
      buf.writeln('Active modified files: $changed');
    }
    final vcs = _controller.vcsState;
    final vcsFiles = <String>{
      ...vcs.stagedChanges.map((c) => c.path),
      ...vcs.workingChanges.map((c) => c.path),
    }.take(15).toList();
    if (vcsFiles.isNotEmpty) {
      final branch = vcs.currentRef.isNotEmpty ? ' (${vcs.currentRef})' : '';
      buf.writeln('Git changed files$branch: ${vcsFiles.join(', ')}');
    }
    return buf.toString().trim();
  }

  Future<String> _resolveGitTopLevel(String? wsUri) async {
    if (wsUri == null || wsUri.isEmpty) {
      throw StateError('Worktrees mode requires an active Git workspace.');
    }
    final fsPath = fileUriToPath(wsUri);
    final res = await _gitRunner(['-C', fsPath, 'rev-parse', '--show-toplevel']);
    if (res.exitCode != 0 || res.stdout.trim().isEmpty) {
      throw StateError('git rev-parse failed for $fsPath: ${res.stderr.trim()}');
    }
    return res.stdout.trim();
  }

  Future<({String? path, String? branch, String? error})> _createGitWorktree(
    String repoRoot,
    int runId,
    int index,
    String profileId,
  ) async {
    final safeId = profileId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final branch = 'repultion/cluster-$runId-$index-$stamp';
    final wtRoot = Directory(p.join(Directory.systemTemp.path, 'repultion_worktrees'));
    try {
      if (!wtRoot.existsSync()) {
        wtRoot.createSync(recursive: true);
      }
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_DIR', e);
      return (path: null, branch: null, error: e.toString());
    }
    final wtPath = p.join(wtRoot.path, 'r${runId}_n${index}_${pid}_${stamp}_$safeId');
    try {
      final res = await _gitRunner(
        ['-C', repoRoot, 'worktree', 'add', '-b', branch, wtPath, 'HEAD'],
      );
      if (res.exitCode == 0) {
        return (path: wtPath, branch: branch, error: null);
      }
      return (
        path: null,
        branch: null,
        error: res.stderr.trim().isNotEmpty ? res.stderr.trim() : 'git worktree add failed',
      );
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_ADD', e);
      return (path: null, branch: null, error: e.toString());
    }
  }

  Future<String?> _collectWorktreeDiffStat(String wtPath) async {
    try {
      final status = await _gitRunner(['-C', wtPath, 'status', '--short']);
      final diff = await _gitRunner(['-C', wtPath, 'diff', '--stat']);
      final parts = <String>[
        if (status.exitCode == 0 && status.stdout.trim().isNotEmpty)
          status.stdout.trim(),
        if (diff.exitCode == 0 && diff.stdout.trim().isNotEmpty)
          diff.stdout.trim(),
      ];
      return parts.isEmpty ? null : parts.join('\n');
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_DIFF', e, null, 'DEBUG');
      return null;
    }
  }

  Future<({bool ok, String message})> mergeWorktreeSlice(String profileId) async {
    final runId = _worktreeRunId;
    final slice = _slices.where((s) => s.profileId == profileId).firstOrNull;
    final wtPath = slice?.worktreePath;
    final branch = slice?.worktreeBranch;
    final worktree = _worktrees[runId]?[profileId];
    if (_disposed || runId == null || slice == null || wtPath == null ||
        branch == null || worktree == null || worktree.removed || isRunning ||
        _cleaningWorktreeRuns.contains(runId) || !_mergingWorktreeRuns.add(runId)) {
      return (ok: false, message: 'No git worktree found for this node.');
    }
    final repoRoot = worktree.repo;
    try {
      final st = await _gitRunner(['-C', wtPath, 'status', '--porcelain']);
      if (st.exitCode == 0 && st.stdout.trim().isNotEmpty) {
        await _gitRunner(['-C', wtPath, 'add', '-A']);
        final commit = await _gitRunner([
          '-C',
          wtPath,
          'commit',
          '-m',
          'Cluster slice: ${slice.title}',
        ]);
        if (commit.exitCode != 0) {
          return (
            ok: false,
            message: 'Commit in worktree failed: ${commit.stderr.trim()}',
          );
        }
      }
      final merge = await _gitRunner(
        ['-C', repoRoot, 'merge', '--no-edit', branch],
      );
      if (merge.exitCode != 0) {
        return (
          ok: false,
          message: 'Merge failed: ${merge.stderr.trim().isNotEmpty ? merge.stderr.trim() : merge.stdout.trim()}',
        );
      }
      if (!_disposed && runId == _worktreeRunId) {
        _updateSliceByProfile(profileId, (s) => s.copyWith(worktreeMerged: true));
        unawaited(_controller.refreshActiveDiffs());
      }
      return (ok: true, message: 'Merged $branch into repository.');
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_MERGE', e);
      return (ok: false, message: e.toString());
    } finally {
      _mergingWorktreeRuns.remove(runId);
    }
  }

  Future<void> cleanupWorktrees({bool force = false}) async {
    if (_disposed) return;
    final runs = {..._worktrees.keys, ..._worktreePreparations.keys};
    await Future.wait([
      for (final runId in runs)
        if (!(runId == _worktreeRunId &&
            (isRunning || _phase == HarnessPhase.awaitingPlanApproval)))
          _cleanupWorktreeRun(runId, force: force),
    ]);
  }

  Future<void> _cleanupWorktreeRun(int runId, {bool force = false}) async {
    if (_mergingWorktreeRuns.contains(runId) ||
        !_cleaningWorktreeRuns.add(runId)) {
      return;
    }
    try {
      final preparation = _worktreePreparations[runId];
      if (preparation != null) await preparation;
      final entries = _worktrees[runId];
      if (entries == null) return;
      for (final entry in entries.entries.toList()) {
        final profileId = entry.key;
        final wt = entry.value;
        try {
          if (!force) {
            if (!wt.removed) {
              final status = await _gitRunner([
                '-C',
                wt.path,
                'status',
                '--porcelain',
              ]);
              if (status.exitCode != 0) {
                throw StateError(
                  'Keeping ${wt.path}: git status failed: ${status.stderr.trim()}',
                );
              }
              if (status.stdout.trim().isNotEmpty) {
                throw StateError(
                  'Keeping ${wt.path}: worktree has uncommitted changes',
                );
              }
            }
            final branchRef = 'refs/heads/${wt.branch}';
            // A worktree may have checked out another branch or a detached HEAD.
            for (final (dir, source, target) in [
              (wt.repo, branchRef, 'HEAD'),
              if (!wt.removed) (wt.path, 'HEAD', branchRef),
            ]) {
              final merged = await _gitRunner([
                '-C',
                dir,
                'merge-base',
                '--is-ancestor',
                source,
                target,
              ]);
              if (merged.exitCode != 0) {
                final reason = merged.exitCode == 1
                    ? '$source is not merged into $target in $dir'
                    : 'git merge-base failed in $dir: ${merged.stderr.trim()}';
                throw StateError(
                  'Skipping cleanup of ${wt.branch} at ${wt.path}: $reason',
                );
              }
            }
          }
          if (!wt.removed) {
            final result = await _gitRunner([
              '-C',
              wt.repo,
              'worktree',
              'remove',
              if (force) '--force',
              wt.path,
            ]);
            if (result.exitCode != 0) {
              throw StateError('git worktree remove failed for ${wt.path}: ${result.stderr.trim()}');
            }
            entries[profileId] = (repo: wt.repo, path: wt.path, branch: wt.branch, removed: true);
            if (runId == _worktreeRunId) {
              _updateSliceByProfile(profileId, (s) => s.copyWith(clearWorktreePath: true));
            }
          }
          final deleteFlag = force ? '-D' : '-d';
          final result = await _gitRunner([
            '-C',
            wt.repo,
            'branch',
            deleteFlag,
            wt.branch,
          ]);
          if (result.exitCode != 0) {
            throw StateError(
              'git branch $deleteFlag failed for ${wt.branch}: ${result.stderr.trim()}',
            );
          }
          entries.remove(profileId);
          if (runId == _worktreeRunId) {
            _updateSliceByProfile(profileId, (s) => s.copyWith(clearWorktreeBranch: true));
          }
        } catch (e) {
          reportCaughtError('HARNESS_WORKTREE_CLEANUP', e);
        }
      }
      if (entries.isEmpty) _worktrees.remove(runId);
    } finally {
      _cleaningWorktreeRuns.remove(runId);
      if (!_disposed) notifyListeners();
    }
  }

  AccountProfile _leadAccount(List<AccountProfile> targets) {
    final activeId = _controller.activeAccount.id;
    return targets.firstWhere(
      (a) => a.id == activeId,
      orElse: () => targets.first,
    );
  }

  Future<void> startRun(String prompt) async {
    if (_disposed ||
        isRunning ||
        _phase == HarnessPhase.awaitingPlanApproval ||
        _mergingWorktreeRuns.contains(_worktreeRunId)) {
      return;
    }
    _idleSleepTimer?.cancel();
    final trimmedPrompt = prompt.trim();
    final targets = selectedAccounts;
    if (targets.isEmpty) {
      _runError = 'Select at least one account node for the cluster.';
      _phase = HarnessPhase.error;
      _outcome = HarnessRunOutcome.failed;
      notifyListeners();
      return;
    }
    if (_mode != HarnessMode.customSlices && trimmedPrompt.isEmpty) {
      _runError = 'Enter a request for the cluster.';
      _phase = HarnessPhase.error;
      _outcome = HarnessRunOutcome.failed;
      notifyListeners();
      return;
    }

    final runId = ++_runSeq;
    _worktreeRunId = runId;
    _runWorkspaceMode = _workspaceMode;
    _runWorkspaceUri = _controller.settings.activeWorkspaceUri;
    _cancelRequested = false;
    _currentPrompt = trimmedPrompt;
    _synthesizedOutput = '';
    _preflightNotes = const [];
    _runError = null;
    _runStartedAt = DateTime.now();
    _runFinishedAt = null;
    _coordinator = null;
    _outcome = null;
    _decompositionError = null;

    bool stale() => _disposed || _cancelRequested || runId != _runSeq;

    // 1. Boot all selected worker nodes in parallel.
    _phase = HarnessPhase.booting;
    _slices = targets
        .map(
          (acc) => HarnessSlice(
            profileId: acc.id,
            accountLabel: acc.displayTitle,
            email: acc.email,
            planTier: acc.planName,
            title: _mode == HarnessMode.broadcast
                ? 'Parallel Run'
                : 'Preparing…',
            prompt: _mode == HarnessMode.customSlices
                ? (_customPrompts[acc.id]?.trim().isNotEmpty == true
                    ? _customPrompts[acc.id]!.trim()
                    : trimmedPrompt)
                : trimmedPrompt,
            modelOverride: _nodeModelOverrides[acc.id],
            status: HarnessNodeRunStatus.booting,
          ),
        )
        .toList();
    notifyListeners();

    final bootResults = await Future.wait([
      for (final acc in targets)
        _ensureNodeRunning(acc.id, isCancelled: stale),
    ]);
    if (stale()) return;

    final bootedAccounts = <AccountProfile>[];
    final notes = <String>[];
    for (var i = 0; i < targets.length; i++) {
      if (stale()) return;
      final acc = targets[i];
      if (bootResults[i]) {
        bootedAccounts.add(acc);
      } else {
        final err = _controller.poolWorkerStatusFor(acc.id).lastError ??
            'Worker failed to start';
        notes.add('${acc.displayTitle}: $err');
        _updateSliceByProfile(
          acc.id,
          (s) => s.copyWith(
            status: HarnessNodeRunStatus.failed,
            error: err,
          ),
        );
      }
    }
    if (bootedAccounts.isEmpty) {
      _preflightNotes = notes;
      _finishRun(HarnessRunOutcome.failed, 'None of the selected account workers could start.');
      return;
    }

    // 2. Pre-flight check: auth & model quota BEFORE decomposing the request.
    _phase = HarnessPhase.preflight;
    notifyListeners();

    final defaultModel =
        _controller.selectedModelOption?.id ?? _controller.settings.selectedModel;
    final preflightErrors = await Future.wait([
      for (final acc in bootedAccounts)
        _preflightCheckNode(
          acc.id,
          modelId: _nodeModelOverrides[acc.id] ?? defaultModel,
          isCancelled: stale,
        ),
    ]);
    if (stale()) return;

    final readyAccounts = <AccountProfile>[];
    for (var i = 0; i < bootedAccounts.length; i++) {
      if (stale()) return;
      final acc = bootedAccounts[i];
      final err = preflightErrors[i];
      if (err == null) {
        readyAccounts.add(acc);
      } else {
        notes.add('${acc.displayTitle}: skipped ($err)');
        _updateSliceByProfile(
          acc.id,
          (s) => s.copyWith(
            status: HarnessNodeRunStatus.failed,
            error: err,
          ),
        );
      }
    }
    _preflightNotes = notes;

    if (readyAccounts.isEmpty) {
      _finishRun(HarnessRunOutcome.failed, 'No selected account passed pre-flight auth/quota checks.');
      return;
    }

    // 3. Build slices according to mode (with repo context injected into Auto-Split!).
    final wsContext = buildWorkspaceContextSummary();
    if (_mode == HarnessMode.autoSplit && readyAccounts.length > 1) {
      _phase = HarnessPhase.decomposing;
      notifyListeners();
      final lead = _leadAccount(readyAccounts);
      String decomposedRaw = '';
      try {
        decomposedRaw = await _runSingleTurnOnProfile(
          runId: runId,
          streamTag: 'decompose',
          profileId: lead.id,
          prompt: buildDecompositionPrompt(
            trimmedPrompt,
            readyAccounts,
            workspaceContext: wsContext,
            workspaceMode: _runWorkspaceMode,
          ),
          modelId: _nodeModelOverrides[lead.id] ?? defaultModel,
          workspaceUriOverride: null,
          includeWorkspace: false,
          onCascadeStarted: (cid) => _coordinator = (profileId: lead.id, cascadeId: cid),
          onProgress: (_, _, _, _, _) {},
          onWaitingChanged: (_, _) {},
          isCancelled: stale,
        );
      } catch (e) {
        if (stale()) return;
        reportCaughtError('HARNESS_DECOMPOSE', e);
        final outcome = _turnFailure(e);
        if (outcome != HarnessRunOutcome.failed) {
          _finishRun(outcome, 'Decomposition failed: $e');
          return;
        }
        _decompositionError = 'Decomposition failed: $e';
      }
      if (stale()) return;
      _coordinator = null;

      final parts = parseDecomposedSlices(
        decomposedRaw,
        readyAccounts.length,
        trimmedPrompt,
      );
      for (var i = 0; i < readyAccounts.length; i++) {
        if (stale()) return;
        final acc = readyAccounts[i];
        final part = parts[i];
        _updateSliceByProfile(
          acc.id,
          (s) => s.copyWith(
            title: part.title,
            prompt: part.prompt,
            status: HarnessNodeRunStatus.queued,
          ),
        );
      }
      if (_reviewPlanBeforeRun) {
        _phase = HarnessPhase.awaitingPlanApproval;
        notifyListeners();
        return;
      }
    } else {
      for (var i = 0; i < readyAccounts.length; i++) {
        if (stale()) return;
        final acc = readyAccounts[i];
        final custom = _customPrompts[acc.id]?.trim() ?? '';
        final slicePrompt = _mode == HarnessMode.customSlices && custom.isNotEmpty
            ? custom
            : trimmedPrompt;
        _updateSliceByProfile(
          acc.id,
          (s) => s.copyWith(
            title: _mode == HarnessMode.broadcast
                ? 'Parallel (${acc.displayTitle})'
                : 'Task ${i + 1}',
            prompt: slicePrompt,
            status: HarnessNodeRunStatus.queued,
          ),
        );
      }
    }

    await _executeCurrentSlices(runId);
  }

  Future<void> approvePlanAndExecute() async {
    if (_disposed || _phase != HarnessPhase.awaitingPlanApproval) return;
    await _executeCurrentSlices(_runSeq);
  }

  Future<void> _executeCurrentSlices(int runId) async {
    bool stale() => _disposed || _cancelRequested || runId != _runSeq;
    if (stale()) return;
    _phase = HarnessPhase.running;
    notifyListeners();

    final runnable = _slices
        .where(
          (s) =>
              s.status != HarnessNodeRunStatus.failed &&
              s.prompt.trim().isNotEmpty,
        )
        .toList();

    if (_runWorkspaceMode == HarnessWorkspaceMode.gitWorktree) {
      final preparation = _prepareWorktrees(runId, runnable, stale);
      _worktreePreparations[runId] = preparation;
      try {
        await preparation;
      } finally {
        _worktreePreparations.remove(runId);
      }
      if (stale()) return;
    }

    await Future.wait([
      for (final slice in _slices)
        if (slice.status == HarnessNodeRunStatus.queued && slice.prompt.trim().isNotEmpty)
          _runNodeSlice(runId, slice.profileId),
    ]);
    if (stale()) return;

    // Automatic failover: reassign transient 429/quota/timeout execution failures
    // (never pre-flight excluded nodes where executedByProfileId is null).
    if (_autoFailover) {
      final failedRetryable = _slices
          .where(
            (s) =>
                s.status == HarnessNodeRunStatus.failed &&
                s.executedByProfileId != null &&
                s.reassignedFrom == null &&
                s.error != null &&
                isFailoverEligibleError(s.error!),
          )
          .toList();
      final healthyPool = _slices
          .where((s) => s.status == HarnessNodeRunStatus.completed)
          .map((s) => s.effectiveProfileId)
          .toList();
      if (failedRetryable.isNotEmpty && healthyPool.isNotEmpty) {
        _phase = HarnessPhase.failover;
        notifyListeners();
        var cursor = 0;
        for (final failedSlice in failedRetryable) {
          if (stale()) return;
          final fallbackProfileId = healthyPool[cursor % healthyPool.length];
          cursor++;
          await _runNodeSlice(
            runId,
            failedSlice.profileId,
            overrideExecutorProfileId: fallbackProfileId,
            reassignedFromLabel: failedSlice.accountLabel,
          );
        }
      }
    }
    if (stale()) return;

    await synthesizeNow(runId: runId);
  }

  Future<void> _prepareWorktrees(
    int runId,
    List<HarnessSlice> runnable,
    bool Function() stale,
  ) async {
    void fail(HarnessSlice slice, String error) {
      _preflightNotes = [..._preflightNotes, '${slice.accountLabel}: $error'];
      _updateSliceByProfile(slice.profileId, (s) => s.copyWith(
        status: HarnessNodeRunStatus.failed,
        error: error,
        finishedAt: DateTime.now(),
      ));
    }

    final String repo;
    try {
      repo = await _resolveGitTopLevel(_runWorkspaceUri);
    } catch (e) {
      for (final slice in runnable) {
        if (stale()) return;
        fail(slice, 'Worktree setup failed: $e');
      }
      return;
    }
    for (var i = 0; i < runnable.length; i++) {
      if (stale()) return;
      final slice = runnable[i];
      final wt = await _createGitWorktree(repo, runId, i + 1, slice.profileId);
      final path = wt.path;
      final branch = wt.branch;
      if (path != null && branch != null) {
        (_worktrees[runId] ??= {})[slice.profileId] =
            (repo: repo, path: path, branch: branch, removed: false);
        if (stale()) {
          if (!_disposed) notifyListeners();
          return;
        }
        _updateSliceByProfile(slice.profileId, (s) => s.copyWith(
          worktreePath: path,
          worktreeBranch: branch,
        ));
      } else if (!stale()) {
        fail(slice, 'git worktree add failed: ${wt.error}');
      }
    }
  }

  Future<void> _runNodeSlice(
    int runId,
    String sliceProfileId, {
    String? overrideExecutorProfileId,
    String? reassignedFromLabel,
  }) async {
    bool stale() => _disposed || _cancelRequested || runId != _runSeq;
    if (stale()) return;
    final slice = _slices.where((s) => s.profileId == sliceProfileId).firstOrNull;
    if (slice == null) return;
    final wtPath = slice.worktreePath;
    if (_runWorkspaceMode == HarnessWorkspaceMode.gitWorktree &&
        (wtPath == null || _cleaningWorktreeRuns.contains(_worktreeRunId))) {
      _updateSliceByProfile(sliceProfileId, (s) => s.copyWith(
        status: HarnessNodeRunStatus.failed,
        error: s.error ?? 'No isolated worktree is available. Start a new cluster run.',
        finishedAt: DateTime.now(),
      ));
      return;
    }
    final execProfileId = overrideExecutorProfileId ?? slice.profileId;

    _updateSliceByProfile(
      sliceProfileId,
      (s) => s.copyWith(
        status: HarnessNodeRunStatus.running,
        outputText: '',
        thinkingText: '',
        stepCount: 0,
        recentTools: const [],
        clearPendingInteraction: true,
        reassignedFrom: reassignedFromLabel ?? s.reassignedFrom,
        executedByProfileId: execProfileId,
        clearError: true,
        startedAt: DateTime.now(),
      ),
    );

    if (stale()) return;
    final effectivePrompt = _runWorkspaceMode == HarnessWorkspaceMode.readOnly
        ? '[READ-ONLY MODE: Inspect, analyze, and answer ONLY. Do NOT edit, create, or delete any files and do NOT run destructive commands.]\n\n${slice.prompt}'
        : slice.prompt;

    final wtUri = wtPath == null ? null : pathToFileUri(wtPath);

    try {
      final finalOutput = await _runSingleTurnOnProfile(
        runId: runId,
        streamTag:
            overrideExecutorProfileId != null ? 'failover_$sliceProfileId' : 'node_$sliceProfileId',
        profileId: execProfileId,
        prompt: effectivePrompt,
        modelId: slice.modelOverride ??
            _controller.selectedModelOption?.id ??
            _controller.settings.selectedModel,
        workspaceUriOverride: wtUri,
        includeWorkspace: _includeWorkspaceContext,
        onCascadeStarted: (cid) => _updateSliceByProfile(
          sliceProfileId,
          (s) => s.copyWith(cascadeId: cid),
        ),
        onProgress: (text, thinking, steps, tools, waitingStep) =>
            _updateSliceByProfile(
          sliceProfileId,
          (s) => s.copyWith(
            outputText: text,
            thinkingText: thinking,
            stepCount: steps,
            recentTools: tools,
            pendingInteractionStep: waitingStep,
            clearPendingInteraction: waitingStep == null,
            status: waitingStep != null
                ? HarnessNodeRunStatus.waiting
                : (s.status == HarnessNodeRunStatus.waiting
                    ? HarnessNodeRunStatus.running
                    : s.status),
          ),
        ),
        onWaitingChanged: (waiting, step) => _updateSliceByProfile(
          sliceProfileId,
          (s) => s.copyWith(
            status: waiting
                ? HarnessNodeRunStatus.waiting
                : HarnessNodeRunStatus.running,
            pendingInteractionStep: step,
            clearPendingInteraction: !waiting,
          ),
        ),
        isCancelled: stale,
      );
      if (stale()) return;

      String? diffStat;
      if (slice.worktreePath != null && slice.worktreePath!.isNotEmpty) {
        diffStat = await _collectWorktreeDiffStat(slice.worktreePath!);
      }
      if (stale()) return;
      _updateSliceByProfile(
        sliceProfileId,
        (s) => s.copyWith(
          status: HarnessNodeRunStatus.completed,
          outputText: finalOutput.isNotEmpty ? finalOutput : s.outputText,
          worktreeDiffStat: diffStat,
          clearPendingInteraction: true,
          finishedAt: DateTime.now(),
        ),
      );
    } catch (e) {
      if (stale()) return;
      reportCaughtError('HARNESS_NODE_$execProfileId', e);
      _updateSliceByProfile(
        sliceProfileId,
        (s) => s.copyWith(
          status: switch (_turnFailure(e)) {
            HarnessRunOutcome.timedOut => HarnessNodeRunStatus.timedOut,
            HarnessRunOutcome.cancelled => HarnessNodeRunStatus.cancelled,
            _ => HarnessNodeRunStatus.failed,
          },
          clearPendingInteraction: true,
          error: e.toString(),
          finishedAt: DateTime.now(),
        ),
      );
    }
  }

  /// Sends Allow / Deny directly to a waiting worker node's `language_server`.
  Future<void> respondToNodeInteraction(
    String sliceProfileId, {
    required bool allow,
  }) async {
    if (_disposed) return;
    final runId = _runSeq;
    final slice = _slices.where((s) => s.profileId == sliceProfileId).firstOrNull;
    final cascadeId = slice?.cascadeId;
    final step = slice?.pendingInteractionStep;
    if (slice == null || cascadeId == null || step == null) return;

    final interactionPayload = switch (step.kind) {
      ChatStepKind.runCommand => {
          'runCommand': {'confirm': allow},
        },
      ChatStepKind.mcpTool => {
          'mcp': {'confirm': allow},
        },
      _ => {
          'permission': {'allow': allow},
        },
    };
    try {
      await _controller.poolRpc(
        slice.effectiveProfileId,
        'HandleCascadeUserInteraction',
        {
          'cascadeId': cascadeId,
          'interaction': {
            'trajectoryId': cascadeId,
            'stepIndex': step.index,
            ...interactionPayload,
          },
        },
      );
      if (_disposed || _cancelRequested || runId != _runSeq) return;
      _updateSliceByProfile(
        sliceProfileId,
        (s) => s.status == HarnessNodeRunStatus.waiting
            ? s.copyWith(
                status: HarnessNodeRunStatus.running,
                clearPendingInteraction: true,
              )
            : s.copyWith(clearPendingInteraction: true),
      );
    } catch (e) {
      reportCaughtError('HARNESS_INTERACTION', e);
      if (_disposed || _cancelRequested || runId != _runSeq) return;
      _updateSliceByProfile(
        sliceProfileId,
        (s) => s.copyWith(error: 'Failed to respond: $e'),
      );
    }
  }

  Future<void> retryNode(String profileId) async {
    if (_disposed ||
        isRunning ||
        _phase == HarnessPhase.awaitingPlanApproval ||
        _worktreePreparations.containsKey(_worktreeRunId) ||
        _cleaningWorktreeRuns.contains(_worktreeRunId) ||
        _mergingWorktreeRuns.contains(_worktreeRunId)) {
      return;
    }
    _idleSleepTimer?.cancel();
    final slice = _slices.where((s) => s.profileId == profileId).firstOrNull;
    if (slice == null) return;
    final runId = ++_runSeq;
    _cancelRequested = false;
    _outcome = null;
    _runError = null;
    _phase = HarnessPhase.running;
    notifyListeners();
    final ok = await _ensureNodeRunning(
      profileId,
      isCancelled: () => _cancelRequested || runId != _runSeq,
    );
    if (_disposed || _cancelRequested || runId != _runSeq) return;
    if (!ok) {
      _updateSliceByProfile(
        profileId,
        (s) => s.copyWith(
          status: HarnessNodeRunStatus.failed,
          error: _controller.poolWorkerStatusFor(profileId).lastError ??
              'Worker failed to start',
        ),
      );
      _finishRun(HarnessRunOutcome.failed, 'Worker failed to start.');
      return;
    }
    await _runNodeSlice(runId, profileId);
    if (_disposed || _cancelRequested || runId != _runSeq) return;
    await synthesizeNow(runId: runId);
  }

  HarnessRunOutcome _turnFailure(Object error) => switch (error) {
    TimeoutException() => HarnessRunOutcome.timedOut,
    _HarnessTurnCancelled() => HarnessRunOutcome.cancelled,
    StateError(:final message) when
        RegExp(r'timed out|deadline[_ ]exceeded', caseSensitive: false).hasMatch(message) =>
      HarnessRunOutcome.timedOut,
    _ => HarnessRunOutcome.failed,
  };

  void _finishRun(HarnessRunOutcome outcome, [String? error]) {
    if (_disposed) return;
    _outcome = outcome;
    _runError = error;
    _coordinator = null;
    _phase = switch (outcome) {
      HarnessRunOutcome.success || HarnessRunOutcome.partial => HarnessPhase.completed,
      HarnessRunOutcome.cancelled => HarnessPhase.cancelled,
      _ => HarnessPhase.error,
    };
    _runFinishedAt = DateTime.now();
    final unfinished = switch (outcome) {
      HarnessRunOutcome.failed => HarnessNodeRunStatus.failed,
      HarnessRunOutcome.timedOut => HarnessNodeRunStatus.timedOut,
      HarnessRunOutcome.cancelled => HarnessNodeRunStatus.cancelled,
      _ => null,
    };
    if (unfinished != null) {
      _slices = [
        for (final slice in _slices)
          switch (slice.status) {
            HarnessNodeRunStatus.booting || HarnessNodeRunStatus.queued ||
            HarnessNodeRunStatus.running || HarnessNodeRunStatus.waiting =>
              slice.copyWith(status: unfinished, error: error, finishedAt: _runFinishedAt,
                clearPendingInteraction: true),
            _ => slice,
          },
      ];
    }
    _persistCurrentRunToHistory();
    _scheduleAutoSleepIfNeeded();
    notifyListeners();
  }

  Future<void> synthesizeNow({int? runId}) async {
    if (runId == null && (isRunning || _phase == HarnessPhase.awaitingPlanApproval)) return;
    final activeRunId = runId ?? ++_runSeq;
    bool stale() => _disposed || _cancelRequested || activeRunId != _runSeq;
    if (stale()) return;

    final completed = _slices
        .where(
          (s) =>
              s.status == HarnessNodeRunStatus.completed &&
              s.outputText.trim().isNotEmpty,
        )
        .toList();

    if (completed.isEmpty) {
      final outcome = _slices.any((s) => s.status == HarnessNodeRunStatus.timedOut)
          ? HarnessRunOutcome.timedOut
          : _slices.isNotEmpty && _slices.every((s) => s.status == HarnessNodeRunStatus.cancelled)
              ? HarnessRunOutcome.cancelled
              : HarnessRunOutcome.failed;
      final detail = _slices.map((s) => s.error).whereType<String>().firstOrNull;
      _synthesizedOutput = '';
      _finishRun(outcome, detail ?? 'No worker nodes completed with output.');
      return;
    }

    final partialError = _decompositionError ?? (completed.length == _slices.length
        ? null
        : '${completed.length} of ${_slices.length} worker slices completed with output.');
    final outcome = partialError == null ? HarnessRunOutcome.success : HarnessRunOutcome.partial;
    if (completed.length == 1 && _slices.length == 1) {
      _synthesizedOutput = completed.single.outputText;
      _finishRun(outcome, partialError);
      return;
    }

    _phase = HarnessPhase.synthesizing;
    _runError = null;
    notifyListeners();

    final leadProfileId =
        completed.any((s) => s.effectiveProfileId == _controller.activeAccount.id)
            ? _controller.activeAccount.id
            : completed.first.effectiveProfileId;

    try {
      final merged = await _runSingleTurnOnProfile(
        runId: activeRunId,
        streamTag: 'synthesize',
        profileId: leadProfileId,
        prompt: buildSynthesisPrompt(_currentPrompt, _slices),
        modelId: _nodeModelOverrides[leadProfileId] ??
            _controller.selectedModelOption?.id ??
            _controller.settings.selectedModel,
        workspaceUriOverride: null,
        includeWorkspace: false,
        onCascadeStarted: (cid) => _coordinator = (profileId: leadProfileId, cascadeId: cid),
        onProgress: (text, _, _, _, _) {
          if (text.isNotEmpty) {
            _synthesizedOutput = text;
            notifyListeners();
          }
        },
        onWaitingChanged: (_, _) {},
        isCancelled: stale,
      );
      if (stale()) return;
      if (merged.isEmpty) throw StateError('Coordinator returned no synthesis output.');
      _synthesizedOutput = merged;
      _finishRun(outcome, partialError);
    } catch (e) {
      if (stale()) return;
      reportCaughtError('HARNESS_SYNTHESIZE', e);
      _synthesizedOutput = _fallbackConcatenation(completed);
      _finishRun(_turnFailure(e), 'Synthesis failed ($e); showing combined worker outputs.');
    }
  }

  String _fallbackConcatenation(List<HarnessSlice> completed) {
    final buf = StringBuffer();
    for (final s in completed) {
      buf
        ..writeln('### ${s.accountLabel} — ${s.title}')
        ..writeln()
        ..writeln(s.outputText.trim())
        ..writeln();
    }
    return buf.toString().trim();
  }

  Future<void> cancelRun() async {
    if (_disposed || (!isRunning && _phase != HarnessPhase.awaitingPlanApproval)) return;
    _cancelRequested = true;
    final runId = ++_runSeq;
    for (final streamId in _activeStreams.toList()) {
      _controller.stopPoolStream(streamId);
    }
    _activeStreams.clear();
    for (final completer in _activeTurnCompleters.values) {
      if (!completer.isCompleted) {
        completer.complete('');
      }
    }
    _activeTurnCompleters.clear();

    final cancellations = <Future<void>>[];
    final coordinator = _coordinator;
    _coordinator = null;
    if (coordinator != null) {
      cancellations.add(_cancelCascade(coordinator.profileId, coordinator.cascadeId));
    }
    for (final slice in _slices) {
      if (slice.cascadeId != null &&
          slice.cascadeId!.isNotEmpty &&
          (slice.status == HarnessNodeRunStatus.running ||
              slice.status == HarnessNodeRunStatus.waiting)) {
        cancellations.add(
          _cancelCascade(slice.effectiveProfileId, slice.cascadeId!),
        );
      }
    }
    _slices = _slices
        .map(
          (s) => s.status == HarnessNodeRunStatus.running ||
                  s.status == HarnessNodeRunStatus.waiting ||
                  s.status == HarnessNodeRunStatus.queued ||
                  s.status == HarnessNodeRunStatus.booting
              ? s.copyWith(
                  status: HarnessNodeRunStatus.cancelled,
                  clearPendingInteraction: true,
                  finishedAt: DateTime.now(),
                )
              : s,
        )
        .toList();
    _phase = HarnessPhase.cancelled;
    _outcome = HarnessRunOutcome.cancelled;
    _runFinishedAt = DateTime.now();
    _persistCurrentRunToHistory();
    notifyListeners();
    if (cancellations.isNotEmpty) {
      await Future.wait(cancellations);
    }
    if (runId == _runSeq) _scheduleAutoSleepIfNeeded();
  }

  Future<void> _cancelCascade(String profileId, String cascadeId) async {
    try {
      await _controller.poolRpc(profileId, 'CancelCascadeInvocation', {'cascadeId': cascadeId},
          kLanguageServerService, const Duration(seconds: 6));
    } catch (e) {
      reportCaughtError('HARNESS_CANCEL', e, null, 'DEBUG');
    }
  }

  void resetRun() {
    if (_disposed || isRunning) return;
    final runId = _worktreeRunId;
    if (runId != null &&
        (_worktrees.containsKey(runId) ||
            _worktreePreparations.containsKey(runId))) {
      unawaited(_cleanupWorktreeRun(runId));
    }
    _phase = HarnessPhase.idle;
    _worktreeRunId = null;
    _outcome = null;
    _runSeq++;
    _slices = const [];
    _preflightNotes = const [];
    _synthesizedOutput = '';
    _runError = null;
    _runStartedAt = null;
    _runFinishedAt = null;
    notifyListeners();
  }

  void loadHistoryRun(HarnessRunRecord record) {
    if (_disposed || isRunning) return;
    _runSeq++;
    _cancelRequested = false;
    _worktreeRunId = null;
    _decompositionError = null;
    _currentPrompt = record.prompt;
    _mode = record.mode;
    _workspaceMode = record.workspaceMode;
    _runWorkspaceMode = record.workspaceMode;
    _runWorkspaceUri = _controller.settings.activeWorkspaceUri;
    _phase = record.phase;
    _outcome = record.outcome;
    _slices = List<HarnessSlice>.of(record.slices);
    _synthesizedOutput = record.synthesizedOutput;
    _runError = record.error;
    _preflightNotes = const [];
    _runStartedAt = record.timestamp;
    _runFinishedAt = record.timestamp;
    notifyListeners();
  }

  void clearRunHistory() {
    _runHistory = const [];
    _saveHistoryToDisk();
    notifyListeners();
  }

  File? _resolveHistoryFile() {
    if (historyFileOverride != null) return historyFileOverride;
    final logPath = _controller.logFilePath;
    if (logPath == null || logPath.isEmpty) return null;
    try {
      final configDir = File(logPath).parent.parent;
      return File(p.join(configDir.path, 'cluster_history.json'));
    } catch (e) {
      reportCaughtError('HARNESS_HISTORY_PATH', e, null, 'DEBUG');
      return null;
    }
  }

  void _loadHistoryFromDisk() {
    final file = _resolveHistoryFile();
    if (file == null || !file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is List) {
        _runHistory = decoded
            .whereType<Map<String, dynamic>>()
            .map(HarnessRunRecord.fromJson)
            .take(maxHistoryEntries)
            .toList();
      }
    } catch (e) {
      reportCaughtError('HARNESS_HISTORY_LOAD', e, null, 'DEBUG');
    }
  }

  void _saveHistoryToDisk() {
    final file = _resolveHistoryFile();
    if (file == null) return;
    try {
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      file.writeAsStringSync(
        const JsonEncoder.withIndent('  ')
            .convert(_runHistory.map((r) => r.toJson()).toList()),
      );
    } catch (e) {
      reportCaughtError('HARNESS_HISTORY_SAVE', e, null, 'DEBUG');
    }
  }

  void _persistCurrentRunToHistory() {
    if (_slices.isEmpty && _synthesizedOutput.isEmpty) return;
    final rec = HarnessRunRecord(
      id: 'run_${DateTime.now().millisecondsSinceEpoch}',
      timestamp: _runStartedAt ?? DateTime.now(),
      mode: _mode,
      workspaceMode: _runWorkspaceMode,
      prompt: _currentPrompt,
      phase: _phase,
      slices: List<HarnessSlice>.of(_slices),
      synthesizedOutput: _synthesizedOutput,
      error: _runError,
      outcome: _outcome,
    );
    _runHistory = [rec, ..._runHistory].take(maxHistoryEntries).toList();
    _saveHistoryToDisk();
  }

  void onWorkerStatusChanged() {
    if (_disposed) return;
    notifyListeners();
  }

  void _updateSliceByProfile(
    String profileId,
    HarnessSlice Function(HarnessSlice) transform,
  ) {
    if (_disposed) return;
    final idx = _slices.indexWhere((s) => s.profileId == profileId);
    if (idx == -1) return;
    final next = List<HarnessSlice>.of(_slices);
    next[idx] = transform(next[idx]);
    _slices = next;
    notifyListeners();
  }

  Future<String> _runSingleTurnOnProfile({
    required int runId,
    required String streamTag,
    required String profileId,
    required String prompt,
    required String? modelId,
    required String? workspaceUriOverride,
    required bool includeWorkspace,
    required void Function(String cascadeId) onCascadeStarted,
    required void Function(
      String response,
      String thinking,
      int stepCount,
      List<HarnessToolActivity> recentTools,
      ChatStep? waitingStep,
    ) onProgress,
    required void Function(bool waiting, ChatStep? step) onWaitingChanged,
    required bool Function() isCancelled,
  }) async {
    if (isCancelled()) return '';
    final wsUri = workspaceUriOverride ?? (includeWorkspace ? _runWorkspaceUri : null);
    final startBody = <String, dynamic>{
      if (wsUri != null && wsUri.isNotEmpty) 'workspaceUris': [wsUri],
      if (modelId != null && modelId.isNotEmpty)
        'requestedModel': {'model': modelId},
    };
    final startResp = await _controller.poolRpc(
      profileId,
      'StartCascade',
      startBody,
    );
    if (isCancelled()) return '';
    final cascadeId =
        (startResp['cascadeId'] ?? startResp['id'] ?? '').toString();
    if (cascadeId.isEmpty) {
      throw StateError('StartCascade did not return a cascadeId');
    }
    onCascadeStarted(cascadeId);
    if (isCancelled()) return '';

    final streamId = 'harness_${runId}_$streamTag';
    final steps = <int, ChatStep>{};
    final completer = Completer<String>();
    completer.future.ignore();
    _activeStreams.add(streamId);
    _activeTurnCompleters[streamId] = completer;

    String latestOutput() {
      final sorted = steps.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final responses = <String>[];
      for (final entry in sorted) {
        final step = entry.value;
        if (step.kind == ChatStepKind.plannerResponse &&
            step.text.trim().isNotEmpty) {
          responses.add(step.text.trim());
        }
      }
      return responses.isNotEmpty ? responses.last : '';
    }

    String latestThinking() {
      final sorted = steps.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      for (var i = sorted.length - 1; i >= 0; i--) {
        if (sorted[i].value.thinking.trim().isNotEmpty) {
          return sorted[i].value.thinking.trim();
        }
      }
      return '';
    }

    List<HarnessToolActivity> collectRecentTools() {
      final sorted = steps.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final tools = <HarnessToolActivity>[];
      for (final entry in sorted) {
        final step = entry.value;
        if (step.kind == ChatStepKind.userInput ||
            step.kind == ChatStepKind.plannerResponse) {
          continue;
        }
        final title = step.title.isNotEmpty ? step.title : step.kind.name;
        final subtitle = step.subtitle.isNotEmpty
            ? step.subtitle
            : (step.text.isNotEmpty ? step.text.split('\n').first : '');
        tools.add(HarnessToolActivity(
          stepIndex: step.index,
          kind: step.kind,
          title: title,
          subtitle: subtitle,
          isRunning: step.isRunning,
          waitingForInteraction: step.waitingForInteraction,
        ));
      }
      return tools.length <= 8 ? tools : tools.sublist(tools.length - 8);
    }

    ChatStep? findWaitingStep() {
      final sorted = steps.entries.toList()
        ..sort((a, b) => b.key.compareTo(a.key));
      for (final entry in sorted) {
        if (entry.value.waitingForInteraction) return entry.value;
      }
      return null;
    }

    bool observedRunningOrResponse = false;

    void handleStepsUpdate(Map<String, dynamic> stepsUpdate) {
      final indices = stepsUpdate['indices'] as List<dynamic>? ?? const [];
      final rawSteps = stepsUpdate['steps'] as List<dynamic>? ?? const [];
      final count = indices.length < rawSteps.length
          ? indices.length
          : rawSteps.length;
      for (var i = 0; i < count; i++) {
        final idx = (indices[i] as num?)?.toInt();
        final raw = rawSteps[i];
        if (idx != null && raw is Map<String, dynamic>) {
          final parsed = ChatStep.fromJson(idx, raw);
          steps[idx] = parsed;
          if (parsed.kind == ChatStepKind.plannerResponse) {
            observedRunningOrResponse = true;
          }
        }
      }
      onProgress(
        latestOutput(),
        latestThinking(),
        steps.length,
        collectRecentTools(),
        findWaitingStep(),
      );
    }

    void finishFromStatus(String status) {
      if (completer.isCompleted || isCancelled()) return;
      final upper = status.toUpperCase();
      if (upper.contains('CANCEL')) {
        completer.completeError(const _HarnessTurnCancelled());
      } else if (upper.contains('TIMEOUT') || upper.contains('TIMED_OUT')) {
        completer.completeError(TimeoutException('Cascade $cascadeId timed out'));
      } else if (upper.contains('ERROR') || upper.contains('FAIL')) {
        completer.completeError(StateError('Cascade $cascadeId ended with $status'));
      } else if ((upper.contains('IDLE') || upper.contains('DONE') || upper.contains('COMPLETED')) &&
          (observedRunningOrResponse || latestOutput().isNotEmpty) &&
          findWaitingStep() == null) {
        completer.complete(latestOutput());
      }
    }

    _controller.startPoolStream(
      streamId,
      profileId,
      kLanguageServerService,
      'StreamAgentStateUpdates',
      {
        'conversationId': cascadeId,
        'subscriberId': 'repultion-$streamId',
      },
      (payload) {
        if (completer.isCompleted || isCancelled()) return;
        final update = payload['update'] as Map<String, dynamic>? ?? payload;
        final mainTraj =
            update['mainTrajectoryUpdate'] as Map<String, dynamic>?;
        final status =
            (mainTraj?['status'] ?? update['status'] ?? '').toString();
        final upperStatus = status.toUpperCase();
        if (upperStatus.contains('RUNNING')) {
          observedRunningOrResponse = true;
        }
        final stepsUpdate =
            mainTraj?['stepsUpdate'] as Map<String, dynamic>?;
        if (stepsUpdate != null) {
          handleStepsUpdate(stepsUpdate);
        }
        final waitingStep = findWaitingStep();
        if (upperStatus.contains('WAITING') || waitingStep != null) {
          onWaitingChanged(true, waitingStep);
        } else if (upperStatus.contains('RUNNING')) {
          onWaitingChanged(false, null);
        }
        finishFromStatus(status);
      },
      onClose: (err) {
        if (!completer.isCompleted && !isCancelled() && err != null && err.isNotEmpty) {
          completer.completeError(StateError(err));
        }
      },
    );

    final plannerModeEnum = _controller.plannerMode == 'fast'
        ? 'CONVERSATIONAL_PLANNER_MODE_NO_PLANNING'
        : 'CONVERSATIONAL_PLANNER_MODE_DEFAULT';
    final effectivePreset = _runWorkspaceMode == HarnessWorkspaceMode.readOnly
        ? 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW'
        : _controller.effectivePermissionPreset;

    final sendBody = <String, dynamic>{
      'cascadeId': cascadeId,
      'items': [
        {'text': prompt},
      ],
      'cascadeConfig': {
        'plannerConfig': {
          if (modelId != null && modelId.isNotEmpty)
            'requestedModel': {'model': modelId},
          'conversational': {
            'plannerMode': plannerModeEnum,
            'agenticMode': true,
          },
          'toolConfig': {
            'permissionConfig': {
              'effectivePermissionPreset': effectivePreset,
            },
          },
        },
      },
    };

    try {
      await _controller.poolRpc(
        profileId,
        'SendUserCascadeMessage',
        sendBody,
      );
      if (isCancelled()) return '';

      var polling = false;
      final pollTimer = Timer.periodic(const Duration(seconds: 3), (_) async {
        if (polling || completer.isCompleted || isCancelled()) return;
        polling = true;
        try {
          final resp = await _controller.poolRpc(
            profileId,
            'GetCascadeTrajectorySteps',
            {'cascadeId': cascadeId},
            kLanguageServerService,
            const Duration(seconds: 12),
          );
          if (completer.isCompleted || isCancelled()) return;
          final raw = resp['steps'] as List<dynamic>? ?? const [];
          for (var i = 0; i < raw.length; i++) {
            final item = raw[i];
            if (item is Map<String, dynamic>) {
              steps[i] = ChatStep.fromJson(i, item);
            }
          }
          final out = latestOutput();
          final waitingStep = findWaitingStep();
          onProgress(
            out,
            latestThinking(),
            steps.length,
            collectRecentTools(),
            waitingStep,
          );
          final trajectory = resp['trajectory'];
          var status = resp['status'] ?? (trajectory is Map ? trajectory['status'] : null);
          if (status == null) {
            final summaries = await _controller.poolRpc(
              profileId, 'GetAllCascadeTrajectories', {'excludeSubtrajectories': true},
              kLanguageServerService, const Duration(seconds: 12),
            );
            final byId = summaries['trajectorySummaries'];
            final summary = byId is Map ? byId[cascadeId] : null;
            if (summary is Map) status = summary['status'];
          }
          finishFromStatus(status?.toString() ?? '');
        } catch (e) {
          reportCaughtError('HARNESS_POLL', e, null, 'DEBUG');
        } finally {
          polling = false;
        }
      });

      try {
        return await completer.future.timeout(const Duration(minutes: 10));
      } finally {
        pollTimer.cancel();
      }
    } on TimeoutException {
      if (!isCancelled()) await _cancelCascade(profileId, cascadeId);
      rethrow;
    } finally {
      final stillActive = _activeStreams.remove(streamId);
      _activeTurnCompleters.remove(streamId);
      if (stillActive) _controller.stopPoolStream(streamId);
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelRequested = true;
    _idleSleepTimer?.cancel();
    for (final streamId in _activeStreams.toList()) {
      _controller.stopPoolStream(streamId);
    }
    _activeStreams.clear();
    for (final c in _activeTurnCompleters.values) {
      if (!c.isCompleted) c.complete('');
    }
    _activeTurnCompleters.clear();
    super.dispose();
  }
}
