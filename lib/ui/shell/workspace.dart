import 'dart:math' as math;

import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../pages/chat_page.dart';
import '../pages/extensions_page.dart';
import '../pages/inspector/overview.dart';
import '../pages/inspector_panel.dart';
import '../widgets/popover_motion.dart';

import 'navigation.dart';

class MainWorkspace extends StatelessWidget {
  const MainWorkspace(
    this.shell,
    this.ctrl, {
    super.key,
    required this.showInspector,
    required this.showSidebarExpand,
  });

  final bool showSidebarExpand;

  final ShellNavigation shell;
  final AgyController ctrl;
  final bool showInspector;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final showOverviewOverlay =
        shell.section == ShellSection.chat && shell.overviewOpen;
    return Material(
      color: scheme.surface,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
      clipBehavior: Clip.hardEdge,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _KeepAliveSectionDeck(
            section: shell.section,
            chatPropsKey: (
              ctrl,
              showSidebarExpand,
              showInspector,
              shell.inspectorTab,
              shell.overviewOpen,
            ),
            toolsPropsKey: (
              ctrl,
              showSidebarExpand,
              shell.extensionsTab,
              shell.focusedPluginId,
            ),
            chatBuilder: () => ChatPage(
              controller: ctrl,
              sidebarCollapsed: showSidebarExpand,
              onToggleSidebar: shell.toggleSidebar,
              inspectorOpen: showInspector,
              inspectorTab: shell.inspectorTab,
              overviewOpen: shell.overviewOpen,
              onOpenInspectorTab: shell.openInspectorTab,
              onOpenBackgroundTask: shell.openBackgroundTask,
              onOpenReviewFile: shell.openReviewForFile,
              onOpenPlugins: () => shell.updateShell(() {
                shell.overviewOpen = false;
                shell.section = ShellSection.tools;
                shell.extensionsTab = 1;
                shell.focusedPluginId = null;
              }),
              onOpenCustomization: shell.openCustomization,
              onOpenSidecar: shell.openSidecarPanel,
              onOpenConversation: shell.openConversationById,
              onOpenMcpAppInSidePane: shell.openMcpAppInSidePane,
            ),
            toolsBuilder: () => ListenableBuilder(
              listenable: ctrl.extensionsChanges,
              builder: (context, _) => ExtensionsPage(
                controller: ctrl,
                sidebarCollapsed: showSidebarExpand,
                initialTab: shell.extensionsTab,
                initialPluginId: shell.focusedPluginId,
                onPluginSelected: (id) =>
                    shell.updateShell(() => shell.focusedPluginId = id),
                onTabChanged: (tab) => shell.updateShell(() {
                  shell.extensionsTab = tab;
                  if (tab != 1) shell.focusedPluginId = null;
                }),
                onOpenFile: (uri) {
                  ctrl.openFile(uri);
                  shell.updateShell(() {
                    shell.overviewOpen = false;
                    shell.section = ShellSection.chat;
                    shell.inspectorOpen = true;
                    shell.inspectorPreferredSplitId = ctrl.splitCascadeId;
                    shell.inspectorTab = InspectorTab.files;
                  });
                },
                onOpenSidecar: shell.openSidecarPanel,
                onRunSuggestedPrompt: shell.runSuggestedPrompt,
                onToggleSidebar: shell.toggleSidebar,
                onBackToChat: () =>
                    shell.updateShell(() => shell.section = ShellSection.chat),
              ),
            ),
          ),
          if (showOverviewOverlay)
            Positioned.fill(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final narrow = constraints.maxWidth < 760;
                  final cardWidth = math.min(
                    320.0,
                    math.max(220.0, constraints.maxWidth - 20.0),
                  );
                  final cardMaxHeight = math.max(
                    120.0,
                    constraints.maxHeight - 56.0,
                  );
                  return Stack(
                    children: [
                      if (narrow)
                        Positioned.fill(
                          child: GestureDetector(
                            behavior: HitTestBehavior.translucent,
                            onTap: () => shell.updateShell(
                              () => shell.overviewOpen = false,
                            ),
                          ),
                        ),
                      Positioned(
                        top: 46,
                        right: 10,
                        width: cardWidth,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: cardMaxHeight,
                          ),
                          child: PopoverMotion(
                            alignment: Alignment.topRight,
                            slideOffset: const Offset(0, -6),
                            child: OverviewFloatingOverlay(
                              controller: ctrl,
                              onOpenTab: (tab) {
                                shell.updateShell(
                                  () => shell.overviewOpen = false,
                                );
                                shell.openInspectorTab(tab);
                              },
                              onOpenBackgroundTask: shell.openBackgroundTask,
                              onClose: () => shell.updateShell(
                                () => shell.overviewOpen = false,
                              ),
                              onOpenPlugins: () => shell.updateShell(() {
                                shell.overviewOpen = false;
                                shell.section = ShellSection.tools;
                                shell.extensionsTab = 1;
                                shell.focusedPluginId = null;
                              }),
                              onOpenSideQuestion: (cascadeId) {
                                shell.updateShell(
                                  () => shell.overviewOpen = false,
                                );
                                shell.openSplitConversation(
                                  ctrl,
                                  cascadeId,
                                  isSideQuestion: true,
                                );
                              },
                              onNewSideQuestion: () {
                                shell.updateShell(() {
                                  shell.overviewOpen = false;
                                  shell.section = ShellSection.chat;
                                  shell.inspectorPreferredSplitId = null;
                                });
                                ctrl.askSideQuestion('');
                              },
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// Keep-alive section deck modeled on keqdroid's `_HomeTabPage`: keeps
/// `ChatPage` mounted offstage with tickers disabled while browsing
/// `Extensions` (and vice versa once visited) so switching sections incurs
/// zero widget re-inflation and uses a single GPU-composited incoming fade.
class _KeepAliveSectionDeck extends StatefulWidget {
  const _KeepAliveSectionDeck({
    required this.section,
    required this.chatPropsKey,
    required this.toolsPropsKey,
    required this.chatBuilder,
    required this.toolsBuilder,
  });

  final ShellSection section;
  final Object chatPropsKey;
  final Object toolsPropsKey;
  final Widget Function() chatBuilder;
  final Widget Function() toolsBuilder;

  @override
  State<_KeepAliveSectionDeck> createState() => _KeepAliveSectionDeckState();
}

class _KeepAliveSectionDeckState extends State<_KeepAliveSectionDeck>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 140),
    value: 1.0,
  );
  late final Animation<double> _curved = CurvedAnimation(
    parent: _anim,
    curve: ExpressiveMotion.spatialFastCurve,
  );
  final Set<ShellSection> _visited = {};
  final Map<ShellSection, Widget> _cachedWidgets = {};
  final Map<ShellSection, Object> _cachedKeys = {};
  ShellSection? _outgoing;

  Object _propsKeyFor(ShellSection s) => switch (s) {
    ShellSection.chat => widget.chatPropsKey,
    ShellSection.tools => widget.toolsPropsKey,
  };

  Widget _widgetFor(ShellSection s) {
    final key = _propsKeyFor(s);
    final existing = _cachedWidgets[s];
    if (existing != null && _cachedKeys[s] == key) return existing;
    final built = switch (s) {
      ShellSection.chat => widget.chatBuilder(),
      ShellSection.tools => widget.toolsBuilder(),
    };
    _cachedWidgets[s] = built;
    _cachedKeys[s] = key;
    return built;
  }

  @override
  void initState() {
    super.initState();
    _visited.add(widget.section);
    _widgetFor(widget.section);
  }

  @override
  void didUpdateWidget(covariant _KeepAliveSectionDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    _visited.add(widget.section);
    _widgetFor(widget.section);
    if (oldWidget.section == widget.section) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _outgoing = null;
      _anim.value = 1.0;
      return;
    }
    _outgoing = oldWidget.section;
    _anim.forward(from: 0.0).whenComplete(() {
      if (mounted && _outgoing != null) {
        setState(() => _outgoing = null);
      }
    });
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  Widget _buildSlot({
    required ShellSection s,
    required bool isActive,
    required bool isVisible,
    required bool animateIn,
    required Animation<Offset> slide,
    required Color surface,
  }) => KeyedSubtree(
    key: ValueKey('section-${s.name}'),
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
                    ? slide
                    : const AlwaysStoppedAnimation<Offset>(Offset.zero),
                child: ColoredBox(
                  color: surface,
                  child: _widgetFor(s),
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
    final surface = Theme.of(context).colorScheme.surface;
    final animating = _outgoing != null && _anim.isAnimating;
    final slide = Tween<Offset>(
      begin: const Offset(0, 0.012),
      end: Offset.zero,
    ).animate(_curved);

    final background = <ShellSection>[
      for (final s in _visited)
        if (s != widget.section) s,
    ];

    return Stack(
      fit: StackFit.expand,
      children: [
        for (final s in background)
          _buildSlot(
            s: s,
            isActive: false,
            isVisible: animating && s == _outgoing,
            animateIn: false,
            slide: slide,
            surface: surface,
          ),
        _buildSlot(
          s: widget.section,
          isActive: true,
          isVisible: true,
          animateIn: animating,
          slide: slide,
          surface: surface,
        ),
      ],
    );
  }
}

class WorkspacePanelSwitcher extends StatelessWidget {
  const WorkspacePanelSwitcher({
    super.key,
    required this.inspectorSelected,
    required this.onSelect,
  });

  final bool inspectorSelected;
  final ValueChanged<bool> onSelect;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: ExpressiveSpacing.extraSmall),
      child: ExpressiveSlidingToggle<bool>(
        compact: true,
        corner: ExpressiveShape.medium,
        selected: inspectorSelected,
        onSelected: onSelect,
        options: [
          ExpressiveToggleOption<bool>(
            value: false,
            label: context.tr('Split view'),
          ),
          ExpressiveToggleOption<bool>(
            value: true,
            label: context.tr('Inspector'),
          ),
        ],
      ),
    );
  }
}

class InspectorWorkspace extends StatelessWidget {
  const InspectorWorkspace(
    this.shell,
    this.ctrl, {
    super.key,
    required this.width,
    required this.switcher,
  });

  final ShellNavigation shell;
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
              activeTab: shell.inspectorTab,
              isTerminalVisible: shell.isTerminalVisible,
              focusDiffUri: shell.focusDiffUri,
              focusedSidecarId: shell.focusedSidecarId,
              focusedViewPath: shell.focusedSidecarViewPath,
              focusedBackgroundTaskId: shell.focusedBackgroundTaskId,
              onOpenBackgroundTask: shell.openBackgroundTask,
              focusedMcpApp:
                  shell.focusedMcpApp?.sessionKey ==
                          shell.mcpAppSessionKey(ctrl)
                      ? shell.focusedMcpApp
                      : null,
              isExpandedWidth: shell.inspectorExpanded,
              onToggleExpandWidth: () => shell.updateShell(
                () => shell.inspectorExpanded = !shell.inspectorExpanded,
              ),
              onTabChanged: (tab) {
                if (tab == InspectorTab.overview) {
                  shell.updateShell(() {
                    shell.inspectorOpen = false;
                    shell.overviewOpen = true;
                  });
                  ctrl.refreshActiveDiffs();
                } else {
                  shell.updateShell(() => shell.inspectorTab = tab);
                }
              },
              onOpenPlugins: () => shell.updateShell(() {
                shell.section = ShellSection.tools;
                shell.extensionsTab = 1;
                shell.focusedPluginId = null;
              }),
              onOpenPlugin: shell.openCustomization,
              onOpenSideQuestion: (cascadeId) => shell.openSplitConversation(
                ctrl,
                cascadeId,
                isSideQuestion: true,
              ),
              onNewSideQuestion: () {
                shell.updateShell(() {
                  shell.section = ShellSection.chat;
                  shell.inspectorPreferredSplitId = null;
                });
                ctrl.askSideQuestion('');
              },
              onClose: () =>
                  shell.updateShell(() => shell.inspectorOpen = false),
            ),
          ),
        ],
      ),
    ),
  );
}
