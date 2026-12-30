import 'dart:async';

import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import 'plugin_detail_view.dart';

import 'extensions/mcp.dart';
import 'extensions/installed.dart';
import 'extensions/marketplace.dart';
import 'extensions/customizations.dart';
import 'extensions/automations.dart';

export 'extensions/marketplace.dart' show launchSafeMarketplaceDocsUrl;

/// Borderless Material 3 Expressive hub for MCP servers, plugins,
/// skills, rules, workflows, triggers, sidecars, and the Antigravity Marketplace.
class ExtensionsPage extends StatefulWidget {
  const ExtensionsPage({
    super.key,
    required this.controller,
    required this.sidebarCollapsed,
    required this.onToggleSidebar,
    required this.onBackToChat,
    this.initialTab = 1,
    this.initialPluginId,
    this.onTabChanged,
    this.onPluginSelected,
    this.onOpenFile,
    this.onOpenSidecar,
    this.onRunSuggestedPrompt,
  });

  final AgyController controller;
  final bool sidebarCollapsed;
  final VoidCallback onToggleSidebar;
  final VoidCallback onBackToChat;
  final int initialTab;
  final String? initialPluginId;
  final ValueChanged<int>? onTabChanged;
  final ValueChanged<String?>? onPluginSelected;
  final ValueChanged<String>? onOpenFile;
  final void Function(String sidecarId, String viewPath)? onOpenSidecar;
  final ValueChanged<String>? onRunSuggestedPrompt;

  @override
  State<ExtensionsPage> createState() => _ExtensionsPageState();
}

class _ExtensionsPageState extends State<ExtensionsPage> {
  late int _tab;
  String? _selectedPluginId;
  String _pluginFilter = 'all'; // all | enabled | disabled | builtin
  String _selectedShelfId = '';
  String _marketplaceSort = 'MARKETPLACE_SORT_MOST_INSTALLED';
  final _tabKeys = <int, GlobalKey>{};
  final TextEditingController _pluginSearchCtrl = TextEditingController();
  final TextEditingController _marketSearchCtrl = TextEditingController();
  final Set<String> _expandedMcpServers = {};
  Timer? _marketSearchDebounce;
  String _lastMarketSearchQuery = '';
  Future<({List<CustomizationItem> hooks, List<CustomizationItem> subagents})>?
  _localCustomizations;

  void _openInstalledPlugin(String id) {
    setState(() => _tab = 1);
    widget.onTabChanged?.call(1);
    _selectPlugin(id);
  }

  void _browseMarketplace() {
    setState(() => _tab = 4);
    widget.onTabChanged?.call(4);
    _loadMarketplace();
  }

  void _selectPlugin(String? id) {
    setState(() => _selectedPluginId = id);
    widget.onPluginSelected?.call(id);
  }

  void _revealTab({bool animate = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final current = _tabKeys[_tab]?.currentContext;
      if (!mounted || current == null) return;
      Scrollable.ensureVisible(
        current,
        alignment: 0.5,
        duration: animate && !MediaQuery.disableAnimationsOf(current)
            ? ExpressiveMotion.durationFast
            : Duration.zero,
        curve: ExpressiveMotion.emphasizedDecelerate,
      );
    });
  }

  void _scheduleMarketplaceLoadIfNeeded({bool force = false}) {
    if (_tab != 4) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _tab == 4) {
        _loadMarketplace(force: force);
      }
    });
  }

  void _loadMarketplace({bool force = false}) {
    unawaited(
      widget.controller.loadMarketplace(
        query: _marketSearchCtrl.text.trim(),
        groupId: _selectedShelfId,
        sort: _marketplaceSort,
        force: force,
      ),
    );
  }

  void _onMarketplaceSearchChanged() {
    final query = _marketSearchCtrl.text.trim();
    if (query == _lastMarketSearchQuery) return;
    _lastMarketSearchQuery = query;
    _marketSearchDebounce?.cancel();
    _marketSearchDebounce = Timer(const Duration(milliseconds: 280), () {
      if (mounted && _tab == 4) {
        _loadMarketplace(force: true);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
    _selectedPluginId = widget.initialPluginId;
    if (_tab == 2) _localCustomizations = loadLocalCustomizations(widget.controller.settings.uiLanguage);
    _lastMarketSearchQuery = _marketSearchCtrl.text.trim();
    _marketSearchCtrl.addListener(_onMarketplaceSearchChanged);
    _revealTab();
    _scheduleMarketplaceLoadIfNeeded();
  }

  @override
  void didUpdateWidget(covariant ExtensionsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab &&
        _tab != widget.initialTab) {
      _tab = widget.initialTab;
      if (_tab == 2) _localCustomizations = loadLocalCustomizations(widget.controller.settings.uiLanguage);
      _revealTab();
      _scheduleMarketplaceLoadIfNeeded();
    }
    if (oldWidget.initialPluginId != widget.initialPluginId) {
      _selectedPluginId = widget.initialPluginId;
    }
  }

  @override
  void dispose() {
    _marketSearchDebounce?.cancel();
    _marketSearchCtrl.removeListener(_onMarketplaceSearchChanged);
    _pluginSearchCtrl.dispose();
    _marketSearchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 880),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(ctrl),
            ListenableBuilder(
              listenable: ctrl.extensionsChanges,
              builder: (context, _) => _buildTabs(context),
            ),
            Expanded(
              child: AnimatedSwitcher(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : ExpressiveMotion.durationFast,
                switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                layoutBuilder: (current, previous) {
                  Widget page(Widget child, {required bool active}) =>
                      ExcludeFocus(
                        key: child.key,
                        excluding: !active,
                        child: IgnorePointer(
                          ignoring: !active,
                          child: ExcludeSemantics(
                            excluding: !active,
                            child: child,
                          ),
                        ),
                      );
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      for (final child in previous) page(child, active: false),
                      if (current != null) page(current, active: true),
                    ],
                  );
                },
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween(
                      begin: const Offset(0, 0.025),
                      end: Offset.zero,
                    ).animate(animation),
                    child: child,
                  ),
                ),
                child: KeyedSubtree(
                  key: ValueKey(
                    '$_tab:${_tab == 1 ? _selectedPluginId ?? "" : ""}',
                  ),
                  child: _buildControllerTab(ctrl, _tab),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(AgyController ctrl) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final compact =
            constraints.maxWidth <
            280 + MediaQuery.textScalerOf(context).scale(160);
        return Row(
          children: [
            if (widget.sidebarCollapsed) ...[
              IconButton(
                tooltip: context.tr('Expand sidebar (Ctrl+B)'),
                onPressed: widget.onToggleSidebar,
                icon: const Icon(Symbols.view_sidebar_rounded, size: 19),
              ),
              const SizedBox(width: 4),
            ],
            if (compact)
              IconButton(
                tooltip: context.tr('Chat'),
                onPressed: widget.onBackToChat,
                icon: const Icon(Symbols.arrow_back_rounded),
              )
            else
              TextButton.icon(
                onPressed: widget.onBackToChat,
                icon: const Icon(Symbols.arrow_back_rounded, size: 18),
                label: Text(context.tr('Chat')),
              ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                _tab == 3 ? context.tr('Automations') : context.tr('Plugins & Tools'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(width: 8),
            ListenableBuilder(
              listenable: ctrl.serverChanges,
              builder: (context, _) {
                final running = ctrl.serverStatus.isRunning;
                final VoidCallback? refresh = running || _tab == 2 || _tab == 4
                    ? () {
                        if (_tab == 2) {
                          setState(() {
                            _localCustomizations = loadLocalCustomizations(widget.controller.settings.uiLanguage);
                          });
                        }
                        if (_tab == 4) {
                          _loadMarketplace(force: true);
                        }
                        if (running) {
                          ctrl.refreshMcpServers();
                          ctrl.refreshPlugins();
                          ctrl.refreshPluginUpdates();
                          ctrl.refreshCustomizations();
                          ctrl.refreshTriggersAndSidecars();
                        }
                      }
                    : null;
                if (compact) {
                  return IconButton(
                    tooltip: context.tr('Refresh'),
                    onPressed: refresh,
                    icon: const Icon(Symbols.refresh_rounded),
                  );
                }
                return TextButton.icon(
                  onPressed: refresh,
                  icon: const Icon(Symbols.refresh_rounded, size: 18),
                  label: Text(context.tr('Refresh')),
                );
              },
            ),
          ],
        );
      },
    ),
  );

  Widget _buildTabs(BuildContext context) {
    final ctrl = widget.controller;
    final marketCount = ctrl.marketplaceItems.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4,
                children: [
                  _pillTab(
                    context,
                    0,
                    context.tr('MCP Servers ({0})', [ctrl.mcpServers.length]),
                  ),
                  _pillTab(context, 1, context.tr('Plugins ({0})', [ctrl.plugins.length])),
                  _pillTab(
                    context,
                    2,
                    context.tr('Customizations ({0})', [ctrl.skills.length + ctrl.rules.length + ctrl.workflows.length]),
                  ),
                  _pillTab(
                    context,
                    3,
                    context.tr('Automation ({0})', [ctrl.triggers.length + ctrl.sidecars.length]),
                  ),
                  _pillTab(
                    context,
                    4,
                    marketCount == 0
                        ? context.tr('Marketplace')
                        : context.tr('Marketplace ({0})', [marketCount]),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 4),
          const Divider(height: 1),
        ],
      ),
    );
  }

  Widget _buildControllerTab(AgyController ctrl, int tab) => ListenableBuilder(
    listenable: tab == 0 || tab == 1 || tab == 3
        ? Listenable.merge([ctrl.extensionsChanges, ctrl.serverChanges])
        : ctrl.extensionsChanges,
    builder: (context, _) => switch (tab) {
      0 => buildMcpList(
        context,
        ctrl,
        expandedServers: _expandedMcpServers,
        update: setState,
        openPlugin: _openInstalledPlugin,
      ),
      1 =>
        _selectedPluginId != null
            ? PluginDetailView(
                controller: ctrl,
                pluginKey: _selectedPluginId!,
                onBack: () => _selectPlugin(null),
                onOpenFile: widget.onOpenFile,
                onOpenCustomization: (dir) => _selectPlugin(dir),
                onOpenSidecar: widget.onOpenSidecar,
                onRunPrompt: widget.onRunSuggestedPrompt,
                onUninstalled: () => _selectPlugin(null),
              )
            : buildPluginsList(
                context,
                ctrl,
                browseMarketplace: _browseMarketplace,
                search: _pluginSearchCtrl,
                filter: _pluginFilter,
                onFilter: (key) => setState(() => _pluginFilter = key),
                selectPlugin: _selectPlugin,
              ),
      2 => buildCustomizationsList(
        ctrl,
        localCustomizations: _localCustomizations,
      ),
      3 => buildAutomationList(
        context,
        ctrl,
        onBackToChat: widget.onBackToChat,
        onOpenSidecar: widget.onOpenSidecar,
      ),
      _ => buildMarketplaceTab(
        context,
        ctrl,
        openPlugin: _openInstalledPlugin,
        search: _marketSearchCtrl,
        sortOrder: _marketplaceSort,
        selectedShelfId: _selectedShelfId,
        onSort: (sort) => setState(() => _marketplaceSort = sort),
        onShelf: (id) => setState(() => _selectedShelfId = id),
        reload: () => _loadMarketplace(force: true),
      ),
    },
  );

  Widget _pillTab(BuildContext context, int idx, String label) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _tab == idx;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationFast;
    const shape = BorderRadius.all(Radius.circular(7));
    return Semantics(
      key: _tabKeys.putIfAbsent(idx, GlobalKey.new),
      selected: selected,
      child: Material(
        color: selected ? scheme.secondaryContainer : Colors.transparent,
        borderRadius: shape,
        animationDuration: duration,
        child: InkWell(
          borderRadius: shape,
          onTap: () {
            if (_tab != idx) {
              setState(() {
                _tab = idx;
                if (idx != 1) _selectedPluginId = null;
                if (idx == 2) _localCustomizations = loadLocalCustomizations(widget.controller.settings.uiLanguage);
              });
              widget.onTabChanged?.call(idx);
              if (idx != 1) widget.onPluginSelected?.call(null);
              _revealTab(animate: true);
            } else if (idx == 1 && _selectedPluginId != null) {
              _selectPlugin(null);
            }
            if (idx == 4) {
              _loadMarketplace();
            }
          },
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 32),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Center(
                child: AnimatedDefaultTextStyle(
                  duration: duration,
                  curve: ExpressiveMotion.emphasizedDecelerate,
                  style:
                      (Theme.of(context).textTheme.labelMedium ??
                              const TextStyle())
                          .copyWith(
                            fontWeight: selected
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: selected
                                ? scheme.onSecondaryContainer
                                : scheme.onSurfaceVariant,
                          ),
                  child: Text(label),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
