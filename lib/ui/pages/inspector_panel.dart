import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/rendering.dart'
    show RenderBox, RenderObject, RenderViewport;
import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/controllers/workspace.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration;
import '../widgets/account_harness_panel.dart';
import '../widgets/ansi_terminal_view.dart';
import '../widgets/code_syntax.dart';
import '../widgets/dialog_lifecycle.dart';
import '../widgets/editor_tools.dart';
import '../widgets/file_icon.dart';
import '../widgets/plugin_chat_widgets.dart';
import '../widgets/sidecar_panel.dart';
import '../widgets/swarm_panel.dart';
import 'inspector/background_tasks.dart';
import 'inspector/diff_store.dart';
import 'inspector/files.dart';
import 'inspector/git.dart';
import 'inspector/git_actions.dart';
import 'inspector/memrova.dart';
import 'inspector/navigation.dart';
import 'inspector/overview.dart';
import 'inspector/previews.dart';
import 'inspector/review.dart';
import 'inspector/review_cache.dart';
import 'inspector/terminal.dart';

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
    this.focusedBackgroundTaskId,
    this.focusedMcpApp,
    this.isExpandedWidth = false,
    this.onToggleExpandWidth,
    this.onOpenPlugins,
    this.onOpenPlugin,
    this.onOpenSideQuestion,
    this.onNewSideQuestion,
    this.onOpenBackgroundTask,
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
  final String? focusedBackgroundTaskId;
  final FocusedMcpApp? focusedMcpApp;
  final bool isExpandedWidth;
  final VoidCallback? onToggleExpandWidth;
  final VoidCallback? onOpenPlugins;
  final ValueChanged<String>? onOpenPlugin;
  final ValueChanged<String>? onOpenSideQuestion;
  final VoidCallback? onNewSideQuestion;
  final ValueChanged<String?>? onOpenBackgroundTask;
  final bool Function()? isTerminalVisible;
  @visibleForTesting
  final Future<ComputedDiff> Function(String, String)? debugComputeReviewDiff;

  @override
  State<InspectorPanel> createState() => _InspectorPanelState();

  @visibleForTesting
  static ({int entries, int bytes}) debugDiffCacheStats(
    State<InspectorPanel> state,
  ) {
    return (state as _InspectorPanelState).diffs.cacheStats;
  }

  @visibleForTesting
  static ({int entries, int bytes, int queued, int running})
  debugReviewDiffStats(State<InspectorPanel> state) {
    return (state as _InspectorPanelState).diffs.jobStats;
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
  void Function(String? taskId)? get onOpenBackgroundTask =>
      widget.onOpenBackgroundTask;
  @override
  bool Function()? get isTerminalVisible => widget.isTerminalVisible;
  @override
  AgyController get controller => widget.controller;
  @override
  InspectorTab get activeTab => widget.activeTab;
  // Keep editor and review state when AnimatedSwitcher unmounts a tab.

  String? _lastSyncedFileUri;
  String? _editorSyncedUri;
  int _fileViewRevision = 0;
  int _tabKeepAliveEpoch = 0;

  bool _filenameSearching = false;

  (AgyController, int, String?, String?)? _fileSearchScope;
  (AgyController, int, String?, String?, String?, String?)? _terminalScope;

  int _swarmSubTab = 0; // 0 = Account Cluster, 1 = Swarm Board
  String? _selectedBackgroundTaskId;
  (AgyController, int, String?)? _bgTaskScope;

  @override
  late final git = InspectorGitActions(
    readController: () => widget.controller,
    isMounted: () => mounted,
    updatePanel: setState,
  );

  @override
  late final previews = FilePreviews(() => widget.controller);

  @override
  late final diffs = ReviewDiffStore(
    readController: () => widget.controller,
    isMounted: () => mounted,
    showsDiffs: () => _showsDiffs,
    showsOverview: () => widget.activeTab == InspectorTab.overview,
    readDiffComputer: () => widget.debugComputeReviewDiff,
    onChanged: () => setState(() {}),
  );

  bool get _showsDiffs => switch (widget.activeTab) {
    InspectorTab.diffs || InspectorTab.overview || InspectorTab.files => true,
    _ => false,
  };

  @override
  void initState() {
    super.initState();
    widget.controller.workspaceChanges.addListener(_onWorkspaceChanged);
    widget.controller.settingsChanges.addListener(_syncScopes);
    widget.controller.conversationChanges.addListener(_onConversationChanged);
    widget.controller.cacheEvictionSignal.addListener(_clearRenderCaches);
    _syncScopes();
    _syncOpenedFileIntoEditor(notify: false);
    _focusRequestedDiff();
  }

  @override
  void didUpdateWidget(covariant InspectorPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.focusedBackgroundTaskId != oldWidget.focusedBackgroundTaskId) {
      _selectedBackgroundTaskId = null;
    }
    if (widget.controller != oldWidget.controller) {
      oldWidget.controller.workspaceChanges.removeListener(_onWorkspaceChanged);
      oldWidget.controller.settingsChanges.removeListener(_syncScopes);
      oldWidget.controller.conversationChanges.removeListener(
        _onConversationChanged,
      );
      oldWidget.controller.cacheEvictionSignal.removeListener(
        _clearRenderCaches,
      );
      widget.controller.workspaceChanges.addListener(_onWorkspaceChanged);
      widget.controller.settingsChanges.addListener(_syncScopes);
      widget.controller.conversationChanges.addListener(_onConversationChanged);
      widget.controller.cacheEvictionSignal.addListener(_clearRenderCaches);
    }
    final tabChangedToTerminal =
        widget.activeTab != oldWidget.activeTab &&
        widget.activeTab == InspectorTab.terminal;
    final prevTerminalScope = _terminalScope;
    _syncScopes();
    if (widget.controller != oldWidget.controller) {
      _lastSyncedFileUri = null;
      _editorSyncedUri = null;
      _syncOpenedFileIntoEditor(notify: false);
    }
    if (widget.activeTab != oldWidget.activeTab &&
        oldWidget.activeTab == InspectorTab.files) {
      resetWorkspaceSearch();
    }
    if (widget.activeTab != oldWidget.activeTab ||
        widget.controller != oldWidget.controller) {
      terminalViewRevision++;
      _fileViewRevision++;
      diffs.resetVisibleJobs();
      if (tabChangedToTerminal && prevTerminalScope == _terminalScope) {
        _refreshTerminalTab();
      }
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
    widget.controller.conversationChanges.removeListener(
      _onConversationChanged,
    );
    widget.controller.cacheEvictionSignal.removeListener(_clearRenderCaches);
    diffs.clear();
    editorCtrl.dispose();
    editorFocusNode.dispose();
    searchCtrl.dispose();
    searchFocusNode.dispose();
    findCtrl.dispose();
    findFocusNode.dispose();
    replaceCtrl.dispose();
    terminalSearchRequests.dispose();
    git.dispose();
    diffScrollCtrl.dispose();
    super.dispose();
  }

  @override
  void updatePanel(VoidCallback update) => setState(() {
    final turn = diffs.selectedTurnStepIndex;
    update();
    if (widget.activeTab != InspectorTab.diffs) return;
    diffs.pruneJobs(turn);
  });

  void _onWorkspaceChanged() {
    if (!mounted) return;
    _syncScopes();
    _syncOpenedFileIntoEditor();
  }

  void _onConversationChanged() {
    if (!mounted) return;
    final nextBgScope = (
      widget.controller,
      widget.controller.serverContext,
      widget.controller.activeCascadeId,
    );
    if (_bgTaskScope != nextBgScope) {
      _bgTaskScope = nextBgScope;
      if (_selectedBackgroundTaskId != null) {
        setState(() => _selectedBackgroundTaskId = null);
      }
    }
    diffs.syncScope();
    _syncTerminalScope();
  }

  (AgyController, int, String?, String?, String?, String?) _currentTerminalScope(
    AgyController ctrl,
  ) => (
    ctrl,
    ctrl.serverContext,
    ctrl.activeRemoteId,
    ctrl.activeCascadeId,
    ctrl.activeConversationSummary?.projectId ?? ctrl.draftProject?.id,
    ctrl.settings.activeWorkspaceUri,
  );

  void _syncTerminalScope() {
    final next = _currentTerminalScope(widget.controller);
    if (_terminalScope == next) return;
    _terminalScope = next;
    if (widget.activeTab == InspectorTab.terminal) {
      _refreshTerminalTab();
    }
  }

  void _syncScopes() {
    final ctrl = widget.controller;
    git.syncScope(ctrl);
    final searchScope = currentFileSearchScope(ctrl);
    if (_fileSearchScope != searchScope) {
      _fileSearchScope = searchScope;
      resetWorkspaceSearch();
    }
    diffs.syncScope();
    _syncTerminalScope();
  }

  void _clearRenderCaches() {
    diffs.clear();
    editorCtrl.clearRenderCache();
    previews.clear();
    _tabKeepAliveEpoch++;
  }

  @override
  void ensureEditorSynced(AgyController ctrl, {bool preserveDirty = false}) {
    final uri = ctrl.openedFileUri;
    final lang = uri != null ? languageFromPath(fileUriToPath(uri)) : '';
    if (editorCtrl.language != lang) editorCtrl.language = lang;
    syncFileEditorText(
      editorCtrl,
      ctrl.openedFileContent,
      sameFile: _editorSyncedUri == uri,
      preserveDirty: preserveDirty,
    );
    _editorSyncedUri = uri;
  }

  void _syncOpenedFileIntoEditor({bool notify = true}) {
    final ctrl = widget.controller;
    final uri = ctrl.openedFileUri;
    if (_lastSyncedFileUri == uri &&
        (!editMode || editorCtrl.text == ctrl.openedFileContent)) {
      return;
    }
    if (uri == null) openFileTabs.remove(_lastSyncedFileUri);
    if (editMode || uri == null) {
      ensureEditorSynced(ctrl, preserveDirty: ctrl.openedFileDirty);
    } else {
      _editorSyncedUri = null;
    }
    _lastSyncedFileUri = uri;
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

    final renderObject = diffs.reviewListKey.currentContext?.findRenderObject();
    if (renderObject != null) findViewport(renderObject);
    return viewport;
  }

  @override
  void scrollToDiffFile(String uri) {
    diffs.reviewListKey.currentState?.scrollToFile(
      uri,
      filePath: fileUriToPath(uri),
    );
  }

  void _focusRequestedDiff() {
    final uri = widget.focusDiffUri;
    if (uri == null || widget.activeTab != InspectorTab.diffs) return;
    final pathKey = reviewPathKey(fileUriToPath(uri));
    final diff = widget.controller.activeDiffs
        .where((diff) => reviewPathKey(fileUriToPath(diff.uri)) == pathKey)
        .firstOrNull;
    if (diff == null) return;
    if (diffs.selectedTurnStepIndex != null &&
        !collectReviewTurns(widget.controller).any(
          (turn) =>
              turn.stepIndex == diffs.selectedTurnStepIndex &&
              turn.fileUris.contains(pathKey),
        )) {
      diffs.selectedTurnStepIndex = null;
    }
    diffs.selectedDiffUri = diff.uri;
    diffs.collapsedDiffUris.remove(diff.uri);
    diffs.allowRetry(diff.uri);
    final scope = diffs.scope;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          diffs.scope == scope &&
          widget.activeTab == InspectorTab.diffs &&
          widget.focusDiffUri == uri) {
        scrollToDiffFile(diff.uri);
      }
    });
  }

  @override
  Future<void> pickFolder() async {
    final uri = await FilePicker.pickDirectory(
      dialogTitle: context.tr('Select workspace folder'),
    );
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
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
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
                    ? context.tr('Open')
                    : expanded
                    ? context.tr('Collapse folder')
                    : context.tr('Expand folder'),
              ),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'copy_path',
          child: Row(
            children: [
              Icon(Symbols.content_copy_rounded, size: 15),
              SizedBox(width: 8),
              Text(context.tr('Copy Path')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'reveal',
          child: Row(
            children: [
              Icon(Symbols.open_in_new_rounded, size: 15),
              SizedBox(width: 8),
              Text(context.tr('Reveal in Explorer')),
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
          SnackBar(
            content: Text(context.tr('Path copied to clipboard')),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } else if (action == 'reveal') {
      try {
        await revealPathInFileManager(fsPath, isDirectory: entry.isDirectory);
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
    _fileViewRevision++;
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
            elevation: 4,
            shadowColor: scheme.shadow.withValues(alpha: 0.28),
            shape: RoundedRectangleBorder(
              borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
              side: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: 0.5),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                OverviewCardHeader(
                  hiddenSections: hiddenOverviewSections,
                  onToggleSection: (id) => setState(() {
                    if (!hiddenOverviewSections.remove(id)) {
                      hiddenOverviewSections.add(id);
                    }
                  }),
                ),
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
      borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
      clipBehavior: Clip.hardEdge,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(context, ctrl),
          Expanded(
            child: _InspectorTabSwitcher(
              activeTab: widget.activeTab,
              scopeKey: (
                ctrl,
                ctrl.serverContext,
                ctrl.activeCascadeId,
                _tabKeepAliveEpoch,
              ),
              builder: (tab) => _buildTabBody(context, ctrl, tab),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTabBody(
    BuildContext context,
    AgyController ctrl,
    InspectorTab tab,
  ) => switch (tab) {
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
    InspectorTab.git => InspectorGitTab(ctrl, git),
    InspectorTab.terminal => InspectorTerminalTab(
      ctrl,
      this,
      terminalViewRevision,
    ),
    InspectorTab.backgroundTasks => InspectorBackgroundTasksTab(
      controller: ctrl,
      focusedTaskId:
          _selectedBackgroundTaskId ?? widget.focusedBackgroundTaskId,
      onTaskSelected: (taskId) {
        if (_selectedBackgroundTaskId != taskId && mounted) {
          setState(() => _selectedBackgroundTaskId = taskId);
        }
      },
    ),
    InspectorTab.sidecars => NativeSidecarsPanel(
      controller: ctrl,
      focusedSidecarId: widget.focusedSidecarId,
      focusedViewPath: widget.focusedViewPath,
      focusedMcpApp: widget.focusedMcpApp,
      onOpenPlugin: widget.onOpenPlugin,
    ),
    InspectorTab.memrova => InspectorMemrovaTab(controller: ctrl),
  };

  Widget _buildSwarmOrClusterTab(BuildContext context, AgyController ctrl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
          child: ExpressiveSlidingToggle<int>(
            corner: ExpressiveShape.small,
            options: [
              ExpressiveToggleOption(
                value: 0,
                label: context.tr('Account Cluster'),
                icon: Symbols.memory_rounded,
              ),
              ExpressiveToggleOption(
                value: 1,
                label: context.tr('Swarm Board'),
                icon: Symbols.hub_rounded,
              ),
            ],
            selected: _swarmSubTab,
            onSelected: (index) => setState(() => _swarmSubTab = index),
          ),
        ),
        Expanded(
          child: ExpressiveFadeSlideSwitcher(
            duration: ExpressiveMotion.durationFast,
            slideOffset: const Offset(0, 0.014),
            child: _swarmSubTab == 0
                ? KeyedSubtree(
                    key: const ValueKey('swarm-sub-cluster'),
                    child: AccountHarnessPanel(controller: ctrl),
                  )
                : KeyedSubtree(
                    key: const ValueKey('swarm-sub-board'),
                    child: SwarmPanel(controller: ctrl),
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildHeader(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final (tabIcon, tabLabel) = switch (widget.activeTab) {
      InspectorTab.overview => (Symbols.dashboard_rounded, context.tr('Overview')),
      InspectorTab.swarm => (Symbols.hub_rounded, context.tr('Cluster & Swarm')),
      InspectorTab.files => (Symbols.folder_rounded, context.tr('Files')),
      InspectorTab.diffs => (Symbols.difference_rounded, context.tr('Review')),
      InspectorTab.git => (Symbols.commit_rounded, 'Git'),
      InspectorTab.terminal => (Symbols.terminal_rounded, context.tr('Terminal')),
      InspectorTab.backgroundTasks => (
        Symbols.terminal_rounded,
        context.tr('Background Task Output'),
      ),
      InspectorTab.sidecars => (Symbols.devices_other_rounded, context.tr('Sidecars')),
      InspectorTab.memrova => (Symbols.neurology_rounded, 'Memrova'),
    };

    final isFileOrReview =
        widget.activeTab == InspectorTab.files ||
        widget.activeTab == InspectorTab.diffs;
    final isBackgroundTasks = widget.activeTab == InspectorTab.backgroundTasks;

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 5, 4),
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
                            icon: Symbols.folder_rounded,
                            label: context.tr('Files'),
                            selected: widget.activeTab == InspectorTab.files,
                            tooltip: ctrl.openedFileUri == null
                                ? null
                                : context.tr(
                                    'Ctrl+Shift+Tab moves focus out of the editor',
                                  ),
                            onTap: () =>
                                widget.onTabChanged(InspectorTab.files),
                          ),
                        ),
                      ),
                      Flexible(
                        child: _headerTabPill(
                          context,
                          icon: Symbols.difference_rounded,
                          label: context.tr('Review'),
                          selected: widget.activeTab == InspectorTab.diffs,
                          onTap: () {
                            ctrl.refreshActiveDiffs();
                            widget.onTabChanged(InspectorTab.diffs);
                          },
                        ),
                      ),
                    ],
                  )
                : isBackgroundTasks
                ? ListenableBuilder(
                    listenable: ctrl.conversationChanges,
                    builder: (context, _) {
                      final activeBgTask = resolveSelectedBackgroundTask(
                        ctrl.activeBackgroundTasks,
                        _selectedBackgroundTaskId ??
                            widget.focusedBackgroundTaskId,
                      );
                      return Align(
                        alignment: Alignment.centerLeft,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 320),
                          child: Material(
                            color: scheme.surfaceContainerHigh,
                            borderRadius: ExpressiveShape.radius(
                              ExpressiveShape.full,
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                spacing: 6,
                                children: [
                                  Icon(
                                    activeBgTask?.isTimer == true
                                        ? Symbols.timer_rounded
                                        : (activeBgTask?.isFailed == true
                                              ? Symbols.cancel_rounded
                                              : Symbols.terminal_rounded),
                                    size: 15,
                                    color: activeBgTask?.isFailed == true
                                        ? scheme.error
                                        : scheme.onSurfaceVariant,
                                  ),
                                  Flexible(
                                    child: Text(
                                      activeBgTask?.displayTitle ??
                                          context.tr('Background Tasks'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelMedium
                                          ?.copyWith(
                                            color: scheme.onSurface,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  )
                : Row(
                    children: [
                      Icon(tabIcon, size: 16, color: scheme.onSurfaceVariant),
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
                  ? context.tr('Restore panel width')
                  : context.tr('Expand panel'),
              visualDensity: VisualDensity.compact,
              onPressed: widget.onToggleExpandWidth,
              icon: Icon(
                widget.isExpandedWidth
                    ? Symbols.close_fullscreen_rounded
                    : Symbols.open_in_full_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
            ),
          IconButton(
            tooltip: context.tr('Close panel'),
            visualDensity: VisualDensity.compact,
            onPressed: _closeInspector,
            icon: Icon(
              Symbols.close_rounded,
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
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(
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
  (AgyController, int, String?, String?) currentFileSearchScope(
    AgyController ctrl,
  ) => (
    ctrl,
    ctrl.workspaceGeneration,
    ctrl.activeVcsWorkspaceUri,
    ctrl.activeIsCloud ? ctrl.activeCascadeId : ctrl.currentDirUri,
  );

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
  ) =>
      mounted &&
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
            : ctrl.activeVcsWorkspaceUri;
        _filenameSearching = filenameSearchWorkspaceUri != null;
      });
      await ctrl.searchFilesInWorkspace(q);
      if (!isCurrentWorkspaceSearch(request, scope)) return;
      setState(() => _filenameSearching = false);
      return;
    }
    if (ctrl.activeIsCloud) return;
    final wsUri = ctrl.settings.activeWorkspaceUri ?? ctrl.currentDirUri;
    if (wsUri == null || q.isEmpty) return;
    setState(() => grepSearching = true);
    final hits = await grepWorkspaceFiles(
      fileUriToPath(wsUri),
      q,
      isCurrent: () => isCurrentWorkspaceSearch(request, scope),
    );
    if (!isCurrentWorkspaceSearch(request, scope) ||
        searchCtrl.text.trim() != q) {
      return;
    }
    setState(() {
      grepHits = hits;
      grepSearching = false;
    });
  }

  ({int line, int column})? _editorCursorPosition() {
    if (!editMode) return null;
    final sel = editorCtrl.selection;
    if (!sel.isValid || sel.baseOffset < 0) return null;
    final text = editorCtrl.text;
    final offset = sel.baseOffset.clamp(0, text.length);
    var line = 0;
    var lastNewline = -1;
    for (var i = 0; i < offset; i++) {
      if (text.codeUnitAt(i) == 0x0A) {
        line++;
        lastNewline = i;
      }
    }
    return (line: line, column: offset - lastNewline - 1);
  }

  @override
  Future<void> runSymbolHover(BuildContext context, AgyController ctrl) async {
    final openedUri = ctrl.openedFileUri;
    if (openedUri == null || openedUri.isEmpty) return;
    final pos = _editorCursorPosition() ?? (line: 0, column: 0);
    final hover = await ctrl.lspGetHover(
      fileUri: openedUri,
      line: pos.line,
      column: pos.column,
    );
    if (!context.mounted) return;
    if (hover == null || hover.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.tr('No hover information available at cursor.')),
        ),
      );
      return;
    }
    await showManagedDialog<void>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: Text(dCtx.tr('Hover info')),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: SelectableText(hover.contents),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dCtx).pop(),
            child: Text(dCtx.tr('Close')),
          ),
        ],
      ),
    );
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
    final openedUri = ctrl.openedFileUri;
    final cursorPos = _editorCursorPosition();
    if (openedUri != null && openedUri.isNotEmpty && cursorPos != null) {
      final List<LspLocation> lspLocations;
      if (definitionsOnly) {
        lspLocations = await ctrl.lspGetDefinition(
          fileUri: openedUri,
          line: cursorPos.line,
          column: cursorPos.column,
        );
      } else {
        final refs = await ctrl.lspGetReferences(
          fileUri: openedUri,
          line: cursorPos.line,
          column: cursorPos.column,
        );
        lspLocations = refs.locations;
      }
      if (!isCurrentWorkspaceSearch(request, scope)) return;
      if (lspLocations.isNotEmpty) {
        if (definitionsOnly && lspLocations.length == 1) {
          final target = lspLocations.first;
          await ctrl.openFile('${target.uri}#L${target.lineNumber}');
          return;
        }
        final wsUri = ctrl.settings.activeWorkspaceUri ?? ctrl.currentDirUri;
        final wsPath = wsUri != null ? fileUriToPath(wsUri) : '';
        final converted = lspLocations.map((loc) {
          final fsPath = fileUriToPath(loc.uri);
          final rel = wsPath.isNotEmpty && fsPath.startsWith(wsPath)
              ? p.relative(fsPath, from: wsPath)
              : loc.displayName;
          return WorkspaceGrepHit(
            filePath: fsPath,
            relativePath: rel,
            lineNumber: loc.lineNumber,
            lineText: loc.linePreview.isNotEmpty
                ? loc.linePreview
                : '${loc.displayName}:${loc.lineNumber}',
          );
        }).toList();
        setState(() {
          workspaceGrepMode = true;
          grepHits = converted;
          grepSearching = false;
        });
        return;
      }
    }
    final sel = editMode
        ? editorCtrl.selection
        : const TextSelection.collapsed(offset: -1);
    var symbol =
        (editMode &&
            sel.isValid &&
            !sel.isCollapsed &&
            sel.start >= 0 &&
            sel.end <= editorCtrl.text.length)
        ? editorCtrl.text.substring(sel.start, sel.end).trim()
        : '';
    if (symbol.isEmpty) {
      if (!context.mounted) return;
      final symCtrl = TextEditingController();
      final res = await showManagedDialog<String>(
        context: context,
        builder: (dCtx) => AlertDialog(
          title: Text(definitionsOnly ? dCtx.tr('Go to Definition') : dCtx.tr('Find References')),
          content: TextField(
            controller: symCtrl,
            autofocus: true,
            onSubmitted: (v) => Navigator.of(dCtx).pop(v.trim()),
            decoration: agyFieldDecoration(dCtx, hintText: dCtx.tr('Symbol name…')),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dCtx).pop(),
              child: Text(dCtx.tr('Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dCtx).pop(symCtrl.text.trim()),
              child: Text(dCtx.tr('Search')),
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
    if (!isCurrentWorkspaceSearch(request, scope) ||
        searchCtrl.text != symbol) {
      return;
    }
    setState(() {
      grepHits = hits;
      grepSearching = false;
    });
    if (definitionsOnly && hits.length == 1) {
      await ctrl.openFile(
        '${pathToFileUri(hits.first.filePath)}#L${hits.first.lineNumber}',
      );
    }
  }

  @override
  void replaceInFile({required bool all}) {
    if (widget.controller.openedFileReadOnlyEncoding) return;
    ensureEditorSynced(
      widget.controller,
      preserveDirty: editMode && widget.controller.openedFileDirty,
    );
    final pattern = editorCtrl.searchPattern;
    if (pattern == null) return;
    final rep = replaceCtrl.text;
    final value = editorCtrl.value;
    final cur = value.text;
    final sel = value.selection;
    if (all) {
      final next = cur.replaceAll(pattern, rep);
      if (next == cur) return;
      final clampedSel = sel.isValid
          ? TextSelection(
              baseOffset: sel.baseOffset.clamp(0, next.length),
              extentOffset: sel.extentOffset.clamp(0, next.length),
            )
          : TextSelection.collapsed(offset: next.length);
      editorCtrl.value = value.copyWith(
        text: next,
        selection: clampedSel,
        composing: TextRange.empty,
      );
      widget.controller.updateOpenedFileContent(next);
      setState(() {});
      return;
    }
    final matches = pattern.allMatches(cur).toList();
    if (matches.isEmpty) return;
    final anchor = sel.isValid && sel.start >= 0 ? sel.start : 0;
    Match target = matches.first;
    final exactSelected = sel.isValid && !sel.isCollapsed
        ? matches
              .where((m) => m.start == sel.start && m.end == sel.end)
              .firstOrNull
        : null;
    if (exactSelected != null) {
      target = exactSelected;
    } else {
      for (final m in matches) {
        if (m.start >= anchor) {
          target = m;
          break;
        }
      }
    }
    final next = cur.replaceRange(target.start, target.end, rep);
    final afterReplace = target.start + rep.length;
    final nextMatches = buildEditorSearchRegex(
      editorCtrl.searchQuery,
      caseSensitive: editorCtrl.searchCaseSensitive,
      wholeWord: editorCtrl.searchWholeWord,
    ).allMatches(next).toList();
    TextSelection nextSel;
    if (nextMatches.isEmpty) {
      nextSel = TextSelection.collapsed(offset: afterReplace);
    } else {
      Match follow = nextMatches.first;
      for (final m in nextMatches) {
        if (m.start >= afterReplace) {
          follow = m;
          break;
        }
      }
      nextSel = TextSelection(
        baseOffset: follow.start,
        extentOffset: follow.end,
      );
    }
    editorCtrl.value = value.copyWith(
      text: next,
      selection: nextSel,
      composing: TextRange.empty,
    );
    widget.controller.updateOpenedFileContent(next);
    setState(() {});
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
    final generation = ctrl.workspaceGeneration;
    final fileViewRevision = _fileViewRevision;
    final request = ctrl.fileOpenRequest;
    final revision = ctrl.fileEditRevision(uri);
    final disk = conflict.disk;
    final binary = disk != null && AgyController.isLikelyBinaryBytes(disk);
    final decoded = WorkspaceController.decodeFileContent(binary ? null : disk);
    final original = decoded.text;
    final modified = ctrl.openedFileContent;
    final diff = binary ? null : computeInspectorDiff(original, modified);
    final keepEdits = await showManagedDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.tr('File changed on disk')),
        content: SizedBox(
          width: 540,
          height: 330,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                binary
                    ? context.tr('The disk version is binary. Your edits are still open.')
                    : decoded.readOnlyEncoding
                    ? context.tr('The disk version is not UTF-8. Your edits are still open.')
                    : disk == null
                    ? context.tr('The file was removed. Your edits are still open.')
                    : context.tr('Removed lines are from disk. Added lines are from your editor.'),
              ),
              const SizedBox(height: 8),
              if (!binary)
                Expanded(
                  child: FutureBuilder<ComputedDiff>(
                    future: diff,
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return Center(
                          child: Text(context.tr('Could not compute diff.')),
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
            onPressed: () => Navigator.pop(context),
            child: Text(context.tr('Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.tr('Use disk version')),
          ),
          FilledButton(
            onPressed: binary || decoded.readOnlyEncoding
                ? null
                : () => Navigator.pop(context, true),
            child: Text(context.tr('Allow replacing disk version')),
          ),
        ],
      ),
    );
    if (!mounted ||
        _fileViewRevision != fileViewRevision ||
        !identical(widget.controller, ctrl) ||
        ctrl.workspaceGeneration != generation ||
        ctrl.fileOpenRequest != request ||
        ctrl.openedFileUri != uri ||
        ctrl.fileEditRevision(uri) != revision ||
        ctrl.openedFileConflict != conflict) {
      return;
    }
    if (keepEdits == true) {
      ctrl.keepOpenedFileEditsAfterComparison(uri, conflict);
    } else if (keepEdits == false) {
      await ctrl.discardOpenedFileEdits();
    }
  }

  @override
  Widget buildFilenameSearchResults(AgyController ctrl, String workspaceUri) {
    if (_filenameSearching) {
      return const Center(child: CircularProgressIndicator());
    }
    final workspacePath = fileUriToPath(workspaceUri);
    final rawResults = ctrl.searchResults
        .where((raw) => fileUriToPath(raw).isNotEmpty)
        .toList();
    if (workspacePath.isEmpty || rawResults.isEmpty) {
      return Center(child: Text(context.tr('No matching files')));
    }
    final isPosixRemote = ctrl.activeIsCloud || workspacePath.startsWith('/');
    return ListView.builder(
      padding: const EdgeInsets.all(6),
      itemCount: rawResults.length,
      itemBuilder: (context, index) {
        final raw = rawResults[index];
        final resultPath = fileUriToPath(raw);
        final path = isPosixRemote
            ? (p.posix.isAbsolute(resultPath)
                  ? resultPath
                  : p.posix.join(workspacePath, resultPath))
            : (p.isAbsolute(resultPath)
                  ? resultPath
                  : p.join(workspacePath, resultPath));
        final uri = raw.startsWith('file://')
            ? raw
            : (isPosixRemote
                  ? Uri(scheme: 'file', path: path).toString()
                  : pathToFileUri(path));
        final relPath = isPosixRemote
            ? p.posix.relative(path, from: workspacePath)
            : p.relative(path, from: workspacePath);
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
                        isPosixRemote ? p.posix.basename(path) : p.basename(path),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                      Text(
                        relPath,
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

  final Map<(String, String?), String> _relativeDirCache = {};

  @override
  String relativeDirFor(String uri, AgyController ctrl) {
    final wsUri = ctrl.activeVcsWorkspaceUri;
    final key = (uri, wsUri);
    final cached = _relativeDirCache[key];
    if (cached != null) return cached;
    if (_relativeDirCache.length >= 512) {
      _relativeDirCache.clear();
    }
    final fsPath = fileUriToPath(uri);
    var rel = Platform.isWindows ? fsPath.replaceAll('\\', '/') : fsPath;
    var insideWorkspace = false;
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
        insideWorkspace = true;
      }
    }
    if (!insideWorkspace) {
      final home =
          Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        final normHome = Platform.isWindows ? home.replaceAll('\\', '/') : home;
        final homePrefix = normHome.endsWith('/') ? normHome : '$normHome/';
        if (reviewPathKey(rel).startsWith(reviewPathKey(homePrefix))) {
          rel = '~/${rel.substring(homePrefix.length)}';
        }
      }
    }
    final parts = rel.split('/').where((s) => s.isNotEmpty).toList();
    if (parts.length <= 1) return _relativeDirCache[key] = '';
    final dirParts = parts.sublist(0, parts.length - 1);
    final result = !insideWorkspace && dirParts.length > 3
        ? '${dirParts.first}/…/${dirParts.sublist(dirParts.length - 2).join('/')}'
        : dirParts.join('/');
    return _relativeDirCache[key] = result;
  }

  static final _reviewTurnWhitespaceRe = RegExp(r'\s+');
  List<ChatStep>? _cachedReviewTurnSteps;
  String? _cachedReviewTurnLang;
  List<({int stepIndex, String label, Set<String> fileUris})>
  _cachedReviewTurns = const [];

  @override
  List<({int stepIndex, String label, Set<String> fileUris})>
  collectReviewTurns(AgyController ctrl) {
    final steps = ctrl.activeSteps;
    final lang = context.uiLanguage;
    if (identical(steps, _cachedReviewTurnSteps) &&
        lang == _cachedReviewTurnLang) {
      return _cachedReviewTurns;
    }
    final turns = <({int stepIndex, String label, Set<String> fileUris})>[];
    int? curStepIdx;
    String curLabel = '';
    Set<String> curFiles = {};

    void flush() {
      if (curStepIdx != null && curFiles.isNotEmpty) {
        turns.add((stepIndex: curStepIdx, label: curLabel, fileUris: curFiles));
      }
    }

    for (final s in steps) {
      if (s.kind == ChatStepKind.userInput) {
        flush();
        curStepIdx = s.index;
        final raw = s.displayUserText
            .replaceAll(_reviewTurnWhitespaceRe, ' ')
            .trim();
        curLabel = raw.isEmpty
            ? context.tr('Turn {0}', [turns.length + 1])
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
    _cachedReviewTurnSteps = steps;
    _cachedReviewTurnLang = lang;
    _cachedReviewTurns = List.unmodifiable(turns);
    return _cachedReviewTurns;
  }
}

/// Spring-driven inspector tab switcher:
/// - Keeps [InspectorTab.diffs] alive in [Offstage] + muted [TickerMode] once
///   visited (evicted on conversation/server scope change or cache clear) so
///   switching Review -> Files -> Review is instantaneous with zero sliver
///   re-inflation.
/// - Uses a subtle spring slide during tab switches, with zero `Opacity`
///   (`saveLayer`) at rest or on initial panel open.
class _InspectorTabSwitcher extends StatefulWidget {
  const _InspectorTabSwitcher({
    required this.activeTab,
    required this.scopeKey,
    required this.builder,
  });

  final InspectorTab activeTab;
  final Object scopeKey;
  final Widget Function(InspectorTab tab) builder;

  @override
  State<_InspectorTabSwitcher> createState() => _InspectorTabSwitcherState();
}

class _InspectorTabSwitcherState extends State<_InspectorTabSwitcher>
    with SingleTickerProviderStateMixin {
  late InspectorTab _to = widget.activeTab;
  InspectorTab? _from;
  late final AnimationController _t = AnimationController.unbounded(
    vsync: this,
    value: 1.0,
  );
  final Set<InspectorTab> _keptTabs = {};
  final Map<InspectorTab, Widget> _cachedWidgets = {};

  static bool _shouldKeepAlive(InspectorTab tab) => switch (tab) {
    InspectorTab.diffs ||
    InspectorTab.files ||
    InspectorTab.git ||
    InspectorTab.memrova ||
    InspectorTab.backgroundTasks ||
    InspectorTab.swarm => true,
    _ => false,
  };

  Widget _widgetFor(InspectorTab tab, {required bool refresh}) {
    if (!refresh) {
      final cached = _cachedWidgets[tab];
      if (cached != null) return cached;
    }
    final built = widget.builder(tab);
    if (_shouldKeepAlive(tab)) {
      _cachedWidgets[tab] = built;
    }
    return built;
  }

  @override
  void initState() {
    super.initState();
    if (_shouldKeepAlive(widget.activeTab)) {
      _keptTabs.add(widget.activeTab);
    }
  }

  @override
  void didUpdateWidget(covariant _InspectorTabSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.scopeKey != oldWidget.scopeKey) {
      _keptTabs.clear();
      _cachedWidgets.clear();
    }
    if (_shouldKeepAlive(widget.activeTab)) {
      _keptTabs.add(widget.activeTab);
    }
    if (widget.activeTab == _to) return;

    if (MediaQuery.disableAnimationsOf(context)) {
      _from = null;
      _to = widget.activeTab;
      _t.stop();
      _t.value = 1.0;
      return;
    }

    _from = _to;
    _to = widget.activeTab;
    _t.value = 0.0;
    ExpressiveMotion.springTo(
      _t,
      1.0,
      spring: ExpressiveMotion.effectsDefault,
      snapToEnd: true,
    ).whenComplete(() {
      if (mounted && _from != null) {
        setState(() => _from = null);
      }
    });
  }

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  Widget _buildTabSlot({
    required InspectorTab tab,
    required bool isActive,
    required bool isVisible,
    required bool animateIn,
    required Animation<Offset> incomingSlide,
    required Color surface,
  }) => KeyedSubtree(
    key: ValueKey(tab),
    child: Offstage(
      offstage: !isVisible,
      child: TickerMode(
        enabled: isActive,
        child: ExcludeFocus(
          excluding: !isActive,
          child: ExcludeSemantics(
            excluding: !isActive,
            child: IgnorePointer(
              ignoring: !isActive,
              child: SlideTransition(
                position: animateIn
                    ? incomingSlide
                    : const AlwaysStoppedAnimation<Offset>(Offset.zero),
                child: ColoredBox(
                  color: surface,
                  child: _widgetFor(tab, refresh: isActive),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final from = _from;
    final animating = from != null && _t.isAnimating;
    final surface = Theme.of(context).colorScheme.surface;

    final incomingSlide = _t.drive(
      Tween<Offset>(begin: const Offset(0, 0.012), end: Offset.zero),
    );

    final backgroundTabs = <InspectorTab>[
      for (final tab in _keptTabs)
        if (tab != _to) tab,
      if (animating && from != _to && !_keptTabs.contains(from)) from,
    ];

    return Stack(
      fit: StackFit.expand,
      children: [
        for (final tab in backgroundTabs)
          _buildTabSlot(
            tab: tab,
            isActive: false,
            isVisible: animating && tab == from,
            animateIn: false,
            incomingSlide: incomingSlide,
            surface: surface,
          ),
        _buildTabSlot(
          tab: _to,
          isActive: true,
          isVisible: true,
          animateIn: animating,
          incomingSlide: incomingSlide,
          surface: surface,
        ),
      ],
    );
  }
}
