import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../agy_ffi.dart';
import '../chat/interaction_decision.dart';
import '../diag_reporter.dart';
import '../models.dart';
import '../session.dart' show jsonEquals;
import 'history.dart';
import 'host.dart';
import 'models.dart';
import 'nodes.dart';
import 'planning.dart';
import 'run_worktrees.dart';
import 'swarm_board.dart';
import 'turns.dart';
import 'worktrees.dart';

bool _toolActivityEquals(HarnessToolActivity a, HarnessToolActivity b) =>
    a.stepIndex == b.stepIndex &&
    a.kind == b.kind &&
    a.title == b.title &&
    a.subtitle == b.subtitle &&
    a.isRunning == b.isRunning &&
    a.waitingForInteraction == b.waitingForInteraction;

bool _toolsEquals(List<HarnessToolActivity> a, List<HarnessToolActivity> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!_toolActivityEquals(a[i], b[i])) return false;
  }
  return true;
}

bool _chatStepEquals(ChatStep? a, ChatStep? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.index == b.index &&
      a.kind == b.kind &&
      a.rawType == b.rawType &&
      a.status == b.status &&
      a.text == b.text &&
      a.title == b.title &&
      a.subtitle == b.subtitle &&
      a.waitingForInteraction == b.waitingForInteraction &&
      jsonEquals(a.requestedInteraction, b.requestedInteraction) &&
      jsonEquals(a.raw, b.raw);
}

bool _sliceEquals(HarnessSlice a, HarnessSlice b) =>
    identical(a, b) ||
    (a.profileId == b.profileId &&
        a.accountLabel == b.accountLabel &&
        a.rosterName == b.rosterName &&
        a.email == b.email &&
        a.planTier == b.planTier &&
        a.title == b.title &&
        a.prompt == b.prompt &&
        a.modelOverride == b.modelOverride &&
        a.status == b.status &&
        a.cascadeId == b.cascadeId &&
        a.trajectoryId == b.trajectoryId &&
        a.outputText == b.outputText &&
        a.thinkingText == b.thinkingText &&
        a.stepCount == b.stepCount &&
        _toolsEquals(a.recentTools, b.recentTools) &&
        _chatStepEquals(a.pendingInteractionStep, b.pendingInteractionStep) &&
        a.worktreePath == b.worktreePath &&
        a.worktreeBranch == b.worktreeBranch &&
        a.worktreeDiffStat == b.worktreeDiffStat &&
        a.worktreeMerged == b.worktreeMerged &&
        a.reassignedFrom == b.reassignedFrom &&
        a.executedByProfileId == b.executedByProfileId &&
        a.error == b.error &&
        a.interactionError == b.interactionError &&
        a.startedAt == b.startedAt &&
        a.finishedAt == b.finishedAt);

/// Returns true when a waiting step represents a code edit or command whose
/// Allow button must be disabled/hidden in Read-Only mode.
bool isReadOnlyBlockedInteraction(ChatStep step) {
  if (step.kind == ChatStepKind.codeAction ||
      step.kind == ChatStepKind.runCommand) {
    return true;
  }
  final interaction = step.requestedInteraction;
  return interaction != null &&
      (interaction.containsKey('codeAction') ||
          interaction.containsKey('runCommand'));
}

/// Orchestrates multiple signed-in Repultion account profiles as one unified
/// parallel compute block (one isolated `language_server` worker per profile).
class AccountHarnessOrchestrator extends ChangeNotifier {
  AccountHarnessOrchestrator(
    this._controller, {
    this.historyFileOverride,
    GitCommandRunner? gitRunner,
    this.turnInactivityTimeout = const Duration(minutes: 10),
    this.cleanupRetryDelays = const [
      Duration(milliseconds: 200),
      Duration(milliseconds: 500),
      Duration(milliseconds: 1000),
    ],
    this._isSwitchingProfile,
    this.onRunFinished,
  }) : _gitRunner = gitRunner ?? defaultGitRunner {
    _history.load();
    _worktrees.loadRegistry();
    if (_worktrees.hasRegistryFile) {
      unawaited(
        _worktrees.reconcile(
          workspaceUri: _controller.settings.activeWorkspaceUri,
        ),
      );
    }
  }

  static const int maxHistoryEntries = ClusterHistory.maxHistoryEntries;
  static const Duration progressNotifyInterval = Duration(milliseconds: 150);

  final ClusterHost _controller;
  final File? historyFileOverride;
  final GitCommandRunner _gitRunner;
  final bool Function()? _isSwitchingProfile;
  final void Function({
    required String prompt,
    required HarnessRunOutcome outcome,
    required List<HarnessSlice> slices,
    required List<ClusterSwarmMessage> boardMessages,
    required String synthesizedOutput,
    String? workspaceUri,
  })? onRunFinished;
  final Duration turnInactivityTimeout;
  final List<Duration> cleanupRetryDelays;
  String? _runDefaultModelId;
  ModelOption? _runDefaultModelOption;

  ({String? id, ModelOption? option}) _resolvePoolCompatibleModel(
    String? preferredId, {
    ModelOption? preferredOption,
  }) {
    final serverModels = _controller.models
        .where((m) => !m.isCustom)
        .toList();

    ModelOption? matchServer(String id) {
      final trimmed = id.trim();
      if (trimmed.isEmpty || trimmed.startsWith('custom:')) return null;
      for (final m in serverModels) {
        if (m.id == trimmed ||
            m.modelEnum?.toString() == trimmed ||
            m.alias?.toString() == trimmed) {
          return m;
        }
      }
      return null;
    }

    if (preferredOption != null) {
      if (!preferredOption.isCustom &&
          !preferredOption.id.startsWith('custom:')) {
        return (id: preferredOption.id, option: preferredOption);
      }
      final baseEnum = preferredOption.validPlanModelEnum?.toString().trim();
      if (baseEnum != null && baseEnum.isNotEmpty) {
        final matched = matchServer(baseEnum);
        return (id: matched?.id ?? baseEnum, option: matched);
      }
      final baseAlias = preferredOption.alias?.toString().trim();
      if (baseAlias != null && baseAlias.isNotEmpty) {
        final matched = matchServer(baseAlias);
        return (id: matched?.id ?? baseAlias, option: matched);
      }
    }

    final trimmedId = preferredId?.trim() ?? '';
    if (trimmedId.isNotEmpty && !trimmedId.startsWith('custom:')) {
      final matched = matchServer(trimmedId);
      return (id: matched?.id ?? trimmedId, option: matched);
    }

    for (final m in serverModels) {
      if (m.isRecommended && !m.disabled) return (id: m.id, option: m);
    }
    for (final m in serverModels) {
      if (!m.disabled) return (id: m.id, option: m);
    }
    if (serverModels.isNotEmpty) {
      return (id: serverModels.first.id, option: serverModels.first);
    }
    return (id: null, option: null);
  }

  /// Resolves the effective pool-compatible model for a run node, explicitly
  /// distinguishing an absent per-node override (uses the snapped run default)
  /// from an explicit override. Shared by both preflight and execution so quota
  /// checks always evaluate the exact model that will run.
  ({String? id, ModelOption? option}) _resolveEffectiveRunModel(
    String? nodeOverride,
  ) {
    final trimmedOverride = nodeOverride?.trim() ?? '';
    if (trimmedOverride.isNotEmpty) {
      return _resolvePoolCompatibleModel(trimmedOverride);
    }
    if (_runDefaultModelId != null || _runDefaultModelOption != null) {
      return (id: _runDefaultModelId, option: _runDefaultModelOption);
    }
    return _resolvePoolCompatibleModel(
      _controller.selectedModelOption?.id ?? _controller.settings.selectedModel,
      preferredOption: _controller.selectedModelOption,
    );
  }

  Timer? _progressNotifyTimer;
  bool _hasPendingProgressNotify = false;

  final Set<String> _selectedProfileIds = <String>{};
  bool _selectionInitialized = false;
  final Map<String, String> _customPrompts = <String, String>{};
  final Map<String, String?> _nodeModelOverrides = <String, String?>{};

  HarnessMode _mode = HarnessMode.swarm;
  HarnessMode _runMode = HarnessMode.swarm;
  HarnessWorkspaceMode _workspaceMode = HarnessWorkspaceMode.readOnly;
  bool _reviewPlanBeforeRun = false;
  bool _includeWorkspaceContext = true;
  bool _attachWorkspaceToWorkers = true;
  bool _autoFailover = true;
  int maxSwarmRounds = 3;

  HarnessPhase _phase = HarnessPhase.idle;
  HarnessRunOutcome? _outcome;
  HarnessWorkspaceMode _runWorkspaceMode = HarnessWorkspaceMode.readOnly;
  String? _runWorkspaceUri;
  bool _runIncludeWorkspaceContext = true;
  bool _runAttachWorkspaceToWorkers = true;
  bool _runAutoFailover = true;
  String _currentPrompt = '';
  List<HarnessSlice> _slices = const [];
  List<ClusterSwarmMessage> _boardMessages = const [];
  int _boardMsgSeq = 0;
  int _boardFollowupSeq = 0;
  List<String> _preflightNotes = const [];
  String _synthesizedOutput = '';
  String? _runError;
  String? _dirtyWorktreeWarning;
  bool _checkingDirtyWorktree = false;
  DateTime? _runStartedAt;
  DateTime? _runFinishedAt;
  int _runSeq = 0;
  String? _currentHistoryId;
  int _historyIdSeq = 0;
  bool _isViewingHistory = false;
  bool _cancelRequested = false;
  bool _disposed = false;
  Future<void>? _activeIntegrationFuture;
  final Map<String, int> _inFlightNodeInteractions = <String, int>{};
  int _nodeInteractionTokenSeq = 0;
  bool isNodeInteractionPending(String profileId) =>
      _inFlightNodeInteractions.containsKey(profileId);

  ({String profileId, String cascadeId})? _coordinator;
  String? _decompositionError;
  late final _turns = ClusterTurns(
    _controller,
    inactivityTimeout: turnInactivityTimeout,
  );
  late final _nodes = ClusterNodes(
    _controller,
    isRunning: () => isRunning,
    isAwaitingPlanApproval: () => _phase == HarnessPhase.awaitingPlanApproval,
    notify: notifyListeners,
    readSelectedAccounts: () => selectedAccounts,
  );
  late final _worktrees = RunWorktrees(
    _gitRunner,
    updateSlice: _updateSliceByProfile,
    isDisposed: () => _disposed,
    notify: notifyListeners,
    refreshActiveDiffs: _controller.refreshActiveDiffs,
    logFilePath: () => _controller.logFilePath,
    releaseWorker: _releaseWorkerForCleanup,
    cleanupRetryDelays: cleanupRetryDelays,
    onRunIdRestored: (restoredId) {
      if (restoredId > _runSeq) _runSeq = restoredId;
    },
  );
  late final _history = ClusterHistory(
    historyFileOverride,
    () => _controller.logFilePath,
  );

  bool _releaseWorkerForCleanup(String profileId) {
    if (_disposed || _phase == HarnessPhase.awaitingPlanApproval) {
      return false;
    }
    final hasActiveSlice = _slices.any(
      (s) =>
          (s.profileId == profileId || s.effectiveProfileId == profileId) &&
          (s.status == HarnessNodeRunStatus.booting ||
              s.status == HarnessNodeRunStatus.queued ||
              s.status == HarnessNodeRunStatus.running ||
              s.status == HarnessNodeRunStatus.waiting),
    );
    if (hasActiveSlice) return false;
    if (profileId == _controller.activeAccount.id) {
      return true;
    }
    final status = _controller.poolWorkerStatusFor(profileId);
    if (status.isRunning || status.isStarting) {
      _nodes.powerOffNode(profileId);
    }
    return true;
  }

  HarnessMode get mode => _mode;
  HarnessMode get runMode => _runMode;
  HarnessWorkspaceMode get workspaceMode => _workspaceMode;
  HarnessWorkspaceMode get runWorkspaceMode => _runWorkspaceMode;
  bool get reviewPlanBeforeRun => _reviewPlanBeforeRun;
  bool get includeWorkspaceContext => _includeWorkspaceContext;
  bool get attachWorkspaceToWorkers => _attachWorkspaceToWorkers;
  bool get autoFailover => _autoFailover;
  int get autoSleepMinutes => _nodes.autoSleepMinutes;
  HarnessPhase get phase => _phase;
  HarnessRunOutcome? get outcome => _outcome;
  String get currentPrompt => _currentPrompt;
  List<HarnessSlice> get slices => List.unmodifiable(_slices);
  List<ClusterSwarmMessage> get boardMessages =>
      List.unmodifiable(_boardMessages);
  bool _isSwarmRosterEligible(HarnessSlice s) =>
      s.rosterName.isNotEmpty &&
      s.status != HarnessNodeRunStatus.skipped &&
      !(s.status == HarnessNodeRunStatus.failed &&
          s.executedByProfileId == null);

  List<String> get activeRosterNames => [
    for (final s in _slices)
      if (_isSwarmRosterEligible(s)) s.rosterName,
  ];
  bool get canPostBoardMessage =>
      !_disposed &&
      !isRunning &&
      !_isViewingHistory &&
      _phase != HarnessPhase.awaitingPlanApproval &&
      _runMode == HarnessMode.swarm &&
      _slices.any(
        (s) =>
            _isSwarmRosterEligible(s) &&
            s.cascadeId != null &&
            s.cascadeId!.isNotEmpty,
      );
  int get runnableSliceCount => _slices
      .where(
        (s) =>
            s.status == HarnessNodeRunStatus.queued &&
            s.prompt.trim().isNotEmpty,
      )
      .length;
  List<String> get preflightNotes => List.unmodifiable(_preflightNotes);
  String get synthesizedOutput => _synthesizedOutput;
  String? get runError => _runError;
  String? get dirtyWorktreeWarning => _dirtyWorktreeWarning;
  DateTime? get runStartedAt => _runStartedAt;
  DateTime? get runFinishedAt => _runFinishedAt;
  List<HarnessRunRecord> get runHistory => List.unmodifiable(_history.records);
  bool get isViewingHistory => _isViewingHistory;
  List<TrackedWorktree> get knownWorktrees => _worktrees.knownWorktrees;
  List<TrackedWorktree> get unmergedWorktrees => _worktrees.unmergedWorktrees;
  bool get currentRunHasUnmergedWorktrees =>
      _worktrees.hasUnmergedForRun(_worktrees.currentRunId);
  int? get currentWorktreeRunId => _worktrees.currentRunId;
  HarnessWorktree? worktreeFor(String profileId, {int? runId}) =>
      _worktrees.worktreeFor(profileId, runId: runId);

  bool get isRunning =>
      _phase == HarnessPhase.booting ||
      _phase == HarnessPhase.preflight ||
      _phase == HarnessPhase.decomposing ||
      _phase == HarnessPhase.running ||
      _phase == HarnessPhase.failover ||
      _phase == HarnessPhase.synthesizing;

  /// Returns true when [profileId] is actively executing in the current
  /// cluster/swarm run (excluding skipped/unused/completed slices so idle
  /// accounts on shared subscriptions are never credited with local burn).
  bool isProfileRunning(String profileId) {
    if (!isRunning || profileId.isEmpty) return false;
    if (_coordinator?.profileId == profileId) return true;
    for (final s in _slices) {
      if (s.effectiveProfileId != profileId) continue;
      if (s.status == HarnessNodeRunStatus.booting ||
          s.status == HarnessNodeRunStatus.queued ||
          s.status == HarnessNodeRunStatus.running ||
          s.status == HarnessNodeRunStatus.waiting) {
        return true;
      }
    }
    return false;
  }

  @visibleForTesting
  void debugSetActiveRunForTest({
    required HarnessPhase phase,
    required List<HarnessSlice> slices,
    ({String profileId, String cascadeId})? coordinator,
  }) {
    _phase = phase;
    _slices = slices;
    _coordinator = coordinator;
  }

  bool get hasActiveWorktrees => _worktrees.hasActiveWorktrees;

  void clearDirtyWorktreeWarning() {
    if (_dirtyWorktreeWarning == null) return;
    _dirtyWorktreeWarning = null;
    notifyListeners();
  }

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
    _dirtyWorktreeWarning = null;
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

  void setAttachWorkspaceToWorkers(bool value) {
    if (_attachWorkspaceToWorkers == value) return;
    _attachWorkspaceToWorkers = value;
    notifyListeners();
  }

  void setAutoFailover(bool value) {
    if (_autoFailover == value) return;
    _autoFailover = value;
    notifyListeners();
  }

  void setAutoSleepMinutes(int minutes) => _nodes.setAutoSleepMinutes(minutes);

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
    if (_disposed || _phase != HarnessPhase.awaitingPlanApproval) return;
    if (index < 0 || index >= _slices.length) return;
    if (_slices[index].status != HarnessNodeRunStatus.queued) return;
    final next = List<HarnessSlice>.of(_slices);
    next[index] = next[index].copyWith(title: title, prompt: prompt);
    _slices = next;
    notifyListeners();
  }

  Future<void> powerOnSelectedNodes() => _nodes.powerOnSelectedNodes();
  Future<void> powerOnNode(String profileId) => _nodes.powerOnNode(profileId);
  void powerOffNode(String profileId) => _nodes.powerOffNode(profileId);
  void powerOffAllPoolNodes() => _nodes.powerOffAllPoolNodes();

  /// Builds a concise repository/workspace summary injected into the
  /// Auto-Split decomposition prompt so the lead assigns real, disjoint modules.
  String buildWorkspaceContextSummary({bool? includeContext}) {
    if (!(includeContext ?? _includeWorkspaceContext)) return '';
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

  Future<({bool ok, String message})> mergeWorktreeSlice(
    String profileId, {
    int? runId,
  }) => _worktrees.mergeWorktreeSlice(
    profileId,
    runId == null || runId == _worktrees.currentRunId
        ? _slices.where((s) => s.profileId == profileId).firstOrNull
        : null,
    runId: runId,
    isRunning: isRunning,
  );

  Future<WorktreeCleanupResult> cleanupWorktrees({bool force = false}) =>
      _worktrees.cleanupWorktrees(
        force: force,
        protectActiveRun:
            isRunning || _phase == HarnessPhase.awaitingPlanApproval,
      );

  Future<WorktreeCleanupResult> discardWorktree(
    String profileId, {
    int? runId,
    bool force = true,
  }) => _worktrees.discardWorktree(
    runId ?? _worktrees.currentRunId ?? -1,
    profileId,
    force: force,
    protectActiveRun:
        isRunning || _phase == HarnessPhase.awaitingPlanApproval,
  );

  Future<void> reconcileWorktrees() => _worktrees.reconcile(
    workspaceUri: _controller.settings.activeWorkspaceUri,
  );

  AccountProfile _leadAccount(List<AccountProfile> targets) {
    final activeId = _controller.activeAccount.id;
    return targets.firstWhere(
      (a) => a.id == activeId,
      orElse: () => targets.first,
    );
  }

  Future<void> startRun(
    String prompt, {
    bool allowDirtyWorktree = false,
  }) async {
    if (_disposed) return;
    if (_isSwitchingProfile?.call() == true) {
      _runError = 'Cannot start a cluster run while switching accounts.';
      notifyListeners();
      return;
    }
    if (_checkingDirtyWorktree) {
      _runError = 'Already checking repository status before starting a run.';
      notifyListeners();
      return;
    }
    if (_worktrees.merging) {
      _runError =
          'Cannot start a cluster run while a worktree merge is in progress.';
      notifyListeners();
      return;
    }
    if (isRunning) {
      _runError = 'A cluster run is already in progress.';
      notifyListeners();
      return;
    }
    if (_phase == HarnessPhase.awaitingPlanApproval) {
      _runError =
          'Review or cancel the pending plan before starting a new cluster run.';
      notifyListeners();
      return;
    }
    _nodes.cancelAutoSleep();
    final trimmedPrompt = prompt.trim();
    final targets = selectedAccounts;
    final isCustomMode = _mode == HarnessMode.customSlices;
    final customPrompts = isCustomMode
        ? {
            for (final acc in targets)
              acc.id: _customPrompts[acc.id]?.trim() ?? '',
          }
        : const <String, String>{};
    final activeTargets = isCustomMode
        ? targets.where((acc) => customPrompts[acc.id]!.isNotEmpty).toList()
        : targets;

    if (targets.isEmpty) {
      _runError = 'Select at least one account node for the cluster.';
      notifyListeners();
      return;
    }
    if (!isCustomMode && trimmedPrompt.isEmpty) {
      _runError = 'Enter a request for the cluster.';
      notifyListeners();
      return;
    }
    if (isCustomMode && activeTargets.isEmpty) {
      _runError = 'Enter at least one custom task for a selected node.';
      notifyListeners();
      return;
    }
    final effectiveRunPrompt = isCustomMode
        ? (activeTargets.length == 1
              ? customPrompts[activeTargets.single.id]!
              : [
                  for (final acc in activeTargets)
                    '${acc.displayTitle}: ${customPrompts[acc.id]!}',
                ].join('\n'))
        : trimmedPrompt;
    final isSwarm = _mode == HarnessMode.swarm;
    final activeWorkspaceForCheck = _controller.settings.activeWorkspaceUri;
    final needsDirtyPreflight =
        !allowDirtyWorktree &&
        ((isSwarm &&
                activeWorkspaceForCheck != null &&
                activeWorkspaceForCheck.isNotEmpty) ||
            (!isSwarm && _workspaceMode == HarnessWorkspaceMode.gitWorktree));
    if (needsDirtyPreflight) {
      final seqBefore = _runSeq;
      final workspaceUriBefore = activeWorkspaceForCheck;
      _checkingDirtyWorktree = true;
      String? warning;
      try {
        warning = await _worktrees.dirtyMainRepoWarning(workspaceUriBefore);
      } finally {
        _checkingDirtyWorktree = false;
      }
      if (_disposed ||
          seqBefore != _runSeq ||
          (!isSwarm && _workspaceMode != HarnessWorkspaceMode.gitWorktree) ||
          (isSwarm && _mode != HarnessMode.swarm) ||
          _controller.settings.activeWorkspaceUri != workspaceUriBefore) {
        return;
      }
      if (_isSwitchingProfile?.call() == true) {
        _runError = 'Cannot start a cluster run while switching accounts.';
        notifyListeners();
        return;
      }
      if (warning != null) {
        _dirtyWorktreeWarning = warning;
        notifyListeners();
        return;
      }
    }
    _dirtyWorktreeWarning = null;

    final runId = ++_runSeq;
    _worktrees.currentRunId = runId;
    _isViewingHistory = false;
    _currentHistoryId =
        'run_${DateTime.now().millisecondsSinceEpoch}_${++_historyIdSeq}';
    _runMode = _mode;
    _runWorkspaceMode = isSwarm
        ? HarnessWorkspaceMode.gitWorktree
        : _workspaceMode;
    _runWorkspaceUri = _controller.settings.activeWorkspaceUri;
    _runIncludeWorkspaceContext = _includeWorkspaceContext;
    _runAttachWorkspaceToWorkers = _attachWorkspaceToWorkers;
    _runAutoFailover = _autoFailover;
    final snappedDefault = _resolvePoolCompatibleModel(
      _controller.selectedModelOption?.id ?? _controller.settings.selectedModel,
      preferredOption: _controller.selectedModelOption,
    );
    _runDefaultModelId = snappedDefault.id;
    _runDefaultModelOption = snappedDefault.option;
    final snappedNodeOverrides = Map<String, String>.from(_nodeModelOverrides);
    _cancelRequested = false;
    _currentPrompt = effectiveRunPrompt;
    _boardMessages = const [];
    _synthesizedOutput = '';
    _preflightNotes = const [];
    _runError = null;
    _runStartedAt = DateTime.now();
    _runFinishedAt = null;
    _coordinator = null;
    _outcome = null;
    _decompositionError = null;

    bool stale() => _disposed || _cancelRequested || runId != _runSeq;

    _phase = HarnessPhase.booting;
    _slices = [
      for (var i = 0; i < targets.length; i++)
        () {
          final acc = targets[i];
          final customPrompt = customPrompts[acc.id] ?? '';
          final skippedCustom = isCustomMode && customPrompt.isEmpty;
          return HarnessSlice(
            profileId: acc.id,
            accountLabel: acc.displayTitle,
            rosterName: isSwarm ? 'node-${i + 1}' : '',
            email: acc.email,
            planTier: acc.planName,
            title: skippedCustom
                ? 'No task assigned'
                : _mode == HarnessMode.broadcast
                ? 'Parallel Run'
                : 'Preparing…',
            prompt: isCustomMode ? customPrompt : trimmedPrompt,
            modelOverride: _nodeModelOverrides[acc.id],
            status: skippedCustom
                ? HarnessNodeRunStatus.skipped
                : HarnessNodeRunStatus.booting,
            error: skippedCustom ? 'Skipped: no custom task assigned' : null,
          );
        }(),
    ];
    if (isSwarm) {
      _appendBoardMessage(
        author: 'user',
        authorLabel: 'You',
        body: trimmedPrompt,
        mentions: const ['all'],
        notify: false,
      );
    }
    notifyListeners();

    final bootResults = await Future.wait([
      for (final acc in activeTargets)
        _nodes.ensureNodeRunning(acc.id, isCancelled: stale),
    ]);
    if (stale()) return;

    final bootedAccounts = <AccountProfile>[];
    final notes = <String>[];
    for (var i = 0; i < activeTargets.length; i++) {
      if (stale()) return;
      final acc = activeTargets[i];
      if (bootResults[i]) {
        bootedAccounts.add(acc);
      } else {
        final err =
            _controller.poolWorkerStatusFor(acc.id).lastError ??
            'Worker failed to start';
        notes.add('${acc.displayTitle}: $err');
        _updateSliceByProfile(
          acc.id,
          (s) => s.copyWith(
            title: s.title == 'Preparing…' ? 'Failed to start' : s.title,
            status: HarnessNodeRunStatus.failed,
            error: err,
            finishedAt: DateTime.now(),
          ),
        );
      }
    }
    if (bootedAccounts.isEmpty) {
      _preflightNotes = notes;
      _finishRun(
        HarnessRunOutcome.failed,
        'None of the selected account workers could start.',
      );
      await _history.flush();
      return;
    }

    // Exclude unavailable accounts before assigning work.
    _phase = HarnessPhase.preflight;
    notifyListeners();

    final preflightErrors = await Future.wait([
      for (final acc in bootedAccounts)
        () {
          final target = _resolveEffectiveRunModel(snappedNodeOverrides[acc.id]);
          return _nodes.preflightCheckNode(
            acc.id,
            modelId: target.id,
            modelOption: target.option,
            isCancelled: stale,
          );
        }(),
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
            title: s.title == 'Preparing…' ? 'Skipped in pre-flight' : s.title,
            status: HarnessNodeRunStatus.failed,
            error: err,
            finishedAt: DateTime.now(),
          ),
        );
      }
    }
    _preflightNotes = notes;

    if (readyAccounts.isEmpty) {
      _finishRun(
        HarnessRunOutcome.failed,
        'No selected account passed pre-flight auth/quota checks.',
      );
      await _history.flush();
      return;
    }

    final wsContext = buildWorkspaceContextSummary(
      includeContext: _runIncludeWorkspaceContext,
    );
    if ((_runMode == HarnessMode.swarm || _runMode == HarnessMode.autoSplit) &&
        readyAccounts.length > 1) {
      _phase = HarnessPhase.decomposing;
      notifyListeners();
      final lead = _leadAccount(readyAccounts);
      final leadModel = _resolveEffectiveRunModel(
        snappedNodeOverrides[lead.id],
      );
      String decomposedRaw = '';
      try {
        decomposedRaw = await _turns.run(
          workspaceMode: _runWorkspaceMode,
          workspaceUri: _runWorkspaceUri,
          runId: runId,
          streamTag: 'decompose',
          profileId: lead.id,
          prompt: buildDecompositionPrompt(
            trimmedPrompt,
            readyAccounts,
            workspaceContext: wsContext,
            workspaceMode: _runWorkspaceMode,
          ),
          modelId: leadModel.id,
          modelOption: leadModel.option,
          workspaceUriOverride: null,
          includeWorkspace: false,
          isCoordinator: true,
          onCascadeStarted: (cid) =>
              _coordinator = (profileId: lead.id, cascadeId: cid),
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
          await _history.flush();
          return;
        }
        _decompositionError = 'Decomposition failed: $e';
      }
      if (stale()) return;
      _coordinator = null;

      final decomposed = parseDecomposedSlicesDetailed(
        decomposedRaw,
        readyAccounts.length,
        trimmedPrompt,
      );
      if (decomposed.warnings.isNotEmpty) {
        _preflightNotes = [..._preflightNotes, ...decomposed.warnings];
      }
      final needsSafetyReview =
          _runMode != HarnessMode.swarm &&
          (_decompositionError != null || decomposed.wasPadded) &&
          (_runWorkspaceMode == HarnessWorkspaceMode.gitWorktree ||
              _runWorkspaceMode == HarnessWorkspaceMode.sharedWorkspace);
      if (needsSafetyReview) {
        final reason =
            _decompositionError ??
            'Decomposition returned ${decomposed.parsedCount} of ${readyAccounts.length} unique slices; review the plan before editing files.';
        if (!_preflightNotes.contains(reason)) {
          _preflightNotes = [..._preflightNotes, reason];
        }
      }
      final parts = decomposed.slices;
      final assignmentLines = <String>[];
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
        if (_runMode == HarnessMode.swarm) {
          final slice = _slices.where((s) => s.profileId == acc.id).firstOrNull;
          final tag = slice?.rosterName ?? 'node-${i + 1}';
          assignmentLines.add('@$tag — ${part.title}');
        }
      }
      if (_runMode == HarnessMode.swarm && assignmentLines.isNotEmpty) {
        _appendBoardMessage(
          author: 'coordinator',
          authorLabel: 'Swarm',
          body: 'Assigned parallel tracks:\n${assignmentLines.join('\n')}',
          mentions: activeRosterNames,
          isSystem: true,
        );
      }
      if (_runMode != HarnessMode.swarm &&
          (_reviewPlanBeforeRun || needsSafetyReview)) {
        _phase = HarnessPhase.awaitingPlanApproval;
        notifyListeners();
        return;
      }
    } else {
      for (var i = 0; i < readyAccounts.length; i++) {
        if (stale()) return;
        final acc = readyAccounts[i];
        final custom = customPrompts[acc.id] ?? '';
        final slicePrompt = isCustomMode ? custom : trimmedPrompt;
        _updateSliceByProfile(
          acc.id,
          (s) => s.copyWith(
            title: _runMode == HarnessMode.broadcast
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

  void _markEmptyQueuedSlicesSkipped() {
    final now = DateTime.now();
    _slices = [
      for (final slice in _slices)
        if (slice.status == HarnessNodeRunStatus.queued &&
            slice.prompt.trim().isEmpty)
          slice.copyWith(
            status: HarnessNodeRunStatus.skipped,
            error: 'Skipped: empty slice prompt',
            finishedAt: now,
          )
        else
          slice,
    ];
  }

  Future<void> approvePlanAndExecute() async {
    if (_disposed || _phase != HarnessPhase.awaitingPlanApproval) return;
    if (_isSwitchingProfile?.call() == true) {
      _runError = 'Cannot start a cluster run while switching accounts.';
      notifyListeners();
      return;
    }
    final runId = _runSeq;
    bool stale() => _disposed || _cancelRequested || runId != _runSeq;
    _cancelRequested = false;
    _markEmptyQueuedSlicesSkipped();
    final runnable = _slices
        .where(
          (s) =>
              s.status == HarnessNodeRunStatus.queued &&
              s.prompt.trim().isNotEmpty,
        )
        .toList();
    if (runnable.isEmpty) {
      _finishRun(
        HarnessRunOutcome.failed,
        'No runnable slices remain in the plan.',
      );
      await _history.flush();
      return;
    }

    _phase = HarnessPhase.booting;
    notifyListeners();

    final bootResults = await Future.wait([
      for (final slice in runnable)
        _nodes.ensureNodeRunning(slice.profileId, isCancelled: stale),
    ]);
    if (stale()) return;
    if (_isSwitchingProfile?.call() == true) {
      _finishRun(
        HarnessRunOutcome.cancelled,
        'Cannot start a cluster run while switching accounts.',
      );
      await _history.flush();
      return;
    }

    var bootedCount = 0;
    final notes = List<String>.of(_preflightNotes);
    for (var i = 0; i < runnable.length; i++) {
      final slice = runnable[i];
      if (bootResults[i]) {
        bootedCount++;
      } else {
        final err =
            _controller.poolWorkerStatusFor(slice.profileId).lastError ??
            'Worker failed to start';
        notes.add('${slice.accountLabel}: $err');
        _updateSliceByProfile(
          slice.profileId,
          (s) => s.copyWith(
            status: HarnessNodeRunStatus.failed,
            error: err,
            finishedAt: DateTime.now(),
          ),
        );
      }
    }
    _preflightNotes = notes;
    if (bootedCount == 0) {
      _finishRun(
        HarnessRunOutcome.failed,
        'None of the selected account workers could start.',
      );
      await _history.flush();
      return;
    }

    await _executeCurrentSlices(runId);
  }

  Future<void> _executeCurrentSlices(int runId) async {
    bool stale() => _disposed || _cancelRequested || runId != _runSeq;
    if (stale()) return;
    _markEmptyQueuedSlicesSkipped();
    _phase = HarnessPhase.running;
    notifyListeners();

    final runnable = _slices
        .where(
          (s) =>
              s.status == HarnessNodeRunStatus.queued &&
              s.prompt.trim().isNotEmpty,
        )
        .toList();

    if (_runMode == HarnessMode.swarm) {
      if (_runWorkspaceUri != null && _runWorkspaceUri!.isNotEmpty) {
        await _worktrees.prepare(
          runId,
          runnable,
          stale,
          workspaceUri: _runWorkspaceUri,
          detached: false,
          failSliceOnError: true,
          reportFailure: (message) {
            reportCaughtError('HARNESS_SILENT_WORKTREE', message);
            _preflightNotes = [..._preflightNotes, message];
          },
        );
        if (stale()) return;
      }
    } else if (_runWorkspaceMode == HarnessWorkspaceMode.gitWorktree) {
      await _worktrees.prepare(
        runId,
        runnable,
        stale,
        workspaceUri: _runWorkspaceUri,
        reportFailure: (message) =>
            _preflightNotes = [..._preflightNotes, message],
      );
      if (stale()) return;
    } else if (_runWorkspaceMode == HarnessWorkspaceMode.readOnly &&
        _runAttachWorkspaceToWorkers &&
        _runWorkspaceUri != null &&
        _runWorkspaceUri!.isNotEmpty) {
      await _worktrees.prepare(
        runId,
        runnable,
        stale,
        workspaceUri: _runWorkspaceUri,
        detached: true,
        reportFailure: (message) =>
            reportCaughtError('HARNESS_READONLY_WORKTREE', message),
      );
      if (stale()) return;
    }

    final boardCountBeforeRound1 = _boardMessages.length;

    await Future.wait([
      for (final slice in _slices)
        if (slice.status == HarnessNodeRunStatus.queued &&
            slice.prompt.trim().isNotEmpty)
          _runNodeSlice(runId, slice.profileId, swarmRound: 1),
    ]);
    if (stale()) return;

    // Automatic failover: reassign transient 429/quota/timeout execution failures
    // (never pre-flight excluded nodes where executedByProfileId is null).
    if (_runAutoFailover) {
      final failedRetryable = _slices
          .where(
            (s) =>
                (s.status == HarnessNodeRunStatus.failed ||
                    s.status == HarnessNodeRunStatus.timedOut) &&
                s.executedByProfileId != null &&
                s.reassignedFrom == null &&
                s.error != null &&
                isFailoverEligibleError(s.error!, cascadeId: s.cascadeId),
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
            swarmRound: 1,
          );
        }
      }
    }
    if (stale()) return;

    if (_runMode == HarnessMode.swarm) {
      await _runSwarmFollowupRounds(
        runId,
        startAfterMsgCount: boardCountBeforeRound1,
        stale: stale,
      );
      if (stale()) return;
      await _autoIntegrateSwarmWorktrees(runId, stale: stale);
      if (stale()) return;
    }

    await synthesizeNow(runId: runId);
  }

  ClusterSwarmMessage _appendBoardMessage({
    required String author,
    required String authorLabel,
    required String body,
    List<String> mentions = const [],
    String? profileId,
    int round = 0,
    bool isSystem = false,
    bool notify = true,
  }) {
    final msg = ClusterSwarmMessage(
      id: 'swarm_msg_${++_boardMsgSeq}',
      author: author,
      authorLabel: authorLabel,
      body: body,
      timestamp: DateTime.now(),
      mentions: mentions,
      profileId: profileId,
      round: round,
      isSystem: isSystem,
    );
    _boardMessages = [..._boardMessages, msg];
    if (notify && !_disposed) notifyListeners();
    return msg;
  }

  Future<({List<HarnessSlice> runnable, Set<String> recreatedCascadeIds})>
  _prepareSwarmTargetsForFollowup(
    int runId,
    List<HarnessSlice> targetSlices, {
    required bool Function() stale,
  }) async {
    if (targetSlices.isEmpty || stale()) {
      return (runnable: const <HarnessSlice>[], recreatedCascadeIds: <String>{});
    }
    final bootResults = await Future.wait([
      for (final slice in targetSlices)
        _nodes.ensureNodeRunning(slice.effectiveProfileId, isCancelled: stale),
    ]);
    if (stale()) {
      return (runnable: const <HarnessSlice>[], recreatedCascadeIds: <String>{});
    }

    final bootedTargetIds = <String>{};
    for (var i = 0; i < targetSlices.length; i++) {
      final slice = targetSlices[i];
      if (bootResults[i]) {
        bootedTargetIds.add(slice.profileId);
      } else {
        _updateSliceByProfile(
          slice.profileId,
          (s) => s.copyWith(
            status: HarnessNodeRunStatus.failed,
            error: 'Worker account failed to start for board follow-up.',
            finishedAt: DateTime.now(),
          ),
        );
      }
    }

    // If a worker's isolated worktree was cleaned up after a previous clean
    // merge (or no longer exists on disk), recreate a fresh isolated worktree
    // and start a fresh cascade bound to that worktree instead of reusing a
    // session whose workspace directory was deleted.
    final needsFreshWorktree = <HarnessSlice>[];
    final recreatedCascadeProfileIds = <String>{};
    if (_runWorkspaceUri != null && _runWorkspaceUri!.isNotEmpty) {
      for (final slice in targetSlices) {
        if (!bootedTargetIds.contains(slice.profileId)) continue;
        final current = _slices
            .where((s) => s.profileId == slice.profileId)
            .firstOrNull;
        final wtPath = current?.worktreePath;
        final exists =
            wtPath != null &&
            wtPath.isNotEmpty &&
            await Directory(wtPath).exists();
        if (!exists && current != null) {
          if (wtPath != null) {
            _updateSliceByProfile(
              slice.profileId,
              (s) => s.copyWith(clearWorktreePath: true),
            );
          }
          needsFreshWorktree.add(current);
          recreatedCascadeProfileIds.add(slice.profileId);
        }
      }
      if (stale()) {
        return (
          runnable: const <HarnessSlice>[],
          recreatedCascadeIds: <String>{},
        );
      }
      if (needsFreshWorktree.isNotEmpty) {
        await _worktrees.prepare(
          runId,
          needsFreshWorktree,
          stale,
          workspaceUri: _runWorkspaceUri,
          detached: false,
          failSliceOnError: true,
          reportFailure: (message) {
            reportCaughtError('HARNESS_SILENT_WORKTREE', message);
            _preflightNotes = [..._preflightNotes, message];
          },
        );
        if (stale()) {
          return (
            runnable: const <HarnessSlice>[],
            recreatedCascadeIds: <String>{},
          );
        }
      }
    }

    final runnableTargetSlices = [
      for (final slice in targetSlices)
        if (bootedTargetIds.contains(slice.profileId))
          ?_slices
              .where(
                (s) =>
                    s.profileId == slice.profileId &&
                    s.status != HarnessNodeRunStatus.failed,
              )
              .firstOrNull,
    ];
    return (
      runnable: runnableTargetSlices,
      recreatedCascadeIds: recreatedCascadeProfileIds,
    );
  }

  Future<Set<String>> _runSwarmFollowupRounds(
    int runId, {
    required int startAfterMsgCount,
    required bool Function() stale,
    int initialRound = 1,
  }) async {
    final participatedProfileIds = <String>{};
    var cursor = startAfterMsgCount;
    var round = initialRound;
    final rosterOrder = activeRosterNames;
    if (rosterOrder.isEmpty) return participatedProfileIds;

    while (!stale() && round < maxSwarmRounds) {
      final newMessages = _boardMessages.skip(cursor).toList();
      cursor = _boardMessages.length;
      if (newMessages.isEmpty) break;

      final inboxByRoster = <String, List<ClusterSwarmMessage>>{};
      for (final msg in newMessages) {
        if (msg.isSystem || msg.mentions.isEmpty) continue;
        final targets = resolveSwarmMentionTargets(
          msg.mentions,
          rosterOrder: rosterOrder,
          excludeSelf: msg.author == 'user' ? null : msg.author,
        );
        for (final target in targets) {
          (inboxByRoster[target] ??= []).add(msg);
        }
      }
      if (inboxByRoster.isEmpty) break;

      round++;
      final isFinalRound = round >= maxSwarmRounds;
      _phase = HarnessPhase.running;
      notifyListeners();

      final roundSlices = <HarnessSlice>[];
      final inboxByProfile = <String, List<ClusterSwarmMessage>>{};
      for (final entry in inboxByRoster.entries) {
        final slice = _slices
            .where(
              (s) => s.rosterName == entry.key && _isSwarmRosterEligible(s),
            )
            .firstOrNull;
        if (slice == null) continue;
        roundSlices.add(slice);
        participatedProfileIds.add(slice.profileId);
        inboxByProfile[slice.profileId] = entry.value;
      }
      if (roundSlices.isEmpty) continue;

      final prepared = await _prepareSwarmTargetsForFollowup(
        runId,
        roundSlices,
        stale: stale,
      );
      if (stale()) break;

      await Future.wait([
        for (final slice in prepared.runnable)
          () async {
            final needsFresh = prepared.recreatedCascadeIds.contains(
              slice.profileId,
            );
            final incoming = needsFresh
                ? _boardMessages.sublist(
                    _boardMessages.length > 10
                        ? _boardMessages.length - 10
                        : 0,
                  )
                : (inboxByProfile[slice.profileId] ?? const []);
            final delivery = buildSwarmBoardDeliveryPrompt(
              rosterName: slice.rosterName,
              incomingMessages: incoming,
              finalRound: isFinalRound,
            );
            await _runNodeSlice(
              runId,
              slice.profileId,
              overridePrompt: delivery,
              reuseExistingCascade: !needsFresh,
              swarmRound: round,
            );
          }(),
      ]);
    }
    return participatedProfileIds;
  }

  Future<void> _autoIntegrateSwarmWorktrees(
    int runId, {
    required bool Function() stale,
  }) async {
    if (stale()) return;
    final integration = _worktrees.autoIntegrateRun(
      runId,
      _slices,
      isRunning: false,
      isCancelled: stale,
    );
    _activeIntegrationFuture = integration;
    late final ({
      List<String> mergedProfiles,
      List<String> cleanedEmptyProfiles,
      Map<String, String> pendingConflicts,
    }) result;
    try {
      result = await integration;
    } finally {
      if (identical(_activeIntegrationFuture, integration)) {
        _activeIntegrationFuture = null;
      }
    }

    String labelFor(String profileId) {
      final s = _slices.where((e) => e.profileId == profileId).firstOrNull;
      if (s != null && s.rosterName.isNotEmpty) return '@${s.rosterName}';
      return s?.accountLabel ?? profileId;
    }

    if (result.mergedProfiles.isNotEmpty) {
      final labels = result.mergedProfiles.map(labelFor).join(', ');
      _appendBoardMessage(
        author: 'coordinator',
        authorLabel: 'Swarm',
        body: 'Auto-merged changes into workspace from $labels.',
        isSystem: true,
      );
    }
    if (result.pendingConflicts.isNotEmpty) {
      for (final entry in result.pendingConflicts.entries) {
        final label = labelFor(entry.key);
        _appendBoardMessage(
          author: 'coordinator',
          authorLabel: 'Swarm',
          body: 'Changes from $label kept in a pending branch (${entry.value}).',
          isSystem: true,
        );
      }
    }
  }

  /// Posts a message from the user onto the live Swarm Board and wakes up
  /// every `@mentioned` node (or all active nodes when no `@mention` is given)
  /// inside their existing `cascadeId` sessions.
  Future<void> postBoardMessage(String rawText) async {
    final text = rawText.trim();
    if (text.isEmpty || !canPostBoardMessage) return;
    if (_isSwitchingProfile?.call() == true) {
      _runError = 'Cannot post to Swarm while switching accounts.';
      notifyListeners();
      return;
    }
    _nodes.cancelAutoSleep();
    final rosterOrder = activeRosterNames;
    final mentions = extractSwarmMentions(
      text,
      validRosterNames: rosterOrder,
    );
    final targets = resolveSwarmMentionTargets(
      mentions,
      rosterOrder: rosterOrder,
      defaultToAll: true,
    );
    if (targets.isEmpty) return;

    final runId = ++_runSeq;
    _worktrees.adoptRun(runId);
    _cancelRequested = false;
    _runError = null;
    _phase = HarnessPhase.running;
    final msgBefore = _boardMessages.length;
    final userMsg = _appendBoardMessage(
      author: 'user',
      authorLabel: 'You',
      body: text,
      mentions: mentions.isEmpty ? const ['all'] : mentions,
    );

    bool stale() => _disposed || _cancelRequested || runId != _runSeq;

    final targetSlices = [
      for (final name in targets)
        ?_slices.where((s) => s.rosterName == name).firstOrNull,
    ];
    final prepared = await _prepareSwarmTargetsForFollowup(
      runId,
      targetSlices,
      stale: stale,
    );
    if (stale()) return;

    await Future.wait([
      for (final slice in prepared.runnable)
        _runNodeSlice(
          runId,
          slice.profileId,
          overridePrompt: buildSwarmBoardDeliveryPrompt(
            rosterName: slice.rosterName,
            incomingMessages:
                prepared.recreatedCascadeIds.contains(slice.profileId)
                ? _boardMessages.sublist(
                    _boardMessages.length > 10
                        ? _boardMessages.length - 10
                        : 0,
                  )
                : [userMsg],
            finalRound: maxSwarmRounds <= 1,
          ),
          reuseExistingCascade: !prepared.recreatedCascadeIds.contains(
            slice.profileId,
          ),
          swarmRound: 1,
        ),
    ]);
    if (stale()) return;

    final followupParticipants = await _runSwarmFollowupRounds(
      runId,
      startAfterMsgCount: msgBefore + 1,
      stale: stale,
      initialRound: 1,
    );
    if (stale()) return;

    await _autoIntegrateSwarmWorktrees(runId, stale: stale);
    if (stale()) return;

    final allParticipantIds = {
      for (final s in targetSlices) s.profileId,
      ...followupParticipants,
    };
    final finalTargetSlices = _slices
        .where((s) => allParticipantIds.contains(s.profileId))
        .toList();
    final doneCount = finalTargetSlices
        .where((s) => s.status == HarnessNodeRunStatus.completed)
        .length;
    final failedCount = finalTargetSlices
        .where(
          (s) =>
              s.status == HarnessNodeRunStatus.failed ||
              s.status == HarnessNodeRunStatus.timedOut,
        )
        .length;
    final outcome = doneCount == 0
        ? HarnessRunOutcome.failed
        : (failedCount > 0
              ? HarnessRunOutcome.partial
              : HarnessRunOutcome.success);
    _finishRun(
      outcome,
      outcome == HarnessRunOutcome.failed
          ? 'All targeted Swarm workers failed during board follow-up.'
          : null,
    );
    await _history.flush();
  }

  Future<void> _runNodeSlice(
    int runId,
    String sliceProfileId, {
    String? overrideExecutorProfileId,
    String? reassignedFromLabel,
    bool clearReassignedFrom = false,
    String? overridePrompt,
    bool reuseExistingCascade = false,
    int swarmRound = 0,
  }) async {
    bool stale() => _disposed || _cancelRequested || runId != _runSeq;
    if (stale()) return;
    final slice = _slices
        .where((s) => s.profileId == sliceProfileId)
        .firstOrNull;
    if (slice == null) return;
    final wtPath = slice.worktreePath;
    final requiresIsolatedWorktree =
        (_runMode == HarnessMode.swarm &&
            _runWorkspaceUri != null &&
            _runWorkspaceUri!.isNotEmpty) ||
        (_runMode != HarnessMode.swarm &&
            _runWorkspaceMode == HarnessWorkspaceMode.gitWorktree);
    if (requiresIsolatedWorktree &&
        (wtPath == null || _worktrees.isCleaningRun(runId))) {
      _updateSliceByProfile(
        sliceProfileId,
        (s) => s.copyWith(
          status: HarnessNodeRunStatus.failed,
          error:
              s.error ??
              'No isolated worktree is available. Start a new cluster run.',
          finishedAt: DateTime.now(),
        ),
      );
      return;
    }
    final execProfileId =
        overrideExecutorProfileId ??
        (reuseExistingCascade ? slice.effectiveProfileId : slice.profileId);
    final existingCid =
        reuseExistingCascade &&
            overrideExecutorProfileId == null &&
            slice.cascadeId != null &&
            slice.cascadeId!.isNotEmpty
        ? slice.cascadeId
        : null;
    final baselineSteps = existingCid != null ? slice.stepCount : 0;

    _updateSliceByProfile(
      sliceProfileId,
      (s) => s.copyWith(
        status: HarnessNodeRunStatus.running,
        outputText: existingCid != null ? s.outputText : '',
        thinkingText: '',
        stepCount: existingCid != null ? s.stepCount : 0,
        recentTools: existingCid != null ? s.recentTools : const [],
        clearCascadeId: existingCid == null,
        clearTrajectoryId: existingCid == null,
        clearPendingInteraction: true,
        clearWorktreeDiffStat: true,
        reassignedFrom: reassignedFromLabel,
        clearReassignedFrom: clearReassignedFrom && reassignedFromLabel == null,
        executedByProfileId: execProfileId,
        clearError: true,
        clearInteractionError: true,
        startedAt: DateTime.now(),
        clearFinishedAt: true,
      ),
    );

    if (stale()) return;
    final wtUri = wtPath == null ? null : pathToFileUri(wtPath);
    final effectivePrompt = overridePrompt ??
        (_runMode == HarnessMode.swarm && slice.rosterName.isNotEmpty
            ? buildSwarmWorkerPrompt(
                rosterName: slice.rosterName,
                assignedTitle: slice.title,
                assignedPrompt: slice.prompt,
                overallGoal: _currentPrompt,
                peers: _slices,
                hasIsolatedCopy: wtUri != null,
              )
            : _runWorkspaceMode == HarnessWorkspaceMode.readOnly
            ? '[READ-ONLY MODE: Inspect, analyze, and answer ONLY. Do NOT edit, create, or delete any files and do NOT run destructive commands.]\n\n${slice.prompt}'
            : slice.prompt);

    final includeWorkerWorkspace = _runMode == HarnessMode.swarm
        ? wtUri != null
        : switch (_runWorkspaceMode) {
            HarnessWorkspaceMode.sharedWorkspace => true,
            HarnessWorkspaceMode.gitWorktree => wtUri != null,
            HarnessWorkspaceMode.readOnly => false,
          };
    final effectiveWorkspaceUriOverride =
        _runMode != HarnessMode.swarm &&
            _runWorkspaceMode == HarnessWorkspaceMode.readOnly
        ? (_runAttachWorkspaceToWorkers ? wtUri : null)
        : wtUri;

    try {
      final sliceModel = _resolveEffectiveRunModel(slice.modelOverride);
      final streamTag = existingCid != null
          ? 'swarm_${++_boardFollowupSeq}_r${swarmRound}_$sliceProfileId'
          : (overrideExecutorProfileId != null
                ? 'failover_$sliceProfileId'
                : 'node_$sliceProfileId');
      final finalOutput = await _turns.run(
        workspaceMode: _runMode == HarnessMode.swarm
            ? (wtUri != null
                  ? HarnessWorkspaceMode.gitWorktree
                  : HarnessWorkspaceMode.readOnly)
            : _runWorkspaceMode,
        workspaceUri: _runWorkspaceUri,
        runId: runId,
        streamTag: streamTag,
        profileId: execProfileId,
        prompt: effectivePrompt,
        modelId: sliceModel.id,
        modelOption: sliceModel.option,
        existingCascadeId: existingCid,
        baselineStepCount: baselineSteps,
        workspaceUriOverride: effectiveWorkspaceUriOverride,
        includeWorkspace: includeWorkerWorkspace,
        onCascadeStarted: (cid) => _updateSliceByProfile(
          sliceProfileId,
          (s) => s.copyWith(cascadeId: cid),
        ),
        onTrajectoryId: (tid) => _updateSliceByProfile(
          sliceProfileId,
          (s) => s.trajectoryId == tid ? s : s.copyWith(trajectoryId: tid),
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
                clearInteractionError:
                    waitingStep == null ||
                    waitingStep.index != s.pendingInteractionStep?.index,
                status: waitingStep != null
                    ? HarnessNodeRunStatus.waiting
                    : s.status,
              ),
              throttle: true,
            ),
        onWaitingChanged: (waiting, step) => _updateSliceByProfile(
          sliceProfileId,
          (s) => s.copyWith(
            status: waiting
                ? HarnessNodeRunStatus.waiting
                : HarnessNodeRunStatus.running,
            pendingInteractionStep: step,
            clearPendingInteraction: !waiting,
            clearInteractionError:
                !waiting || step?.index != s.pendingInteractionStep?.index,
          ),
        ),
        isCancelled: stale,
      );
      if (stale()) return;

      String? diffStat;
      if ((_runMode == HarnessMode.swarm ||
              _runWorkspaceMode == HarnessWorkspaceMode.gitWorktree) &&
          slice.worktreePath != null &&
          slice.worktreePath!.isNotEmpty) {
        diffStat = await _worktrees.collectDiffStat(
          slice.worktreePath!,
          runId: runId,
          profileId: sliceProfileId,
        );
      }
      if (stale()) return;
      _updateSliceByProfile(
        sliceProfileId,
        (s) => s.copyWith(
          status: HarnessNodeRunStatus.completed,
          outputText: finalOutput.isNotEmpty ? finalOutput : s.outputText,
          worktreeDiffStat: diffStat,
          clearPendingInteraction: true,
          clearError: true,
          clearInteractionError: true,
          finishedAt: DateTime.now(),
        ),
      );
      if (_runMode == HarnessMode.swarm &&
          slice.rosterName.isNotEmpty &&
          finalOutput.trim().isNotEmpty) {
        final mentions = extractSwarmMentions(
          finalOutput,
          validRosterNames: activeRosterNames,
          excludeSelf: slice.rosterName,
        );
        _appendBoardMessage(
          author: slice.rosterName,
          authorLabel: '@${slice.rosterName} · ${slice.accountLabel}',
          body: finalOutput.trim(),
          mentions: mentions,
          profileId: slice.profileId,
          round: swarmRound,
        );
      }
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
          clearInteractionError: true,
          error: e.toString(),
          finishedAt: DateTime.now(),
        ),
      );
    }
  }

  Future<String> _resolveNodeTrajectoryId(
    HarnessSlice slice,
    String cascadeId,
  ) async {
    final existing = slice.trajectoryId?.trim() ?? '';
    if (existing.isNotEmpty) return existing;
    try {
      final resp = await _controller.poolRpc(
        slice.effectiveProfileId,
        'GetCascadeTrajectory',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 10),
      );
      final resolved = extractTrajectoryId(resp);
      if (resolved != null) return resolved;
    } catch (e) {
      reportCaughtError('HARNESS_TRAJECTORY_ID', e, null, 'DEBUG');
    }
    try {
      final resp = await _controller.poolRpc(
        slice.effectiveProfileId,
        'GetAllCascadeTrajectories',
        const {'excludeSubtrajectories': true},
        kLanguageServerService,
        const Duration(seconds: 10),
      );
      final summaries = resp['trajectorySummaries'];
      if (summaries is Map) {
        final resolved = extractTrajectoryId(summaries[cascadeId]);
        if (resolved != null) return resolved;
      }
    } catch (e) {
      reportCaughtError('HARNESS_TRAJECTORY_ID', e, null, 'DEBUG');
    }
    return cascadeId;
  }

  /// Sends Allow / Deny directly to a waiting worker node's `language_server`.
  Future<void> respondToNodeInteraction(
    String sliceProfileId, {
    required bool allow,
  }) async {
    if (_disposed || _cancelRequested) return;
    final slice = _slices
        .where((s) => s.profileId == sliceProfileId)
        .firstOrNull;
    final cascadeId = slice?.cascadeId;
    final step = slice?.pendingInteractionStep;
    if (slice == null ||
        cascadeId == null ||
        cascadeId.isEmpty ||
        step == null) {
      return;
    }
    if (allow &&
        _runWorkspaceMode == HarnessWorkspaceMode.readOnly &&
        isReadOnlyBlockedInteraction(step)) {
      _controller.logDiag(
        'WARN',
        'HARNESS_INTERACTION',
        'Refusing Allow for ${step.kind.name} on step ${step.index} in Read-Only mode '
            '(profile=$sliceProfileId)',
      );
      return;
    }
    final interactionPayload = interactionDecision(
      step,
      allow: allow,
      logDiag: _controller.logDiag,
    );
    if (interactionPayload == null) {
      if (isAskQuestionInteraction(step)) {
        _controller.logDiag(
          'WARN',
          'HARNESS_INTERACTION',
          'Refusing binary Allow/Deny for askQuestion on step ${step.index} '
              '(profile=$sliceProfileId)',
        );
      }
      return;
    }
    await _sendNodeInteraction(
      sliceProfileId,
      interactionPayload: interactionPayload,
      expectedStepIndex: step.index,
    );
  }

  /// Sends an `askQuestion` answer directly to the executing worker node's
  /// `language_server` via `poolRpc`.
  Future<void> submitNodeAskQuestion(
    String sliceProfileId,
    List<Map<String, dynamic>> responses, {
    bool cancelled = false,
    int? expectedStepIndex,
  }) async {
    if (_disposed || _cancelRequested) return;
    final slice = _slices
        .where((s) => s.profileId == sliceProfileId)
        .firstOrNull;
    final cascadeId = slice?.cascadeId;
    final step = slice?.pendingInteractionStep;
    if (slice == null ||
        cascadeId == null ||
        cascadeId.isEmpty ||
        step == null) {
      return;
    }
    if (expectedStepIndex != null && step.index != expectedStepIndex) {
      _controller.logDiag(
        'WARN',
        'HARNESS_INTERACTION',
        'Refusing stale askQuestion response for step $expectedStepIndex; '
            'current step is ${step.index} (profile=$sliceProfileId)',
      );
      return;
    }
    if (!isAskQuestionInteraction(step)) {
      _controller.logDiag(
        'WARN',
        'HARNESS_INTERACTION',
        'Refusing askQuestion response for non-askQuestion step ${step.index} '
            '(profile=$sliceProfileId, '
            'keys=${step.requestedInteraction?.keys.toList()})',
      );
      return;
    }
    await _sendNodeInteraction(
      sliceProfileId,
      interactionPayload: askQuestionDecision(responses, cancelled: cancelled),
      expectedStepIndex: expectedStepIndex ?? step.index,
    );
  }

  Future<void> _sendNodeInteraction(
    String sliceProfileId, {
    required Map<String, dynamic> interactionPayload,
    int? expectedStepIndex,
  }) async {
    if (_disposed || _cancelRequested) return;
    final runId = _runSeq;
    final slice = _slices
        .where((s) => s.profileId == sliceProfileId)
        .firstOrNull;
    final cascadeId = slice?.cascadeId;
    final step = slice?.pendingInteractionStep;
    if (slice == null ||
        cascadeId == null ||
        cascadeId.isEmpty ||
        step == null) {
      return;
    }
    if (expectedStepIndex != null && step.index != expectedStepIndex) return;
    if (_inFlightNodeInteractions.containsKey(sliceProfileId)) return;
    final token = ++_nodeInteractionTokenSeq;
    _inFlightNodeInteractions[sliceProfileId] = token;
    notifyListeners();

    try {
      final trajectoryId = await _resolveNodeTrajectoryId(slice, cascadeId);
      if (_disposed || _cancelRequested || runId != _runSeq) return;
      final currentSlice = _slices
          .where((s) => s.profileId == sliceProfileId)
          .firstOrNull;
      final currentStep = currentSlice?.pendingInteractionStep;
      if (currentSlice == null ||
          currentSlice.cascadeId != cascadeId ||
          currentStep == null ||
          currentStep.index != step.index) {
        return;
      }
      if (trajectoryId != cascadeId &&
          currentSlice.trajectoryId != trajectoryId) {
        _updateSliceByProfile(
          sliceProfileId,
          (s) => s.copyWith(trajectoryId: trajectoryId),
        );
      }
      await _controller.poolRpc(
        currentSlice.effectiveProfileId,
        'HandleCascadeUserInteraction',
        {
          'cascadeId': cascadeId,
          'interaction': {
            'trajectoryId': trajectoryId,
            'stepIndex': currentStep.index,
            ...interactionPayload,
          },
        },
      );
      if (_disposed || _cancelRequested || runId != _runSeq) return;
      _updateSliceByProfile(
        sliceProfileId,
        (s) => s.cascadeId == cascadeId &&
                s.pendingInteractionStep?.index == step.index
            ? (s.status == HarnessNodeRunStatus.waiting
                  ? s.copyWith(
                      status: HarnessNodeRunStatus.running,
                      clearPendingInteraction: true,
                      clearInteractionError: true,
                    )
                  : s.copyWith(
                      clearPendingInteraction: true,
                      clearInteractionError: true,
                    ))
            : s,
      );
    } catch (e) {
      reportCaughtError('HARNESS_INTERACTION', e);
      if (_disposed || _cancelRequested || runId != _runSeq) return;
      _updateSliceByProfile(
        sliceProfileId,
        (s) => s.cascadeId == cascadeId &&
                s.status != HarnessNodeRunStatus.completed &&
                s.pendingInteractionStep?.index == step.index
            ? s.copyWith(interactionError: 'Failed to respond: $e')
            : s,
      );
    } finally {
      final removed = _inFlightNodeInteractions[sliceProfileId] == token;
      if (removed) {
        _inFlightNodeInteractions.remove(sliceProfileId);
      }
      if (!_disposed && removed && runId == _runSeq) {
        notifyListeners();
      }
    }
  }

  @visibleForTesting
  void debugSetPhase(HarnessPhase phase) => _phase = phase;

  Future<void> retryNode(String profileId) async {
    if (_disposed ||
        isRunning ||
        _phase == HarnessPhase.awaitingPlanApproval ||
        _worktrees.preparing ||
        _worktrees.cleaning ||
        _worktrees.merging) {
      return;
    }
    if (_isSwitchingProfile?.call() == true) {
      _runError = 'Cannot start a cluster run while switching accounts.';
      notifyListeners();
      return;
    }
    _nodes.cancelAutoSleep();
    final slice = _slices.where((s) => s.profileId == profileId).firstOrNull;
    if (slice == null) return;
    final runId = ++_runSeq;
    _worktrees.adoptRun(runId);
    _cancelRequested = false;
    _outcome = null;
    _runError = null;
    _runStartedAt = DateTime.now();
    _runFinishedAt = null;
    _phase = HarnessPhase.running;
    notifyListeners();
    final ok = await _nodes.ensureNodeRunning(
      profileId,
      isCancelled: () => _cancelRequested || runId != _runSeq,
    );
    if (_disposed || _cancelRequested || runId != _runSeq) return;
    if (_isSwitchingProfile?.call() == true) {
      _finishRun(
        HarnessRunOutcome.cancelled,
        'Cannot start a cluster run while switching accounts.',
      );
      await _history.flush();
      return;
    }
    if (!ok) {
      _updateSliceByProfile(
        profileId,
        (s) => s.copyWith(
          status: HarnessNodeRunStatus.failed,
          clearReassignedFrom: true,
          error:
              _controller.poolWorkerStatusFor(profileId).lastError ??
              'Worker failed to start',
          finishedAt: DateTime.now(),
        ),
      );
      _finishRun(HarnessRunOutcome.failed, 'Worker failed to start.');
      await _history.flush();
      return;
    }
    await _runNodeSlice(runId, profileId, clearReassignedFrom: true);
    if (_disposed || _cancelRequested || runId != _runSeq) return;
    await synthesizeNow(runId: runId);
  }

  HarnessRunOutcome _turnFailure(Object error) => switch (error) {
    TimeoutException() => HarnessRunOutcome.timedOut,
    HarnessTurnCancelled() => HarnessRunOutcome.cancelled,
    StateError(:final message)
        when RegExp(
          r'timed out|deadline[_ ]exceeded',
          caseSensitive: false,
        ).hasMatch(message) =>
      HarnessRunOutcome.timedOut,
    _ => HarnessRunOutcome.failed,
  };

  void _finishRun(HarnessRunOutcome outcome, [String? error]) {
    if (_disposed) return;
    _outcome = outcome;
    _runError = error;
    _coordinator = null;
    _phase = switch (outcome) {
      HarnessRunOutcome.success ||
      HarnessRunOutcome.partial => HarnessPhase.completed,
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
    final unfinishedTitle = switch (outcome) {
      HarnessRunOutcome.failed => 'Failed',
      HarnessRunOutcome.timedOut => 'Timed out',
      HarnessRunOutcome.cancelled => 'Cancelled',
      _ => null,
    };
    if (unfinished != null) {
      _slices = [
        for (final slice in _slices)
          switch (slice.status) {
            HarnessNodeRunStatus.booting ||
            HarnessNodeRunStatus.queued ||
            HarnessNodeRunStatus.running ||
            HarnessNodeRunStatus.waiting => slice.copyWith(
              title: slice.title == 'Preparing…'
                  ? unfinishedTitle
                  : slice.title,
              status: unfinished,
              error: error,
              finishedAt: _runFinishedAt,
              clearPendingInteraction: true,
              clearInteractionError: true,
            ),
            _ => slice,
          },
      ];
    }
    _persistCurrentRunToHistory();
    _nodes.scheduleAutoSleepIfNeeded(afterRun: true);
    if (outcome != HarnessRunOutcome.cancelled &&
        _currentPrompt.trim().isNotEmpty) {
      onRunFinished?.call(
        prompt: _currentPrompt,
        outcome: outcome,
        slices: List<HarnessSlice>.unmodifiable(_slices),
        boardMessages: List<ClusterSwarmMessage>.unmodifiable(_boardMessages),
        synthesizedOutput: _synthesizedOutput,
        workspaceUri: _runWorkspaceUri,
      );
    }
    notifyListeners();
  }

  Future<void> synthesizeNow({int? runId}) async {
    if (runId == null &&
        (isRunning || _phase == HarnessPhase.awaitingPlanApproval)) {
      return;
    }
    final activeRunId = runId ?? ++_runSeq;
    bool stale() => _disposed || _cancelRequested || activeRunId != _runSeq;
    if (stale()) return;

    final activeSlices = _slices
        .where((s) => s.status != HarnessNodeRunStatus.skipped)
        .toList();
    final completed = activeSlices
        .where(
          (s) =>
              s.status == HarnessNodeRunStatus.completed &&
              s.outputText.trim().isNotEmpty,
        )
        .toList();

    if (completed.isEmpty) {
      final outcome =
          activeSlices.any((s) => s.status == HarnessNodeRunStatus.timedOut)
          ? HarnessRunOutcome.timedOut
          : activeSlices.isNotEmpty &&
                activeSlices.every(
                  (s) => s.status == HarnessNodeRunStatus.cancelled,
                )
          ? HarnessRunOutcome.cancelled
          : HarnessRunOutcome.failed;
      final detail = activeSlices
          .map((s) => s.error)
          .whereType<String>()
          .firstOrNull;
      _synthesizedOutput = '';
      _finishRun(outcome, detail ?? 'No worker nodes completed with output.');
      await _history.flush();
      return;
    }

    final partialError =
        _decompositionError ??
        (completed.length == activeSlices.length
            ? null
            : '${completed.length} of ${activeSlices.length} worker slices completed with output.');
    final outcome = partialError == null
        ? HarnessRunOutcome.success
        : HarnessRunOutcome.partial;
    if (completed.length == 1) {
      _synthesizedOutput = completed.single.outputText;
      _finishRun(outcome, partialError);
      await _history.flush();
      return;
    }

    _phase = HarnessPhase.synthesizing;
    _runError = null;
    notifyListeners();

    final leadProfileId =
        completed.any(
          (s) => s.effectiveProfileId == _controller.activeAccount.id,
        )
        ? _controller.activeAccount.id
        : completed.first.effectiveProfileId;

    try {
      final leadReady = await _nodes.ensureNodeRunning(
        leadProfileId,
        isCancelled: stale,
      );
      if (stale()) return;
      if (!leadReady) {
        throw StateError('Coordinator worker failed to start for synthesis.');
      }
      final synthModel = _resolveEffectiveRunModel(
        _nodeModelOverrides[leadProfileId],
      );
      final merged = await _turns.run(
        workspaceMode: _runWorkspaceMode,
        workspaceUri: _runWorkspaceUri,
        runId: activeRunId,
        streamTag: 'synthesize',
        profileId: leadProfileId,
        prompt: buildSynthesisPrompt(_currentPrompt, activeSlices),
        modelId: synthModel.id,
        modelOption: synthModel.option,
        workspaceUriOverride: null,
        includeWorkspace: false,
        isCoordinator: true,
        onCascadeStarted: (cid) =>
            _coordinator = (profileId: leadProfileId, cascadeId: cid),
        onProgress: (text, _, _, _, _) {
          if (text.isNotEmpty && text != _synthesizedOutput) {
            _synthesizedOutput = text;
            _scheduleProgressNotify();
          }
        },
        onWaitingChanged: (_, _) {},
        isCancelled: stale,
      );
      if (stale()) return;
      if (merged.isEmpty) {
        throw StateError('Coordinator returned no synthesis output.');
      }
      _synthesizedOutput = merged;
      _finishRun(outcome, partialError);
      await _history.flush();
    } catch (e) {
      if (stale()) return;
      reportCaughtError('HARNESS_SYNTHESIZE', e);
      _synthesizedOutput = _fallbackConcatenation(completed);
      _finishRun(
        HarnessRunOutcome.partial,
        'Synthesis failed ($e); showing combined worker outputs.',
      );
      await _history.flush();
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
    if (_disposed ||
        (!isRunning && _phase != HarnessPhase.awaitingPlanApproval)) {
      return;
    }
    _cancelRequested = true;
    final runId = ++_runSeq;
    _inFlightNodeInteractions.clear();
    _turns.stopAll();

    final cancellations = <Future<void>>[];
    final coordinator = _coordinator;
    _coordinator = null;
    if (coordinator != null) {
      cancellations.add(
        _turns.cancelCascade(coordinator.profileId, coordinator.cascadeId),
      );
    }
    for (final slice in _slices) {
      if (slice.cascadeId != null &&
          slice.cascadeId!.isNotEmpty &&
          (slice.status == HarnessNodeRunStatus.running ||
              slice.status == HarnessNodeRunStatus.waiting)) {
        cancellations.add(
          _turns.cancelCascade(slice.effectiveProfileId, slice.cascadeId!),
        );
      }
    }
    _slices = _slices
        .map(
          (s) =>
              s.status == HarnessNodeRunStatus.running ||
                  s.status == HarnessNodeRunStatus.waiting ||
                  s.status == HarnessNodeRunStatus.queued ||
                  s.status == HarnessNodeRunStatus.booting
              ? s.copyWith(
                  title: s.title == 'Preparing…' ? 'Cancelled' : s.title,
                  status: HarnessNodeRunStatus.cancelled,
                  clearPendingInteraction: true,
                  clearInteractionError: true,
                  finishedAt: DateTime.now(),
                )
              : s,
        )
        .toList();
    final pendingIntegration = _activeIntegrationFuture;
    if (cancellations.isNotEmpty) {
      await Future.wait(cancellations);
    }
    if (pendingIntegration != null) {
      try {
        await pendingIntegration;
      } catch (e, st) {
        reportCaughtError('HARNESS_CANCEL_INTEGRATION', e, st, 'DEBUG');
      }
    }
    if (!_disposed && runId == _runSeq) {
      _phase = HarnessPhase.cancelled;
      _outcome = HarnessRunOutcome.cancelled;
      _runFinishedAt = DateTime.now();
      _persistCurrentRunToHistory();
      notifyListeners();
      await _history.flush();
      _nodes.scheduleAutoSleepIfNeeded(afterRun: true);
    }
  }

  void resetRun() {
    if (_disposed || isRunning) return;
    _worktrees.reset();
    _isViewingHistory = false;
    _currentHistoryId = null;
    _phase = HarnessPhase.idle;
    _outcome = null;
    _runSeq++;
    _inFlightNodeInteractions.clear();
    _slices = const [];
    _boardMessages = const [];
    _preflightNotes = const [];
    _synthesizedOutput = '';
    _runError = null;
    _dirtyWorktreeWarning = null;
    _runStartedAt = null;
    _runFinishedAt = null;
    _nodes.scheduleAutoSleepIfNeeded();
    notifyListeners();
  }

  void loadHistoryRun(HarnessRunRecord record) {
    if (_disposed || isRunning) return;
    _runSeq++;
    _cancelRequested = false;
    _worktrees.currentRunId = null;
    _isViewingHistory = true;
    _currentHistoryId = record.id.isNotEmpty ? record.id : null;
    _decompositionError = null;
    _dirtyWorktreeWarning = null;
    _currentPrompt = record.prompt;
    _mode = record.mode;
    _runMode = record.mode;
    _workspaceMode = record.workspaceMode;
    _runWorkspaceMode = record.workspaceMode;
    _runWorkspaceUri = _controller.settings.activeWorkspaceUri;
    _runIncludeWorkspaceContext = _includeWorkspaceContext;
    _runAttachWorkspaceToWorkers = _attachWorkspaceToWorkers;
    _runAutoFailover = _autoFailover;
    _phase = record.phase;
    _outcome = record.outcome;
    _slices = List<HarnessSlice>.of(record.slices);
    _boardMessages = List<ClusterSwarmMessage>.of(record.boardMessages);
    _synthesizedOutput = record.synthesizedOutput;
    _runError = record.error;
    _preflightNotes = const [];
    _runStartedAt = record.timestamp;
    _runFinishedAt = record.finishedAt;
    notifyListeners();
  }

  void clearRunHistory() {
    _history.records = const [];
    unawaited(_history.save());
    notifyListeners();
  }

  void _persistCurrentRunToHistory() {
    if (_slices.isEmpty && _synthesizedOutput.isEmpty) return;
    final id = _currentHistoryId ??=
        'run_${DateTime.now().millisecondsSinceEpoch}_${++_historyIdSeq}';
    final rec = HarnessRunRecord(
      id: id,
      timestamp: _runStartedAt ?? DateTime.now(),
      finishedAt: _runFinishedAt,
      mode: _runMode,
      workspaceMode: _runWorkspaceMode,
      prompt: _currentPrompt,
      phase: _phase,
      slices: List<HarnessSlice>.of(_slices),
      boardMessages: List<ClusterSwarmMessage>.of(_boardMessages),
      synthesizedOutput: _synthesizedOutput,
      error: _runError,
      outcome: _outcome,
    );
    _history.upsert(rec);
    unawaited(_history.save());
  }

  void onWorkerStatusChanged() {
    if (_disposed) return;
    notifyListeners();
  }

  void _onProgressNotifyTimer() {
    if (_disposed) {
      _progressNotifyTimer = null;
      _hasPendingProgressNotify = false;
      return;
    }
    if (_hasPendingProgressNotify) {
      _hasPendingProgressNotify = false;
      _progressNotifyTimer = Timer(
        progressNotifyInterval,
        _onProgressNotifyTimer,
      );
      super.notifyListeners();
    } else {
      _progressNotifyTimer = null;
    }
  }

  void _scheduleProgressNotify() {
    if (_disposed) return;
    if (_progressNotifyTimer != null) {
      _hasPendingProgressNotify = true;
      return;
    }
    _hasPendingProgressNotify = false;
    _progressNotifyTimer = Timer(
      progressNotifyInterval,
      _onProgressNotifyTimer,
    );
    super.notifyListeners();
  }

  @override
  void notifyListeners() {
    _progressNotifyTimer?.cancel();
    _progressNotifyTimer = null;
    _hasPendingProgressNotify = false;
    super.notifyListeners();
  }

  void _updateSliceByProfile(
    String profileId,
    HarnessSlice Function(HarnessSlice) transform, {
    bool throttle = false,
  }) {
    if (_disposed) return;
    final idx = _slices.indexWhere((s) => s.profileId == profileId);
    if (idx == -1) return;
    final prev = _slices[idx];
    final updated = transform(prev);
    if (_sliceEquals(prev, updated)) return;
    final next = List<HarnessSlice>.of(_slices);
    next[idx] = updated;
    _slices = next;
    final isUrgent =
        !throttle ||
        prev.status != updated.status ||
        prev.error != updated.error ||
        !_chatStepEquals(
          prev.pendingInteractionStep,
          updated.pendingInteractionStep,
        );
    if (isUrgent) {
      notifyListeners();
    } else {
      _scheduleProgressNotify();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelRequested = true;
    _progressNotifyTimer?.cancel();
    _progressNotifyTimer = null;
    _hasPendingProgressNotify = false;
    _inFlightNodeInteractions.clear();
    _nodes.dispose();
    _turns.stopAll();
    super.dispose();
  }
}
