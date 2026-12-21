import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data' show BytesBuilder;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:flutter/rendering.dart'
    show
        MatrixUtils,
        RenderAbstractViewport,
        RenderBox,
        RenderObject,
        RenderSliverToBoxAdapter,
        RenderViewport;
import 'package:flutter/services.dart';
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration, kCodeFontFamily;
import '../widgets/plugin_chat_widgets.dart';
import '../widgets/account_harness_panel.dart';
import '../widgets/agy_animated_size.dart';
import '../widgets/agy_search_field.dart';
import '../widgets/ansi_terminal_view.dart';
import '../widgets/chat_composer_shortcuts.dart';
import '../widgets/code_syntax.dart';
import '../widgets/dialog_lifecycle.dart';
import '../widgets/editor_tools.dart';
import '../widgets/file_icon.dart';
import '../widgets/markdown_view.dart';
import '../widgets/sidecar_panel.dart';
import '../widgets/swarm_panel.dart';
import 'git_action_feedback.dart';

part 'inspector_wp10_overview.dart';
part 'inspector_wp10_files.dart';
part 'inspector_wp10_review.dart';
part 'inspector_wp10_git.dart';

enum InspectorTab { overview, swarm, files, diffs, git, terminal, sidecars }

String _reviewPathKey(String path) =>
    Platform.isWindows ? path.replaceAll('\\', '/').toLowerCase() : path;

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
      queued: inspector._diffJobs.values.where((job) => !job.started).length,
      running: inspector._runningDiffUris.length,
    );
  }
}

typedef _ReviewDiffSnapshot = ({String original, String modified});

_ReviewDiffSnapshot _snapshotOf(FileDiffItem diff) => (
  original: diff.originalContent,
  modified: diff.modifiedContent,
);

const _asyncInspectorDiffThreshold = 4096;

Future<ComputedDiff> _computeInspectorDiff(String original, String modified) {
  if (original.length + modified.length < _asyncInspectorDiffThreshold) {
    return Future.value(computeUnifiedDiff(original, modified));
  }
  return Isolate.run(() => computeUnifiedDiff(original, modified));
}

class _ReviewDiffCacheEntry {
  _ReviewDiffCacheEntry(this.snapshot, this.bytes);

  final _ReviewDiffSnapshot snapshot;
  final int bytes;
  ComputedDiff? diff;
  bool failed = false;
  bool started = false;
}

int _estimatedDiffBytes(String uri, _ReviewDiffSnapshot snapshot) {
  // Each input line can contribute at most one row, with its own text.
  var lines = 2;
  for (final text in [snapshot.original, snapshot.modified]) {
    for (var i = text.indexOf('\n'); i != -1; i = text.indexOf('\n', i + 1)) {
      lines++;
    }
  }
  return 128 +
      2 * uri.length +
      4 * (snapshot.original.length + snapshot.modified.length) +
      96 * lines;
}

class _GitScope {
  _GitScope(this.controller)
    : generation = controller.workspaceGeneration,
      workspace = controller.settings.activeWorkspaceUri;

  final AgyController controller;
  final int generation;
  final String? workspace;

  bool matches(AgyController ctrl) =>
      identical(controller, ctrl) &&
      generation == ctrl.workspaceGeneration &&
      workspace == ctrl.settings.activeWorkspaceUri;
}

/// Computes the replacement content for reverting [hunkIdx] in [target],
/// returning `null` when reverting the sole hunk of a newly created file so
/// [AgyController.revertFileDiff] deletes the file rather than leaving a stub.
String? revertReviewHunkContent(
  FileDiffItem target,
  int hunkIdx, {
  ComputedDiff? precomputedDiff,
}) {
  final diff =
      precomputedDiff ??
      computeUnifiedDiff(target.originalContent, target.modifiedContent);
  final hunks = extractDiffHunks(diff);
  if (hunkIdx < 0 || hunkIdx >= hunks.length) {
    return target.modifiedContent;
  }
  if (target.isNewFile && target.originalContent.isEmpty && hunks.length == 1) {
    return null;
  }
  return revertComputedHunk(diff, hunks[hunkIdx]);
}

class _InspectorPanelState extends State<InspectorPanel> {
  // Keep editor and review state when AnimatedSwitcher unmounts a tab.
  final CodeEditingController _editorCtrl = CodeEditingController();
  final FocusNode _editorFocusNode = FocusNode();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final TextEditingController _findCtrl = TextEditingController();
  final FocusNode _findFocusNode = FocusNode();
  final TextEditingController _replaceCtrl = TextEditingController();
  final TextEditingController _commitCtrl = TextEditingController();
  final ScrollController _diffScrollCtrl = SmoothScrollController();

  String? _lastSyncedFileUri;
  String? _selectedDiffUri;
  final List<String> _openFileTabs = [];
  bool _previewMode = true;
  bool _editMode = false;
  bool _fileFindOpen = false;
  bool _workspaceGrepMode = false;
  String? _filenameSearchWorkspaceUri;
  bool _filenameSearching = false;
  int _workspaceSearchRequest = 0;
  (AgyController, int, String?, String?)? _fileSearchScope;
  bool _grepSearching = false;
  List<WorkspaceGrepHit> _grepHits = const [];
  String? _splitFileUri;
  String _splitFileContent = '';
  bool _splitTerminalMode = false;
  String? _secondaryTerminalId;
  int _terminalViewRevision = 0;
  bool _showReviewSidebar = true;
  int _swarmSubTab = 0; // 0 = Account Cluster, 1 = Swarm Board
  bool _expandAllDiffHunks = false;
  int? _selectedTurnStepIndex; // null = All Changes
  final Set<String> _collapsedDiffUris = {};
  final Map<String, _ReviewDiffSnapshot> _acceptedDiffsByUri = {};
  GlobalKey<VirtualizedReviewDiffListState> _reviewListKey = GlobalKey();
  (AgyController, int, String?, String?)? _reviewScope;
  static const _diffCacheMaxEntries = 64;
  static const _diffCacheMaxBytes = 8 * 1024 * 1024;
  static const _diffStatsMaxEntries = 2048;
  static const _visibleDiffMaxEntries = 16;
  static const _visibleDiffMaxBytes = 8 * 1024 * 1024;
  static const _diffConcurrency = 2;
  final _diffCache = <String, _ReviewDiffCacheEntry>{};
  final _diffStatsCache =
      <String, ({_ReviewDiffSnapshot snapshot, int added, int removed})>{};
  final _diffStatsJobs = <String, _ReviewDiffSnapshot>{};
  final _runningDiffStatsUris = <String>{};
  final _oversizedStatsUris = <String>{};
  ({String? cascadeId, int added, int removed})? _lastStableOverviewTotals;
  final _addedLinesCache =
      <String, ({_ReviewDiffSnapshot snapshot, Set<int> lines})>{};
  final _reviewImageCache = _ReviewImageCache();
  int _diffCacheBytes = 0;
  List<FileDiffItem>? _diffInputs;
  bool _asyncDiffsFitInCache = true;
  final _visibleDiffs = <String, _ReviewDiffCacheEntry>{};
  int _visibleDiffBytes = 0;
  final _diffJobs = <String, _ReviewDiffCacheEntry>{};
  final _runningDiffUris = <String>{};
  // Avoid recomputing evicted results on every frame of the same view.
  final _reviewDiffRequests = <String>{};
  final _oversizedDiffUris = <String>{};
  bool _reviewVisibilityCheckScheduled = false;
  String? _notebookJson;
  List<dynamic> _notebookCells = const [];
  Object? _notebookError;
  ChatDraftTarget? _fileCommentTarget;
  ChatDraftTarget? _reviewCommentTarget;
  bool _subagentsExpanded = false;
  bool _sideQuestionsExpanded = true;
  bool _sideQuestionsShowAll = false;
  bool _bgTasksExpanded = false;
  bool _bgTasksShowAll = false;
  bool _goalsExpanded = false;
  bool _artifactsExpanded = false;
  bool _artifactsShowAll = false;
  List<({String path, String branch})> _worktrees = const [];
  String? _worktreesRepoPath;
  bool _loadingWorktrees = false;
  int _worktreesRequest = 0;
  List<({String name, bool isCurrent})> _gitBranches = const [];
  List<({String hash, String subject, String author, String when})> _gitCommits = const [];
  bool _gitMetaRequested = false;
  int _gitMetaRequest = 0;
  String? _gitInlineDiffPath;
  String _gitInlineDiffOrig = '';
  String _gitInlineDiffMod = '';
  ComputedDiff? _gitInlineDiff;
  String? _gitInlineDiffMessage;
  int _gitInlineDiffRequest = 0;
  _GitScope? _gitScope;
  Object? _gitActionRequest;
  bool get _gitBusy => _gitActionRequest != null;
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
      _resetWorkspaceSearch();
    }
    if (widget.activeTab != oldWidget.activeTab ||
        widget.controller != oldWidget.controller) {
      _terminalViewRevision++;
      _clearVisibleDiffs();
      _diffJobs.clear();
      _diffStatsJobs.clear();
      _reviewDiffRequests.clear();
      _oversizedDiffUris.clear();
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
    _editorCtrl.dispose();
    _editorFocusNode.dispose();
    _searchCtrl.dispose();
    _searchFocusNode.dispose();
    _findCtrl.dispose();
    _findFocusNode.dispose();
    _replaceCtrl.dispose();
    _commitCtrl.dispose();
    _diffScrollCtrl.dispose();
    super.dispose();
  }

  void _update(VoidCallback update) => setState(() {
    final turn = _selectedTurnStepIndex;
    update();
    if (widget.activeTab != InspectorTab.diffs) return;
    if (turn != _selectedTurnStepIndex) {
      _diffJobs.clear();
      _reviewDiffRequests.clear();
    } else {
      _diffJobs.removeWhere((uri, _) => _collapsedDiffUris.contains(uri));
      _reviewDiffRequests.removeWhere(_collapsedDiffUris.contains);
    }
  });

  void _onWorkspaceChanged() {
    if (!mounted) return;
    _syncScopes();
    _syncOpenedFileIntoEditor();
  }

  void _syncScopes() {
    final ctrl = widget.controller;
    if (_gitScope?.matches(ctrl) != true) {
      _gitScope = _GitScope(ctrl);
      _gitActionRequest = null;
      _invalidateGitInlineDiff();
      _gitCommits = const [];
      _gitBranches = const [];
      _gitMetaRequested = false;
      _gitMetaRequest++;
      _worktreesRequest++;
      _worktreesRepoPath = null;
      _worktrees = const [];
      _loadingWorktrees = false;
      _commitCtrl.clear();
    }
    final searchScope = _currentFileSearchScope(ctrl);
    if (_fileSearchScope != searchScope) {
      _fileSearchScope = searchScope;
      _resetWorkspaceSearch();
    }
    _syncReviewScope();
  }

  bool _isGitScopeCurrent(_GitScope scope) =>
      mounted && identical(_gitScope, scope) && scope.matches(widget.controller);

  Future<void> _withGitAction(
    _GitScope scope,
    Future<void> Function(bool Function() isCurrent) action,
  ) async {
    if (!_isGitScopeCurrent(scope) || _gitBusy) return;
    final request = Object();
    setState(() => _gitActionRequest = request);
    bool isCurrent() =>
        identical(_gitActionRequest, request) && _isGitScopeCurrent(scope);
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
      _selectedTurnStepIndex = null;
      _selectedDiffUri = null;
      _collapsedDiffUris.clear();
      _acceptedDiffsByUri.clear();
      _clearDiffCache();
      _reviewListKey = GlobalKey();
    }
    final diffs = ctrl.activeDiffs;
    if (identical(diffs, _diffInputs)) return;
    final previousDiffs = _diffInputs;
    _diffInputs = diffs;
    final snapshots = {for (final diff in diffs) diff.uri: _snapshotOf(diff)};
    for (final uri in _diffCache.keys.toList()) {
      if (_diffCache[uri]!.snapshot != snapshots[uri]) _removeCachedDiff(uri);
    }
    for (final uri in _visibleDiffs.keys.toList()) {
      if (_visibleDiffs[uri]!.snapshot != snapshots[uri]) {
        _removeVisibleDiff(uri);
      }
    }
    _diffJobs.removeWhere((uri, entry) => entry.snapshot != snapshots[uri]);
    _diffStatsCache.removeWhere((uri, entry) => entry.snapshot != snapshots[uri]);
    _diffStatsJobs.removeWhere((uri, snap) => snap != snapshots[uri]);
    _addedLinesCache.removeWhere((uri, entry) => entry.snapshot != snapshots[uri]);
    for (final diff in previousDiffs ?? const <FileDiffItem>[]) {
      if (_snapshotOf(diff) == snapshots[diff.uri]) continue;
      _reviewDiffRequests.remove(diff.uri);
      _oversizedDiffUris.remove(diff.uri);
      _oversizedStatsUris.remove(diff.uri);
    }
    _acceptedDiffsByUri.removeWhere((uri, snapshot) {
      if (snapshot == snapshots[uri]) return false;
      _collapsedDiffUris.remove(uri);
      return true;
    });

    // Keep large results out of the main cache when the full set won't fit.
    _asyncDiffsFitInCache = snapshots.length <= _diffCacheMaxEntries;
    if (_asyncDiffsFitInCache) {
      var bytes = 0;
      for (final entry in snapshots.entries) {
        bytes +=
            _diffCache[entry.key]?.bytes ??
            _estimatedDiffBytes(entry.key, entry.value);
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
    _lastStableOverviewTotals = null;
    _addedLinesCache.clear();
    _clearVisibleDiffs();
    _diffJobs.clear();
    _reviewDiffRequests.clear();
    _oversizedDiffUris.clear();
    _reviewImageCache.clear();
    _diffCacheBytes = 0;
    _diffInputs = null;
  }

  void _clearRenderCaches() {
    _clearDiffCache();
    _editorCtrl.clearRenderCache();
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

  void _ensureEditorSynced(AgyController ctrl) {
    final uri = ctrl.openedFileUri;
    final lang = uri != null ? languageFromPath(fileUriToPath(uri)) : '';
    if (_editorCtrl.language != lang) _editorCtrl.language = lang;
    if (_editorCtrl.text != ctrl.openedFileContent) {
      _editorCtrl.text = ctrl.openedFileContent;
    }
  }

  void _syncOpenedFileIntoEditor({bool notify = true}) {
    final ctrl = widget.controller;
    final uri = ctrl.openedFileUri;
    if (_lastSyncedFileUri == uri &&
        (ctrl.openedFileDirty ||
            !_editMode ||
            _editorCtrl.text == ctrl.openedFileContent)) {
      return;
    }
    if (uri == null) _openFileTabs.remove(_lastSyncedFileUri);
    _lastSyncedFileUri = uri;
    if (_editMode || uri == null) {
      _ensureEditorSynced(ctrl);
    }
    if (uri != null && uri.isNotEmpty && !_openFileTabs.contains(uri)) {
      _openFileTabs.add(uri);
      if (_openFileTabs.length > 12) {
        final clean = _openFileTabs.indexWhere(
          (tab) => tab != uri && !ctrl.isFileDirty(tab),
        );
        if (clean >= 0) _openFileTabs.removeAt(clean);
      }
    }
    if (notify && mounted) {
      setState(() {});
    }
  }

  RenderViewport? _reviewViewport() {
    RenderViewport? viewport;
    void findViewport(RenderObject object) {
      if (object is RenderViewport) {
        viewport = object;
      } else if (viewport == null) {
        object.visitChildren(findViewport);
      }
    }

    final renderObject = _reviewListKey.currentContext?.findRenderObject();
    if (renderObject != null) findViewport(renderObject);
    return viewport;
  }

  void _scrollToDiffFile(String uri) {
    final list = _reviewListKey.currentWidget as VirtualizedReviewDiffList?;
    if (list == null) return;
    final pathKey = _reviewPathKey(fileUriToPath(uri));
    var index = list.files.indexWhere(
      (file) => _reviewPathKey(file.filePath) == pathKey,
    );
    if (index < 0) return;

    final view = _reviewViewport();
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
    final pathKey = _reviewPathKey(fileUriToPath(uri));
    final diff = widget.controller.activeDiffs
        .where((diff) => _reviewPathKey(fileUriToPath(diff.uri)) == pathKey)
        .firstOrNull;
    if (diff == null) return;
    if (_selectedTurnStepIndex != null &&
        !_collectReviewTurns(widget.controller).any(
          (turn) =>
              turn.stepIndex == _selectedTurnStepIndex &&
              turn.fileUris.contains(pathKey),
        )) {
      _selectedTurnStepIndex = null;
    }
    _selectedDiffUri = diff.uri;
    _collapsedDiffUris.remove(diff.uri);
    _reviewDiffRequests.remove(diff.uri);
    final scope = _reviewScope;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          _reviewScope == scope &&
          widget.activeTab == InspectorTab.diffs &&
          widget.focusDiffUri == uri) {
        _scrollToDiffFile(diff.uri);
      }
    });
  }

  ComputedDiff? _cachedDiffOrScheduleAsync(
    FileDiffItem d, {
    bool schedule = true,
  }) {
    if (widget.controller.isInTray) return null;
    final snapshot = _snapshotOf(d);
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
        _asyncInspectorDiffThreshold;
    if (isLarge &&
        (!schedule ||
            _diffJobs[d.uri]?.snapshot == snapshot ||
            _oversizedDiffUris.contains(d.uri))) {
      return null;
    }
    final entry = _ReviewDiffCacheEntry(
      snapshot,
      _estimatedDiffBytes(d.uri, snapshot),
    );
    if (!isLarge) {
      entry.diff = computeUnifiedDiff(snapshot.original, snapshot.modified);
      _storeDiff(d.uri, entry, overflow: false);
      _recordDiffStats(d.uri, snapshot, entry.diff!.addedCount, entry.diff!.removedCount);
      return entry.diff;
    }
    if (entry.bytes > _visibleDiffMaxBytes) {
      _oversizedDiffUris.add(d.uri);
      return null;
    }
    _diffJobs[d.uri] = entry;
    _pumpDiffQueue();
    return null;
  }

  void _storeDiff(
    String uri,
    _ReviewDiffCacheEntry entry, {
    required bool overflow,
  }) {
    if (overflow) {
      _removeVisibleDiff(uri);
      final selectedBytes = _visibleDiffs[_selectedDiffUri]?.bytes ?? 0;
      if (selectedBytes + entry.bytes > _visibleDiffMaxBytes) return;
      while (_visibleDiffs.length >= _visibleDiffMaxEntries ||
          _visibleDiffBytes + entry.bytes > _visibleDiffMaxBytes) {
        final oldest = _visibleDiffs.keys
            .firstWhere((key) => key != _selectedDiffUri);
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
      final next = _diffJobs.entries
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

  Future<void> _runDiffJob(String uri, _ReviewDiffCacheEntry entry) async {
    try {
      try {
        final compute = widget.debugComputeReviewDiff ?? _computeInspectorDiff;
        final snapshot = entry.snapshot;
        entry.diff = await compute(snapshot.original, snapshot.modified);
      } catch (error, stack) {
        reportCaughtError('REVIEW_DIFF', error, stack);
        entry.failed = true;
      }
      if (mounted &&
          !widget.controller.isInTray &&
          identical(_diffJobs[uri], entry)) {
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
      if (identical(_diffJobs[uri], entry)) _diffJobs.remove(uri);
      _runningDiffUris.remove(uri);
      _pumpDiffQueue();
    }
  }

  void _recordDiffStats(
    String uri,
    _ReviewDiffSnapshot snapshot,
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

  /// Lightweight `(added, removed)` lookup for Overview that never evicts or
  /// re-queues heavy `ComputedDiff` rows, eliminating random Review count jumps.
  ({int added, int removed})? _diffStatsOrScheduleAsync(FileDiffItem d) {
    if (widget.controller.isInTray) return null;
    final snapshot = _snapshotOf(d);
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
        _asyncInspectorDiffThreshold;
    if (!isLarge) {
      final diff = computeUnifiedDiff(snapshot.original, snapshot.modified);
      _recordDiffStats(d.uri, snapshot, diff.addedCount, diff.removedCount);
      return (added: diff.addedCount, removed: diff.removedCount);
    }
    if (_oversizedStatsUris.contains(d.uri)) {
      return (added: 0, removed: 0);
    }
    if (_estimatedDiffBytes(d.uri, snapshot) > _visibleDiffMaxBytes * 2) {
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
    _ReviewDiffSnapshot snapshot,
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

  bool _diffFailed(String uri) =>
      (_visibleDiffs[uri] ?? _diffCache[uri])?.failed ?? false;

  Future<void> _pickFolder() async {
    final uri = await FilePicker.pickDirectory(dialogTitle: 'Select workspace folder');
    if (uri != null) {
      await widget.controller.openWorkspace(uri.toString());
    }
  }

  Future<void> _showFileContextMenu(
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
    _terminalViewRevision++;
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
                  child: _InspectorOverviewTab(ctrl, this),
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
                  InspectorTab.overview => _InspectorOverviewTab(ctrl, this),
                  InspectorTab.swarm => _buildSwarmOrClusterTab(context, ctrl),
                  InspectorTab.files => Focus(
                    canRequestFocus: false,
                    onKeyEvent: (_, event) {
                      if (event is KeyDownEvent &&
                          _editorFocusNode.hasFocus &&
                          isCodeInputFocusExit(event)) {
                        _editorFocusNode.nextFocus();
                        return KeyEventResult.handled;
                      }
                      return KeyEventResult.ignored;
                    },
                    child: _InspectorFilesTab(ctrl, this),
                  ),
                  InspectorTab.diffs => _InspectorReviewTab(ctrl, this),
                  InspectorTab.git => _InspectorGitTab(ctrl, this),
                  InspectorTab.terminal => _InspectorTerminalTab(
                    ctrl,
                    this,
                    _terminalViewRevision,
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

  (AgyController, int, String?, String?) _currentFileSearchScope(AgyController ctrl) =>
      (ctrl, ctrl.workspaceGeneration, ctrl.settings.activeWorkspaceUri, ctrl.currentDirUri);

  void _resetWorkspaceSearch() {
    _workspaceSearchRequest++;
    _filenameSearchWorkspaceUri = null;
    _filenameSearching = false;
    _grepHits = const [];
    _grepSearching = false;
  }

  bool _isCurrentWorkspaceSearch(
    int request,
    (AgyController, int, String?, String?) scope,
  ) => mounted &&
      widget.activeTab == InspectorTab.files &&
      _workspaceSearchRequest == request &&
      _currentFileSearchScope(widget.controller) == scope;

  Future<void> _runWorkspaceSearch(AgyController ctrl, String query) async {
    final q = query.trim();
    final scope = _currentFileSearchScope(ctrl);
    setState(_resetWorkspaceSearch);
    final request = _workspaceSearchRequest;
    if (!_workspaceGrepMode) {
      setState(() {
        _filenameSearchWorkspaceUri = q.isEmpty
            ? null
            : ctrl.settings.activeWorkspaceUri;
        _filenameSearching = _filenameSearchWorkspaceUri != null;
      });
      await ctrl.searchFilesInWorkspace(q);
      if (!_isCurrentWorkspaceSearch(request, scope)) return;
      setState(() => _filenameSearching = false);
      return;
    }
    final wsUri = ctrl.settings.activeWorkspaceUri ?? ctrl.currentDirUri;
    if (wsUri == null || q.isEmpty) return;
    setState(() => _grepSearching = true);
    final hits = await grepWorkspaceFiles(
      fileUriToPath(wsUri), q,
      isCurrent: () => _isCurrentWorkspaceSearch(request, scope),
    );
    if (!_isCurrentWorkspaceSearch(request, scope) || _searchCtrl.text.trim() != q) return;
    setState(() {
      _grepHits = hits;
      _grepSearching = false;
    });
  }

  Future<void> _runSymbolLookup(
    BuildContext context,
    AgyController ctrl, {
    required bool definitionsOnly,
  }) async {
    final scope = _currentFileSearchScope(ctrl);
    setState(_resetWorkspaceSearch);
    final request = _workspaceSearchRequest;
    final sel = _editMode
        ? _editorCtrl.selection
        : const TextSelection.collapsed(offset: -1);
    var symbol = (_editMode &&
            sel.isValid &&
            !sel.isCollapsed &&
            sel.start >= 0 &&
            sel.end <= _editorCtrl.text.length)
        ? _editorCtrl.text.substring(sel.start, sel.end).trim()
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
    if (symbol.isEmpty || !_isCurrentWorkspaceSearch(request, scope)) return;
    final wsUri = ctrl.settings.activeWorkspaceUri ?? ctrl.currentDirUri;
    if (wsUri == null) return;
    setState(() {
      _workspaceGrepMode = true;
      _searchCtrl.text = symbol;
      _grepSearching = true;
    });
    final hits = await grepWorkspaceFiles(
      fileUriToPath(wsUri),
      symbol,
      definitionsOnly: definitionsOnly,
      isCurrent: () => _isCurrentWorkspaceSearch(request, scope),
    );
    if (!_isCurrentWorkspaceSearch(request, scope) || _searchCtrl.text != symbol) return;
    setState(() {
      _grepHits = hits;
      _grepSearching = false;
    });
    if (definitionsOnly && hits.length == 1) {
      await ctrl.openFile('${pathToFileUri(hits.first.filePath)}#L${hits.first.lineNumber}');
    }
  }

  void _replaceInFile({required bool all}) {
    _ensureEditorSynced(widget.controller);
    final find = _editorCtrl.searchPattern;
    if (find == null) return;
    final rep = _replaceCtrl.text;
    final cur = _editorCtrl.text;
    final next = all ? cur.replaceAll(find, rep) : cur.replaceFirst(find, rep);
    if (next != cur) {
      _editorCtrl.text = next;
      widget.controller.updateOpenedFileContent(next);
      setState(() {});
    }
  }

  void _openFileFind() {
    setState(() => _fileFindOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _fileFindOpen && widget.activeTab == InspectorTab.files) {
        _findFocusNode.requestFocus();
      }
    });
  }

  Future<void> _compareFileConflict(AgyController ctrl) async {
    final conflict = ctrl.openedFileConflict;
    final uri = ctrl.openedFileUri;
    if (conflict == null || uri == null) return;
    final disk = conflict.disk;
    final binary = disk != null && AgyController.isLikelyBinaryBytes(disk);
    final original = disk == null || binary
        ? ''
        : utf8.decode(disk, allowMalformed: true);
    final modified = ctrl.openedFileContent;
    final diff = binary ? null : _computeInspectorDiff(original, modified);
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

  Widget _buildFilenameSearchResults(AgyController ctrl, String workspaceUri) {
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

  Widget _buildImagePreview(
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

  Widget _buildBinaryFileCard(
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

  Set<int> _addedLinesForUri(AgyController ctrl, String uri) {
    final norm = _reviewPathKey(fileUriToPath(uri));
    final match = ctrl.activeDiffs
        .where((d) => _reviewPathKey(fileUriToPath(d.uri)) == norm)
        .firstOrNull;
    if (match == null) return const {};
    final snapshot = _snapshotOf(match);
    final hit = _addedLinesCache[match.uri];
    if (hit != null && hit.snapshot == snapshot) return hit.lines;
    final diff = _cachedDiffOrScheduleAsync(match);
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

  Widget _buildRichFilePreview(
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
        return _NotebookCell(
          cell: cell,
          codeFontSize: codeFontSize,
          onOpenFile: widget.controller.openFile,
        );
      },
    );
  }

  String _relativeDirFor(String uri, AgyController ctrl) {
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
      if (_reviewPathKey(rel).startsWith(_reviewPathKey(prefix))) {
        rel = rel.substring(prefix.length);
      }
    }
    final parts = rel.split('/').where((s) => s.isNotEmpty).toList();
    if (parts.length <= 1) return '';
    return parts.sublist(0, parts.length - 1).join('/');
  }

  List<({int stepIndex, String label, Set<String> fileUris})> _collectReviewTurns(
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
        curFiles.add(_reviewPathKey(fileUriToPath(s.fileUri!)));
      }
    }
    flush();
    return turns;
  }

  Future<void> _showQuickCommitDialog(
    BuildContext context,
    AgyController ctrl,
  ) async {
    final scope = _gitScope!;
    if (!scope.matches(ctrl) || !_isGitScopeCurrent(scope) || _gitBusy) return;
    final initialDraft = _commitCtrl.text;
    final msgCtrl = TextEditingController(text: initialDraft);
    var generating = false;
    var committing = false;
    String? commitError;

    Future<void> generate(BuildContext dialog, StateSetter update) async {
      if (!ctrl.serverStatus.isRunning) return;
      await _withGitAction(scope, (isCurrent) async {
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
      if (!_isGitScopeCurrent(scope)) {
        Navigator.of(dialog).pop();
        return;
      }
      final message = msgCtrl.text.trim();
      if (message.isEmpty || !ctrl.serverStatus.isRunning) return;
      await _withGitAction(scope, (isCurrent) async {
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
          if (_commitCtrl.text == initialDraft) _commitCtrl.clear();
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

  Future<void> _loadGitWorktrees(
    _GitScope scope,
    String repoPath, {
    bool force = false,
  }) async {
    if (!_isGitScopeCurrent(scope) ||
        repoPath.isEmpty ||
        repoPath != scope.controller.vcsState.repoPath ||
        (!force && (_loadingWorktrees || _worktreesRepoPath == repoPath))) {
      return;
    }
    final request = ++_worktreesRequest;
    _worktreesRepoPath = repoPath;
    _loadingWorktrees = true;
    try {
      final res = await Process.run(
        'git',
        ['worktree', 'list', '--porcelain'],
        workingDirectory: fileUriToPath(repoPath),
      );
      if (res.exitCode != 0 ||
          !_isGitScopeCurrent(scope) ||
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
      setState(() => _worktrees = parsed);
    } catch (e) {
      reportCaughtError('GIT_WORKTREES', e, null, 'DEBUG');
    } finally {
      if (request == _worktreesRequest) _loadingWorktrees = false;
    }
  }

  Future<void> _createWorktreeDialog(
    BuildContext context,
    _GitScope scope,
    String repoPath,
  ) async {
    final ctrl = scope.controller;
    if (!_isGitScopeCurrent(scope) ||
        _gitBusy ||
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
        !_isGitScopeCurrent(scope) ||
        branch == null ||
        branch.isEmpty ||
        ctrl.vcsState.repoPath != repoPath) {
      return;
    }
    final root = fileUriToPath(repoPath);
    final safeDir = branch.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final targetDir = p.join(p.dirname(root), '${p.basename(root)}-$safeDir');
    await _withGitAction(scope, (isCurrent) async {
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
          await _loadGitWorktrees(scope, repoPath, force: true);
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

  Future<void> _refreshGitMeta(_GitScope scope) async {
    if (!_isGitScopeCurrent(scope)) return;
    _gitMetaRequested = true;
    final request = ++_gitMetaRequest;
    final ctrl = scope.controller;

    bool isCurrent() =>
        _isGitScopeCurrent(scope) && request == _gitMetaRequest;
    try {
      final branches = await ctrl.gitListBranches();
      if (!isCurrent()) return;
      final commits = await ctrl.gitLog(limit: 12);
      if (!isCurrent()) return;
      setState(() {
        _gitBranches = branches;
        _gitCommits = commits;
      });
    } catch (error) {
      reportCaughtError('GIT_META', error, null, 'DEBUG');
    }
  }

  Future<void> _runGitAction(
    BuildContext context,
    _GitScope scope,
    String label,
    Future<({bool ok, String output})> Function(bool Function() isCurrent) run,
  ) => _withGitAction(scope, (isCurrent) async {
    ({bool ok, String output}) result;
    try {
      result = await run(isCurrent);
    } catch (error) {
      result = (ok: false, output: error.toString());
    }
    if (!isCurrent()) return;
    await _refreshGitMeta(scope);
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

  void _invalidateGitInlineDiff() {
    _gitInlineDiffRequest++;
    _gitInlineDiffPath = null;
    _gitInlineDiffOrig = '';
    _gitInlineDiffMod = '';
    _gitInlineDiff = null;
    _gitInlineDiffMessage = null;
  }

  Future<void> _openGitInlineDiff(
    _GitScope scope,
    VcsState snapshot,
    VcsChangeItem change,
  ) async {
    if (!_isGitScopeCurrent(scope) || _gitBusy) return;
    final request = ++_gitInlineDiffRequest;
    final ctrl = scope.controller;
    ({List<int>? original, List<int>? modified})? contents;
    try {
      contents = await ctrl.gitChangeDiff(snapshot, change);
    } on FileSystemException catch (error) {
      reportCaughtError('GIT_INLINE_DIFF', error, null, 'DEBUG');
    }
    if (!_isGitScopeCurrent(scope) || request != _gitInlineDiffRequest) {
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
        computed = await _computeInspectorDiff(original, modified);
      } catch (error, stack) {
        reportCaughtError('GIT_INLINE_DIFF', error, stack);
      }
      if (!_isGitScopeCurrent(scope) ||
          request != _gitInlineDiffRequest ||
          !ctrl.isCurrentVcsSnapshot(snapshot)) {
        return;
      }
    }
    setState(() {
      _gitInlineDiffPath = change.path;
      _gitInlineDiffMessage = contents == null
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
      _gitInlineDiffOrig = original;
      _gitInlineDiffMod = modified;
      _gitInlineDiff = computed;
    });
  }

  Future<void> _showCreateBranchDialog(
    BuildContext context,
    _GitScope scope,
  ) async {
    if (!_isGitScopeCurrent(scope) || _gitBusy) return;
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
      await _runGitAction(
        context,
        scope,
        'Create branch $name',
        (_) => scope.controller.gitCreateBranch(name),
      );
    }
  }
}

class _InspectorTerminalTab extends StatelessWidget {
  const _InspectorTerminalTab(this.ctrl, this.state, this.revision);

  final AgyController ctrl;
  final _InspectorPanelState state;
  final int revision;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      ctrl.terminalChanges,
      ctrl.serverChanges,
      ctrl.settingsChanges,
    ]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final terms = ctrl.terminals;
    final active = ctrl.activeTerminal;
    final otherTerms = terms.where((t) => t.terminalId != active?.terminalId);
    final secondary = state._splitTerminalMode
        ? otherTerms
                  .where((t) => t.terminalId == state._secondaryTerminalId)
                  .firstOrNull ??
              otherTerms.firstOrNull
        : null;
    final generation = ctrl.terminalGeneration;

    bool canSend(String id) =>
        state.mounted &&
        state.widget.activeTab == InspectorTab.terminal &&
        (state.widget.isTerminalVisible?.call() ?? true) &&
        identical(state.widget.controller, ctrl) &&
        state._terminalViewRevision == revision &&
        ctrl.terminalGeneration == generation &&
        ctrl.activeTerminalId == active?.terminalId &&
        ctrl.canSendTerminalInput(id);

    void send(String id, String input) {
      if (canSend(id)) ctrl.sendTerminalInput(id, input);
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Column(
        children: [
          _toolbar(
            context,
            terms,
            active,
            secondary,
            otherTerms.firstOrNull,
            canSend,
            send,
          ),
          const SizedBox(height: 8),
          Expanded(
            child: active == null
                ? Material(
                    color: scheme.surfaceContainerLowest,
                    borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          'Tap New to open an interactive ANSI PTY terminal',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    ),
                  )
                : Row(
                    children: [
                      Expanded(
                        child: AnsiTerminalView(
                          key: ValueKey((ctrl, generation, active.terminalId)),
                          output: active.output,
                          fontSize: ctrl.settings.codeFontSize - 0.5,
                          onSendInput: (seq) => send(active.terminalId, seq),
                        ),
                      ),
                      if (secondary != null) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: AnsiTerminalView(
                            key: ValueKey((
                              ctrl,
                              generation,
                              secondary.terminalId,
                            )),
                            output: secondary.output,
                            fontSize: ctrl.settings.codeFontSize - 0.5,
                            onSendInput: (seq) =>
                                send(secondary.terminalId, seq),
                          ),
                        ),
                      ],
                    ],
                  ),
          ),
          if (active != null) ...[
            const SizedBox(height: 8),
            _TerminalCommandField(
              key: ValueKey((ctrl, generation, active.terminalId)),
              controller: ctrl,
              terminalId: active.terminalId,
              canSend: () => canSend(active.terminalId),
            ),
          ],
        ],
      ),
    );
  }

  Widget _toolbar(
    BuildContext context,
    List<TerminalSession> terms,
    TerminalSession? active,
    TerminalSession? secondary,
    TerminalSession? firstOther,
    bool Function(String) canSend,
    void Function(String, String) send,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final labelStyle = theme.textTheme.labelMedium;
    final lineHeight = MediaQuery.textScalerOf(context)
        .scale(labelStyle?.fontSize ?? 12) *
        (labelStyle?.height ?? 1.33);
    return Row(
      children: [
        FilledButton.tonalIcon(
          onPressed: ctrl.serverStatus.isRunning ? ctrl.createTerminal : null,
          icon: const Icon(Icons.add_rounded, size: 16),
          label: const Text('New'),
          style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: SizedBox(
            height: lineHeight + 20,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: terms.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (context, i) {
                final t = terms[i];
                return InputChip(
                  visualDensity: VisualDensity.compact,
                  selected: t.terminalId == active?.terminalId,
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 180),
                    child: Text(
                      t.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: labelStyle,
                    ),
                  ),
                  tooltip: t.title,
                  onSelected: (_) {
                    if (t.terminalId != active?.terminalId) {
                      state._update(() {
                        state._terminalViewRevision++;
                        state._secondaryTerminalId =
                            t.terminalId == secondary?.terminalId
                            ? active?.terminalId
                            : secondary?.terminalId;
                      });
                    }
                    ctrl.selectTerminal(t.terminalId);
                  },
                  onDeleted: () => ctrl.closeTerminal(t.terminalId),
                );
              },
            ),
          ),
        ),
        if (terms.length >= 2)
          IconButton(
            tooltip: state._splitTerminalMode
                ? 'Single terminal'
                : 'Split terminals',
            visualDensity: VisualDensity.compact,
            onPressed: () => state._update(() {
              state._terminalViewRevision++;
              state._splitTerminalMode = !state._splitTerminalMode;
              if (state._splitTerminalMode) {
                state._secondaryTerminalId = firstOther?.terminalId;
              }
            }),
            icon: Icon(
              Icons.vertical_split_outlined,
              size: 17,
              color: state._splitTerminalMode ? scheme.primary : null,
            ),
          ),
        if (active != null)
          IconButton(
            tooltip: 'Send Ctrl+C',
            visualDensity: VisualDensity.compact,
            onPressed: canSend(active.terminalId)
                ? () => send(active.terminalId, '\x03')
                : null,
            icon: const Icon(Icons.stop_circle_outlined, size: 18),
          ),
      ],
    );
  }
}

class _TerminalCommandField extends StatefulWidget {
  const _TerminalCommandField({
    super.key,
    required this.controller,
    required this.terminalId,
    required this.canSend,
  });

  final AgyController controller;
  final String terminalId;
  final bool Function() canSend;

  @override
  State<_TerminalCommandField> createState() => _TerminalCommandFieldState();
}

class _TerminalCommandFieldState extends State<_TerminalCommandField> {
  late final _input = TextEditingController(
    text: widget.controller.terminalDraft(widget.terminalId),
  );

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _send() {
    final text = _input.text;
    if (text.isEmpty || !widget.canSend()) return;
    widget.controller.setTerminalDraft(widget.terminalId, '');
    _input.clear();
    widget.controller.sendTerminalInput(widget.terminalId, '$text\r\n');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = widget.canSend();
    return Material(
      color: scheme.surface,
      borderRadius: BorderRadius.circular(999),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 2, 6, 2),
        child: Row(
          children: [
            Text(
              '>',
              style: TextStyle(
                fontFamily: kCodeFontFamily,
                fontWeight: FontWeight.w700,
                color: scheme.primary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _input,
                enabled: enabled,
                onChanged: (text) {
                  if (widget.canSend()) {
                    widget.controller.setTerminalDraft(widget.terminalId, text);
                  }
                },
                onSubmitted: (_) => _send(),
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: widget.controller.settings.codeFontSize - 0.5,
                ),
                decoration: const InputDecoration(
                  hintText: 'Run command or click terminal above for direct TTY…',
                  border: InputBorder.none,
                  isDense: true,
                ),
              ),
            ),
            IconButton(
              tooltip: 'Run command',
              visualDensity: VisualDensity.compact,
              onPressed: enabled ? _send : null,
              icon: const Icon(Icons.arrow_upward_rounded, size: 18),
            ),
          ],
        ),
      ),
    );
  }
}
