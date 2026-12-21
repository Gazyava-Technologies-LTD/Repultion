import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:flutter/rendering.dart' show RenderBox, RenderObject, RenderSliverToBoxAdapter, RenderViewport;
import 'package:flutter/services.dart';
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration;
import '../widgets/plugin_chat_widgets.dart';
import '../widgets/account_harness_panel.dart';
import '../widgets/ansi_terminal_view.dart';
import '../widgets/code_syntax.dart';
import '../widgets/dialog_lifecycle.dart';
import '../widgets/editor_tools.dart';
import '../widgets/file_icon.dart';
import '../widgets/markdown_view.dart';
import '../widgets/sidecar_panel.dart';
import '../widgets/swarm_panel.dart';
import 'git_action_feedback.dart';

import 'inspector/navigation.dart';
import 'inspector/review_cache.dart';
import 'inspector/git_scope.dart';
import 'inspector/terminal.dart';
import 'inspector/files.dart';
import 'inspector/git.dart';
import 'inspector/overview.dart';
import 'inspector/review.dart';

export 'inspector/navigation.dart' show InspectorTab;
export 'inspector/review_cache.dart' show revertReviewHunkContent;

/// Floating borderless right-side inspector pane (Antigravity 2.0 style)
/// combining Files/Editor, Diffs, Git/VCS, and built-in PTY Terminal.
class InspectorPanel extends StatefulWidget {
  const InspectorPanel({
    super.key,
    required this.controller,
    required this.activeTab,
    required this.onTabChanged,
    required this.onClose,
    this.focusDiffUri,
    this.focusedSidecarId,
    this.focusedViewPath,
    this.focusedMcpApp,
    this.isExpandedWidth = false,
    this.onToggleExpandWidth,
    this.onOpenPlugins,
    this.onOpenPlugin,
    this.onOpenSideQuestion,
    this.onNewSideQuestion,
    this.isTerminalVisible,
    this.debugComputeReviewDiff,
  });

  final AgyController controller;
  final InspectorTab activeTab;
  final ValueChanged<InspectorTab> onTabChanged;
  final VoidCallback onClose;
  final String? focusDiffUri;
  final String? focusedSidecarId;
  final String? focusedViewPath;
  final FocusedMcpApp? focusedMcpApp;
  final bool isExpandedWidth;
  final VoidCallback? onToggleExpandWidth;
  final VoidCallback? onOpenPlugins;
  final ValueChanged<String>? onOpenPlugin;
  final ValueChanged<String>? onOpenSideQuestion;
  final VoidCallback? onNewSideQuestion;
  final bool Function()? isTerminalVisible;
  @visibleForTesting
  final Future<ComputedDiff> Function(String, String)? debugComputeReviewDiff;

  @override
  State<InspectorPanel> createState() => _InspectorPanelState();

  @visibleForTesting
  static ({int entries, int bytes}) debugDiffCacheStats(
    State<InspectorPanel> state,
  ) {
    final inspector = state as _InspectorPanelState;
    return (
      entries: inspector._diffCache.length,
      bytes: inspector._diffCacheBytes,
    );
  }

  @visibleForTesting
  static ({int entries, int bytes, int queued, int running})
  debugReviewDiffStats(State<InspectorPanel> state) {
    final inspector = state as _InspectorPanelState;
    return (
      entries: inspector._visibleDiffs.length,
      bytes: inspector._visibleDiffBytes,
      queued: inspector.diffJobs.values.where((job) => !job.started).length,
      running: inspector._runningDiffUris.length,
    );
  }
}

class _InspectorPanelState extends State<InspectorPanel> with InspectorSession {
  @override
  void Function(InspectorTab) get onTabChanged => widget.onTabChanged;
  @override
  void Function(String)? get onOpenSideQuestion => widget.onOpenSideQuestion;
  @override
  void Function()? get onOpenPlugins => widget.onOpenPlugins;
  @override
  void Function()? get onNewSideQuestion => widget.onNewSideQuestion;
  @override
  bool Function()? get isTerminalVisible => widget.isTerminalVisible;
  @override
  AgyController get controller => widget.controller;
  @override
  InspectorTab get activeTab => widget.activeTab;
  // Keep editor and review state when AnimatedSwitcher unmounts a tab.

  String? _lastSyncedFileUri;

  bool _filenameSearching = false;

  (AgyController, int, String?, String?)? _fileSearchScope;

  int _swarmSubTab = 0; // 0 = Account Cluster, 1 = Swarm Board


  (AgyController, int, String?, String?)? _reviewScope;
  static const _diffCacheMaxEntries = 64;
  static const _diffCacheMaxBytes = 8 * 1024 * 1024;
  static const _diffStatsMaxEntries = 2048;
  static const _visibleDiffMaxEntries = 16;
  static const _visibleDiffMaxBytes = 8 * 1024 * 1024;
  static const _diffConcurrency = 2;
  final _diffCache = <String, ReviewDiffCacheEntry>{};
  final _diffStatsCache =
      <String, ({ReviewDiffSnapshot snapshot, int added, int removed})>{};
  final _diffStatsJobs = <String, ReviewDiffSnapshot>{};
  final _runningDiffStatsUris = <String>{};
  final _oversizedStatsUris = <String>{};

  final _addedLinesCache =
      <String, ({ReviewDiffSnapshot snapshot, Set<int> lines})>{};

  int _diffCacheBytes = 0;
  List<FileDiffItem>? _diffInputs;
  bool _asyncDiffsFitInCache = true;
  final _visibleDiffs = <String, ReviewDiffCacheEntry>{};
  int _visibleDiffBytes = 0;

  final _runningDiffUris = <String>{};

  String? _notebookJson;
  List<dynamic> _notebookCells = const [];
  Object? _notebookError;

  int _worktreesRequest = 0;

  int _gitMetaRequest = 0;

  int _gitInlineDiffRequest = 0;

  Object? _gitActionRequest;
  @override
  bool get gitBusy => _gitActionRequest != null;
  bool get _showsDiffs => switch (widget.activeTab) {
    InspectorTab.diffs || InspectorTab.overview || InspectorTab.files => true,
    _ => false,
  };

  @override
  void initState() {
    super.initState();
    widget.controller.workspaceChanges.addListener(_onWorkspaceChanged);
    widget.controller.settingsChanges.addListener(_syncScopes);
    widget.controller.conversationChanges.addListener(_syncReviewScope);
    widget.controller.cacheEvictionSignal.addListener(_clearRenderCaches);
    _syncScopes();
    _syncOpenedFileIntoEditor(notify: false);
    if (widget.activeTab == InspectorTab.terminal) _refreshTerminalTab();
    _focusRequestedDiff();
  }

  @override
  void didUpdateWidget(covariant InspectorPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      oldWidget.controller.workspaceChanges.removeListener(_onWorkspaceChanged);
      oldWidget.controller.settingsChanges.removeListener(_syncScopes);
      oldWidget.controller.conversationChanges.removeListener(_syncReviewScope);
      oldWidget.controller.cacheEvictionSignal.removeListener(_clearRenderCaches);
      widget.controller.workspaceChanges.addListener(_onWorkspaceChanged);
      widget.controller.settingsChanges.addListener(_syncScopes);
      widget.controller.conversationChanges.addListener(_syncReviewScope);
      widget.controller.cacheEvictionSignal.addListener(_clearRenderCaches);
    }
    _syncScopes();
    if (widget.controller != oldWidget.controller) {
      _syncOpenedFileIntoEditor(notify: false);
    }
    if (widget.activeTab != oldWidget.activeTab &&
        oldWidget.activeTab == InspectorTab.files) {
      resetWorkspaceSearch();
    }
    if (widget.activeTab != oldWidget.activeTab ||
        widget.controller != oldWidget.controller) {
      terminalViewRevision++;
      _clearVisibleDiffs();
      diffJobs.clear();
      _diffStatsJobs.clear();
      reviewDiffRequests.clear();
      oversizedDiffUris.clear();
      if (widget.activeTab == InspectorTab.terminal) _refreshTerminalTab();
    }
    if (widget.focusDiffUri != oldWidget.focusDiffUri ||
        widget.activeTab != oldWidget.activeTab) {
      _focusRequestedDiff();
    }
  }

  @override
  void dispose() {
    widget.controller.workspaceChanges.removeListener(_onWorkspaceChanged);
    widget.controller.settingsChanges.removeListener(_syncScopes);
    widget.controller.conversationChanges.removeListener(_syncReviewScope);
    widget.controller.cacheEvictionSignal.removeListener(_clearRenderCaches);
    _clearDiffCache();
    editorCtrl.dispose();
    editorFocusNode.dispose();
    searchCtrl.dispose();
    searchFocusNode.dispose();
    findCtrl.dispose();
    findFocusNode.dispose();
    replaceCtrl.dispose();
    commitCtrl.dispose();
    diffScrollCtrl.dispose();
    super.dispose();
  }

  @override
  void updatePanel(VoidCallback update) => setState(() {
    final turn = selectedTurnStepIndex;
    update();
    if (widget.activeTab != InspectorTab.diffs) return;
    if (turn != selectedTurnStepIndex) {
      diffJobs.clear();
      reviewDiffRequests.clear();
    } else {
      diffJobs.removeWhere((uri, _) => collapsedDiffUris.contains(uri));
      reviewDiffRequests.removeWhere(collapsedDiffUris.contains);
    }
  });

  void _onWorkspaceChanged() {
    if (!mounted) return;
    _syncScopes();
    _syncOpenedFileIntoEditor();
  }

  void _syncScopes() {
    final ctrl = widget.controller;
    if (gitScope?.matches(ctrl) != true) {
      gitScope = GitScope(ctrl);
      _gitActionRequest = null;
      invalidateGitInlineDiff();
      gitCommits = const [];
      gitBranches = const [];
      gitMetaRequested = false;
      _gitMetaRequest++;
      _worktreesRequest++;
      worktreesRepoPath = null;
      worktrees = const [];
      loadingWorktrees = false;
      commitCtrl.clear();
    }
    final searchScope = currentFileSearchScope(ctrl);
    if (_fileSearchScope != searchScope) {
      _fileSearchScope = searchScope;
      resetWorkspaceSearch();
    }
    _syncReviewScope();
  }

  @override
  bool isGitScopeCurrent(GitScope scope) =>
      mounted && identical(gitScope, scope) && scope.matches(widget.controller);

  @override
  Future<void> withGitAction(
    GitScope scope,
    Future<void> Function(bool Function() isCurrent) action,
  ) async {
    if (!isGitScopeCurrent(scope) || gitBusy) return;
    final request = Object();
    setState(() => _gitActionRequest = request);
    bool isCurrent() =>
        identical(_gitActionRequest, request) && isGitScopeCurrent(scope);
    try {
      await action(isCurrent);
    } finally {
      if (isCurrent()) setState(() => _gitActionRequest = null);
    }
  }

  void _syncReviewScope() {
    final ctrl = widget.controller;
    final reviewScope = (
      ctrl,
      ctrl.workspaceGeneration,
      ctrl.activeCascadeId,
      ctrl.settings.activeWorkspaceUri,
    );
    if (reviewScope != _reviewScope) {
      _reviewScope = reviewScope;
      selectedTurnStepIndex = null;
      selectedDiffUri = null;
      collapsedDiffUris.clear();
      acceptedDiffsByUri.clear();
      _clearDiffCache();
      reviewListKey = GlobalKey();
    }
    final diffs = ctrl.activeDiffs;
    if (identical(diffs, _diffInputs)) return;
    final previousDiffs = _diffInputs;
    _diffInputs = diffs;
    final snapshots = {for (final diff in diffs) diff.uri: snapshotOf(diff)};
    for (final uri in _diffCache.keys.toList()) {
      if (_diffCache[uri]!.snapshot != snapshots[uri]) _removeCachedDiff(uri);
    }
    for (final uri in _visibleDiffs.keys.toList()) {
      if (_visibleDiffs[uri]!.snapshot != snapshots[uri]) {
        _removeVisibleDiff(uri);
      }
    }
    diffJobs.removeWhere((uri, entry) => entry.snapshot != snapshots[uri]);
    _diffStatsCache.removeWhere((uri, entry) => entry.snapshot != snapshots[uri]);
    _diffStatsJobs.removeWhere((uri, snap) => snap != snapshots[uri]);
    _addedLinesCache.removeWhere((uri, entry) => entry.snapshot != snapshots[uri]);
    for (final diff in previousDiffs ?? const <FileDiffItem>[]) {
      if (snapshotOf(diff) == snapshots[diff.uri]) continue;
      reviewDiffRequests.remove(diff.uri);
      oversizedDiffUris.remove(diff.uri);
      _oversizedStatsUris.remove(diff.uri);
    }
    acceptedDiffsByUri.removeWhere((uri, snapshot) {
      if (snapshot == snapshots[uri]) return false;
      collapsedDiffUris.remove(uri);
      return true;
    });

    // Keep large results out of the main cache when the full set won't fit.
    _asyncDiffsFitInCache = snapshots.length <= _diffCacheMaxEntries;
    if (_asyncDiffsFitInCache) {
      var bytes = 0;
      for (final entry in snapshots.entries) {
        bytes +=
            _diffCache[entry.key]?.bytes ??
            estimatedDiffBytes(entry.key, entry.value);
        if (bytes > _diffCacheMaxBytes) {
          _asyncDiffsFitInCache = false;
          break;
        }
      }
    }
  }

  void _clearDiffCache() {
    _diffCache.clear();
    _diffStatsCache.clear();
    _diffStatsJobs.clear();
    _oversizedStatsUris.clear();
    lastStableOverviewTotals = null;
    _addedLinesCache.clear();
    _clearVisibleDiffs();
    diffJobs.clear();
    reviewDiffRequests.clear();
    oversizedDiffUris.clear();
    reviewImageCache.clear();
    _diffCacheBytes = 0;
    _diffInputs = null;
  }

  void _clearRenderCaches() {
    _clearDiffCache();
    editorCtrl.clearRenderCache();
    _notebookJson = null;
    _notebookCells = const [];
    _notebookError = null;
  }

  void _removeCachedDiff(String uri) {
    _diffCacheBytes -= _diffCache.remove(uri)?.bytes ?? 0;
  }

  void _clearVisibleDiffs() {
    _visibleDiffs.clear();
    _visibleDiffBytes = 0;
  }

  void _removeVisibleDiff(String uri) {
    _visibleDiffBytes -= _visibleDiffs.remove(uri)?.bytes ?? 0;
  }

  @override
  void ensureEditorSynced(AgyController ctrl) {
    final uri = ctrl.openedFileUri;
    final lang = uri != null ? languageFromPath(fileUriToPath(uri)) : '';
    if (editorCtrl.language != lang) editorCtrl.language = lang;
    if (editorCtrl.text != ctrl.openedFileContent) {
      editorCtrl.text = ctrl.openedFileContent;
    }
  }

  void _syncOpenedFileIntoEditor({bool notify = true}) {
    final ctrl = widget.controller;
    final uri = ctrl.openedFileUri;
    if (_lastSyncedFileUri == uri &&
        (ctrl.openedFileDirty ||
            !editMode ||
            editorCtrl.text == ctrl.openedFileContent)) {
      return;
    }
    if (uri == null) openFileTabs.remove(_lastSyncedFileUri);
    _lastSyncedFileUri = uri;
    if (editMode || uri == null) {
      ensureEditorSynced(ctrl);
    }
    if (uri != null && uri.isNotEmpty && !openFileTabs.contains(uri)) {
      openFileTabs.add(uri);
      if (openFileTabs.length > 12) {
        final clean = openFileTabs.indexWhere(
          (tab) => tab != uri && !ctrl.isFileDirty(tab),
        );
        if (clean >= 0) openFileTabs.removeAt(clean);
      }
    }
    if (notify && mounted) {
      setState(() {});
    }
  }

  @override
  RenderViewport? reviewViewport() {
    RenderViewport? viewport;
    void findViewport(RenderObject object) {
      if (object is RenderViewport) {
        viewport = object;
      } else if (viewport == null) {
        object.visitChildren(findViewport);
      }
    }

    final renderObject = reviewListKey.currentContext?.findRenderObject();
    if (renderObject != null) findViewport(renderObject);
    return viewport;
  }

  @override
  void scrollToDiffFile(String uri) {
    final list = reviewListKey.currentWidget as VirtualizedReviewDiffList?;
    if (list == null) return;
    final pathKey = reviewPathKey(fileUriToPath(uri));
    var index = list.files.indexWhere(
      (file) => reviewPathKey(file.filePath) == pathKey,
    );
    if (index < 0) return;

    final view = reviewViewport();
    if (view == null) return;
    var card = view.firstChild;
    if (card != null && list.padding.top > 0) card = view.childAfter(card);
    // Each file ends with an unpadded gap sliver, including custom image cards.
    while (card != null && index > 0) {
      if (card is RenderSliverToBoxAdapter) index--;
      card = view.childAfter(card);
    }
    if (card == null) return;
    final position = view.offset;
    if (position is! ScrollPosition || !position.hasContentDimensions) return;
    final target = view
        .getOffsetToReveal(card, 0)
        .offset
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    if (MediaQuery.disableAnimationsOf(context)) {
      position.jumpTo(target);
    } else {
      position.animateTo(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _focusRequestedDiff() {
    final uri = widget.focusDiffUri;
    if (uri == null || widget.activeTab != InspectorTab.diffs) return;
    final pathKey = reviewPathKey(fileUriToPath(uri));
    final diff = widget.controller.activeDiffs
        .where((diff) => reviewPathKey(fileUriToPath(diff.uri)) == pathKey)
        .firstOrNull;
    if (diff == null) return;
    if (selectedTurnStepIndex != null &&
        !collectReviewTurns(widget.controller).any(
          (turn) =>
              turn.stepIndex == selectedTurnStepIndex &&
              turn.fileUris.contains(pathKey),
        )) {
      selectedTurnStepIndex = null;
    }
    selectedDiffUri = diff.uri;
    collapsedDiffUris.remove(diff.uri);
    reviewDiffRequests.remove(diff.uri);
    final scope = _reviewScope;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          _reviewScope == scope &&
          widget.activeTab == InspectorTab.diffs &&
          widget.focusDiffUri == uri) {
        scrollToDiffFile(diff.uri);
      }
    });
  }

  @override
  ComputedDiff? cachedDiffOrScheduleAsync(
    FileDiffItem d, {
    bool schedule = true,
  }) {
    if (widget.controller.isInTray) return null;
    final snapshot = snapshotOf(d);
    final hit = _diffCache.remove(d.uri);
    if (hit != null && hit.snapshot == snapshot) {
      _diffCache[d.uri] = hit;
      return hit.diff;
    }
    if (hit != null) _diffCacheBytes -= hit.bytes;
    final visible = _visibleDiffs[d.uri];
    if (visible?.snapshot == snapshot) return visible!.diff;
    final isLarge =
        snapshot.original.length + snapshot.modified.length >=
        asyncInspectorDiffThreshold;
    if (isLarge &&
        (!schedule ||
            diffJobs[d.uri]?.snapshot == snapshot ||
            oversizedDiffUris.contains(d.uri))) {
      return null;
    }
    final entry = ReviewDiffCacheEntry(
      snapshot,
      estimatedDiffBytes(d.uri, snapshot),
    );
    if (!isLarge) {
      entry.diff = computeUnifiedDiff(snapshot.original, snapshot.modified);
      _storeDiff(d.uri, entry, overflow: false);
      _recordDiffStats(d.uri, snapshot, entry.diff!.addedCount, entry.diff!.removedCount);
      return entry.diff;
    }
    if (entry.bytes > _visibleDiffMaxBytes) {
      oversizedDiffUris.add(d.uri);
      return null;
    }
    diffJobs[d.uri] = entry;
    _pumpDiffQueue();
    return null;
  }

  void _storeDiff(
    String uri,
    ReviewDiffCacheEntry entry, {
    required bool overflow,
  }) {
    if (overflow) {
      _removeVisibleDiff(uri);
      final selectedBytes = _visibleDiffs[selectedDiffUri]?.bytes ?? 0;
      if (selectedBytes + entry.bytes > _visibleDiffMaxBytes) return;
      while (_visibleDiffs.length >= _visibleDiffMaxEntries ||
          _visibleDiffBytes + entry.bytes > _visibleDiffMaxBytes) {
        final oldest = _visibleDiffs.keys
            .firstWhere((key) => key != selectedDiffUri);
        _removeVisibleDiff(oldest);
      }
      _visibleDiffs[uri] = entry;
      _visibleDiffBytes += entry.bytes;
      return;
    }
    _removeCachedDiff(uri);
    while (_diffCache.length >= _diffCacheMaxEntries ||
        _diffCacheBytes + entry.bytes > _diffCacheMaxBytes) {
      _removeCachedDiff(_diffCache.keys.first);
    }
    _diffCache[uri] = entry;
    _diffCacheBytes += entry.bytes;
  }

  void _pumpDiffQueue() {
    if (!mounted || widget.controller.isInTray || !_showsDiffs) return;
    while (_runningDiffUris.length < _diffConcurrency) {
      final next = diffJobs.entries
          .where(
            (job) => !job.value.started && !_runningDiffUris.contains(job.key),
          )
          .firstOrNull;
      if (next == null) return;
      next.value.started = true;
      _runningDiffUris.add(next.key);
      unawaited(_runDiffJob(next.key, next.value));
    }
  }

  Future<void> _runDiffJob(String uri, ReviewDiffCacheEntry entry) async {
    try {
      try {
        final compute = widget.debugComputeReviewDiff ?? computeInspectorDiff;
        final snapshot = entry.snapshot;
        entry.diff = await compute(snapshot.original, snapshot.modified);
      } catch (error, stack) {
        reportCaughtError('REVIEW_DIFF', error, stack);
        entry.failed = true;
      }
      if (mounted &&
          !widget.controller.isInTray &&
          identical(diffJobs[uri], entry)) {
        if (entry.diff != null) {
          _recordDiffStats(
            uri,
            entry.snapshot,
            entry.diff!.addedCount,
            entry.diff!.removedCount,
          );
        }
        final overflow =
            !_asyncDiffsFitInCache || entry.bytes > _diffCacheMaxBytes;
        _storeDiff(uri, entry, overflow: overflow);
        setState(() {});
      }
    } finally {
      if (identical(diffJobs[uri], entry)) diffJobs.remove(uri);
      _runningDiffUris.remove(uri);
      _pumpDiffQueue();
    }
  }

  void _recordDiffStats(
    String uri,
    ReviewDiffSnapshot snapshot,
    int added,
    int removed,
  ) {
    _diffStatsCache.remove(uri);
    while (_diffStatsCache.length >= _diffStatsMaxEntries) {
      _diffStatsCache.remove(_diffStatsCache.keys.first);
    }
    _diffStatsCache[uri] = (
      snapshot: snapshot,
      added: added,
      removed: removed,
    );
  }

  @override
  /// Lightweight `(added, removed)` lookup for Overview that never evicts or
  /// re-queues heavy `ComputedDiff` rows, eliminating random Review count jumps.
  ({int added, int removed})? diffStatsOrScheduleAsync(FileDiffItem d) {
    if (widget.controller.isInTray) return null;
    final snapshot = snapshotOf(d);
    final statsHit = _diffStatsCache[d.uri];
    if (statsHit != null && statsHit.snapshot == snapshot) {
      return (added: statsHit.added, removed: statsHit.removed);
    }
    final cached = _diffCache[d.uri];
    if (cached != null && cached.snapshot == snapshot && cached.diff != null) {
      _recordDiffStats(
        d.uri,
        snapshot,
        cached.diff!.addedCount,
        cached.diff!.removedCount,
      );
      return (added: cached.diff!.addedCount, removed: cached.diff!.removedCount);
    }
    final visible = _visibleDiffs[d.uri];
    if (visible != null &&
        visible.snapshot == snapshot &&
        visible.diff != null) {
      _recordDiffStats(
        d.uri,
        snapshot,
        visible.diff!.addedCount,
        visible.diff!.removedCount,
      );
      return (
        added: visible.diff!.addedCount,
        removed: visible.diff!.removedCount,
      );
    }
    final isLarge =
        snapshot.original.length + snapshot.modified.length >=
        asyncInspectorDiffThreshold;
    if (!isLarge) {
      final diff = computeUnifiedDiff(snapshot.original, snapshot.modified);
      _recordDiffStats(d.uri, snapshot, diff.addedCount, diff.removedCount);
      return (added: diff.addedCount, removed: diff.removedCount);
    }
    if (_oversizedStatsUris.contains(d.uri)) {
      return (added: 0, removed: 0);
    }
    if (estimatedDiffBytes(d.uri, snapshot) > _visibleDiffMaxBytes * 2) {
      _oversizedStatsUris.add(d.uri);
      return (added: 0, removed: 0);
    }
    if (_diffStatsJobs[d.uri] != snapshot &&
        !_runningDiffStatsUris.contains(d.uri)) {
      _diffStatsJobs[d.uri] = snapshot;
      _pumpDiffStatsQueue();
    }
    return null;
  }

  void _pumpDiffStatsQueue() {
    if (!mounted ||
        widget.controller.isInTray ||
        widget.activeTab != InspectorTab.overview) {
      return;
    }
    while (_runningDiffStatsUris.length < _diffConcurrency) {
      final next = _diffStatsJobs.entries
          .where((job) => !_runningDiffStatsUris.contains(job.key))
          .firstOrNull;
      if (next == null) return;
      _runningDiffStatsUris.add(next.key);
      unawaited(_runDiffStatsJob(next.key, next.value));
    }
  }

  Future<void> _runDiffStatsJob(
    String uri,
    ReviewDiffSnapshot snapshot,
  ) async {
    ({int added, int removed})? counts;
    try {
      final customCompute = widget.debugComputeReviewDiff;
      if (customCompute != null) {
        final diff = await customCompute(snapshot.original, snapshot.modified);
        counts = (added: diff.addedCount, removed: diff.removedCount);
      } else {
        counts = await Isolate.run(() {
          final diff = computeUnifiedDiff(snapshot.original, snapshot.modified);
          return (added: diff.addedCount, removed: diff.removedCount);
        });
      }
    } catch (error, stack) {
      reportCaughtError('REVIEW_DIFF_STATS', error, stack);
    } finally {
      final stillCurrent = _diffStatsJobs[uri] == snapshot;
      if (stillCurrent) _diffStatsJobs.remove(uri);
      _runningDiffStatsUris.remove(uri);
      if (mounted &&
          !widget.controller.isInTray &&
          stillCurrent &&
          counts != null) {
        _recordDiffStats(uri, snapshot, counts.added, counts.removed);
      }
      _pumpDiffStatsQueue();
      // Batch UI rebuild until the stats batch finishes so the Overview counter
      // transitions atomically without intermediate jumps.
      if (mounted &&
          !widget.controller.isInTray &&
          _diffStatsJobs.isEmpty &&
          _runningDiffStatsUris.isEmpty) {
        setState(() {});
      }
    }
  }

  @override
  bool diffFailed(String uri) =>
      (_visibleDiffs[uri] ?? _diffCache[uri])?.failed ?? false;

  @override
  Future<void> pickFolder() async {
    final uri = await FilePicker.pickDirectory(dialogTitle: 'Select workspace folder');
    if (uri != null) {
      await widget.controller.openWorkspace(uri.toString());
    }
  }

  @override
  Future<void> showFileContextMenu(
    BuildContext context,
    WorkspaceEntry entry,
    Offset globalPos, {
    required bool expanded,
    required VoidCallback onOpen,
  }) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final position = RelativeRect.fromRect(
      Rect.fromLTWH(globalPos.dx, globalPos.dy, 1, 1),
      Offset.zero & overlay.size,
    );
    final fsPath = fileUriToPath(entry.uri);
    final action = await showMenu<String>(
      context: context,
      position: position,
      items: [
        PopupMenuItem(
          value: 'open',
          child: Row(
            children: [
              AgyFileIcon(
                entry.uri,
                isDirectory: entry.isDirectory,
                expanded: true,
                size: 15,
              ),
              const SizedBox(width: 8),
              Text(
                !entry.isDirectory
                    ? 'Open'
                    : expanded
                    ? 'Collapse folder'
                    : 'Expand folder',
              ),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'copy_path',
          child: Row(
            children: [
              Icon(Icons.copy_rounded, size: 15),
              SizedBox(width: 8),
              Text('Copy Path'),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'reveal',
          child: Row(
            children: [
              Icon(Icons.open_in_new_rounded, size: 15),
              SizedBox(width: 8),
              Text('Reveal in Explorer'),
            ],
          ),
        ),
      ],
    );
    if (!context.mounted) return;
    if (action == 'open') {
      onOpen();
    } else if (action == 'copy_path') {
      await Clipboard.setData(ClipboardData(text: fsPath));
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Path copied to clipboard'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } else if (action == 'reveal') {
      final cmd = buildRevealInFileManagerCommand(
        fsPath,
        isDirectory: entry.isDirectory,
      );
      if (cmd == null) return;
      try {
        await Process.start(cmd.executable, cmd.arguments);
      } catch (e) {
        reportCaughtError('REVEAL_FILE', e);
      }
    }
  }

  void _refreshTerminalTab() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.activeTab == InspectorTab.terminal) {
        widget.controller.refreshTerminals();
      }
    });
  }

  void _closeInspector() {
    terminalViewRevision++;
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    if (widget.activeTab == InspectorTab.overview) {
      return Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(0, 8, 8, 8),
          child: Material(
            key: const ValueKey('overview-floating-card'),
            color: scheme.surfaceContainerLow,
            shape: RoundedRectangleBorder(
              borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
              side: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(context, ctrl),
                Flexible(
                  fit: FlexFit.loose,
                  child: InspectorOverviewTab(ctrl, this),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Material(
      color: scheme.surface,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(context, ctrl),
          Expanded(
            child: AnimatedSwitcher(
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : ExpressiveMotion.durationFast,
              switchInCurve: ExpressiveMotion.emphasizedDecelerate,
              switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
              layoutBuilder: (current, _) => current ?? const SizedBox.shrink(),
              transitionBuilder: (child, anim) {
                final slide = Tween<Offset>(
                  begin: const Offset(0, 0.014),
                  end: Offset.zero,
                ).animate(anim);
                return FadeTransition(
                  opacity: anim,
                  child: SlideTransition(position: slide, child: child),
                );
              },
              child: KeyedSubtree(
                key: ValueKey(widget.activeTab),
                child: switch (widget.activeTab) {
                  InspectorTab.overview => InspectorOverviewTab(ctrl, this),
                  InspectorTab.swarm => _buildSwarmOrClusterTab(context, ctrl),
                  InspectorTab.files => Focus(
                    canRequestFocus: false,
                    onKeyEvent: (_, event) {
                      if (event is KeyDownEvent &&
                          editorFocusNode.hasFocus &&
                          isCodeInputFocusExit(event)) {
                        editorFocusNode.nextFocus();
                        return KeyEventResult.handled;
                      }
                      return KeyEventResult.ignored;
                    },
                    child: InspectorFilesTab(ctrl, this),
                  ),
                  InspectorTab.diffs => InspectorReviewTab(ctrl, this),
                  InspectorTab.git => InspectorGitTab(ctrl, this),
                  InspectorTab.terminal => InspectorTerminalTab(
                    ctrl,
                    this,
                    terminalViewRevision,
                  ),
                  InspectorTab.sidecars => NativeSidecarsPanel(
                    controller: ctrl,
                    focusedSidecarId: widget.focusedSidecarId,
                    focusedViewPath: widget.focusedViewPath,
                    focusedMcpApp: widget.focusedMcpApp,
                    onOpenPlugin: widget.onOpenPlugin,
                  ),
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSwarmOrClusterTab(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    Widget subPill(int index, IconData icon, String label) {
      final active = _swarmSubTab == index;
      final foreground = active
          ? scheme.onSecondaryContainer
          : scheme.onSurfaceVariant;
      final radius = ExpressiveShape.radius(ExpressiveShape.small);
      return Expanded(
        child: Semantics(
          selected: active,
          child: Material(
            color: active ? scheme.secondaryContainer : Colors.transparent,
            borderRadius: radius,
            animationDuration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : ExpressiveMotion.durationFast,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => setState(() => _swarmSubTab = index),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 30),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(icon, size: 16, color: foreground),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          label,
                          textAlign: TextAlign.center,
                          style: textTheme.labelMedium?.copyWith(
                            color: foreground,
                            fontWeight: active ? FontWeight.w600 : null,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 2, 8, 4),
          child: Row(
            spacing: 4,
            children: [
              subPill(0, Icons.memory_rounded, 'Account Cluster'),
              subPill(1, Icons.hub_outlined, 'Swarm Board'),
            ],
          ),
        ),
        Expanded(
          child: _swarmSubTab == 0
              ? AccountHarnessPanel(controller: ctrl)
              : SwarmPanel(controller: ctrl),
        ),
      ],
    );
  }

  Widget _buildHeader(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final (tabIcon, tabLabel) = switch (widget.activeTab) {
      InspectorTab.overview => (Icons.dashboard_outlined, 'Overview'),
      InspectorTab.swarm => (Icons.hub_outlined, 'Cluster & Swarm'),
      InspectorTab.files => (Icons.folder_outlined, 'Files'),
      InspectorTab.diffs => (Icons.difference_outlined, 'Review'),
      InspectorTab.git => (Icons.commit_rounded, 'Git'),
      InspectorTab.terminal => (Icons.terminal_rounded, 'Terminal'),
      InspectorTab.sidecars => (Icons.devices_other_rounded, 'Sidecars'),
    };

    final isFileOrReview =
        widget.activeTab == InspectorTab.files ||
        widget.activeTab == InspectorTab.diffs;

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 3, 5, 3),
      child: Row(
        spacing: 4,
        children: [
          Expanded(
            child: isFileOrReview
                ? Row(
                    spacing: 4,
                    children: [
                      Flexible(
                        child: ListenableBuilder(
                          listenable: ctrl.workspaceChanges,
                          builder: (context, _) => _headerTabPill(
                            context,
                            icon: Icons.folder_outlined,
                            filePath: ctrl.openedFileUri,
                            label: ctrl.openedFileUri != null
                                ? p.basename(fileUriToPath(ctrl.openedFileUri!))
                                : 'Files',
                            selected: widget.activeTab == InspectorTab.files,
                            tooltip: ctrl.openedFileUri == null ? null : 'Ctrl+Shift+Tab moves focus out of the editor',
                            onTap: () =>
                                widget.onTabChanged(InspectorTab.files),
                          ),
                        ),
                      ),
                      Flexible(
                        child: _headerTabPill(
                          context,
                          icon: Icons.difference_outlined,
                          label: 'Review',
                          selected: widget.activeTab == InspectorTab.diffs,
                          onTap: () {
                            ctrl.refreshActiveDiffs();
                            widget.onTabChanged(InspectorTab.diffs);
                          },
                        ),
                      ),
                    ],
                  )
                : Row(
                    children: [
                      Icon(
                        tabIcon,
                        size: 16,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          tabLabel,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall
                              ?.copyWith(color: scheme.onSurface),
                        ),
                      ),
                    ],
                  ),
          ),
          if (widget.onToggleExpandWidth != null)
            IconButton(
              tooltip: widget.isExpandedWidth
                  ? 'Restore panel width'
                  : 'Expand panel',
              visualDensity: VisualDensity.compact,
              onPressed: widget.onToggleExpandWidth,
              icon: Icon(
                widget.isExpandedWidth
                    ? Icons.close_fullscreen_rounded
                    : Icons.open_in_full_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
            ),
          IconButton(
            tooltip: 'Close panel',
            visualDensity: VisualDensity.compact,
            onPressed: _closeInspector,
            icon: Icon(
              Icons.close_rounded,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _headerTabPill(
    BuildContext context, {
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
    String? filePath,
    String? tooltip,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    return Semantics(
      selected: selected,
      child: Tooltip(
        message: tooltip ?? label,
        excludeFromSemantics: true,
        child: Material(
          color: selected ? scheme.secondaryContainer : Colors.transparent,
          borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
          animationDuration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : ExpressiveMotion.durationFast,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 30),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6,
                  children: [
                    if (filePath != null)
                      AgyFileIcon(filePath, size: 15)
                    else
                      Icon(icon, size: 15, color: foreground),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelMedium?.copyWith(
                          color: foreground,
                          fontWeight: selected ? FontWeight.w600 : null,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  (AgyController, int, String?, String?) currentFileSearchScope(AgyController ctrl) =>
      (ctrl, ctrl.workspaceGeneration, ctrl.settings.activeWorkspaceUri, ctrl.currentDirUri);

  @override
  void resetWorkspaceSearch() {
    workspaceSearchRequest++;
    filenameSearchWorkspaceUri = null;
    _filenameSearching = false;
    grepHits = const [];
    grepSearching = false;
  }

  @override
  bool isCurrentWorkspaceSearch(
    int request,
    (AgyController, int, String?, String?) scope,
  ) => mounted &&
      widget.activeTab == InspectorTab.files &&
      workspaceSearchRequest == request &&
      currentFileSearchScope(widget.controller) == scope;

  @override
  Future<void> runWorkspaceSearch(AgyController ctrl, String query) async {
    final q = query.trim();
    final scope = currentFileSearchScope(ctrl);
    setState(resetWorkspaceSearch);
    final request = workspaceSearchRequest;
    if (!workspaceGrepMode) {
      setState(() {
        filenameSearchWorkspaceUri = q.isEmpty
            ? null
            : ctrl.settings.activeWorkspaceUri;
        _filenameSearching = filenameSearchWorkspaceUri != null;
      });
      await ctrl.searchFilesInWorkspace(q);
      if (!isCurrentWorkspaceSearch(request, scope)) return;
      setState(() => _filenameSearching = false);
      return;
    }
    final wsUri = ctrl.settings.activeWorkspaceUri ?? ctrl.currentDirUri;
    if (wsUri == null || q.isEmpty) return;
    setState(() => grepSearching = true);
    final hits = await grepWorkspaceFiles(
      fileUriToPath(wsUri), q,
      isCurrent: () => isCurrentWorkspaceSearch(request, scope),
    );
    if (!isCurrentWorkspaceSearch(request, scope) || searchCtrl.text.trim() != q) return;
    setState(() {
      grepHits = hits;
      grepSearching = false;
    });
  }

  @override
  Future<void> runSymbolLookup(
    BuildContext context,
    AgyController ctrl, {
    required bool definitionsOnly,
  }) async {
    final scope = currentFileSearchScope(ctrl);
    setState(resetWorkspaceSearch);
    final request = workspaceSearchRequest;
    final sel = editMode
        ? editorCtrl.selection
        : const TextSelection.collapsed(offset: -1);
    var symbol = (editMode &&
            sel.isValid &&
            !sel.isCollapsed &&
            sel.start >= 0 &&
            sel.end <= editorCtrl.text.length)
        ? editorCtrl.text.substring(sel.start, sel.end).trim()
        : '';
    if (symbol.isEmpty) {
      final symCtrl = TextEditingController();
      final res = await showManagedDialog<String>(
        context: context,
        builder: (dCtx) => AlertDialog(
          title: Text(definitionsOnly ? 'Go to Definition' : 'Find References'),
          content: TextField(
            controller: symCtrl,
            autofocus: true,
            onSubmitted: (v) => Navigator.of(dCtx).pop(v.trim()),
            decoration: agyFieldDecoration(dCtx, hintText: 'Symbol name…'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dCtx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dCtx).pop(symCtrl.text.trim()),
              child: const Text('Search'),
            ),
          ],
        ),
      );
      symCtrl.dispose();
      symbol = res ?? '';
    }
    if (symbol.isEmpty || !isCurrentWorkspaceSearch(request, scope)) return;
    final wsUri = ctrl.settings.activeWorkspaceUri ?? ctrl.currentDirUri;
    if (wsUri == null) return;
    setState(() {
      workspaceGrepMode = true;
      searchCtrl.text = symbol;
      grepSearching = true;
    });
    final hits = await grepWorkspaceFiles(
      fileUriToPath(wsUri),
      symbol,
      definitionsOnly: definitionsOnly,
      isCurrent: () => isCurrentWorkspaceSearch(request, scope),
    );
    if (!isCurrentWorkspaceSearch(request, scope) || searchCtrl.text != symbol) return;
    setState(() {
      grepHits = hits;
      grepSearching = false;
    });
    if (definitionsOnly && hits.length == 1) {
      await ctrl.openFile('${pathToFileUri(hits.first.filePath)}#L${hits.first.lineNumber}');
    }
  }

  @override
  void replaceInFile({required bool all}) {
    ensureEditorSynced(widget.controller);
    final find = editorCtrl.searchPattern;
    if (find == null) return;
    final rep = replaceCtrl.text;
    final cur = editorCtrl.text;
    final next = all ? cur.replaceAll(find, rep) : cur.replaceFirst(find, rep);
    if (next != cur) {
      editorCtrl.text = next;
      widget.controller.updateOpenedFileContent(next);
      setState(() {});
    }
  }

  @override
  void openFileFind() {
    setState(() => fileFindOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && fileFindOpen && widget.activeTab == InspectorTab.files) {
        findFocusNode.requestFocus();
      }
    });
  }

  @override
  Future<void> compareFileConflict(AgyController ctrl) async {
    final conflict = ctrl.openedFileConflict;
    final uri = ctrl.openedFileUri;
    if (conflict == null || uri == null) return;
    final disk = conflict.disk;
    final binary = disk != null && AgyController.isLikelyBinaryBytes(disk);
    final original = disk == null || binary
        ? ''
        : utf8.decode(disk, allowMalformed: true);
    final modified = ctrl.openedFileContent;
    final diff = binary ? null : computeInspectorDiff(original, modified);
    final keepEdits = await showManagedDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('File changed on disk'),
        content: SizedBox(
          width: 540,
          height: 330,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                binary
                    ? 'The disk version is binary. Your edits are still open.'
                    : disk == null
                        ? 'The file was removed. Your edits are still open.'
                        : 'Removed lines are from disk. Added lines are from your editor.',
              ),
              const SizedBox(height: 8),
              if (!binary)
                Expanded(
                  child: FutureBuilder<ComputedDiff>(
                    future: diff,
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return const Center(
                          child: Text('Could not compute diff.'),
                        );
                      }
                      final computed = snapshot.data;
                      if (computed == null) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      return UnifiedDiffViewer(
                        filePath: fileUriToPath(uri),
                        original: original,
                        modified: modified,
                        fontSize: ctrl.settings.codeFontSize,
                        precomputedDiff: computed,
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Allow replacing disk version'),
          ),
        ],
      ),
    );
    if (mounted &&
        identical(widget.controller, ctrl) &&
        ctrl.openedFileContent == modified &&
        keepEdits == true) {
      ctrl.keepOpenedFileEditsAfterComparison(uri, conflict);
    }
  }

  @override
  Widget buildFilenameSearchResults(AgyController ctrl, String workspaceUri) {
    if (_filenameSearching) {
      return const Center(child: CircularProgressIndicator());
    }
    final results = ctrl.searchResults;
    if (results.isEmpty) {
      return const Center(child: Text('No matching files'));
    }
    final workspacePath = fileUriToPath(workspaceUri);
    return ListView.builder(
      padding: const EdgeInsets.all(6),
      itemCount: results.length,
      itemBuilder: (context, index) {
        final result = results[index];
        final resultPath = fileUriToPath(result);
        final path = p.isAbsolute(resultPath)
            ? resultPath
            : p.join(workspacePath, resultPath);
        final uri = pathToFileUri(path);
        final theme = Theme.of(context);
        return InkWell(
          borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
          onTap: () => ctrl.openFile(uri),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            child: Row(
              spacing: 8,
              children: [
                AgyFileIcon(path, size: 15),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        p.basename(path),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                      Text(
                        p.relative(path, from: workspacePath),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _revealInFileManager(String fsPath) async {
    final cmd = buildRevealInFileManagerCommand(fsPath, isDirectory: false);
    if (cmd == null) return;
    try {
      await Process.start(cmd.executable, cmd.arguments);
    } catch (e) {
      reportCaughtError('REVEAL_FILE', e);
    }
  }

  Future<void> _openExternally(String fsPath) async {
    final cmd = buildExternalFileOpenCommand(fsPath);
    if (cmd == null) return;
    try {
      await Process.start(cmd.executable, cmd.arguments);
    } catch (e) {
      reportCaughtError('OPEN_EXTERNAL', e);
    }
  }

  String _formatBytes(int? bytes) {
    if (bytes == null) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @override
  Widget buildImagePreview(
    BuildContext context,
    String fsPath,
    int? sizeBytes,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final file = File(fsPath);
    final sizeLabel = _formatBytes(sizeBytes);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: InteractiveViewer(
            minScale: 0.25,
            maxScale: 5.0,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Image.file(
                  file,
                  fit: BoxFit.contain,
                  cacheWidth: boundedImageCachePxForDpr(
                    1920,
                    MediaQuery.devicePixelRatioOf(context),
                    maxPx: 2560,
                  ),
                  errorBuilder: (_, _, _) => Text(
                    'Unable to load image.',
                    style: textTheme.bodySmall?.copyWith(color: scheme.error),
                  ),
                ),
              ),
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          color: scheme.surfaceContainerLow,
          child: Row(
            children: [
              Text(
                '${p.extension(fsPath).toUpperCase().replaceFirst('.', '')}'
                '${sizeLabel.isNotEmpty ? ' · $sizeLabel' : ''}',
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: () => _revealInFileManager(fsPath),
                icon: const Icon(Icons.folder_open_outlined, size: 15),
                label: const Text('Reveal'),
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              ),
              const SizedBox(width: 4),
              FilledButton.tonalIcon(
                onPressed: () => _openExternally(fsPath),
                icon: const Icon(Icons.open_in_new_rounded, size: 15),
                label: const Text('Open'),
                style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget buildBinaryFileCard(
    BuildContext context,
    String fsPath,
    int? sizeBytes,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final ext = p.extension(fsPath).toLowerCase();
    final icon = switch (ext) {
      '.pdf' => Icons.picture_as_pdf_outlined,
      '.zip' || '.7z' || '.rar' || '.tar' || '.gz' => Icons.folder_zip_outlined,
      '.mp4' || '.mkv' || '.avi' || '.mov' || '.webm' => Icons.video_file_outlined,
      '.mp3' || '.wav' || '.flac' || '.ogg' => Icons.audio_file_outlined,
      _ => Icons.insert_drive_file_outlined,
    };
    final sizeLabel = _formatBytes(sizeBytes);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: ExpressiveCard(
          color: scheme.surfaceContainerLow,
          corner: ExpressiveShape.large,
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 42, color: scheme.primary),
              const SizedBox(height: 12),
              Text(
                p.basename(fsPath),
                textAlign: TextAlign.center,
                style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                '${ext.isNotEmpty ? ext.substring(1).toUpperCase() : 'Binary'} file'
                '${sizeLabel.isNotEmpty ? ' · $sizeLabel' : ''}',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'This file cannot be displayed in the text editor.',
                textAlign: TextAlign.center,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => _revealInFileManager(fsPath),
                    icon: const Icon(Icons.folder_open_outlined, size: 16),
                    label: const Text('Reveal in File Manager'),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: () => _openExternally(fsPath),
                    icon: const Icon(Icons.open_in_new_rounded, size: 16),
                    label: const Text('Open Externally'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Set<int> addedLinesForUri(AgyController ctrl, String uri) {
    final norm = reviewPathKey(fileUriToPath(uri));
    final match = ctrl.activeDiffs
        .where((d) => reviewPathKey(fileUriToPath(d.uri)) == norm)
        .firstOrNull;
    if (match == null) return const {};
    final snapshot = snapshotOf(match);
    final hit = _addedLinesCache[match.uri];
    if (hit != null && hit.snapshot == snapshot) return hit.lines;
    final diff = cachedDiffOrScheduleAsync(match);
    if (diff == null) return const {};
    final out = <int>{};
    for (final r in diff.rawRows) {
      if (r.kind == DiffRowKind.added && r.newLine != null) {
        out.add(r.newLine!);
      }
    }
    _addedLinesCache[match.uri] = (snapshot: snapshot, lines: out);
    return out;
  }

  @override
  Widget buildRichFilePreview(
    BuildContext context,
    String uri,
    String content,
    double codeFontSize,
  ) {
    final lower = uri.toLowerCase();
    if (lower.endsWith('.ipynb')) {
      return _buildNotebookPreview(context, content, codeFontSize);
    }
    final isArtifactDoc = lower.contains('/brain/') ||
        lower.contains('\\brain\\') ||
        lower.endsWith('implementation_plan.md') ||
        lower.endsWith('walkthrough.md');
    final scheme = Theme.of(context).colorScheme;
    final mdScroll = SingleChildScrollView(
      padding: const EdgeInsets.all(14),
      child: AgyMarkdownView(
        data: content,
        codeFontSize: codeFontSize,
        onOpenFile: widget.controller.openFile,
        onAddToChat: (quote) {
          final fsPath = fileUriToPath(uri);
          final note = '@$fsPath\n> ${quote.replaceAll('\n', '\n> ')}\n';
          final added = widget.controller.appendToChatDraft(note);
          if (added && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Added selection comment to chat draft'),
                duration: Duration(seconds: 2),
              ),
            );
          }
        },
      ),
    );
    if (!isArtifactDoc) return mdScroll;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: mdScroll),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: scheme.surfaceContainer,
            border: Border(
              top: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: 0.3),
              ),
            ),
          ),
          child: Row(
            children: [
              Icon(Icons.auto_awesome_outlined, size: 15, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Select any text to add review feedback, or proceed.',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => widget.controller.sendMessage('Proceed'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                ),
                child: const Text('Proceed'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildNotebookPreview(
    BuildContext context,
    String rawJson,
    double codeFontSize,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (_notebookJson != rawJson) {
      _notebookJson = rawJson;
      _notebookCells = const [];
      _notebookError = null;
      try {
        final decoded = jsonDecode(rawJson);
        _notebookCells =
            (decoded is Map<String, dynamic> ? decoded['cells'] : null)
                as List<dynamic>? ??
            const [];
      } catch (error) {
        _notebookError = error;
      }
    }
    final error = _notebookError;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            'Could not parse notebook JSON: $error',
            style: textTheme.bodySmall?.copyWith(color: scheme.error),
          ),
        ),
      );
    }
    final cells = _notebookCells;
    if (cells.isEmpty) {
      return Center(
        child: Text(
          'Empty notebook.',
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: cells.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, idx) {
        final cell = cells[idx] is Map<String, dynamic>
            ? cells[idx] as Map<String, dynamic>
            : const <String, dynamic>{};
        return NotebookCell(
          cell: cell,
          codeFontSize: codeFontSize,
          onOpenFile: widget.controller.openFile,
        );
      },
    );
  }

  @override
  String relativeDirFor(String uri, AgyController ctrl) {
    final fsPath = fileUriToPath(uri);
    final wsUri = ctrl.settings.activeWorkspaceUri;
    var rel = Platform.isWindows ? fsPath.replaceAll('\\', '/') : fsPath;
    if (wsUri != null && wsUri.isNotEmpty) {
      final wsPath = fileUriToPath(wsUri);
      final normalizedWorkspace = Platform.isWindows
          ? wsPath.replaceAll('\\', '/')
          : wsPath;
      final prefix = normalizedWorkspace.endsWith('/')
          ? normalizedWorkspace
          : '$normalizedWorkspace/';
      if (reviewPathKey(rel).startsWith(reviewPathKey(prefix))) {
        rel = rel.substring(prefix.length);
      }
    }
    final parts = rel.split('/').where((s) => s.isNotEmpty).toList();
    if (parts.length <= 1) return '';
    return parts.sublist(0, parts.length - 1).join('/');
  }

  @override
  List<({int stepIndex, String label, Set<String> fileUris})> collectReviewTurns(
    AgyController ctrl,
  ) {
    final steps = ctrl.activeSteps;
    final turns = <({int stepIndex, String label, Set<String> fileUris})>[];
    int? curStepIdx;
    String curLabel = '';
    Set<String> curFiles = {};

    void flush() {
      if (curStepIdx != null && curFiles.isNotEmpty) {
        turns.add((
          stepIndex: curStepIdx,
          label: curLabel,
          fileUris: curFiles,
        ));
      }
    }

    for (final s in steps) {
      if (s.kind == ChatStepKind.userInput) {
        flush();
        curStepIdx = s.index;
        final raw = s.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        curLabel = raw.isEmpty
            ? 'Turn ${turns.length + 1}'
            : (raw.length > 52 ? '${raw.substring(0, 52)}…' : raw);
        curFiles = {};
      } else if (curStepIdx != null &&
          s.kind == ChatStepKind.codeAction &&
          s.fileUri != null &&
          s.fileUri!.isNotEmpty) {
        curFiles.add(reviewPathKey(fileUriToPath(s.fileUri!)));
      }
    }
    flush();
    return turns;
  }

  @override
  Future<void> showQuickCommitDialog(
    BuildContext context,
    AgyController ctrl,
  ) async {
    final scope = gitScope!;
    if (!scope.matches(ctrl) || !isGitScopeCurrent(scope) || gitBusy) return;
    final initialDraft = commitCtrl.text;
    final msgCtrl = TextEditingController(text: initialDraft);
    var generating = false;
    var committing = false;
    String? commitError;

    Future<void> generate(BuildContext dialog, StateSetter update) async {
      if (!ctrl.serverStatus.isRunning) return;
      await withGitAction(scope, (isCurrent) async {
        final draft = msgCtrl.text;
        update(() {
          generating = true;
          commitError = null;
        });
        try {
          final generated = await ctrl.generateCommitMessage();
          if (isCurrent() &&
              dialog.mounted &&
              msgCtrl.text == draft &&
              generated != null &&
              generated.isNotEmpty) {
            msgCtrl.text = generated;
          }
        } catch (error) {
          reportCaughtError('GEN_COMMIT_MSG', error);
          if (isCurrent() && dialog.mounted) {
            commitError = 'Could not generate commit message: $error';
          }
        } finally {
          if (dialog.mounted) update(() => generating = false);
        }
      });
    }

    Future<void> commit(BuildContext dialog, StateSetter update) async {
      if (!isGitScopeCurrent(scope)) {
        Navigator.of(dialog).pop();
        return;
      }
      final message = msgCtrl.text.trim();
      if (message.isEmpty || !ctrl.serverStatus.isRunning) return;
      await withGitAction(scope, (isCurrent) async {
        update(() {
          committing = true;
          commitError = null;
        });
        try {
          final error = await runGitActionForFeedback(
            ctrl,
            'Commit',
            () => ctrl.gitCommit(message),
          );
          if (!isCurrent() || !dialog.mounted) return;
          if (error != null) {
            commitError = error;
            return;
          }
          if (commitCtrl.text == initialDraft) commitCtrl.clear();
          Navigator.of(dialog).pop();
          try {
            await ctrl.refreshActiveDiffs();
          } catch (error) {
            reportCaughtError('DIFFS', error);
          }
        } finally {
          if (dialog.mounted) update(() => committing = false);
        }
      });
    }

    await showManagedDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) {
          final scheme = Theme.of(dialogCtx).colorScheme;
          return AlertDialog(
            title: const Text('Commit Changes'),
            scrollable: true,
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: msgCtrl,
                    autofocus: true,
                    maxLines: 3,
                    minLines: 2,
                    decoration: agyFieldDecoration(
                      dialogCtx,
                      hintText: 'Enter commit message…',
                    ),
                  ),
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: generating || committing
                          ? null
                          : () => generate(dialogCtx, setDialogState),
                      icon: generating
                          ? const SizedBox.square(
                              dimension: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.auto_awesome_outlined, size: 16),
                      label: const Text('Generate message'),
                    ),
                  ),
                  if (commitError != null) ...[
                    const SizedBox(height: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 128),
                      child: SingleChildScrollView(
                        primary: false,
                        child: SelectableText(
                          commitError!,
                          style: Theme.of(dialogCtx).textTheme.bodySmall
                              ?.copyWith(color: scheme.error),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: committing
                    ? null
                    : () => Navigator.of(dialogCtx).pop(),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: generating || committing
                    ? null
                    : () => commit(dialogCtx, setDialogState),
                child: committing
                    ? const SizedBox.square(
                        dimension: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Commit'),
              ),
            ],
          );
        },
      ),
    );
    msgCtrl.dispose();
  }

  @override
  Future<void> loadGitWorktrees(
    GitScope scope,
    String repoPath, {
    bool force = false,
  }) async {
    if (!isGitScopeCurrent(scope) ||
        repoPath.isEmpty ||
        repoPath != scope.controller.vcsState.repoPath ||
        (!force && (loadingWorktrees || worktreesRepoPath == repoPath))) {
      return;
    }
    final request = ++_worktreesRequest;
    worktreesRepoPath = repoPath;
    loadingWorktrees = true;
    try {
      final res = await Process.run(
        'git',
        ['worktree', 'list', '--porcelain'],
        workingDirectory: fileUriToPath(repoPath),
      );
      if (res.exitCode != 0 ||
          !isGitScopeCurrent(scope) ||
          request != _worktreesRequest ||
          repoPath != scope.controller.vcsState.repoPath) {
        return;
      }
      final parsed = <({String path, String branch})>[];
      String? curPath;
      String curBranch = '';
      for (final raw in const LineSplitter().convert(res.stdout.toString())) {
        final line = raw.trim();
        if (line.startsWith('worktree ')) {
          if (curPath != null) {
            parsed.add((path: curPath, branch: curBranch));
          }
          curPath = line.substring('worktree '.length).trim();
          curBranch = '';
        } else if (line.startsWith('branch ')) {
          curBranch = line
              .substring('branch '.length)
              .replaceFirst('refs/heads/', '')
              .trim();
        } else if (line == 'detached') {
          curBranch = 'detached HEAD';
        }
      }
      if (curPath != null) {
        parsed.add((path: curPath, branch: curBranch));
      }
      setState(() => worktrees = parsed);
    } catch (e) {
      reportCaughtError('GIT_WORKTREES', e, null, 'DEBUG');
    } finally {
      if (request == _worktreesRequest) loadingWorktrees = false;
    }
  }

  @override
  Future<void> createWorktreeDialog(
    BuildContext context,
    GitScope scope,
    String repoPath,
  ) async {
    final ctrl = scope.controller;
    if (!isGitScopeCurrent(scope) ||
        gitBusy ||
        ctrl.vcsState.repoPath != repoPath) {
      return;
    }
    final branchCtrl = TextEditingController();
    final branch = await showManagedDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('New Git Worktree'),
        content: TextField(
          controller: branchCtrl,
          autofocus: true,
          decoration: agyFieldDecoration(
            ctx,
            labelText: 'New branch name',
            hintText: 'feat/my-task',
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(branchCtrl.text.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    branchCtrl.dispose();
    if (!context.mounted ||
        !isGitScopeCurrent(scope) ||
        branch == null ||
        branch.isEmpty ||
        ctrl.vcsState.repoPath != repoPath) {
      return;
    }
    final root = fileUriToPath(repoPath);
    final safeDir = branch.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final targetDir = p.join(p.dirname(root), '${p.basename(root)}-$safeDir');
    await withGitAction(scope, (isCurrent) async {
      bool isCurrentRepo() =>
          isCurrent() && ctrl.vcsState.repoPath == repoPath;
      String error;
      try {
        final result = await Process.run(
          'git',
          ['worktree', 'add', '-b', branch, targetDir],
          workingDirectory: root,
        );
        if (!isCurrentRepo()) return;
        if (result.exitCode == 0) {
          await loadGitWorktrees(scope, repoPath, force: true);
          if (isCurrentRepo()) await ctrl.openWorkspace(targetDir);
          return;
        }
        error = result.stderr.toString().trim();
      } catch (exception) {
        error = exception.toString();
      }
      if (isCurrentRepo() && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('git worktree failed: $error')),
        );
      }
    });
  }

  @override
  Future<void> refreshGitMeta(GitScope scope) async {
    if (!isGitScopeCurrent(scope)) return;
    gitMetaRequested = true;
    final request = ++_gitMetaRequest;
    final ctrl = scope.controller;

    bool isCurrent() =>
        isGitScopeCurrent(scope) && request == _gitMetaRequest;
    try {
      final branches = await ctrl.gitListBranches();
      if (!isCurrent()) return;
      final commits = await ctrl.gitLog(limit: 12);
      if (!isCurrent()) return;
      setState(() {
        gitBranches = branches;
        gitCommits = commits;
      });
    } catch (error) {
      reportCaughtError('GIT_META', error, null, 'DEBUG');
    }
  }

  @override
  Future<void> runGitAction(
    BuildContext context,
    GitScope scope,
    String label,
    Future<({bool ok, String output})> Function(bool Function() isCurrent) run,
  ) => withGitAction(scope, (isCurrent) async {
    ({bool ok, String output}) result;
    try {
      result = await run(isCurrent);
    } catch (error) {
      result = (ok: false, output: error.toString());
    }
    if (!isCurrent()) return;
    await refreshGitMeta(scope);
    if (isCurrent() && context.mounted) {
      final firstLine = const LineSplitter().convert(result.output).firstOrNull;
      final details = firstLine == null ? '' : ': $firstLine';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.ok
                ? '$label succeeded$details'
                : '$label failed: ${result.output}',
          ),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  });

  @override
  void invalidateGitInlineDiff() {
    _gitInlineDiffRequest++;
    gitInlineDiffPath = null;
    gitInlineDiffOrig = '';
    gitInlineDiffMod = '';
    gitInlineDiff = null;
    gitInlineDiffMessage = null;
  }

  @override
  Future<void> openGitInlineDiff(
    GitScope scope,
    VcsState snapshot,
    VcsChangeItem change,
  ) async {
    if (!isGitScopeCurrent(scope) || gitBusy) return;
    final request = ++_gitInlineDiffRequest;
    final ctrl = scope.controller;
    ({List<int>? original, List<int>? modified})? contents;
    try {
      contents = await ctrl.gitChangeDiff(snapshot, change);
    } on FileSystemException catch (error) {
      reportCaughtError('GIT_INLINE_DIFF', error, null, 'DEBUG');
    }
    if (!isGitScopeCurrent(scope) || request != _gitInlineDiffRequest) {
      return;
    }
    final before = contents?.original;
    final after = contents?.modified;
    final binary = AgyController.classifyFilePreviewKind(change.path) == FilePreviewKind.image ||
        AgyController.classifyFilePreviewKind(change.path) == FilePreviewKind.binary ||
        (before != null && AgyController.isLikelyBinaryBytes(before)) ||
        (after != null && AgyController.isLikelyBinaryBytes(after));
    final original = before == null || binary
        ? ''
        : utf8.decode(before, allowMalformed: true);
    final modified = after == null || binary
        ? ''
        : utf8.decode(after, allowMalformed: true);
    ComputedDiff? computed;
    if (contents != null && !binary) {
      try {
        computed = await computeInspectorDiff(original, modified);
      } catch (error, stack) {
        reportCaughtError('GIT_INLINE_DIFF', error, stack);
      }
      if (!isGitScopeCurrent(scope) ||
          request != _gitInlineDiffRequest ||
          !ctrl.isCurrentVcsSnapshot(snapshot)) {
        return;
      }
    }
    setState(() {
      gitInlineDiffPath = change.path;
      gitInlineDiffMessage = contents == null
          ? 'Could not load this Git diff.'
          : binary
          ? before == null
                ? 'Binary file added'
                : after == null
                ? 'Binary file removed'
                : listEquals(before, after)
                ? 'Binary content unchanged'
                : 'Binary file changed'
          : computed == null
          ? 'Could not compute this Git diff.'
          : null;
      gitInlineDiffOrig = original;
      gitInlineDiffMod = modified;
      gitInlineDiff = computed;
    });
  }

  @override
  Future<void> showCreateBranchDialog(
    BuildContext context,
    GitScope scope,
  ) async {
    if (!isGitScopeCurrent(scope) || gitBusy) return;
    final nameCtrl = TextEditingController();
    final name = await showManagedDialog<String>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: const Text('Create Branch'),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: agyFieldDecoration(dCtx, hintText: 'feature/my-branch'),
          onSubmitted: (v) => Navigator.of(dCtx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dCtx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dCtx).pop(nameCtrl.text.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    nameCtrl.dispose();
    if (name != null && name.isNotEmpty && context.mounted) {
      await runGitAction(
        context,
        scope,
        'Create branch $name',
        (_) => scope.controller.gitCreateBranch(name),
      );
    }
  }
}
