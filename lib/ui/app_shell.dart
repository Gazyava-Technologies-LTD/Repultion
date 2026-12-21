import 'dart:io';

import 'package:flutter/services.dart';
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import '../core/agy_controller.dart';
import '../core/diag_reporter.dart';
import '../core/models.dart';
import 'pages/chat_page.dart';
import 'pages/extensions_page.dart';
import 'pages/inspector_panel.dart';
import 'pages/settings_page.dart';
import 'theme.dart' show agyFieldDecoration;
import 'widgets/account_switcher_popover.dart';
import 'widgets/agy_animated_size.dart';
import 'widgets/agy_search_field.dart';
import 'widgets/app_update_dialog.dart';
import 'widgets/command_palette_dialog.dart';
import 'widgets/conversation_delete_dialog.dart';
import 'widgets/create_project_dialog.dart';
import 'widgets/dialog_lifecycle.dart';
import 'widgets/plugin_chat_widgets.dart';
import 'widgets/split_chat_pane.dart';

enum _ShellSection { chat, tools }

Duration _motionDuration(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : ExpressiveMotion.durationFast;

typedef _WorkspaceWidths = ({double sidebar, double split, double inspector});

class _WorkspaceWidthsTween extends Tween<_WorkspaceWidths> {
  _WorkspaceWidthsTween(_WorkspaceWidths end) : super(end: end);

  @override
  _WorkspaceWidths lerp(double t) => (
    sidebar: begin!.sidebar + (end!.sidebar - begin!.sidebar) * t,
    split: begin!.split + (end!.split - begin!.split) * t,
    inspector: begin!.inspector + (end!.inspector - begin!.inspector) * t,
  );
}

/// Desktop shell with a collapsible sidebar, chat, and optional auxiliary panes.
class AgyAppShell extends StatefulWidget {
  const AgyAppShell({
    super.key,
    required this.controller,
    this.onRootShellBuild,
  });

  final AgyController controller;

  @visibleForTesting
  final VoidCallback? onRootShellBuild;

  @override
  State<AgyAppShell> createState() => _AgyAppShellState();
}

class _AgyAppShellState extends State<AgyAppShell> {
  static const _sidebarWidth = 278.0;
  static const _chatMin = 270.0;
  static const _panelMin = 340.0;
  static const _splitGap = 8.0;
  static const _handleWidth = 12.0;

  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _sidebarSearchFocus = FocusNode();
  FocusNode? _focusBeforeSidebarSearch;
  _ShellSection _section = _ShellSection.chat;
  int _extensionsTab = 1; // 1 = Plugins, 3 = Automations
  String? _focusedPluginId;
  String? _focusedSidecarId;
  String? _focusedSidecarViewPath;
  FocusedMcpApp? _focusedMcpApp;
  bool _clearingFocusedMcpApp = false;

  String _mcpAppSessionKey(AgyController ctrl) =>
      '${ctrl.activeAccount.id}|${ctrl.serverStatus.baseUrl ?? ''}|${ctrl.serverStatus.port}|${ctrl.serverStatus.pid ?? ''}';
  bool _settingsOpen = false;
  // Null follows the available space until the user chooses a layout.
  bool? _sidebarCollapsedPreference;
  bool _searchOpen = false;
  bool _projectsSectionExpanded = true;
  bool _conversationsSectionExpanded = true;
  bool _sortProjectsAlpha = false;
  bool _hideEmptyProjects = false;
  bool _inspectorOpen = false;
  String? _inspectorPreferredSplitId;
  InspectorTab _inspectorTab = InspectorTab.files;
  final ValueNotifier<double?> _inspectorWidthNotifier = ValueNotifier(null);
  final ValueNotifier<({bool hover, bool dragging})> _inspectorHandleNotifier =
      ValueNotifier((hover: false, dragging: false));
  bool _inspectorExpanded = false;
  double? _lastLayoutWidth;
  String? _focusDiffUri;
  String _searchQuery = '';
  String _sidebarFilter = 'all'; // all | pinned | active
  final Set<String> _expandedProjects = {};
  bool _initializedProjectExpansion = false;

  Future<void> _createNewProject(AgyController ctrl) async {
    final outcome = await showCreateProjectDialog(
      context: context,
      controller: ctrl,
      initialRemote: ctrl.isCloudMode,
    );
    if (!mounted || outcome == null) return;
    if (outcome.project != null) {
      setState(() {
        _section = _ShellSection.chat;
        _projectsSectionExpanded = true;
        _expandedProjects.add(outcome.project!.id);
      });
    } else if (outcome.skipped) {
      setState(() => _section = _ShellSection.chat);
      ctrl.startNewDraft(preserveDraft: true);
    }
  }

  KeyEventResult _handleShellKeyEvent(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    if (_searchOpen) {
      _toggleSidebarSearch();
    } else if (_section != _ShellSection.chat) {
      setState(() => _section = _ShellSection.chat);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _toggleSidebar() {
    if (!mounted) return;
    final current = _workspaceLayout(_lastLayoutWidth ?? double.infinity);
    if (!current.canShowSidebar) return;
    setState(() => _sidebarCollapsedPreference = !current.hideSidebar);
  }

  void _toggleSidebarSearch() {
    if (_searchOpen) {
      setState(() {
        _searchOpen = false;
        _searchQuery = '';
        _searchCtrl.clear();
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
      setState(() => _searchOpen = true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _searchOpen) _sidebarSearchFocus.requestFocus();
      });
    }
  }

  Future<void> _openSettings({bool openAccount = false}) async {
    if (!mounted || _settingsOpen) return;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    setState(() => _settingsOpen = true);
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
          child: child,
        );
      },
      pageBuilder: (context, animation, secondaryAnimation) {
        final scheme = Theme.of(context).colorScheme;
        void close() => Navigator.of(context).pop();
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.comma, control: true):
                close,
          },
          child: Dialog(
            insetPadding: const EdgeInsets.all(24),
            constraints: const BoxConstraints(maxWidth: 1020, maxHeight: 740),
            backgroundColor: scheme.surfaceContainerLowest,
            elevation: 20,
            shadowColor: Colors.black.withValues(alpha: 0.55),
            shape: RoundedRectangleBorder(
              borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
            ),
            clipBehavior: Clip.antiAlias,
            child: SettingsPage(
              controller: widget.controller,
              initialOpenAccount: openAccount,
              onBackToChat: close,
            ),
          ),
        );
      },
    );
    if (mounted) setState(() => _settingsOpen = false);
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _sidebarSearchFocus.dispose();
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
          _section = _ShellSection.chat;
        });
        ctrl.startNewDraft(preserveDraft: true);
      },
      onOpenSettings: _openSettings,
      onOpenPlugins: () => setState(() {
        _section = _ShellSection.tools;
        _extensionsTab = 1;
      }),
      onOpenOverview: () {
        setState(() {
          _section = _ShellSection.chat;
          _inspectorOpen = true;
          _inspectorPreferredSplitId = ctrl.splitCascadeId;
          _inspectorTab = InspectorTab.overview;
        });
        ctrl.refreshActiveDiffs();
      },
      onToggleSidebar: _toggleSidebar,
      onSelectConversation: (id) {
        setState(() {
          _section = _ShellSection.chat;
        });
        ctrl.selectConversation(id);
      },
      onOpenFile: (uri) {
        ctrl.openFile(uri);
        setState(() {
          _section = _ShellSection.chat;
          _inspectorOpen = true;
          _inspectorPreferredSplitId = ctrl.splitCascadeId;
          _inspectorTab = InspectorTab.files;
        });
      },
      onSelectProject: (proj) {
        setState(() {
          _section = _ShellSection.chat;
          _expandedProjects.add(proj.id);
        });
        ctrl.startNewDraft(preserveDraft: true, project: proj);
      },
    );
  }

  void _openInspectorTab(InspectorTab tab) {
    final ctrl = widget.controller;
    final wasSelected =
        _inspectorTab == tab &&
        _workspaceLayout(_lastLayoutWidth ?? double.infinity).showInspector;
    setState(() {
      _section = _ShellSection.chat;
      _inspectorOpen = !wasSelected;
      _inspectorTab = tab;
      _inspectorPreferredSplitId = ctrl.splitCascadeId;
    });
    if (tab == InspectorTab.diffs && _inspectorOpen) {
      ctrl.refreshActiveDiffs();
    }
  }

  void _openReviewForFile(String uri) {
    setState(() {
      _section = _ShellSection.chat;
      _inspectorOpen = true;
      _inspectorPreferredSplitId = widget.controller.splitCascadeId;
      _inspectorTab = InspectorTab.diffs;
      _focusDiffUri = uri;
    });
    widget.controller.refreshActiveDiffs();
  }

  void _openCustomization(String dirOrId) {
    setState(() {
      _section = _ShellSection.tools;
      _extensionsTab = 1;
      _focusedPluginId = dirOrId;
    });
  }

  void _openSidecarPanel(String sidecarId, String viewPath) {
    setState(() {
      _section = _ShellSection.chat;
      _inspectorOpen = true;
      _inspectorTab = InspectorTab.sidecars;
      _inspectorPreferredSplitId = widget.controller.splitCascadeId;
      _focusedSidecarId = sidecarId;
      _focusedSidecarViewPath = viewPath;
      _focusedMcpApp = null;
    });
  }

  void _openMcpAppInSidePane(
    McpAppViewInfo view,
    String serverName,
    String toolName, {
    String toolArgsJson = '{}',
    String? cascadeId,
  }) {
    final sessionKey = _mcpAppSessionKey(widget.controller);
    setState(() {
      _section = _ShellSection.chat;
      _inspectorOpen = true;
      _inspectorTab = InspectorTab.sidecars;
      _inspectorPreferredSplitId = widget.controller.splitCascadeId;
      _focusedMcpApp = (
        view: view,
        serverName: serverName,
        toolName: toolName,
        toolArgsJson: toolArgsJson,
        cascadeId: cascadeId,
        sessionKey: sessionKey,
      );
      _focusedSidecarId = null;
      _focusedSidecarViewPath = null;
    });
  }

  void _runSuggestedPrompt(String prompt) {
    final ctrl = widget.controller;
    ctrl.appendToChatDraft(prompt);
    setState(() {
      _section = _ShellSection.chat;
    });
  }

  void _openConversationById(String id) {
    setState(() {
      _section = _ShellSection.chat;
    });
    widget.controller.selectConversation(id);
  }

  void _openSplitConversation(
    AgyController ctrl,
    String id, {
    bool isSideQuestion = false,
  }) {
    setState(() {
      _section = _ShellSection.chat;
      _inspectorPreferredSplitId = null;
    });
    ctrl.openSplitConversation(id, isSideQuestion: isSideQuestion);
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
    final currentSessionKey = _mcpAppSessionKey(ctrl);
    if (_focusedMcpApp != null &&
        _focusedMcpApp!.sessionKey != currentSessionKey &&
        !_clearingFocusedMcpApp) {
      _clearingFocusedMcpApp = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _clearingFocusedMcpApp = false;
        if (!mounted) return;
        final activeKey = _mcpAppSessionKey(widget.controller);
        if (_focusedMcpApp != null && _focusedMcpApp!.sessionKey != activeKey) {
          setState(() => _focusedMcpApp = null);
        }
      });
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyB, control: true):
            _toggleSidebar,
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            _openCommandPalette(context, ctrl),
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): () {
          setState(() {
            _section = _ShellSection.chat;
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
            _openSettings,
        const SingleActivator(LogicalKeyboardKey.keyJ, control: true): () =>
            _openInspectorTab(InspectorTab.terminal),
        const SingleActivator(
          LogicalKeyboardKey.keyO,
          control: true,
          shift: true,
        ): () =>
            _openInspectorTab(InspectorTab.overview),
        const SingleActivator(
          LogicalKeyboardKey.backslash,
          control: true,
        ): () =>
            _openInspectorTab(_inspectorTab),
      },
      child: Focus(
        autofocus: true,
        onKeyEvent: _handleShellKeyEvent,
        child: Scaffold(
          backgroundColor: scheme.surfaceContainerLow,
          body: Column(
            children: [
              if (theme.platform == TargetPlatform.windows)
                _buildDesktopTitleBar(context, ctrl),
              _ShellBanner(ctrl),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: LayoutBuilder(
                    builder: (context, constraints) =>
                        ValueListenableBuilder<double?>(
                          valueListenable: _inspectorWidthNotifier,
                          builder: (context, draggedWidth, _) => _buildWorkspace(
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
    final isChat = _section == _ShellSection.chat;
    final splitId = isChat ? widget.controller.splitCascadeId : null;
    final hasInspector = isChat && _inspectorOpen;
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
    final favorInspector = _inspectorPreferredSplitId == splitId;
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

  bool _isTerminalVisible() =>
      !_settingsOpen &&
      _inspectorTab == InspectorTab.terminal &&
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
    final preferredInspectorWidth = _inspectorExpanded
        ? available * 0.72
        : draggedWidth ??
              (_inspectorTab == InspectorTab.diffs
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
        ? _WorkspacePanelSwitcher(
            inspectorSelected: inspectorSelected,
            onSelect: (inspector) => setState(
              () => _inspectorPreferredSplitId = inspector ? splitId : null,
            ),
          )
        : const SizedBox.shrink();

    final windowResizing =
        _lastLayoutWidth != null && (_lastLayoutWidth! - width).abs() > 0.5;
    _lastLayoutWidth = width;
    final duration =
        (windowResizing ||
            _inspectorHandleNotifier.value.dragging ||
            MediaQuery.disableAnimationsOf(context))
        ? Duration.zero
        : ExpressiveMotion.durationDefault;

    final widths = (
      sidebar: hideSidebar ? 0.0 : _sidebarWidth,
      split: showSplit ? splitWidth + _splitGap : 0.0,
      inspector: showInspector ? inspectorWidth + _handleWidth : 0.0,
    );
    final sidebar = hideSidebar
        ? null
        : Padding(
            padding: const EdgeInsets.only(right: _splitGap),
            child: _Sidebar(this, ctrl),
          );
    final split = showSplit
        ? Padding(
            padding: const EdgeInsets.only(left: _splitGap),
            child: Column(
              children: [
                panelSwitcher(inspectorSelected: false),
                Expanded(
                  child: RepaintBoundary(
                    child: ListenableBuilder(
                      listenable: ctrl.conversationChanges,
                      builder: (context, _) => SplitChatPane(
                        controller: ctrl,
                        onOpenFile: (uri) {
                          ctrl.openFile(uri);
                          if (!showInspector ||
                              _inspectorTab != InspectorTab.files) {
                            _openInspectorTab(InspectorTab.files);
                          }
                        },
                        onOpenCustomization: _openCustomization,
                        onOpenSidecar: _openSidecarPanel,
                        onOpenConversation: _openConversationById,
                        onOpenMcpAppInSidePane: _openMcpAppInSidePane,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          )
        : null;
    final overviewMerged =
        showInspector && !showSplit && _inspectorTab == InspectorTab.overview;
    final overviewFloating =
        showInspector && _inspectorTab == InspectorTab.overview;
    final inspectorContent = showInspector
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildInspectorResizeHandle(
                context,
                inspectorWidth,
                inspectorMin,
                inspectorMax,
                _handleWidth,
                quietIdle: overviewMerged,
              ),
              _InspectorWorkspace(
                this,
                ctrl,
                width: inspectorWidth,
                switcher: panelSwitcher(inspectorSelected: true),
              ),
            ],
          )
        : null;
    final inspector = inspectorContent == null
        ? null
        : (overviewFloating
              ? Material(
                  color: Theme.of(context).colorScheme.surface,
                  borderRadius: overviewMerged
                      ? BorderRadiusDirectional.horizontal(
                          end: Radius.circular(ExpressiveShape.medium),
                        )
                      : ExpressiveShape.radius(ExpressiveShape.medium),
                  clipBehavior: Clip.hardEdge,
                  child: inspectorContent,
                )
              : inspectorContent);

    // Interpolate the widths together to keep the middle pane usable while
    // the sidebar and auxiliary panes enter or leave at the same time.
    return TweenAnimationBuilder<_WorkspaceWidths>(
      tween: _WorkspaceWidthsTween(widths),
      duration: duration,
      curve: ExpressiveMotion.emphasizedDecelerate,
      child: _MainWorkspace(
        this,
        ctrl,
        showInspector: showInspector,
        showSidebarExpand: hideSidebar && canShowSidebar,
        mergeRightEdge: overviewMerged,
      ),
      builder: (context, current, main) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WorkspacePanel(
            width: current.sidebar,
            targetWidth: widths.sidebar,
            alignment: Alignment.centerRight,
            child: sidebar,
          ),
          Expanded(key: const ValueKey('main-workspace'), child: main!),
          _WorkspacePanel(
            width: current.split,
            targetWidth: widths.split,
            alignment: Alignment.centerLeft,
            child: split,
          ),
          _WorkspacePanel(
            width: current.inspector,
            targetWidth: widths.inspector,
            alignment: Alignment.centerLeft,
            child: inspector,
          ),
        ],
      ),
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
    final scheme = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) {
        final cur = _inspectorHandleNotifier.value;
        if (!cur.hover) {
          _inspectorHandleNotifier.value = (
            hover: true,
            dragging: cur.dragging,
          );
        }
      },
      onExit: (_) {
        final cur = _inspectorHandleNotifier.value;
        if (cur.hover) {
          _inspectorHandleNotifier.value = (
            hover: false,
            dragging: cur.dragging,
          );
        }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: () {
          _inspectorWidthNotifier.value = null;
          if (_inspectorExpanded) {
            setState(() => _inspectorExpanded = false);
          }
        },
        onHorizontalDragStart: (_) {
          final cur = _inspectorHandleNotifier.value;
          _inspectorHandleNotifier.value = (hover: cur.hover, dragging: true);
          _inspectorWidthNotifier.value = effectiveW;
          if (_inspectorExpanded) {
            setState(() => _inspectorExpanded = false);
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
          final cur = _inspectorHandleNotifier.value;
          _inspectorHandleNotifier.value = (hover: cur.hover, dragging: false);
        },
        onHorizontalDragCancel: () {
          final cur = _inspectorHandleNotifier.value;
          _inspectorHandleNotifier.value = (hover: cur.hover, dragging: false);
        },
        child: SizedBox(
          width: width,
          child: Center(
            child: ValueListenableBuilder<({bool hover, bool dragging})>(
              valueListenable: _inspectorHandleNotifier,
              builder: (context, hs, _) => AnimatedContainer(
                duration: _motionDuration(context),
                curve: ExpressiveMotion.emphasizedDecelerate,
                width: hs.hover || hs.dragging ? 4 : 2,
                height: hs.hover || hs.dragging ? 48 : 32,
                decoration: BoxDecoration(
                  color: hs.dragging
                      ? scheme.primary
                      : (hs.hover
                            ? scheme.primary.withValues(alpha: 0.75)
                            : (quietIdle
                                  ? Colors.transparent
                                  : scheme.outlineVariant)),
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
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
                          message: 'Search (Ctrl+K)',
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
                                      Icons.search_rounded,
                                      size: ExpressiveIconSize.inline,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                    if (showSearchLabel) ...[
                                      const SizedBox(
                                        width: ExpressiveSpacing.extraSmall,
                                      ),
                                      Text(
                                        'Search  Ctrl+K',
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
            icon: Icons.minimize_rounded,
            tooltip: 'Minimize',
            onTap: minimize,
          ),
          _windowCaptionBtn(
            context,
            icon: Icons.crop_square_rounded,
            tooltip: 'Maximize / Restore',
            onTap: toggleMaximize,
          ),
          _windowCaptionBtn(
            context,
            icon: Icons.close_rounded,
            tooltip: 'Close',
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

  void _updateShell(VoidCallback update) => setState(update);

  Future<void> _promptRename(
    BuildContext context,
    AgyController ctrl,
    ConversationSummary item,
  ) async {
    final textCtrl = TextEditingController(text: item.title);
    final result = await showManagedDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename conversation'),
        content: TextField(
          controller: textCtrl,
          autofocus: true,
          decoration: agyFieldDecoration(ctx, hintText: 'Title'),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(textCtrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    textCtrl.dispose();
    if (result != null && result.isNotEmpty) {
      await ctrl.updateConversationAnnotations(item.cascadeId, title: result);
    }
  }

  Future<void> _copyConversationMarkdown(
    BuildContext context,
    AgyController ctrl,
    String cascadeId,
  ) async {
    final md = await ctrl.exportConversationMarkdown(cascadeId);
    if (md != null && md.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: md));
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Conversation copied as Markdown'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    }
  }

  Future<void> _revealInFileManager(String fsPath) async {
    if (fsPath.isEmpty) return;
    try {
      if (Platform.isWindows) {
        await Process.start('explorer.exe', [fsPath]);
      } else if (Platform.isMacOS) {
        await Process.start('open', [fsPath]);
      } else {
        await Process.start('xdg-open', [fsPath]);
      }
    } catch (e) {
      reportCaughtError('REVEAL_FILE', e);
    }
  }
}

class _WorkspacePanel extends StatefulWidget {
  const _WorkspacePanel({
    required this.width,
    required this.targetWidth,
    required this.alignment,
    required this.child,
  });

  final double width;
  final double targetWidth;
  final Alignment alignment;
  final Widget? child;

  @override
  State<_WorkspacePanel> createState() => _WorkspacePanelState();
}

class _WorkspacePanelState extends State<_WorkspacePanel> {
  ({Widget child, double width})? _closing;

  @override
  void didUpdateWidget(_WorkspacePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.width == 0 || widget.child != null) {
      _closing = null;
    } else if (oldWidget.child case final child?) {
      _closing = (child: child, width: oldWidget.targetWidth);
    }
  }

  @override
  Widget build(BuildContext context) {
    final closing = widget.child == null;
    final child = widget.child ?? _closing?.child;
    final layoutWidth = _closing?.width ?? widget.targetWidth;
    return SizedBox(
      width: widget.width,
      child: child == null
          ? null
          : ClipRect(
              child: IgnorePointer(
                ignoring: closing,
                child: ExcludeSemantics(
                  excluding: closing,
                  child: ExcludeFocus(
                    excluding: closing,
                    child: OverflowBox(
                      alignment: widget.alignment,
                      minWidth: layoutWidth,
                      maxWidth: layoutWidth,
                      child: child,
                    ),
                  ),
                ),
              ),
            ),
    );
  }
}

class _ShellBanner extends StatelessWidget {
  const _ShellBanner(this.ctrl);

  final AgyController ctrl;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: ctrl.appUpdater,
      builder: (context, _) {
        final appUpdateState = ctrl.appUpdater.state;
        final appUpdateLatest = appUpdateState.result?.latestVersion ?? '';
        return AgyAnimatedSize(
          alignment: Alignment.topCenter,
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          child: ctrl.applyingBackendUpdate && ctrl.backendInstallStage.isNotEmpty
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.primary,
                    icon: Icons.downloading_rounded,
                    text: ctrl.backendInstallStage,
                    action: SizedBox(
                      width: 120,
                      child: LinearProgressIndicator(
                        value: ctrl.backendInstallProgress,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                )
              : ctrl.lastError != null
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.error,
                    icon: Icons.error_outline_rounded,
                    text: ctrl.lastError!,
                    action: TextButton(
                      onPressed: ctrl.clearError,
                      child: const Text('Dismiss'),
                    ),
                  ),
                )
              : ctrl.inAppNotice != null
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.primary,
                    icon: Icons.notifications_active_outlined,
                    text: ctrl.inAppNotice!,
                    action: TextButton(
                      onPressed: ctrl.clearInAppNotice,
                      child: const Text('Dismiss'),
                    ),
                  ),
                )
              : ctrl.appUpdater.shouldShowBanner && appUpdateLatest.isNotEmpty
              ? Padding(
                  key: const ValueKey('shell_app_update_banner'),
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.primary,
                    icon: Icons.system_update_rounded,
                    text: 'Repultion v$appUpdateLatest is available',
                    action: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        FilledButton.tonal(
                          key: const ValueKey('shell_app_update_button'),
                          onPressed: () =>
                              showAppUpdateDialog(context, ctrl.appUpdater),
                          child: const Text('Update'),
                        ),
                        const SizedBox(width: ExpressiveSpacing.extraSmall),
                        IconButton(
                          key: const ValueKey('shell_app_update_dismiss_button'),
                          tooltip: 'Dismiss',
                          onPressed: ctrl.appUpdater.dismissBanner,
                          icon: const Icon(Icons.close_rounded, size: 18),
                        ),
                      ],
                    ),
                  ),
                )
              : ctrl.showBackendUpdateBanner
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.secondary,
                    icon: Icons.system_update_alt_rounded,
                    text: ctrl.backendUpdateStatus.latestVersion.isNotEmpty
                        ? (ctrl.backendUpdateStatus.currentVersion.isNotEmpty
                              ? 'Backend update available: ${ctrl.backendUpdateStatus.currentVersion} → ${ctrl.backendUpdateStatus.latestVersion}'
                              : 'Backend update available: ${ctrl.backendUpdateStatus.latestVersion}')
                        : 'A new Antigravity update is available.',
                    action: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 216),
                      child: Wrap(
                        alignment: WrapAlignment.end,
                        spacing: ExpressiveSpacing.extraSmall,
                        children: [
                          FilledButton.tonal(
                            onPressed: ctrl.applyingBackendUpdate
                                ? null
                                : ctrl.applyBackendUpdate,
                            child: Text(
                              ctrl.applyingBackendUpdate
                                  ? (ctrl.backendInstallProgress != null
                                        ? '${(ctrl.backendInstallProgress! * 100).round()}%'
                                        : 'Updating…')
                                  : 'Update LS',
                            ),
                          ),
                          TextButton(
                            onPressed: ctrl.dismissBackendUpdateBanner,
                            child: const Text('Later'),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        );
      },
    );
  }
}

class _MainWorkspace extends StatelessWidget {
  const _MainWorkspace(
    this.shell,
    this.ctrl, {
    required this.showInspector,
    required this.showSidebarExpand,
    this.mergeRightEdge = false,
  });

  final bool showSidebarExpand;
  final bool mergeRightEdge;

  final _AgyAppShellState shell;
  final AgyController ctrl;
  final bool showInspector;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return RepaintBoundary(
      child: Material(
        color: scheme.surface,
        borderRadius: mergeRightEdge
            ? BorderRadiusDirectional.horizontal(
                start: Radius.circular(ExpressiveShape.medium),
              )
            : ExpressiveShape.radius(ExpressiveShape.medium),
        clipBehavior: Clip.hardEdge,
        child: AnimatedSwitcher(
          duration: _motionDuration(context),
          switchInCurve: ExpressiveMotion.emphasizedDecelerate,
          switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
          layoutBuilder: (current, previous) {
            Widget section(Widget child, {required bool isOutgoing}) =>
                ExcludeFocus(
                  key: child.key,
                  excluding: isOutgoing,
                  child: ExcludeSemantics(
                    excluding: isOutgoing,
                    child: IgnorePointer(ignoring: isOutgoing, child: child),
                  ),
                );
            return Stack(
              alignment: Alignment.center,
              children: [
                for (final child in previous) section(child, isOutgoing: true),
                if (current != null) section(current, isOutgoing: false),
              ],
            );
          },
          transitionBuilder: (child, anim) {
            final slide = Tween<Offset>(
              begin: const Offset(0, 0.015),
              end: Offset.zero,
            ).animate(anim);
            return FadeTransition(
              opacity: anim,
              child: SlideTransition(position: slide, child: child),
            );
          },
          child: switch (shell._section) {
            _ShellSection.chat => KeyedSubtree(
              key: const ValueKey('section-chat'),
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  ctrl.conversationChanges,
                  ctrl.workspaceChanges,
                  ctrl.extensionsChanges,
                ]),
                builder: (context, _) => ChatPage(
                  controller: ctrl,
                  sidebarCollapsed: showSidebarExpand,
                  onToggleSidebar: shell._toggleSidebar,
                  inspectorOpen: showInspector,
                  inspectorTab: shell._inspectorTab,
                  onOpenInspectorTab: shell._openInspectorTab,
                  onOpenReviewFile: shell._openReviewForFile,
                  onOpenPlugins: () => shell._updateShell(() {
                    shell._section = _ShellSection.tools;
                    shell._extensionsTab = 1;
                    shell._focusedPluginId = null;
                  }),
                  onOpenCustomization: shell._openCustomization,
                  onOpenSidecar: shell._openSidecarPanel,
                  onOpenConversation: shell._openConversationById,
                  onOpenMcpAppInSidePane: shell._openMcpAppInSidePane,
                ),
              ),
            ),
            _ShellSection.tools => KeyedSubtree(
              key: const ValueKey('section-tools'),
              child: ListenableBuilder(
                listenable: ctrl.extensionsChanges,
                builder: (context, _) => ExtensionsPage(
                  controller: ctrl,
                  sidebarCollapsed: showSidebarExpand,
                  initialTab: shell._extensionsTab,
                  initialPluginId: shell._focusedPluginId,
                  onPluginSelected: (id) =>
                      shell._updateShell(() => shell._focusedPluginId = id),
                  onTabChanged: (tab) => shell._updateShell(() {
                    shell._extensionsTab = tab;
                    if (tab != 1) shell._focusedPluginId = null;
                  }),
                  onOpenFile: (uri) {
                    ctrl.openFile(uri);
                    shell._updateShell(() {
                      shell._section = _ShellSection.chat;
                      shell._inspectorOpen = true;
                      shell._inspectorPreferredSplitId = ctrl.splitCascadeId;
                      shell._inspectorTab = InspectorTab.files;
                    });
                  },
                  onOpenSidecar: shell._openSidecarPanel,
                  onRunSuggestedPrompt: shell._runSuggestedPrompt,
                  onToggleSidebar: shell._toggleSidebar,
                  onBackToChat: () => shell._updateShell(
                    () => shell._section = _ShellSection.chat,
                  ),
                ),
              ),
            ),
          },
        ),
      ),
    );
  }
}

class _WorkspacePanelSwitcher extends StatelessWidget {
  const _WorkspacePanelSwitcher({
    required this.inspectorSelected,
    required this.onSelect,
  });

  final bool inspectorSelected;
  final ValueChanged<bool> onSelect;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    Widget tab(String label, {required bool inspector}) {
      final selected = inspector == inspectorSelected;
      return Expanded(
        child: Semantics(
          selected: selected,
          child: TextButton(
            style: TextButton.styleFrom(
              backgroundColor: selected ? scheme.secondaryContainer : null,
              foregroundColor: selected
                  ? scheme.onSecondaryContainer
                  : scheme.onSurfaceVariant,
            ),
            onPressed: () {
              if (!selected) onSelect(inspector);
            },
            child: Text(label),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: ExpressiveSpacing.extraSmall),
      child: Row(
        children: [
          tab('Split view', inspector: false),
          const SizedBox(width: ExpressiveSpacing.extraSmall),
          tab('Inspector', inspector: true),
        ],
      ),
    );
  }
}

class _InspectorWorkspace extends StatelessWidget {
  const _InspectorWorkspace(
    this.shell,
    this.ctrl, {
    required this.width,
    required this.switcher,
  });

  final _AgyAppShellState shell;
  final AgyController ctrl;
  final double width;
  final Widget switcher;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: RepaintBoundary(
      child: Column(
        children: [
          switcher,
          Expanded(
            child: InspectorPanel(
              controller: ctrl,
              activeTab: shell._inspectorTab,
              isTerminalVisible: shell._isTerminalVisible,
              focusDiffUri: shell._focusDiffUri,
              focusedSidecarId: shell._focusedSidecarId,
              focusedViewPath: shell._focusedSidecarViewPath,
              focusedMcpApp:
                  shell._focusedMcpApp?.sessionKey ==
                          shell._mcpAppSessionKey(ctrl)
                      ? shell._focusedMcpApp
                      : null,
              isExpandedWidth: shell._inspectorExpanded,
              onToggleExpandWidth: () => shell._updateShell(
                () => shell._inspectorExpanded = !shell._inspectorExpanded,
              ),
              onTabChanged: (tab) =>
                  shell._updateShell(() => shell._inspectorTab = tab),
              onOpenPlugins: () => shell._updateShell(() {
                shell._section = _ShellSection.tools;
                shell._extensionsTab = 1;
                shell._focusedPluginId = null;
              }),
              onOpenPlugin: shell._openCustomization,
              onOpenSideQuestion: (cascadeId) => shell._openSplitConversation(
                ctrl,
                cascadeId,
                isSideQuestion: true,
              ),
              onNewSideQuestion: () {
                shell._updateShell(() {
                  shell._section = _ShellSection.chat;
                  shell._inspectorPreferredSplitId = null;
                });
                ctrl.askSideQuestion('');
              },
              onClose: () =>
                  shell._updateShell(() => shell._inspectorOpen = false),
            ),
          ),
        ],
      ),
    ),
  );
}

class _Sidebar extends StatelessWidget {
  const _Sidebar(this.shell, this.ctrl);

  final _AgyAppShellState shell;
  final AgyController ctrl;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      ctrl.sidebarChanges,
      ctrl.serverChanges,
      ctrl.settingsChanges,
    ]),
    builder: (context, _) => LayoutBuilder(
      builder: (context, constraints) => _buildSidebar(context, constraints),
    ),
  );

  Widget _buildSidebar(BuildContext context, BoxConstraints constraints) {
    final top = Column(
      children: [
        _SidebarToolbar(shell, ctrl),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Column(
            children: [
              _navRow(
                context,
                icon: Icons.add_rounded,
                label: 'New Conversation',
                primary: true,
                selected:
                    shell._section == _ShellSection.chat &&
                    ctrl.activeCascadeId == null &&
                    ctrl.draftProject == null,
                onTap: () {
                  shell._updateShell(() => shell._section = _ShellSection.chat);
                  ctrl.startNewDraft(preserveDraft: true);
                },
              ),
              const SizedBox(height: ExpressiveSpacing.small),
              _navRow(
                context,
                icon: Icons.schedule_rounded,
                label: 'Automations',
                selected:
                    shell._section == _ShellSection.tools &&
                    shell._extensionsTab == 3,
                onTap: () => shell._updateShell(() {
                  shell._extensionsTab = 3;
                  shell._section = _ShellSection.tools;
                }),
              ),
              const SizedBox(height: ExpressiveSpacing.hairline),
              _navRow(
                context,
                icon: Icons.extension_outlined,
                label: 'Plugins',
                selected:
                    shell._section == _ShellSection.tools &&
                    shell._extensionsTab != 3,
                onTap: () => shell._updateShell(() {
                  shell._extensionsTab = 1;
                  shell._section = _ShellSection.tools;
                }),
              ),
            ],
          ),
        ),
        const SizedBox(height: ExpressiveSpacing.medium),
      ],
    );
    final bottom = Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
      child: Column(
        children: [
          _navRow(
            context,
            icon: Icons.settings_outlined,
            label: 'Settings',
            selected: shell._settingsOpen,
            onTap: shell._openSettings,
          ),
          const SizedBox(height: ExpressiveSpacing.extraSmall),
          AccountSwitcherPill(
            controller: ctrl,
            onOpenSettings: () => shell._openSettings(openAccount: true),
            onOpenCluster: () => shell._openInspectorTab(InspectorTab.swarm),
          ),
        ],
      ),
    );
    Widget scrollWhenConstrained(Widget child, double heightFraction) {
      return ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: constraints.maxHeight * heightFraction,
        ),
        child: SingleChildScrollView(primary: false, child: child),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        scrollWhenConstrained(top, 0.55),
        Expanded(child: _SidebarLists(shell, ctrl)),
        scrollWhenConstrained(bottom, 0.3),
      ],
    );
  }
}

class _SidebarToolbar extends StatelessWidget {
  const _SidebarToolbar(this.shell, this.ctrl);

  final _AgyAppShellState shell;
  final AgyController ctrl;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Collapse sidebar (Ctrl+B)',
                visualDensity: VisualDensity.compact,
                onPressed: shell._toggleSidebar,
                icon: Icon(
                  Icons.view_sidebar_outlined,
                  size: ExpressiveIconSize.small,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: 'New Window (Ctrl+Shift+N)',
                visualDensity: VisualDensity.compact,
                onPressed: () => ctrl.openNewWindow(
                  workspaceUri: ctrl.settings.activeWorkspaceUri,
                ),
                icon: Icon(
                  Icons.open_in_new_rounded,
                  size: ExpressiveIconSize.small,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (ctrl.serverStatus.isRunning)
                IconButton(
                  tooltip: 'Refresh',
                  visualDensity: VisualDensity.compact,
                  onPressed: ctrl.refreshConversations,
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: ExpressiveIconSize.small,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              PopupMenuButton<String>(
                popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
                    ? AnimationStyle.noAnimation
                    : null,
                tooltip: 'Filter conversations',
                icon: Icon(
                  Icons.filter_list_rounded,
                  size: ExpressiveIconSize.small,
                  color: shell._sidebarFilter == 'all'
                      ? scheme.onSurfaceVariant
                      : scheme.primary,
                ),
                onSelected: (v) =>
                    shell._updateShell(() => shell._sidebarFilter = v),
                itemBuilder: (_) => [
                  CheckedPopupMenuItem(
                    value: 'all',
                    checked: shell._sidebarFilter == 'all',
                    child: const Text('All conversations'),
                  ),
                  CheckedPopupMenuItem(
                    value: 'pinned',
                    checked: shell._sidebarFilter == 'pinned',
                    child: const Text('Pinned only'),
                  ),
                  CheckedPopupMenuItem(
                    value: 'active',
                    checked: shell._sidebarFilter == 'active',
                    child: const Text('Active / Waiting'),
                  ),
                ],
              ),
              IconButton(
                tooltip: shell._searchOpen
                    ? 'Close search'
                    : 'Search conversations',
                visualDensity: VisualDensity.compact,
                onPressed: shell._toggleSidebarSearch,
                icon: Icon(
                  shell._searchOpen
                      ? Icons.close_rounded
                      : Icons.search_rounded,
                  size: ExpressiveIconSize.small,
                  color: shell._searchOpen
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),

        // Smooth collapsible search field
        AgyAnimatedSize(
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.topCenter,
          child: shell._searchOpen
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                  child: AgySearchField(
                    controller: shell._searchCtrl,
                    focusNode: shell._sidebarSearchFocus,
                    hintText: 'Search conversations…',
                    onChanged: (v) => shell._updateShell(
                      () => shell._searchQuery = v.trim(),
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

class _SidebarLists extends StatelessWidget {
  const _SidebarLists(this.shell, this.ctrl);

  final _AgyAppShellState shell;
  final AgyController ctrl;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final query = shell._searchQuery.toLowerCase();
    final convById = {for (final c in ctrl.conversations) c.cascadeId: c};
    var visibleProjects = List<ProjectItem>.from(ctrl.visibleProjects);
    if (shell._hideEmptyProjects) {
      visibleProjects = visibleProjects
          .where((p) => p.conversationIds.isNotEmpty)
          .toList();
    }
    if (shell._sortProjectsAlpha) {
      visibleProjects.sort(
        (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      );
    }

    final assignedIds = <String>{};
    for (final p in ctrl.visibleProjects) {
      assignedIds.addAll(p.conversationIds);
    }
    final internalProjectConvIds = <String>{};
    for (final p in ctrl.projects) {
      if (p.isInternalProject &&
          p.id != 'outside-of-project' &&
          p.name.toLowerCase() != 'outside of project') {
        internalProjectConvIds.addAll(p.conversationIds);
      }
    }
    bool matchesFilter(ConversationSummary c) {
      if (c.isHiddenFromSidebar ||
          internalProjectConvIds.contains(c.cascadeId)) {
        return false;
      }
      if (query.isNotEmpty && !c.title.toLowerCase().contains(query)) {
        return false;
      }
      if (shell._sidebarFilter == 'pinned') return c.pinned;
      if (shell._sidebarFilter == 'active') {
        return c.isRunning || c.isWaitingForUser;
      }
      return true;
    }

    final pinnedConvs = ctrl.conversations
        .where((c) => c.pinned && !c.archived)
        .where(matchesFilter)
        .toList();
    final unassignedConvs = ctrl.conversations
        .where(
          (c) => !c.pinned && !c.archived && !assignedIds.contains(c.cascadeId),
        )
        .where(matchesFilter)
        .toList();

    final children = <Widget>[
      if (pinnedConvs.isNotEmpty) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: Text(
            'Pinned',
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        for (final c in pinnedConvs) _SidebarChatTile(shell, ctrl, c),
        const SizedBox(height: ExpressiveSpacing.small),
      ],
      _SidebarProjects(shell, ctrl, visibleProjects, convById, query),
      const SizedBox(height: ExpressiveSpacing.small),
      _SidebarConversations(shell, ctrl, unassignedConvs, query),
      if (visibleProjects.isEmpty &&
          unassignedConvs.isEmpty &&
          pinnedConvs.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 24, 12, 12),
          child: Text(
            ctrl.serverStatus.isRunning
                ? 'No conversations yet'
                : 'Waiting for language_server…',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
    ];
    return ListView(
      key: const PageStorageKey('sidebar-conversations'),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      children: children,
    );
  }
}

class _SidebarProjects extends StatelessWidget {
  const _SidebarProjects(
    this.shell,
    this.ctrl,
    this.projects,
    this.convById,
    this.query,
  );

  final _AgyAppShellState shell;
  final AgyController ctrl;
  final List<ProjectItem> projects;
  final Map<String, ConversationSummary> convById;
  final String query;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Collapsible Projects header with Create New Project + filter buttons
        _sectionHeaderRow(
          context,
          title: 'Projects',
          expanded: shell._projectsSectionExpanded || query.isNotEmpty,
          onToggle: () => shell._updateShell(
            () => shell._projectsSectionExpanded =
                !shell._projectsSectionExpanded,
          ),
          actions: [
            IconButton(
              tooltip: 'Create New Project',
              visualDensity: VisualDensity.compact,
              iconSize: ExpressiveIconSize.small,
              onPressed: ctrl.serverStatus.isRunning
                  ? () => shell._createNewProject(ctrl)
                  : null,
              icon: const Icon(Icons.create_new_folder_outlined),
            ),
            PopupMenuButton<String>(
              popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
                  ? AnimationStyle.noAnimation
                  : null,
              tooltip: 'Project display options',
              padding: EdgeInsets.zero,
              iconSize: 16,
              onSelected: (v) {
                shell._updateShell(() {
                  if (v == 'recent') shell._sortProjectsAlpha = false;
                  if (v == 'alpha') shell._sortProjectsAlpha = true;
                  if (v == 'empty') {
                    shell._hideEmptyProjects = !shell._hideEmptyProjects;
                  }
                });
              },
              itemBuilder: (_) => [
                CheckedPopupMenuItem(
                  value: 'recent',
                  checked: !shell._sortProjectsAlpha,
                  child: const Text('Sort by recent'),
                ),
                CheckedPopupMenuItem(
                  value: 'alpha',
                  checked: shell._sortProjectsAlpha,
                  child: const Text('Sort A–Z'),
                ),
                CheckedPopupMenuItem(
                  value: 'empty',
                  checked: shell._hideEmptyProjects,
                  child: const Text('Hide empty projects'),
                ),
              ],
              child: SizedBox(
                width: 32,
                height: 32,
                child: Icon(
                  Icons.tune_rounded,
                  size: ExpressiveIconSize.inline,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
        AgyAnimatedSize(
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.topCenter,
          child: (shell._projectsSectionExpanded || query.isNotEmpty)
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final proj in projects)
                      ..._buildProjectGroup(
                        context,
                        ctrl,
                        proj,
                        convById,
                        query,
                      ),
                  ],
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  List<Widget> _buildProjectGroup(
    BuildContext context,
    AgyController ctrl,
    ProjectItem proj,
    Map<String, ConversationSummary> convById,
    String query,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final matchingConvs = proj.conversationIds
        .map((id) => convById[id])
        .whereType<ConversationSummary>()
        .where((c) => query.isEmpty || c.title.toLowerCase().contains(query))
        .toList();

    if (query.isNotEmpty &&
        matchingConvs.isEmpty &&
        !proj.name.toLowerCase().contains(query)) {
      return const [];
    }

    if (!shell._initializedProjectExpansion && ctrl.projects.isNotEmpty) {
      shell._initializedProjectExpansion = true;
      for (final p in ctrl.projects.take(3)) {
        if (p.conversationIds.isNotEmpty) {
          shell._expandedProjects.add(p.id);
        }
      }
    }

    final expanded =
        query.isNotEmpty || shell._expandedProjects.contains(proj.id);

    return [
      _SidebarProjectRow(
        project: proj,
        expanded: expanded,
        conversationCount: matchingConvs.length,
        onToggleExpand: () {
          shell._updateShell(() {
            if (shell._expandedProjects.contains(proj.id)) {
              shell._expandedProjects.remove(proj.id);
            } else {
              shell._expandedProjects.add(proj.id);
            }
          });
          if (proj.workspaceUris.isNotEmpty) {
            ctrl.openWorkspace(proj.workspaceUris.first);
          }
        },
        onNewConversation: () {
          shell._updateShell(() {
            shell._section = _ShellSection.chat;
            shell._expandedProjects.add(proj.id);
          });
          ctrl.startNewConversationInProject(proj);
        },
        onOpenFiles: proj.workspaceUris.isNotEmpty
            ? () {
                ctrl.openWorkspace(proj.workspaceUris.first);
                shell._updateShell(() {
                  shell._section = _ShellSection.chat;
                  shell._inspectorOpen = true;
                  shell._inspectorPreferredSplitId = ctrl.splitCascadeId;
                  shell._inspectorTab = InspectorTab.files;
                });
              }
            : null,
        onRevealInExplorer: proj.workspaceUris.isNotEmpty
            ? () => shell._revealInFileManager(
                fileUriToPath(proj.workspaceUris.first),
              )
            : null,
        onRefresh: ctrl.refreshConversations,
      ),
      AgyAnimatedSize(
        duration: ExpressiveMotion.durationFast,
        curve: ExpressiveMotion.emphasizedDecelerate,
        alignment: Alignment.topCenter,
        child: expanded
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (matchingConvs.isEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(34, 2, 10, 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              'No conversations',
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(
                                    color: scheme.onSurfaceVariant.withValues(
                                      alpha: 0.7,
                                    ),
                                  ),
                            ),
                          ),
                          InkWell(
                            borderRadius: BorderRadius.circular(999),
                            onTap: () {
                              shell._updateShell(
                                () => shell._section = _ShellSection.chat,
                              );
                              ctrl.startNewConversationInProject(proj);
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              child: Text(
                                '+ New',
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(
                                      color: scheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  else
                    for (final c in matchingConvs.take(15))
                      Padding(
                        padding: const EdgeInsets.only(left: 14),
                        child: _SidebarChatTile(shell, ctrl, c),
                      ),
                ],
              )
            : const SizedBox.shrink(),
      ),
    ];
  }
}

class _SidebarConversations extends StatelessWidget {
  const _SidebarConversations(
    this.shell,
    this.ctrl,
    this.unassignedConvs,
    this.query,
  );

  final _AgyAppShellState shell;
  final AgyController ctrl;
  final List<ConversationSummary> unassignedConvs;
  final String query;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Collapsible Conversations header with `+` (New Conversation without project)
        _sectionHeaderRow(
          context,
          title: 'Conversations',
          expanded: shell._conversationsSectionExpanded || query.isNotEmpty,
          onToggle: () => shell._updateShell(
            () => shell._conversationsSectionExpanded =
                !shell._conversationsSectionExpanded,
          ),
          actions: [
            IconButton(
              tooltip: 'New Conversation',
              visualDensity: VisualDensity.compact,
              iconSize: ExpressiveIconSize.small,
              onPressed: () {
                shell._updateShell(() => shell._section = _ShellSection.chat);
                ctrl.startNewDraft(preserveDraft: true);
              },
              icon: const Icon(Icons.add_rounded),
            ),
          ],
        ),
        AgyAnimatedSize(
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.topCenter,
          child: (shell._conversationsSectionExpanded || query.isNotEmpty)
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final c in unassignedConvs)
                      _SidebarChatTile(shell, ctrl, c),
                  ],
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

class _SidebarChatTile extends StatelessWidget {
  const _SidebarChatTile(this.shell, this.ctrl, this.item);

  final _AgyAppShellState shell;
  final AgyController ctrl;
  final ConversationSummary item;

  @override
  Widget build(BuildContext context) => _SidebarConversationTile(
    item: item,
    selected:
        shell._section == _ShellSection.chat &&
        item.cascadeId == ctrl.activeCascadeId,
    onTap: () {
      shell._updateShell(() => shell._section = _ShellSection.chat);
      ctrl.selectConversation(item.cascadeId);
    },
    onOpenInSplit: () => shell._openSplitConversation(ctrl, item.cascadeId),
    onTogglePin: () => ctrl.updateConversationAnnotations(
      item.cascadeId,
      pinned: !item.pinned,
    ),
    onRename: () => shell._promptRename(context, ctrl, item),
    onFork: () {
      shell._updateShell(() => shell._section = _ShellSection.chat);
      ctrl.forkConversation(item.cascadeId);
    },
    onCopyMarkdown: () =>
        shell._copyConversationMarkdown(context, ctrl, item.cascadeId),
    onDelete: () =>
        confirmConversationDeletion(context, ctrl, item.cascadeId, item.title),
  );
}

Widget _sectionHeaderRow(
  BuildContext context, {
  required String title,
  required bool expanded,
  required VoidCallback onToggle,
  List<Widget> actions = const [],
}) {
  final scheme = Theme.of(context).colorScheme;
  return Padding(
    padding: const EdgeInsets.fromLTRB(8, 2, 4, 4),
    child: Row(
      children: [
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: onToggle,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    AnimatedRotation(
                      turns: expanded ? 0.0 : -0.25,
                      duration: _motionDuration(context),
                      curve: ExpressiveMotion.emphasizedDecelerate,
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 14,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        for (var i = 0; i < actions.length; i++) ...[
          if (i > 0) const SizedBox(width: 2),
          actions[i],
        ],
      ],
    ),
  );
}

Widget _navRow(
  BuildContext context, {
  required IconData icon,
  required String label,
  required bool selected,
  bool primary = false,
  required VoidCallback onTap,
}) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final foreground = switch ((primary, selected)) {
    (true, true) => scheme.onPrimaryContainer,
    (true, false) => scheme.primary,
    (false, true) => scheme.onSecondaryContainer,
    (false, false) => scheme.onSurface,
  };
  final background = switch ((primary, selected)) {
    (true, true) => scheme.primaryContainer,
    (true, false) => scheme.surfaceContainer,
    (false, true) => scheme.secondaryContainer,
    (false, false) => Colors.transparent,
  };
  return Semantics(
    selected: selected,
    button: true,
    child: Material(
      color: background,
      animationDuration: _motionDuration(context),
      borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 32),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: ExpressiveIconSize.small,
                  color: primary || selected
                      ? foreground
                      : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: ExpressiveSpacing.small),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: primary || selected
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: foreground,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _SidebarProjectRow extends StatefulWidget {
  const _SidebarProjectRow({
    required this.project,
    required this.expanded,
    required this.conversationCount,
    required this.onToggleExpand,
    required this.onNewConversation,
    required this.onOpenFiles,
    required this.onRevealInExplorer,
    required this.onRefresh,
  });

  final ProjectItem project;
  final bool expanded;
  final int conversationCount;
  final VoidCallback onToggleExpand;
  final VoidCallback onNewConversation;
  final VoidCallback? onOpenFiles;
  final VoidCallback? onRevealInExplorer;
  final VoidCallback onRefresh;

  @override
  State<_SidebarProjectRow> createState() => _SidebarProjectRowState();
}

class _SidebarProjectRowState extends State<_SidebarProjectRow> {
  bool _hovered = false;

  Future<void> _openContextMenu(Offset globalPos) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final position = RelativeRect.fromRect(
      Rect.fromLTWH(globalPos.dx, globalPos.dy, 1, 1),
      Offset.zero & overlay.size,
    );
    final selected = await showMenu<String>(
      context: context,
      position: position,
      items: [
        const PopupMenuItem(
          value: 'new',
          child: Row(
            children: [
              Icon(Icons.add_rounded, size: 16),
              SizedBox(width: 8),
              Flexible(
                child: Text(
                  'New Conversation in Project',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
        if (widget.onOpenFiles != null)
          const PopupMenuItem(
            value: 'files',
            child: Row(
              children: [
                Icon(Icons.folder_copy_outlined, size: 16),
                SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'Open in Files',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        if (widget.onRevealInExplorer != null)
          const PopupMenuItem(
            value: 'explorer',
            child: Row(
              children: [
                Icon(Icons.open_in_new_rounded, size: 16),
                SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'Open Folder in Explorer',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        const PopupMenuItem(
          value: 'refresh',
          child: Row(
            children: [
              Icon(Icons.refresh_rounded, size: 16),
              SizedBox(width: 8),
              Flexible(
                child: Text(
                  'Refresh',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ],
    );
    if (selected == 'new') widget.onNewConversation();
    if (selected == 'files') widget.onOpenFiles?.call();
    if (selected == 'explorer') widget.onRevealInExplorer?.call();
    if (selected == 'refresh') widget.onRefresh();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapDown: (d) => _openContextMenu(d.globalPosition),
        child: Material(
          color: _hovered ? scheme.surfaceContainer : Colors.transparent,
          borderRadius: const BorderRadius.all(Radius.circular(6)),
          animationDuration: _motionDuration(context),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: widget.onToggleExpand,
            child: Container(
              constraints: const BoxConstraints(minHeight: 32),
              padding: const EdgeInsets.fromLTRB(8, 3, 6, 3),
              child: Row(
                children: [
                  AnimatedRotation(
                    turns: widget.expanded ? 0.25 : 0.0,
                    duration: _motionDuration(context),
                    curve: ExpressiveMotion.emphasizedDecelerate,
                    child: Icon(
                      Icons.chevron_right_rounded,
                      size: ExpressiveIconSize.inline,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    widget.project.isCloud
                        ? Icons.cloud_outlined
                        : (widget.expanded
                              ? Icons.folder_open_rounded
                              : Icons.folder_outlined),
                    size: ExpressiveIconSize.inline,
                    color: widget.expanded || widget.project.isCloud
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      widget.project.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                  ),
                  if (_hovered) ...[
                    Builder(
                      builder: (btnCtx) => Tooltip(
                        message: 'Project actions',
                        child: InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () {
                            final box = btnCtx.findRenderObject() as RenderBox?;
                            if (box != null) {
                              final pos = box.localToGlobal(
                                Offset(0, box.size.height),
                              );
                              _openContextMenu(pos);
                            }
                          },
                          child: SizedBox(
                            width: 26,
                            height: 26,
                            child: Icon(
                              Icons.more_vert_rounded,
                              size: ExpressiveIconSize.inline,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    Tooltip(
                      message: 'New Conversation in Project',
                      child: InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: widget.onNewConversation,
                        child: SizedBox(
                          width: 26,
                          height: 26,
                          child: Icon(
                            Icons.add_rounded,
                            size: ExpressiveIconSize.inline,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ] else if (widget.conversationCount > 0) ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      child: Text(
                        '${widget.conversationCount}',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarConversationTile extends StatefulWidget {
  const _SidebarConversationTile({
    required this.item,
    required this.selected,
    required this.onTap,
    this.onOpenInSplit,
    required this.onTogglePin,
    required this.onRename,
    required this.onFork,
    required this.onCopyMarkdown,
    required this.onDelete,
  });

  final ConversationSummary item;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onOpenInSplit;
  final VoidCallback onTogglePin;
  final VoidCallback onRename;
  final VoidCallback onFork;
  final VoidCallback onCopyMarkdown;
  final VoidCallback onDelete;

  @override
  State<_SidebarConversationTile> createState() =>
      _SidebarConversationTileState();
}

class _SidebarConversationTileState extends State<_SidebarConversationTile> {
  bool _hovered = false;

  Future<void> _openContextMenu(Offset globalPos) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final position = RelativeRect.fromRect(
      Rect.fromLTWH(globalPos.dx, globalPos.dy, 1, 1),
      Offset.zero & overlay.size,
    );
    final selected = await showMenu<String>(
      context: context,
      position: position,
      items: [
        const PopupMenuItem(
          value: 'open',
          child: Row(
            children: [
              Icon(Icons.chat_bubble_outline_rounded, size: 15),
              SizedBox(width: 8),
              Flexible(child: Text('Open')),
            ],
          ),
        ),
        if (widget.onOpenInSplit != null)
          const PopupMenuItem(
            value: 'split',
            child: Row(
              children: [
                Icon(Icons.vertical_split_rounded, size: 15),
                SizedBox(width: 8),
                Flexible(child: Text('Open in Split View')),
              ],
            ),
          ),
        PopupMenuItem(
          value: 'pin',
          child: Row(
            children: [
              Icon(
                widget.item.pinned
                    ? Icons.push_pin_outlined
                    : Icons.push_pin_rounded,
                size: 15,
              ),
              const SizedBox(width: 8),
              Flexible(child: Text(widget.item.pinned ? 'Unpin' : 'Pin')),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'rename',
          child: Row(
            children: [
              Icon(Icons.edit_outlined, size: 15),
              SizedBox(width: 8),
              Flexible(child: Text('Rename')),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'fork',
          child: Row(
            children: [
              Icon(Icons.fork_right_rounded, size: 15),
              SizedBox(width: 8),
              Flexible(child: Text('Fork')),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'markdown',
          child: Row(
            children: [
              Icon(Icons.copy_rounded, size: 15),
              SizedBox(width: 8),
              Flexible(child: Text('Copy as Markdown')),
            ],
          ),
        ),
        const PopupMenuItem(
          value: 'delete',
          child: Row(
            children: [
              Icon(Icons.delete_outline_rounded, size: 15),
              SizedBox(width: 8),
              Flexible(child: Text('Delete')),
            ],
          ),
        ),
      ],
    );
    if (selected == 'open') widget.onTap();
    if (selected == 'split') widget.onOpenInSplit?.call();
    if (selected == 'pin') widget.onTogglePin();
    if (selected == 'rename') widget.onRename();
    if (selected == 'fork') widget.onFork();
    if (selected == 'markdown') widget.onCopyMarkdown();
    if (selected == 'delete') widget.onDelete();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final secondary = widget.selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapDown: (d) => _openContextMenu(d.globalPosition),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: Material(
            color: widget.selected
                ? scheme.secondaryContainer
                : (_hovered ? scheme.surfaceContainer : Colors.transparent),
            borderRadius: const BorderRadius.all(Radius.circular(6)),
            animationDuration: _motionDuration(context),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: widget.onTap,
              onDoubleTap: widget.onRename,
              child: Container(
                constraints: const BoxConstraints(minHeight: 32),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 3,
                ),
                child: Row(
                  children: [
                    if (widget.item.pinned) ...[
                      Icon(
                        Icons.push_pin_rounded,
                        size: 12,
                        color: widget.selected ? secondary : scheme.primary,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              widget.item.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    fontWeight: widget.selected
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                    color: widget.selected
                                        ? scheme.onSecondaryContainer
                                        : scheme.onSurface,
                                  ),
                            ),
                          ),
                          if (widget.item.isCloud) ...[
                            const SizedBox(width: 5),
                            Icon(
                              Icons.cloud_outlined,
                              size: 13,
                              color: secondary,
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    if (_hovered)
                      Builder(
                        builder: (btnCtx) => Tooltip(
                          message: 'Conversation actions',
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () {
                              final box =
                                  btnCtx.findRenderObject() as RenderBox?;
                              if (box != null) {
                                final pos = box.localToGlobal(
                                  Offset(0, box.size.height),
                                );
                                _openContextMenu(pos);
                              }
                            },
                            child: SizedBox(
                              width: 26,
                              height: 26,
                              child: Icon(
                                Icons.more_vert_rounded,
                                size: 15,
                                color: secondary,
                              ),
                            ),
                          ),
                        ),
                      )
                    else if (widget.item.isRunning ||
                        widget.item.isWaitingForUser)
                      Tooltip(
                        message: widget.item.isRunning
                            ? 'Running'
                            : 'Waiting for input',
                        child: Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: widget.item.isRunning
                                ? (widget.selected ? secondary : scheme.primary)
                                : AppTheme.orange(context),
                          ),
                        ),
                      )
                    else if (widget.item.shortAgeLabel.isNotEmpty)
                      Text(
                        widget.item.shortAgeLabel,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: secondary,
                          fontFeatures: const [FontFeature.tabularFigures()],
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
}
