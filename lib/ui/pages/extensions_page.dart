import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../theme.dart';
import '../widgets/agy_search_field.dart';
import '../widgets/dialog_lifecycle.dart';
import '../widgets/plugin_chat_widgets.dart';
import 'plugin_detail_view.dart';

/// Borderless Material 3 Expressive (`kequi`) hub for MCP servers, plugins,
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
  Future<({List<CustomizationItem> hooks, List<CustomizationItem> subagents})>?
      _localCustomizations;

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
    if (_tab == 2) _localCustomizations = _loadLocalCustomizations();
    _marketSearchCtrl.addListener(_onMarketplaceSearchChanged);
    _revealTab();
    _scheduleMarketplaceLoadIfNeeded();
  }

  @override
  void didUpdateWidget(covariant ExtensionsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab && _tab != widget.initialTab) {
      _tab = widget.initialTab;
      if (_tab == 2) _localCustomizations = _loadLocalCustomizations();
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
                  Widget page(Widget child, {required bool active}) => ExcludeFocus(
                    key: child.key,
                    excluding: !active,
                    child: IgnorePointer(
                      ignoring: !active,
                      child: ExcludeSemantics(excluding: !active, child: child),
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
                  key: ValueKey('$_tab:${_tab == 1 ? _selectedPluginId ?? "" : ""}'),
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
            constraints.maxWidth < 240 + MediaQuery.textScalerOf(context).scale(80);
        return Row(
          children: [
            if (widget.sidebarCollapsed) ...[
              IconButton(
                tooltip: 'Expand sidebar (Ctrl+B)',
                onPressed: widget.onToggleSidebar,
                icon: const Icon(Icons.view_sidebar_outlined, size: 19),
              ),
              const SizedBox(width: 4),
            ],
            if (compact)
              IconButton(
                tooltip: 'Chat',
                onPressed: widget.onBackToChat,
                icon: const Icon(Icons.arrow_back_rounded),
              )
            else
              TextButton.icon(
                onPressed: widget.onBackToChat,
                icon: const Icon(Icons.arrow_back_rounded, size: 18),
                label: const Text('Chat'),
              ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                _tab == 3 ? 'Automations' : 'Plugins & Tools',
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
                            _localCustomizations = _loadLocalCustomizations();
                          });
                        }
                        if (_tab == 4) {
                          _loadMarketplace(force: true);
                        }
                        if (running) {
                          ctrl.reloadMcpServers();
                          ctrl.refreshPlugins();
                          ctrl.refreshPluginUpdates();
                          ctrl.refreshCustomizations();
                          ctrl.refreshTriggersAndSidecars();
                        }
                      }
                    : null;
                if (compact) {
                  return IconButton(
                    tooltip: 'Refresh',
                    onPressed: refresh,
                    icon: const Icon(Icons.refresh_rounded),
                  );
                }
                return TextButton.icon(
                  onPressed: refresh,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('Refresh'),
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
                    'MCP Servers (${ctrl.mcpServers.length})',
                  ),
                  _pillTab(context, 1, 'Plugins (${ctrl.plugins.length})'),
                  _pillTab(
                    context,
                    2,
                    'Customizations (${ctrl.skills.length + ctrl.rules.length + ctrl.workflows.length})',
                  ),
                  _pillTab(
                    context,
                    3,
                    'Automation (${ctrl.triggers.length + ctrl.sidecars.length})',
                  ),
                  _pillTab(
                    context,
                    4,
                    marketCount == 0
                        ? 'Marketplace'
                        : 'Marketplace ($marketCount)',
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
    listenable: tab == 3
        ? Listenable.merge([ctrl.extensionsChanges, ctrl.serverChanges])
        : ctrl.extensionsChanges,
    builder: (context, _) => switch (tab) {
      0 => _buildMcpList(context, ctrl),
      1 => _selectedPluginId != null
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
          : _buildPluginsList(context, ctrl),
      2 => _buildCustomizationsList(ctrl),
      3 => _buildAutomationList(context, ctrl),
      _ => _buildMarketplaceTab(context, ctrl),
    },
  );

  Widget _pillTab(BuildContext context, int idx, String label) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _tab == idx;
    const shape = BorderRadius.all(Radius.circular(7));
    return Semantics(
      key: _tabKeys.putIfAbsent(idx, GlobalKey.new),
      selected: selected,
      child: Material(
        color: selected ? scheme.secondaryContainer : Colors.transparent,
        borderRadius: shape,
        animationDuration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : ExpressiveMotion.durationFast,
        child: InkWell(
          borderRadius: shape,
          onTap: () {
            if (_tab != idx) {
              setState(() {
                _tab = idx;
                if (idx != 1) _selectedPluginId = null;
                if (idx == 2) _localCustomizations = _loadLocalCustomizations();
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
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected
                        ? scheme.onSecondaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMcpList(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (ctrl.mcpServers.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            'No MCP servers reported by language_server.',
            textAlign: TextAlign.center,
            style: textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        const _ExtensionsSectionHeader('MCP Servers', icon: Icons.hub_outlined),
        ExpressiveGroup(
          outerCorner: 8,
          children: [
            for (final srv in ctrl.mcpServers)
              Builder(
                builder: (context) {
                  final owner = ctrl.findPluginForMcpServer(srv.name);
                  final expanded = _expandedMcpServers.contains(srv.name);
                  return ExpressiveGroupTile(
                    color: scheme.surfaceContainerLow,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.hub_outlined,
                              size: 18,
                              color: srv.error.isEmpty
                                  ? scheme.onSurfaceVariant
                                  : scheme.error,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: InkWell(
                                onTap: srv.tools.isEmpty
                                    ? null
                                    : () => setState(() {
                                          if (expanded) {
                                            _expandedMcpServers.remove(srv.name);
                                          } else {
                                            _expandedMcpServers.add(srv.name);
                                          }
                                        }),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        Text(
                                          srv.name,
                                          style: textTheme.titleMedium?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        if (owner != null)
                                          InlineCustomizationPill(
                                            label: owner.effectiveDisplayName,
                                            dirName: owner.effectiveDirName,
                                            controller: ctrl,
                                            onTap: () {
                                              setState(() => _tab = 1);
                                              widget.onTabChanged?.call(1);
                                              _selectPlugin(owner.effectiveDirName);
                                            },
                                          ),
                                      ],
                                    ),
                                    Text(
                                      '${srv.tools.length} tools · ${srv.status}',
                                      style: textTheme.bodySmall?.copyWith(
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                    if (srv.error.isNotEmpty)
                                      Text(
                                        srv.error,
                                        style: textTheme.bodySmall?.copyWith(
                                          color: scheme.error,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (srv.needsAuth) ...[
                              FilledButton.tonal(
                                onPressed: () =>
                                    unawaited(ctrl.startMcpOAuthSignIn(srv)),
                                child: const Text('Sign in'),
                              ),
                              const SizedBox(width: 8),
                            ],
                            Switch(
                              value: !srv.disabled,
                              onChanged: (v) => ctrl.toggleMcpServer(srv.name, v),
                            ),
                          ],
                        ),
                        if (expanded && srv.tools.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final tool in srv.tools)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: scheme.surfaceContainerHigh,
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  child: Text(
                                    tool,
                                    style: textTheme.labelSmall?.copyWith(
                                      fontFamily: kCodeFontFamily,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildPluginsList(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (ctrl.plugins.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'No plugins installed.',
                style: textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 10),
              FilledButton.tonalIcon(
                onPressed: () {
                  setState(() => _tab = 4);
                  widget.onTabChanged?.call(4);
                  _loadMarketplace();
                },
                icon: const Icon(Icons.storefront_outlined, size: 16),
                label: const Text('Browse Marketplace'),
              ),
            ],
          ),
        ),
      );
    }

    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _pluginSearchCtrl,
      builder: (context, queryVal, _) {
        final q = queryVal.text.trim().toLowerCase();
        final filtered = ctrl.plugins.where((pl) {
          if (_pluginFilter == 'enabled' && !pl.enabled) return false;
          if (_pluginFilter == 'disabled' && pl.enabled) return false;
          if (_pluginFilter == 'builtin' && !pl.isBuiltin) return false;
          if (q.isEmpty) return true;
          return pl.effectiveDisplayName.toLowerCase().contains(q) ||
              pl.name.toLowerCase().contains(q) ||
              pl.description.toLowerCase().contains(q) ||
              pl.effectiveDirName.toLowerCase().contains(q);
        }).toList();

        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          children: [
            if (ctrl.pluginUpdates.isNotEmpty) ...[
              ExpressiveNotice(
                color: scheme.primary,
                icon: Icons.system_update_alt_rounded,
                text:
                    '${ctrl.pluginUpdates.length} plugin update${ctrl.pluginUpdates.length == 1 ? '' : 's'} available',
                action: Wrap(
                  spacing: 6,
                  children: [
                    FilledButton.tonal(
                      onPressed: () {
                        for (final upd in ctrl.pluginUpdates) {
                          final cid = upd.customization?.id ?? upd.pluginId;
                          unawaited(
                            ctrl.installMarketplaceCustomization(
                              cid,
                              isUpgrade: true,
                            ),
                          );
                        }
                      },
                      child: const Text('Update All'),
                    ),
                    TextButton(
                      onPressed: () => unawaited(
                        ctrl.dismissPluginUpdates(
                          ctrl.pluginUpdates.map((u) => u.pluginId).toList(),
                        ),
                      ),
                      child: const Text('Dismiss'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
            ],
            AgySearchField(
              controller: _pluginSearchCtrl,
              hintText: 'Search installed plugins…',
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (key, label) in [
                  ('all', 'All'),
                  ('enabled', 'Enabled'),
                  ('disabled', 'Disabled'),
                  ('builtin', 'Built-in'),
                ])
                  ChoiceChip(
                    label: Text(label),
                    selected: _pluginFilter == key,
                    onSelected: (_) => setState(() => _pluginFilter = key),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            const _ExtensionsSectionHeader(
              'Installed Plugins',
              icon: Icons.extension_rounded,
            ),
            if (filtered.isEmpty)
              ExpressiveCard(
                corner: 8,
                color: scheme.surfaceContainerLow,
                padding: const EdgeInsets.all(14),
                child: Text(
                  'No plugins match the current filter.',
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              ExpressiveGroup(
                outerCorner: 8,
                children: [
                  for (final pl in filtered)
                    _InstalledPluginTile(
                      plugin: pl,
                      update: ctrl.pluginUpdateFor(pl),
                      onOpen: () => _selectPlugin(pl.effectiveDirName),
                      onToggle: pl.forceDisabled
                          ? null
                          : (v) => unawaited(ctrl.togglePluginEnabled(pl, v)),
                    ),
                ],
              ),
          ],
        );
      },
    );
  }

  Widget _buildMarketplaceTab(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final loading = ctrl.marketplaceLoading;
    final error = ctrl.marketplaceError;
    final items = ctrl.marketplaceItems;
    final featured = ctrl.marketplaceFeaturedCards;
    final shelves = ctrl.marketplaceShelves;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 220, maxWidth: 520),
                    child: AgySearchField(
                      controller: _marketSearchCtrl,
                      hintText: 'Search Antigravity Marketplace plugins…',
                    ),
                  ),
                  PopupMenuButton<String>(
                    initialValue: _marketplaceSort,
                    tooltip: 'Sort marketplace',
                    onSelected: (sort) {
                      setState(() => _marketplaceSort = sort);
                      _loadMarketplace(force: true);
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: 'MARKETPLACE_SORT_MOST_INSTALLED',
                        child: Text('Most installed'),
                      ),
                      PopupMenuItem(
                        value: 'MARKETPLACE_SORT_NEWEST',
                        child: Text('Newest'),
                      ),
                      PopupMenuItem(
                        value: 'MARKETPLACE_SORT_NAME',
                        child: Text('Name'),
                      ),
                    ],
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.sort_rounded, size: 16),
                          const SizedBox(width: 5),
                          Text(
                            switch (_marketplaceSort) {
                              'MARKETPLACE_SORT_NEWEST' => 'Newest',
                              'MARKETPLACE_SORT_NAME' => 'Name',
                              _ => 'Most installed',
                            },
                            style: textTheme.labelMedium,
                          ),
                        ],
                      ),
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: loading ? null : () => _loadMarketplace(force: true),
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('Reload'),
                  ),
                ],
              ),
              if (shelves.isNotEmpty) ...[
                const SizedBox(height: 8),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    spacing: 6,
                    children: [
                      ChoiceChip(
                        label: const Text('All'),
                        selected: _selectedShelfId.isEmpty,
                        onSelected: (_) {
                          setState(() => _selectedShelfId = '');
                          _loadMarketplace(force: true);
                        },
                      ),
                      for (final shelf in shelves)
                        ChoiceChip(
                          label: Text(shelf.displayName),
                          selected: _selectedShelfId == shelf.id,
                          onSelected: (_) {
                            setState(() => _selectedShelfId = shelf.id);
                            _loadMarketplace(force: true);
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: loading && items.isEmpty
              ? Center(
                  child: MediaQuery.disableAnimationsOf(context)
                      ? Icon(
                          Icons.hourglass_top_rounded,
                          size: 24,
                          color: scheme.primary,
                          semanticLabel: 'Loading Marketplace',
                        )
                      : const CircularProgressIndicator(),
                )
              : (error != null && items.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          'Failed to load Marketplace: $error',
                          textAlign: TextAlign.center,
                          style: textTheme.bodySmall?.copyWith(color: scheme.error),
                        ),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                      children: [
                        if (error != null) ...[
                          Container(
                            margin: const EdgeInsets.only(bottom: 12),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.errorContainer,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  'Failed to load Marketplace: $error',
                                  style: textTheme.bodySmall?.copyWith(
                                    color: scheme.onErrorContainer,
                                  ),
                                ),
                                TextButton(
                                  onPressed: () => _loadMarketplace(force: true),
                                  child: const Text('Retry'),
                                ),
                              ],
                            ),
                          ),
                        ],
                        if (featured.isNotEmpty &&
                            _marketSearchCtrl.text.trim().isEmpty &&
                            _selectedShelfId.isEmpty) ...[
                          const _ExtensionsSectionHeader(
                            'Featured',
                            icon: Icons.star_outline_rounded,
                          ),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              spacing: 10,
                              children: [
                                for (final card in featured)
                                  SizedBox(
                                    width: 260,
                                    child: ExpressiveCard(
                                      corner: 10,
                                      color: scheme.secondaryContainer
                                          .withValues(alpha: 0.45),
                                      padding: const EdgeInsets.all(12),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (card.eyebrow.isNotEmpty)
                                            Text(
                                              card.eyebrow,
                                              style: textTheme.labelSmall
                                                  ?.copyWith(
                                                    color: scheme.primary,
                                                    fontWeight: FontWeight.w700,
                                                  ),
                                            ),
                                          Text(
                                            card.displayName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: textTheme.titleSmall
                                                ?.copyWith(
                                                  fontWeight: FontWeight.w700,
                                                ),
                                          ),
                                          if (card.description.isNotEmpty) ...[
                                            const SizedBox(height: 4),
                                            Text(
                                              card.description,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: textTheme.bodySmall
                                                  ?.copyWith(
                                                    color: scheme
                                                        .onSurfaceVariant,
                                                  ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                        for (final item in items) ...[
                          _MarketplaceItemCard(
                            controller: ctrl,
                            item: item,
                            onManagePlugin: (dir) {
                              setState(() => _tab = 1);
                              widget.onTabChanged?.call(1);
                              _selectPlugin(dir);
                            },
                            onPreview: () => _showMarketplacePreview(ctrl, item),
                          ),
                          const SizedBox(height: 8),
                        ],
                      ],
                    )),
        ),
      ],
    );
  }

  Future<void> _showMarketplacePreview(
    AgyController ctrl,
    MarketplaceItem item,
  ) async {
    final result = await ctrl.lookupMarketplaceCustomization(
      item.id,
      includePreview: true,
    );
    if (!mounted) return;
    final preview = result.previewPlugin;
    await showManagedDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            PluginLogoAvatar(
              name: item.displayName,
              logoUrl: item.effectiveLogoUrl,
              localPath: preview?.resolvedLogoFilePath,
              trustedRootPath: preview?.path,
              size: 32,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                item.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (item.description.isNotEmpty)
                  Text(item.description),
                if (preview != null && preview.componentSummary.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    preview.componentSummary,
                    style: Theme.of(ctx).textTheme.labelMedium?.copyWith(
                          color: Theme.of(ctx).colorScheme.primary,
                        ),
                  ),
                ],
                if (preview != null && preview.suggestedPrompts.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    'Suggested prompts',
                    style: Theme.of(ctx).textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                  ),
                  const SizedBox(height: 4),
                  for (final sp in preview.suggestedPrompts)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 3),
                      child: Text('• $sp', style: Theme.of(ctx).textTheme.bodySmall),
                    ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          if (item.effectiveDocsUrl.isNotEmpty)
            TextButton(
              onPressed: () =>
                  unawaited(launchSafeMarketplaceDocsUrl(item.effectiveDocsUrl)),
              child: const Text('Docs'),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
          if (ctrl.installedPluginForCatalogId(item.id) == null)
            FilledButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                unawaited(
                  ctrl.installMarketplaceCustomization(
                    item.id,
                    bundleId: item.bundleId.isNotEmpty ? item.bundleId : null,
                  ),
                );
              },
              child: const Text('Install'),
            ),
        ],
      ),
    );
  }

  Future<({List<CustomizationItem> hooks, List<CustomizationItem> subagents})>
      _loadLocalCustomizations() async {
    final home = Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        '';
    if (home.isEmpty) {
      return (
        hooks: const <CustomizationItem>[],
        subagents: const <CustomizationItem>[],
      );
    }
    final hooks = _loadLocalHooks(home);
    final subagents = _loadLocalCustomSubagents(home);
    return (hooks: await hooks, subagents: await subagents);
  }

  Future<List<CustomizationItem>> _loadLocalHooks(String home) async {
    final hooksFile = File(p.join(home, '.gemini', 'hooks.json'));
    try {
      if (!await hooksFile.exists()) return const [];
      final decoded = jsonDecode(await hooksFile.readAsString());
      final items = <CustomizationItem>[];
      if (decoded is Map<String, dynamic>) {
        decoded.forEach((eventName, val) {
          final count = val is List ? val.length : 1;
          items.add(CustomizationItem(
            kind: 'hook',
            name: eventName,
            description: '$count handler${count == 1 ? '' : 's'} in hooks.json',
            path: hooksFile.path,
            scope: 'global',
          ));
        });
      }
      return items;
    } catch (e, st) {
      reportCaughtError('GLOBAL_HOOKS', e, st, 'DEBUG');
      return const [];
    }
  }

  Future<List<CustomizationItem>> _loadLocalCustomSubagents(String home) async {
    final dir = Directory(p.join(home, '.gemini', 'agents'));
    final items = <CustomizationItem>[];
    try {
      if (!await dir.exists()) return const [];
      await for (final entity in dir.list()) {
        if (entity is File && entity.path.toLowerCase().endsWith('.md')) {
          final name = p.basenameWithoutExtension(entity.path);
          items.add(CustomizationItem(
            kind: 'subagent',
            name: name,
            description: entity.path,
            path: entity.path,
            scope: 'global',
          ));
        }
      }
    } catch (e, st) {
      reportCaughtError('GLOBAL_CUSTOMIZATIONS', e, st, 'DEBUG');
    }
    return items;
  }

  Widget _buildCustomizationsList(AgyController ctrl) => FutureBuilder(
    future: _localCustomizations,
    builder: (context, snapshot) => ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        _CustomizationExpressiveSection(
          title: 'Skills',
          icon: Icons.auto_fix_high_rounded,
          items: ctrl.skills,
        ),
        _CustomizationExpressiveSection(
          title: 'Rules',
          icon: Icons.rule_rounded,
          items: ctrl.rules,
        ),
        _CustomizationExpressiveSection(
          title: 'Hooks (hooks.json)',
          icon: Icons.webhook_rounded,
          items: snapshot.data?.hooks ?? const [],
        ),
        _CustomizationExpressiveSection(
          title: 'Custom Subagents',
          icon: Icons.groups_outlined,
          items: snapshot.data?.subagents ?? const [],
        ),
        _CustomizationExpressiveSection(
          title: 'Workflows',
          icon: Icons.account_tree_outlined,
          items: ctrl.workflows,
        ),
      ],
    ),
  );

  Future<void> _createAutomationDialog(
    BuildContext context,
    AgyController ctrl,
  ) async {
    final cronCtrl = TextEditingController(text: '0 9 * * 1-5');
    final promptCtrl = TextEditingController();
    final created = await showManagedDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('New Scheduled Automation'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: cronCtrl,
                decoration: agyFieldDecoration(
                  ctx,
                  labelText: 'Cron schedule (5-field)',
                  hintText: '0 9 * * 1-5',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: promptCtrl,
                maxLines: 3,
                decoration: agyFieldDecoration(
                  ctx,
                  labelText: 'Prompt / instruction',
                  hintText: 'Summarize open PRs and send a brief report.',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Create via /schedule'),
          ),
        ],
      ),
    );
    final cron = cronCtrl.text.trim();
    final prompt = promptCtrl.text.trim();
    cronCtrl.dispose();
    promptCtrl.dispose();
    if (mounted && created == true && prompt.isNotEmpty) {
      widget.onBackToChat();
      await ctrl.sendMessage('/schedule $cron $prompt');
    }
  }

  Future<void> _showSidecarLogs(
    AgyController ctrl,
    SidecarStatusItem sidecar,
  ) async {
    final logs = await ctrl.fetchSidecarLogs(sidecar.sidecarId);
    if (!mounted) return;
    await showManagedDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${sidecar.effectiveDisplayName} logs'),
        content: SizedBox(
          width: 600,
          height: 360,
          child: logs.trim().isEmpty
              ? const Center(child: Text('No logs recorded yet.'))
              : SingleChildScrollView(
                  child: SelectableText(
                    logs,
                    style: const TextStyle(
                      fontFamily: kCodeFontFamily,
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _buildAutomationList(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final sidecarItems = ctrl.sidecarItems;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        _ExtensionsSectionHeader(
          'Scheduled Triggers (${ctrl.triggers.length})',
          icon: Icons.schedule_rounded,
          trailing: FilledButton.tonalIcon(
            onPressed: ctrl.serverStatus.isRunning
                ? () => _createAutomationDialog(context, ctrl)
                : null,
            icon: const Icon(Icons.add_rounded, size: 16),
            label: const Text('New'),
          ),
        ),
        if (ctrl.triggers.isEmpty)
          ExpressiveCard(
            corner: 8,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            color: scheme.surfaceContainerLow,
            child: Text(
              'No scheduled triggers configured. Click "New" to create one via /schedule.',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          )
        else
          ExpressiveGroup(
            outerCorner: 8,
            children: [
              for (final t in ctrl.triggers)
                ExpressiveGroupTile(
                  color: scheme.surfaceContainerLow,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              t['name']?.toString() ?? t['id']?.toString() ?? 'Trigger',
                              style: textTheme.titleSmall,
                            ),
                            if ((t['schedule']?.toString() ?? '').isNotEmpty)
                              Text(
                                t['schedule'].toString(),
                                style: textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: ctrl.serverStatus.isRunning
                            ? () {
                                final prompt = t['prompt']?.toString() ??
                                    t['name']?.toString() ??
                                    '';
                                if (prompt.isNotEmpty) {
                                  widget.onBackToChat();
                                  ctrl.sendMessage(prompt);
                                }
                              }
                            : null,
                        child: const Text('Run now'),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        _ExtensionsSectionHeader(
          'Sidecars (${ctrl.sidecars.length})',
          icon: Icons.memory_rounded,
        ),
        if (sidecarItems.isEmpty && ctrl.sidecars.isEmpty)
          ExpressiveCard(
            corner: 8,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            color: scheme.surfaceContainerLow,
            child: Text(
              'No active sidecars.',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          )
        else if (sidecarItems.isNotEmpty)
          ExpressiveGroup(
            outerCorner: 8,
            children: [
              for (final s in sidecarItems)
                ExpressiveGroupTile(
                  color: scheme.surfaceContainerLow,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                s.effectiveDisplayName,
                                style: textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: s.isRunning
                                      ? scheme.primaryContainer
                                      : (s.isErrored
                                          ? scheme.errorContainer
                                          : scheme.surfaceContainerHigh),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  s.shortStatus,
                                  style: textTheme.labelSmall?.copyWith(
                                    color: s.isRunning
                                        ? scheme.onPrimaryContainer
                                        : (s.isErrored
                                            ? scheme.onErrorContainer
                                            : scheme.onSurfaceVariant),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (s.description.isNotEmpty)
                            Text(
                              s.description,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                      Wrap(
                        spacing: 4,
                        children: [
                          if (widget.onOpenSidecar != null && s.hasWebUi)
                            FilledButton.tonal(
                              onPressed: () {
                                final view = s.views
                                        .where((v) => v.isAuxPane)
                                        .firstOrNull
                                        ?.path ??
                                    '/';
                                widget.onOpenSidecar!(s.sidecarId, view);
                              },
                              child: const Text('Open Panel'),
                            ),
                          if (s.resolvedViewUrl() != null)
                            TextButton(
                              onPressed: () => unawaited(
                                ctrl.openExternalPluginUrl(s.resolvedViewUrl()!),
                              ),
                              child: const Text('Web UI'),
                            ),
                          TextButton(
                            onPressed: () => unawaited(
                              ctrl.manageSidecar(
                                s.sidecarId,
                                'SIDECAR_ACTION_RESTART',
                              ),
                            ),
                            child: const Text('Restart'),
                          ),
                          TextButton(
                            onPressed: () => _showSidecarLogs(ctrl, s),
                            child: const Text('Logs'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
            ],
          )
        else
          ExpressiveGroup(
            outerCorner: 8,
            children: [
              for (final s in ctrl.sidecars)
                ExpressiveGroupTile(
                  color: scheme.surfaceContainerLow,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Text(
                    '${s['name'] ?? s['id'] ?? 'Sidecar'} — ${s['status'] ?? ''}',
                    style: textTheme.bodyMedium,
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

class _InstalledPluginTile extends StatelessWidget {
  const _InstalledPluginTile({
    required this.plugin,
    required this.update,
    required this.onOpen,
    required this.onToggle,
  });

  final PluginItem plugin;
  final MarketplacePluginUpdateInfo? update;
  final VoidCallback onOpen;
  final ValueChanged<bool>? onToggle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final summary = plugin.componentSummary;

    return ExpressiveGroupTile(
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: InkWell(
        onTap: onOpen,
        child: Row(
          children: [
            PluginLogoAvatar(
              name: plugin.effectiveDisplayName,
              localPath: plugin.resolvedLogoFilePath,
              trustedRootPath: plugin.path,
              size: 36,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        plugin.effectiveDisplayName,
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (plugin.effectiveVersion.isNotEmpty)
                        _SmallChip(
                          plugin.effectiveVersion,
                          scheme.surfaceContainerHigh,
                          scheme.onSurfaceVariant,
                        ),
                      if (plugin.isBuiltin)
                        _SmallChip(
                          'Built-in',
                          scheme.secondaryContainer,
                          scheme.onSecondaryContainer,
                        ),
                      if (plugin.needsAuth)
                        _SmallChip(
                          'Sign in',
                          scheme.errorContainer,
                          scheme.onErrorContainer,
                        ),
                      if (update != null)
                        _SmallChip(
                          update!.latestVersion.isNotEmpty
                              ? 'Update v${update!.latestVersion}'
                              : 'Update',
                          scheme.primaryContainer,
                          scheme.onPrimaryContainer,
                        ),
                    ],
                  ),
                  if (plugin.description.isNotEmpty)
                    Text(
                      plugin.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  if (summary.isNotEmpty)
                    Text(
                      summary,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.primary,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Switch(
              value: plugin.enabled && !plugin.forceDisabled,
              onChanged: onToggle,
            ),
          ],
        ),
      ),
    );
  }
}

class _MarketplaceItemCard extends StatelessWidget {
  const _MarketplaceItemCard({
    required this.controller,
    required this.item,
    required this.onManagePlugin,
    required this.onPreview,
  });

  final AgyController controller;
  final MarketplaceItem item;
  final ValueChanged<String> onManagePlugin;
  final VoidCallback onPreview;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final installed = controller.installedPluginForCatalogId(item.id);
    final update = installed != null ? controller.pluginUpdateFor(installed) : null;
    final installing = controller.installingCatalogIds.contains(
      item.id.trim().toLowerCase(),
    );
    final installs = formatInstallCount(item.installCount);

    return ExpressiveCard(
      color: scheme.surfaceContainerLow,
      corner: 10,
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          PluginLogoAvatar(
            name: item.displayName,
            logoUrl: item.effectiveLogoUrl,
            localPath: installed?.resolvedLogoFilePath,
            trustedRootPath: installed?.path,
            size: 40,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      item.displayName,
                      style: textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    _SmallChip(
                      switch (item.kind) {
                        'bundle' => 'Bundle',
                        'skill' => 'Skill',
                        _ => 'Plugin',
                      },
                      scheme.secondaryContainer,
                      scheme.onSecondaryContainer,
                    ),
                    if (item.version.isNotEmpty)
                      _SmallChip(
                        'v${item.version}',
                        scheme.surfaceContainerHigh,
                        scheme.onSurfaceVariant,
                      ),
                  ],
                ),
                if (item.author.name.isNotEmpty ||
                    item.shelf.isNotEmpty ||
                    installs.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (item.author.name.isNotEmpty)
                        Text(
                          'by ${item.author.name}',
                          style: textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      if (item.shelf.isNotEmpty)
                        _SmallChip(
                          item.shelf,
                          scheme.surfaceContainerHigh,
                          scheme.onSurfaceVariant,
                        ),
                      if (installs.isNotEmpty)
                        Text(
                          '$installs installs',
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ],
                if (item.description.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    item.description,
                    style: textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (installed == null)
                      FilledButton.icon(
                        onPressed: installing
                            ? null
                            : () => unawaited(
                                  controller.installMarketplaceCustomization(
                                    item.id,
                                    bundleId: item.bundleId.isNotEmpty
                                        ? item.bundleId
                                        : null,
                                  ),
                                ),
                        icon: installing
                            ? SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: scheme.onPrimary,
                                ),
                              )
                            : const Icon(Icons.add_rounded, size: 15),
                        label: Text(installing ? 'Adding…' : 'Add'),
                      )
                    else ...[
                      OutlinedButton.icon(
                        onPressed: () =>
                            onManagePlugin(installed.effectiveDirName),
                        icon: const Icon(Icons.tune_rounded, size: 15),
                        label: const Text('Installed · Manage'),
                      ),
                      if (update != null)
                        FilledButton.tonal(
                          onPressed: installing
                              ? null
                              : () => unawaited(
                                    controller.installMarketplaceCustomization(
                                      item.id,
                                      isUpgrade: true,
                                    ),
                                  ),
                          child: const Text('Update'),
                        ),
                    ],
                    TextButton(
                      onPressed: onPreview,
                      child: const Text('Preview'),
                    ),
                    if (item.effectiveDocsUrl.isNotEmpty)
                      TextButton(
                        onPressed: () => unawaited(
                          launchSafeMarketplaceDocsUrl(item.effectiveDocsUrl),
                        ),
                        child: const Text('Docs'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SmallChip extends StatelessWidget {
  const _SmallChip(this.label, this.bg, this.fg);

  final String label;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.labelSmall?.copyWith(color: fg),
    ),
  );
}

class _ExtensionsSectionHeader extends StatelessWidget {
  const _ExtensionsSectionHeader(
    this.title, {
    required this.icon,
    this.trailing,
  });

  final String title;
  final IconData icon;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final heading = Semantics(
      header: true,
      child: Row(
        children: [
          Icon(icon, size: 16, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(child: Text(title, style: theme.textTheme.titleSmall)),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(4, 10, 4, 6),
      child: trailing == null
          ? heading
          : Row(
              children: [
                Expanded(child: heading),
                const SizedBox(width: 8),
                trailing!,
              ],
            ),
    );
  }
}

class _CustomizationExpressiveSection extends StatelessWidget {
  const _CustomizationExpressiveSection({
    required this.title,
    required this.icon,
    required this.items,
  });

  final String title;
  final IconData icon;
  final List<CustomizationItem> items;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ExtensionsSectionHeader('$title (${items.length})', icon: icon),
        if (items.isEmpty)
          ExpressiveCard(
            corner: 8,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            color: scheme.surfaceContainerLow,
            child: Text(
              'None discovered.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          )
        else
          ExpressiveGroup(
            outerCorner: 8,
            children: [
              for (final item in items)
                ExpressiveGroupTile(
                  color: scheme.surfaceContainerLow,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.name,
                              style: Theme.of(context).textTheme.titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          if (item.isBuiltin) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHigh,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                'Built-in',
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (item.description.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          item.description,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

@visibleForTesting
Future<bool> launchSafeMarketplaceDocsUrl(
  String rawUrl, {
  Future<bool> Function(Uri uri)? launcher,
}) async {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return false;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return false;
  return launchSafeExternalUri(uri, launcher: launcher);
}
