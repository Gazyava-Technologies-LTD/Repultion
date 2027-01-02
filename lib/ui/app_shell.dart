import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import '../l10n/strings.dart';
import '../core/agy_controller.dart';
import '../core/diag_reporter.dart';
import '../core/models.dart';
import 'pages/inspector/review_cache.dart' show warmSharedInspectorDiffs;
import 'pages/inspector_panel.dart';
import 'pages/settings_page.dart';
import 'theme.dart' show agyFieldDecoration;
import 'widgets/app_update_dialog.dart';
import 'widgets/command_palette_dialog.dart';
import 'widgets/create_project_dialog.dart';
import 'widgets/dialog_lifecycle.dart';
import 'widgets/split_chat_pane.dart';

import 'shell/navigation.dart';
import 'shell/layout.dart';
import 'shell/banners.dart';
import 'shell/workspace.dart';
import 'shell/sidebar/sidebar.dart';

/// Desktop shell with a collapsible sidebar, chat, and optional auxiliary panes.
class AgyAppShell extends StatefulWidget {
  const AgyAppShell({
    super.key,
    required this.controller,
    this.onRootShellBuild,
    this.debugAllowAutoUpdatePrompt = false,
  });

  final AgyController controller;

  @visibleForTesting
  final VoidCallback? onRootShellBuild;

  @visibleForTesting
  final bool debugAllowAutoUpdatePrompt;

  @override
  State<AgyAppShell> createState() => _AgyAppShellState();
}

class _InspectorResizeIntent extends Intent {
  const _InspectorResizeIntent(this.delta);

  final double delta;
}

class _AgyAppShellState extends State<AgyAppShell> with ShellNavigation {
  static const _sidebarWidth = 278.0;
  static const _chatMin = 270.0;
  static const _panelMin = 340.0;
  static const _splitGap = 8.0;
  static const _handleWidth = 12.0;

  FocusNode? _focusBeforeSidebarSearch;


  bool _clearingFocusedMcpApp = false;

  @override
  String mcpAppSessionKey(AgyController ctrl) =>
      '${ctrl.activeAccount.id}|${ctrl.serverStatus.baseUrl ?? ''}|${ctrl.serverStatus.port}|${ctrl.serverStatus.pid ?? ''}';

  // Null follows the available space until the user chooses a layout.
  bool? _sidebarCollapsedPreference;

  late final ValueNotifier<double?> _inspectorWidthNotifier = ValueNotifier(
    widget.controller.inspectorWidth,
  );
  final ValueNotifier<({bool hover, bool dragging, bool focused})>
  _inspectorHandleNotifier = ValueNotifier((
    hover: false,
    dragging: false,
    focused: false,
  ));

  double? _lastLayoutWidth;
  double? _inspectorWidthBeforeDrag;
  bool? _inspectorExpandedBeforeDrag;
  int _lastConversationSwitchEpoch = 0;
  List<FileDiffItem>? _lastWarmedDiffs;
  bool _autoUpdatePromptScheduled = false;

  @override
  void initState() {
    super.initState();
    _lastConversationSwitchEpoch = widget.controller.conversationSwitchEpoch;
    widget.controller.settingsChanges.addListener(_syncInspectorWidth);
    widget.controller.mainConversationChanges.addListener(
      _onMainConversationChanged,
    );
    widget.controller.workspaceChanges.addListener(_maybeWarmActiveDiffs);
    widget.controller.appUpdater.addListener(_maybeAutoPromptUpdate);
    _maybeWarmActiveDiffs();
    _maybeAutoPromptUpdate();
  }

  @override
  void didUpdateWidget(covariant AgyAppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.settingsChanges.removeListener(_syncInspectorWidth);
      oldWidget.controller.mainConversationChanges.removeListener(
        _onMainConversationChanged,
      );
      oldWidget.controller.workspaceChanges.removeListener(
        _maybeWarmActiveDiffs,
      );
      oldWidget.controller.appUpdater.removeListener(_maybeAutoPromptUpdate);
      widget.controller.settingsChanges.addListener(_syncInspectorWidth);
      widget.controller.mainConversationChanges.addListener(
        _onMainConversationChanged,
      );
      widget.controller.workspaceChanges.addListener(_maybeWarmActiveDiffs);
      widget.controller.appUpdater.addListener(_maybeAutoPromptUpdate);
      _lastConversationSwitchEpoch = widget.controller.conversationSwitchEpoch;
      _lastWarmedDiffs = null;
      _syncInspectorWidth();
      _maybeWarmActiveDiffs();
      _maybeAutoPromptUpdate();
    }
  }

  void _maybeAutoPromptUpdate() {
    if (!widget.debugAllowAutoUpdatePrompt &&
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    if (_autoUpdatePromptScheduled || !mounted || settingsOpen) return;
    final ctrl = widget.controller;
    if (ctrl.isInTray) return;
    if (!ctrl.appUpdater.shouldAutoPrompt) return;
    _autoUpdatePromptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoUpdatePromptScheduled = false;
      if (!mounted || settingsOpen || ctrl.isInTray) return;
      if (!ctrl.appUpdater.shouldAutoPrompt) return;
      unawaited(showAppUpdateDialog(context, ctrl.appUpdater));
    });
  }

  void _maybeWarmActiveDiffs() {
    final ctrl = widget.controller;
    if (ctrl.isInTray || Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    final diffs = ctrl.activeDiffs;
    if (diffs.isEmpty || identical(_lastWarmedDiffs, diffs)) return;
    _lastWarmedDiffs = diffs;
    warmSharedInspectorDiffs(diffs);
  }

  void _onMainConversationChanged() {
    final epoch = widget.controller.conversationSwitchEpoch;
    if (epoch == _lastConversationSwitchEpoch) return;
    _lastConversationSwitchEpoch = epoch;
    if (!mounted) return;
    if (inspectorOpen ||
        overviewOpen ||
        focusDiffUri != null ||
        focusedBackgroundTaskId != null ||
        focusedSidecarId != null ||
        focusedSidecarViewPath != null ||
        focusedMcpApp != null ||
        inspectorPreferredSplitId != null) {
      setState(() {
        inspectorOpen = false;
        overviewOpen = false;
        focusDiffUri = null;
        focusedBackgroundTaskId = null;
        focusedSidecarId = null;
        focusedSidecarViewPath = null;
        focusedMcpApp = null;
        inspectorPreferredSplitId = null;
      });
    }
  }

  void _syncInspectorWidth() {
    if (_inspectorHandleNotifier.value.dragging) return;
    final saved = widget.controller.inspectorWidth;
    if (_inspectorWidthNotifier.value != saved) {
      _inspectorWidthNotifier.value = saved;
    }
  }


  @override
  Future<void> createNewProject(AgyController ctrl) async {
    final outcome = await showCreateProjectDialog(
      context: context,
      controller: ctrl,
      initialRemote: ctrl.isCloudMode,
    );
    if (!mounted || outcome == null) return;
    if (outcome.project != null) {
      setState(() {
        section = ShellSection.chat;
        projectsSectionExpanded = true;
        expandedProjects.add(outcome.project!.id);
      });
    } else if (outcome.skipped) {
      setState(() => section = ShellSection.chat);
      ctrl.startNewDraft(preserveDraft: true);
    }
  }

  KeyEventResult _handleShellKeyEvent(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    if (ShellBanner.visibleError(widget.controller) != null) {
      widget.controller.clearError();
    } else if (searchOpen) {
      toggleSidebarSearch();
    } else if (overviewOpen && section == ShellSection.chat) {
      setState(() => overviewOpen = false);
    } else if (section != ShellSection.chat) {
      setState(() => section = ShellSection.chat);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  void toggleSidebar() {
    if (!mounted) return;
    final current = _workspaceLayout(_lastLayoutWidth ?? double.infinity);
    if (!current.canShowSidebar) return;
    setState(() => _sidebarCollapsedPreference = !current.hideSidebar);
  }

  @override
  void toggleSidebarSearch() {
    if (searchOpen) {
      setState(() {
        searchOpen = false;
        searchQuery = '';
        searchCtrl.clear();
      });
      final previous = _focusBeforeSidebarSearch;
      _focusBeforeSidebarSearch = null;
      if (previous != null &&
          previous.context != null &&
          previous.canRequestFocus) {
        previous.requestFocus();
      }
    } else {
      _focusBeforeSidebarSearch = FocusManager.instance.primaryFocus;
      setState(() => searchOpen = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && searchOpen) sidebarSearchFocus.requestFocus();
      });
    }
  }

  @override
  Future<void> openSettings({bool openAccount = false}) async {
    if (!mounted || settingsOpen) return;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    setState(() => settingsOpen = true);
    await showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Colors.black.withValues(alpha: 0.52),
      transitionDuration: reduceMotion
          ? Duration.zero
          : ExpressiveMotion.durationFast,
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        if (reduceMotion) return child;
        Widget transition(Animation<double> progress, Widget? child) {
          return FadeTransition(
            opacity: progress,
            child: ScaleTransition(
              scale: progress.drive(Tween<double>(begin: 0.96, end: 1.0)),
              child: child,
            ),
          );
        }

        return DualTransitionBuilder(
          animation: animation,
          forwardBuilder: (context, animation, child) => transition(
            animation.drive(
              CurveTween(curve: ExpressiveMotion.emphasizedDecelerate),
            ),
            child,
          ),
          reverseBuilder: (context, animation, child) => transition(
            ReverseAnimation(
              animation.drive(
                CurveTween(curve: ExpressiveMotion.emphasizedAccelerate),
              ),
            ),
            child,
          ),
          child: RepaintBoundary(child: child),
        );
      },
      pageBuilder: (context, animation, secondaryAnimation) {
        final scheme = Theme.of(context).colorScheme;
        void close() => popRouteOnce(context);
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.comma, control: true):
                close,
          },
          child: Focus(
            autofocus: true,
            child: Dialog(
              insetPadding: const EdgeInsets.all(24),
              constraints: const BoxConstraints(maxWidth: 1020, maxHeight: 740),
              backgroundColor: scheme.surfaceContainerLowest,
              elevation: 4,
              shadowColor: Colors.black.withValues(alpha: 0.38),
              shape: RoundedRectangleBorder(
                borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
                side: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: SettingsPage(
                controller: widget.controller,
                initialOpenAccount: openAccount,
                onBackToChat: close,
              ),
            ),
          ),
        );
      },
    );
    if (mounted) setState(() => settingsOpen = false);
  }

  @override
  void dispose() {
    widget.controller.settingsChanges.removeListener(_syncInspectorWidth);
    widget.controller.mainConversationChanges.removeListener(
      _onMainConversationChanged,
    );
    widget.controller.workspaceChanges.removeListener(_maybeWarmActiveDiffs);
    widget.controller.appUpdater.removeListener(_maybeAutoPromptUpdate);
    searchCtrl.dispose();
    sidebarSearchFocus.dispose();
    _inspectorWidthNotifier.dispose();
    _inspectorHandleNotifier.dispose();
    super.dispose();
  }

  void _openCommandPalette(BuildContext context, AgyController ctrl) {
    showAgyCommandPalette(
      context: context,
      controller: ctrl,
      onNewConversation: () {
        setState(() {
          section = ShellSection.chat;
        });
        ctrl.startNewDraft(preserveDraft: true);
      },
      onOpenSettings: openSettings,
      onOpenPlugins: () => setState(() {
        section = ShellSection.tools;
        extensionsTab = 1;
      }),
      onOpenOverview: () {
        setState(() {
          section = ShellSection.chat;
          overviewOpen = true;
        });
        ctrl.refreshActiveDiffs();
      },
      onToggleSidebar: toggleSidebar,
      onSelectConversation: (id) {
        setState(() {
          section = ShellSection.chat;
        });
        ctrl.selectConversation(id);
      },
      onOpenFile: (uri) {
        ctrl.openFile(uri);
        setState(() {
          section = ShellSection.chat;
          inspectorOpen = true;
          inspectorPreferredSplitId = ctrl.splitCascadeId;
          inspectorTab = InspectorTab.files;
        });
      },
      onSelectProject: (proj) {
        setState(() {
          section = ShellSection.chat;
          expandedProjects.add(proj.id);
        });
        ctrl.startNewDraft(preserveDraft: true, project: proj);
      },
    );
  }

  @override
  void openInspectorTab(InspectorTab tab) {
    final ctrl = widget.controller;
    if (tab == InspectorTab.overview) {
      setState(() {
        section = ShellSection.chat;
        overviewOpen = !overviewOpen;
      });
      if (overviewOpen) {
        ctrl.refreshActiveDiffs();
      }
      return;
    }
    final wasSelected =
        inspectorTab == tab &&
        _workspaceLayout(_lastLayoutWidth ?? double.infinity).showInspector;
    setState(() {
      section = ShellSection.chat;
      overviewOpen = false;
      inspectorOpen = !wasSelected;
      inspectorTab = tab;
      inspectorPreferredSplitId = ctrl.splitCascadeId;
    });
    if (tab == InspectorTab.diffs && inspectorOpen) {
      ctrl.refreshActiveDiffs();
    }
  }

  @override
  void openBackgroundTask(String? taskId) {
    setState(() {
      section = ShellSection.chat;
      overviewOpen = false;
      inspectorOpen = true;
      inspectorTab = InspectorTab.backgroundTasks;
      inspectorPreferredSplitId = widget.controller.splitCascadeId;
      focusedBackgroundTaskId = taskId;
    });
  }

  @override
  void openReviewForFile(String uri) {
    setState(() {
      section = ShellSection.chat;
      overviewOpen = false;
      inspectorOpen = true;
      inspectorPreferredSplitId = widget.controller.splitCascadeId;
      inspectorTab = InspectorTab.diffs;
      focusDiffUri = uri;
    });
    widget.controller.refreshActiveDiffs();
  }

  @override
  void openCustomization(String dirOrId) {
    setState(() {
      overviewOpen = false;
      section = ShellSection.tools;
      extensionsTab = 1;
      focusedPluginId = dirOrId;
    });
  }

  @override
  void openSidecarPanel(String sidecarId, String viewPath) {
    setState(() {
      section = ShellSection.chat;
      overviewOpen = false;
      inspectorOpen = true;
      inspectorTab = InspectorTab.sidecars;
      inspectorPreferredSplitId = widget.controller.splitCascadeId;
      focusedSidecarId = sidecarId;
      focusedSidecarViewPath = viewPath;
      focusedMcpApp = null;
    });
  }

  @override
  void openMcpAppInSidePane(
    McpAppViewInfo view,
    String serverName,
    String toolName, {
    String toolArgsJson = '{}',
    String? cascadeId,
  }) {
    final sessionKey = mcpAppSessionKey(widget.controller);
    setState(() {
      section = ShellSection.chat;
      overviewOpen = false;
      inspectorOpen = true;
      inspectorTab = InspectorTab.sidecars;
      inspectorPreferredSplitId = widget.controller.splitCascadeId;
      focusedMcpApp = (
        view: view,
        serverName: serverName,
        toolName: toolName,
        toolArgsJson: toolArgsJson,
        cascadeId: cascadeId,
        sessionKey: sessionKey,
      );
      focusedSidecarId = null;
      focusedSidecarViewPath = null;
    });
  }

  @override
  void runSuggestedPrompt(String prompt) {
    final ctrl = widget.controller;
    ctrl.appendToChatDraft(prompt);
    setState(() {
      section = ShellSection.chat;
    });
  }

  @override
  void openConversationById(String id) {
    setState(() {
      section = ShellSection.chat;
    });
    widget.controller.selectConversation(id);
  }

  @override
  void openSplitConversation(
    AgyController ctrl,
    String id, {
    bool isSideQuestion = false,
  }) {
    setState(() {
      section = ShellSection.chat;
      inspectorPreferredSplitId = null;
    });
    ctrl.openSplitConversation(id, isSideQuestion: isSideQuestion);
  }

  @override
  void pinExtraConversation(AgyController ctrl, String id) {
    setState(() {
      section = ShellSection.chat;
      inspectorPreferredSplitId = null;
    });
    unawaited(ctrl.pinConversationToMultiPane(id));
  }

  Widget _buildExtraPanesStrip(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final extraIds = ctrl.extraPaneCascadeIds;
    if (extraIds.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: scheme.surfaceContainer,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Symbols.view_column_rounded,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      context.tr('Additional conversations ({0})', [
                        extraIds.length,
                      ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final cid in extraIds)
                    Builder(
                      builder: (context) {
                        final info = ctrl.conversationChipInfo(cid);
                        final title = info.title.isNotEmpty
                            ? info.title
                            : context.tr('New Conversation');
                        return InputChip(
                          avatar: Icon(
                            Symbols.chat_bubble_rounded,
                            size: 14,
                            color: scheme.primary,
                          ),
                          label: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 160),
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          tooltip: context.tr('Focus in Split View'),
                          onPressed: () => ctrl.promoteExtraPaneToSplit(cid),
                          onDeleted: () =>
                              ctrl.unpinConversationFromMultiPane(cid),
                        );
                      },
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
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: ctrl.shellChanges,
      builder: (context, _) {
        widget.onRootShellBuild?.call();
        return _buildShell(context, ctrl);
      },
    );
  }

  Widget _buildShell(BuildContext context, AgyController ctrl) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final currentSessionKey = mcpAppSessionKey(ctrl);
    if (focusedMcpApp != null &&
        focusedMcpApp!.sessionKey != currentSessionKey &&
        !_clearingFocusedMcpApp) {
      _clearingFocusedMcpApp = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _clearingFocusedMcpApp = false;
        if (!mounted) return;
        final activeKey = mcpAppSessionKey(widget.controller);
        if (focusedMcpApp != null && focusedMcpApp!.sessionKey != activeKey) {
          setState(() => focusedMcpApp = null);
        }
      });
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyB, control: true):
            toggleSidebar,
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            _openCommandPalette(context, ctrl),
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): () {
          setState(() {
            section = ShellSection.chat;
          });
          ctrl.startNewDraft(preserveDraft: true);
        },
        const SingleActivator(
          LogicalKeyboardKey.keyN,
          control: true,
          shift: true,
        ): () =>
            ctrl.openNewWindow(workspaceUri: ctrl.settings.activeWorkspaceUri),
        const SingleActivator(LogicalKeyboardKey.comma, control: true):
            openSettings,
        const SingleActivator(LogicalKeyboardKey.keyJ, control: true): () =>
            openInspectorTab(InspectorTab.terminal),
        const SingleActivator(
          LogicalKeyboardKey.keyO,
          control: true,
          shift: true,
        ): () =>
            openInspectorTab(InspectorTab.overview),
        const SingleActivator(
          LogicalKeyboardKey.backslash,
          control: true,
        ): () =>
            openInspectorTab(inspectorTab),
      },
      child: Focus(
        autofocus: true,
        onKeyEvent: _handleShellKeyEvent,
        child: Scaffold(
          backgroundColor: scheme.surfaceContainerLow,
          body: Stack(
            children: [
              TickerMode(
                enabled: !settingsOpen,
                child: Column(
                  children: [
                    if (ctrl.settings.useFlutterTitleBarFor(theme.platform))
                      _buildDesktopTitleBar(context, ctrl),
                    ShellBanner(ctrl),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: LayoutBuilder(
                          builder: (context, constraints) =>
                              ValueListenableBuilder<double?>(
                                valueListenable: _inspectorWidthNotifier,
                                builder: (context, draggedWidth, _) =>
                                    _buildWorkspace(
                                      context,
                                      ctrl,
                                      constraints.maxWidth,
                                      draggedWidth,
                                    ),
                              ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              ShellNoticeToast(ctrl),
            ],
          ),
        ),
      ),
    );
  }

  ({
    String? splitId,
    bool canShowSidebar,
    bool hideSidebar,
    double available,
    bool shareAuxiliarySlot,
    bool showSplit,
    bool showInspector,
  }) _workspaceLayout(double width) {
    final isChat = section == ShellSection.chat;
    final splitId = isChat ? widget.controller.splitCascadeId : null;
    final hasInspector = isChat && inspectorOpen;
    final minWorkspaceWidth = splitId != null || hasInspector
        ? _chatMin + _panelMin + _handleWidth
        : _chatMin;
    final spaceWithSidebar = width - _sidebarWidth;
    final canShowSidebar = spaceWithSidebar >= minWorkspaceWidth;
    // Leave room for enlarged editor text next to the inspector. An explicit
    // request to show the sidebar still wins when all panes physically fit.
    final textAllowance = (MediaQuery.textScalerOf(context).scale(160) - 160)
        .clamp(0.0, 160.0);
    final hideSidebar =
        !canShowSidebar ||
        (_sidebarCollapsedPreference ??
            spaceWithSidebar < minWorkspaceWidth + textAllowance);
    final available = width - (hideSidebar ? 0 : _sidebarWidth);
    final shareAuxiliarySlot = splitId != null &&
        hasInspector &&
        available < _chatMin + 2 * _panelMin + _splitGap + _handleWidth;
    final favorInspector = inspectorPreferredSplitId == splitId;
    return (
      splitId: splitId,
      canShowSidebar: canShowSidebar,
      hideSidebar: hideSidebar,
      available: available,
      shareAuxiliarySlot: shareAuxiliarySlot,
      showSplit: splitId != null && (!shareAuxiliarySlot || !favorInspector),
      showInspector: hasInspector && (!shareAuxiliarySlot || favorInspector),
    );
  }

  @override
  bool isTerminalVisible() =>
      !settingsOpen &&
      inspectorTab == InspectorTab.terminal &&
      _workspaceLayout(_lastLayoutWidth ?? double.infinity).showInspector;

  Widget _buildWorkspace(
    BuildContext context,
    AgyController ctrl,
    double width,
    double? draggedWidth,
  ) {
    final (
      :splitId,
      :canShowSidebar,
      :hideSidebar,
      :available,
      :shareAuxiliarySlot,
      :showSplit,
      :showInspector,
    ) = _workspaceLayout(width);
    final preferredSplitWidth = (width * 0.34).clamp(_panelMin, 560.0);
    final inspectorMax =
        (available -
                _chatMin -
                _handleWidth -
                (showSplit ? _panelMin + _splitGap : 0))
            .clamp(0.0, available);
    final inspectorMin = _panelMin.clamp(0.0, inspectorMax);
    final preferredInspectorWidth = inspectorExpanded
        ? available * 0.72
        : draggedWidth ??
              (inspectorTab == InspectorTab.diffs
                  ? (available -
                            (showSplit ? preferredSplitWidth + _splitGap : 0)) *
                        0.54
                  : width >= 1300
                  ? 460.0
                  : 390.0);
    final inspectorWidth = showInspector
        ? preferredInspectorWidth.clamp(inspectorMin, inspectorMax)
        : 0.0;
    final splitMax =
        (available -
                _chatMin -
                _splitGap -
                (showInspector ? inspectorWidth + _handleWidth : 0))
            .clamp(0.0, 560.0);
    final splitWidth = showSplit
        ? preferredSplitWidth.clamp(0.0, splitMax)
        : 0.0;

    Widget panelSwitcher({required bool inspectorSelected}) =>
        shareAuxiliarySlot
        ? WorkspacePanelSwitcher(
            inspectorSelected: inspectorSelected,
            onSelect: (inspector) => setState(
              () => inspectorPreferredSplitId = inspector ? splitId : null,
            ),
          )
        : const SizedBox.shrink();

    final windowResizing =
        _lastLayoutWidth != null && (_lastLayoutWidth! - width).abs() > 0.5;
    _lastLayoutWidth = width;
    final animatePanels =
        !(windowResizing ||
            _inspectorHandleNotifier.value.dragging ||
            MediaQuery.disableAnimationsOf(context));

    final widths = (
      sidebar: hideSidebar ? 0.0 : _sidebarWidth,
      split: showSplit ? splitWidth + _splitGap : 0.0,
      inspector: showInspector ? inspectorWidth + _handleWidth : 0.0,
    );
    final sidebar = hideSidebar
        ? null
        : Padding(
            padding: const EdgeInsets.only(right: _splitGap),
            child: RepaintBoundary(child: AppSidebar(this, ctrl)),
          );
    final split = showSplit
        ? Padding(
            padding: const EdgeInsets.only(left: _splitGap),
            child: Column(
              children: [
                panelSwitcher(inspectorSelected: false),
                if (ctrl.extraPaneCascadeIds.isNotEmpty)
                  _buildExtraPanesStrip(context, ctrl),
                Expanded(
                  child: RepaintBoundary(
                    child: ListenableBuilder(
                      listenable: ctrl.conversationChanges,
                      builder: (context, _) => SplitChatPane(
                        controller: ctrl,
                        onOpenFile: (uri) {
                          void openInInspector() {
                            ctrl.openFile(uri);
                            if (!showInspector ||
                                inspectorTab != InspectorTab.files) {
                              openInspectorTab(InspectorTab.files);
                            }
                          }

                          if (isUrlArtifactUri(uri)) {
                            unawaited(
                              ctrl
                                  .openUrlArtifact(uri)
                                  .then((opened) {
                                    if (!opened && mounted) openInInspector();
                                  })
                                  .catchError((Object e, StackTrace st) {
                                    reportCaughtError(
                                      'OPEN_URL_ARTIFACT',
                                      e,
                                      st,
                                      'DEBUG',
                                    );
                                    if (mounted) openInInspector();
                                  }),
                            );
                            return;
                          }
                          openInInspector();
                        },
                        onOpenCustomization: openCustomization,
                        onOpenSidecar: openSidecarPanel,
                        onOpenConversation: openConversationById,
                        onOpenMcpAppInSidePane: openMcpAppInSidePane,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          )
        : null;
    final inspector = showInspector
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildInspectorResizeHandle(
                context,
                inspectorWidth,
                inspectorMin,
                inspectorMax,
                _handleWidth,
              ),
              InspectorWorkspace(
                this,
                ctrl,
                width: inspectorWidth,
                switcher: panelSwitcher(inspectorSelected: true),
              ),
            ],
          )
        : null;

    // Interpolate the widths together on a single M3E spatial spring (with a
    // 2-frame pre-warm when opening the inspector from closed).
    return WorkspaceSplitAnimator(
      widths: widths,
      animate: animatePanels,
      keepAliveScope: (ctrl, ctrl.serverContext, ctrl.isInTray),
      main: MainWorkspace(
        this,
        ctrl,
        showInspector: showInspector,
        showSidebarExpand: hideSidebar && canShowSidebar,
      ),
      sidebar: sidebar,
      split: split,
      inspector: inspector,
    );
  }

  Widget _buildInspectorResizeHandle(
    BuildContext context,
    double effectiveW,
    double minW,
    double maxW,
    double width, {
    bool quietIdle = false,
  }) {
    const step = 24.0;
    final scheme = Theme.of(context).colorScheme;
    void setHandleState({bool? hover, bool? dragging, bool? focused}) {
      final cur = _inspectorHandleNotifier.value;
      final next = (
        hover: hover ?? cur.hover,
        dragging: dragging ?? cur.dragging,
        focused: focused ?? cur.focused,
      );
      if (next != cur) {
        _inspectorHandleNotifier.value = next;
      }
    }

    void adjustWidth(double delta) {
      final next = (effectiveW + delta).clamp(minW, maxW);
      _inspectorWidthNotifier.value = next;
      widget.controller.setInspectorWidth(next);
      if (inspectorExpanded) {
        setState(() => inspectorExpanded = false);
      }
    }

    return Semantics(
      slider: true,
      label: context.tr('Inspector panel width'),
      value: context.tr('{0} pixels', [effectiveW.round()]),
      increasedValue: context.tr('{0} pixels', [(effectiveW + step).clamp(minW, maxW).round()]),
      decreasedValue: context.tr('{0} pixels', [(effectiveW - step).clamp(minW, maxW).round()]),
      onIncrease: () => adjustWidth(step),
      onDecrease: () => adjustWidth(-step),
      child: FocusableActionDetector(
        onFocusChange: (focused) => setHandleState(focused: focused),
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.arrowLeft):
              _InspectorResizeIntent(step),
          SingleActivator(LogicalKeyboardKey.arrowRight):
              _InspectorResizeIntent(-step),
        },
        actions: {
          _InspectorResizeIntent: CallbackAction<_InspectorResizeIntent>(
            onInvoke: (intent) {
              adjustWidth(intent.delta);
              return null;
            },
          ),
        },
        child: MouseRegion(
          cursor: SystemMouseCursors.resizeColumn,
          onEnter: (_) => setHandleState(hover: true),
          onExit: (_) => setHandleState(hover: false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onDoubleTap: () {
              _inspectorWidthNotifier.value = null;
              widget.controller.setInspectorWidth(null);
              if (inspectorExpanded) {
                setState(() => inspectorExpanded = false);
              }
            },
            onHorizontalDragStart: (_) {
              _inspectorWidthBeforeDrag = _inspectorWidthNotifier.value;
              _inspectorExpandedBeforeDrag = inspectorExpanded;
              setHandleState(dragging: true);
              _inspectorWidthNotifier.value = effectiveW;
              if (inspectorExpanded) {
                setState(() => inspectorExpanded = false);
              }
            },
            onHorizontalDragUpdate: (details) {
              final base = _inspectorWidthNotifier.value ?? effectiveW;
              _inspectorWidthNotifier.value = (base - details.delta.dx).clamp(
                minW,
                maxW,
              );
            },
            onHorizontalDragEnd: (_) {
              _inspectorWidthBeforeDrag = null;
              _inspectorExpandedBeforeDrag = null;
              setHandleState(dragging: false);
              widget.controller.setInspectorWidth(
                _inspectorWidthNotifier.value,
              );
            },
            onHorizontalDragCancel: () {
              if (!_inspectorHandleNotifier.value.dragging) return;
              final previousWidth = _inspectorWidthBeforeDrag;
              final previousExpanded = _inspectorExpandedBeforeDrag;
              _inspectorWidthBeforeDrag = null;
              _inspectorExpandedBeforeDrag = null;
              setHandleState(dragging: false);
              _inspectorWidthNotifier.value = previousWidth;
              if (previousExpanded != null &&
                  inspectorExpanded != previousExpanded) {
                setState(() => inspectorExpanded = previousExpanded);
              }
            },
            child: SizedBox(
              width: width,
              child: Center(
                child: ValueListenableBuilder<
                  ({bool hover, bool dragging, bool focused})
                >(
                  valueListenable: _inspectorHandleNotifier,
                  builder: (context, hs, _) {
                    final active = hs.hover || hs.dragging || hs.focused;
                    return AnimatedContainer(
                      duration: motionDuration(context),
                      curve: ExpressiveMotion.emphasizedDecelerate,
                      width: active ? 4 : 2,
                      height: active ? 48 : 32,
                      decoration: BoxDecoration(
                        color: hs.dragging || hs.focused
                            ? scheme.primary
                            : (hs.hover
                                  ? scheme.primary.withValues(alpha: 0.75)
                                  : (quietIdle
                                        ? Colors.transparent
                                        : scheme.outlineVariant)),
                        borderRadius: ExpressiveShape.radius(
                          ExpressiveShape.full,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDesktopTitleBar(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    void startDrag() {
      try {
        WindowManager.instance.getCurrent()?.startDragging();
      } catch (e) {
        reportCaughtError('WINDOW_DRAG', e, null, 'DEBUG');
      }
    }

    void toggleMaximize() {
      try {
        final w = WindowManager.instance.getCurrent();
        if (w == null) return;
        if (w.isMaximized) {
          w.unmaximize();
        } else {
          w.maximize();
        }
      } catch (e) {
        reportCaughtError('WINDOW_MAXIMIZE', e, null, 'DEBUG');
      }
    }

    void minimize() {
      try {
        WindowManager.instance.getCurrent()?.minimize();
      } catch (e) {
        reportCaughtError('WINDOW_MINIMIZE', e, null, 'DEBUG');
      }
    }

    void closeWindow() {
      if (Platform.isWindows) {
        ctrl.hideToTray();
        return;
      }
      try {
        WindowManager.instance.getCurrent()?.close();
      } catch (e) {
        reportCaughtError('WINDOW_CLOSE', e, null, 'DEBUG');
      }
    }

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 32),
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanStart: (_) => startDrag(),
              onDoubleTap: toggleMaximize,
              child: Padding(
                padding: const EdgeInsetsDirectional.only(start: 16),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final textSize = MediaQuery.textScalerOf(context).scale(14);
                    final showSearchLabel =
                        constraints.maxWidth >= textSize * 16;
                    final shape = ExpressiveShape.radius(ExpressiveShape.small);
                    return Row(
                      children: [
                        Flexible(
                          child: Text(
                            'Repultion',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.titleSmall?.copyWith(
                              color: scheme.onSurface,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: ExpressiveSpacing.medium),
                        Tooltip(
                          message: context.tr('Search (Ctrl+K)'),
                          child: Material(
                            color: scheme.surfaceContainer,
                            borderRadius: shape,
                            child: InkWell(
                              borderRadius: shape,
                              onTap: () => _openCommandPalette(context, ctrl),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 3,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Symbols.search_rounded,
                                      size: ExpressiveIconSize.inline,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                    if (showSearchLabel) ...[
                                      const SizedBox(
                                        width: ExpressiveSpacing.extraSmall,
                                      ),
                                      Text(
                                        context.tr('Search  Ctrl+K'),
                                        style: textTheme.labelSmall?.copyWith(
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
          _windowCaptionBtn(
            context,
            icon: Symbols.minimize_rounded,
            tooltip: context.tr('Minimize'),
            onTap: minimize,
          ),
          _windowCaptionBtn(
            context,
            icon: Symbols.crop_square_rounded,
            tooltip: context.tr('Maximize / Restore'),
            onTap: toggleMaximize,
          ),
          _windowCaptionBtn(
            context,
            icon: Symbols.close_rounded,
            tooltip: context.tr('Close'),
            isClose: true,
            onTap: closeWindow,
          ),
        ],
      ),
    );
  }

  Widget _windowCaptionBtn(
    BuildContext context, {
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    bool isClose = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        hoverColor: isClose
            ? scheme.errorContainer
            : scheme.surfaceContainerHigh,
        child: SizedBox(
          width: 44,
          height: 32,
          child: Icon(icon, size: 15, color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }

  @override
  void updateShell(VoidCallback update) => setState(update);

  @override
  Future<void> promptRename(
    BuildContext context,
    AgyController ctrl,
    ConversationSummary item,
  ) async {
    final isCurrent = ctrl.captureConversationContext();
    final textCtrl = TextEditingController(text: item.title);
    final result = await showManagedDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('Rename conversation')),
        content: TextField(
          controller: textCtrl,
          autofocus: true,
          decoration: agyFieldDecoration(ctx, hintText: ctx.tr('Title')),
          onSubmitted: (v) => popRouteOnce(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(ctx),
            child: Text(ctx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => popRouteOnce(ctx, textCtrl.text.trim()),
            child: Text(ctx.tr('Save')),
          ),
        ],
      ),
    );
    textCtrl.dispose();
    if (result != null &&
        result.isNotEmpty &&
        context.mounted &&
        mounted &&
        identical(widget.controller, ctrl) &&
        isCurrent()) {
      await ctrl.updateConversationAnnotations(item.cascadeId, title: result);
    }
  }

  @override
  Future<void> copyConversationMarkdown(
    BuildContext context,
    AgyController ctrl,
    String cascadeId,
  ) async {
    final md = await ctrl.exportConversationMarkdown(cascadeId);
    if (md != null && md.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: md));
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(context.tr('Conversation copied as Markdown')),
            duration: Duration(seconds: 2),
          ),
        );
      }
    }
  }

  @override
  Future<void> revealInFileManager(String fsPath) async {
    if (fsPath.isEmpty) return;
    try {
      await revealPathInFileManager(fsPath, isDirectory: true);
    } catch (e) {
      reportCaughtError('REVEAL_FILE', e);
    }
  }
}
