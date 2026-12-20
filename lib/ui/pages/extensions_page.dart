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

/// Borderless Material 3 Expressive (`kequi`) hub for MCP servers, plugins,
/// skills, rules, workflows, triggers, and sidecars.
class ExtensionsPage extends StatefulWidget {
  const ExtensionsPage({
    super.key,
    required this.controller,
    required this.sidebarCollapsed,
    required this.onToggleSidebar,
    required this.onBackToChat,
    this.initialTab = 1,
    this.onTabChanged,
  });

  final AgyController controller;
  final bool sidebarCollapsed;
  final VoidCallback onToggleSidebar;
  final VoidCallback onBackToChat;
  final int initialTab;
  final ValueChanged<int>? onTabChanged;

  @override
  State<ExtensionsPage> createState() => _ExtensionsPageState();
}

class _ExtensionsPageState extends State<ExtensionsPage> {
  late int _tab;
  final _tabKeys = <int, GlobalKey>{};
  final TextEditingController _marketSearchCtrl = TextEditingController();
  List<Map<String, dynamic>> _marketplacePlugins = const [];
  bool _loadingMarketplace = false;
  String? _marketplaceError;
  Future<({List<CustomizationItem> hooks, List<CustomizationItem> subagents})>?
  _localCustomizations;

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

  void _scheduleMarketplaceLoadIfNeeded() {
    if (_tab != 4) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _tab == 4) {
        _loadMarketplace();
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
    if (_tab == 2) _localCustomizations = _loadLocalCustomizations();
    _revealTab();
    _scheduleMarketplaceLoadIfNeeded();
  }

  @override
  void dispose() {
    _marketSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadMarketplace({bool force = false}) async {
    if (_loadingMarketplace || (!force && _marketplacePlugins.isNotEmpty)) return;
    setState(() {
      _loadingMarketplace = true;
      _marketplaceError = null;
    });
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final req = await client
          .getUrl(Uri.parse('https://antigravity.google/api/marketplace'))
          .timeout(const Duration(seconds: 12));
      req.headers.set(HttpHeaders.userAgentHeader, 'AgyClient');
      final resp = await req.close().timeout(const Duration(seconds: 12));
      final body =
          await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 12));
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final decoded = jsonDecode(body);
      final raw = decoded is Map<String, dynamic>
          ? (decoded['plugins'] as List<dynamic>? ?? const [])
          : const <dynamic>[];
      if (!mounted) return;
      setState(() {
        _marketplacePlugins = raw.whereType<Map<String, dynamic>>().toList();
      });
    } catch (e) {
      if (mounted) {
        setState(() => _marketplaceError = e.toString());
      }
    } finally {
      client.close(force: true);
      if (mounted) {
        setState(() => _loadingMarketplace = false);
      }
    }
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
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 860),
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
                  key: ValueKey(_tab),
                  child: switch (_tab) {
                    0 || 1 || 2 || 3 => _buildControllerTab(ctrl, _tab),
                    _ => _MarketplaceTab(
                      searchController: _marketSearchCtrl,
                      plugins: _marketplacePlugins,
                      loading: _loadingMarketplace,
                      error: _marketplaceError,
                      onReload: () => _loadMarketplace(force: true),
                    ),
                  },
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
                final VoidCallback? refresh = running || _tab == 2
                    ? () {
                        if (_tab == 2) {
                          setState(() {
                            _localCustomizations = _loadLocalCustomizations();
                          });
                        }
                        if (running) {
                          ctrl.reloadMcpServers();
                          ctrl.refreshPlugins();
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
                    _marketplacePlugins.isEmpty
                        ? 'Marketplace'
                        : 'Marketplace (${_marketplacePlugins.length})',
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
      1 => _buildPluginsList(context, ctrl),
      2 => _buildCustomizationsList(ctrl),
      _ => _buildAutomationList(context, ctrl),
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
                if (idx == 2) _localCustomizations = _loadLocalCustomizations();
              });
              widget.onTabChanged?.call(idx);
              _revealTab(animate: true);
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
    if (ctrl.mcpServers.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            'No MCP servers reported by language_server.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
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
              ExpressiveGroupTile(
                color: scheme.surfaceContainerLow,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Row(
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
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            srv.name,
                            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          Text(
                            '${srv.tools.length} tools · ${srv.status}',
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                          ),
                          if (srv.error.isNotEmpty)
                            Text(
                              srv.error,
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: scheme.error,
                                  ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Switch(
                      value: !srv.disabled,
                      onChanged: (v) => ctrl.toggleMcpServer(srv.name, v),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildPluginsList(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    if (ctrl.plugins.isEmpty) {
      return Center(
        child: Text(
          'No plugins installed.',
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        const _ExtensionsSectionHeader(
          'Installed Plugins',
          icon: Icons.extension_rounded,
        ),
        ExpressiveGroup(
          outerCorner: 8,
          children: [
            for (final pl in ctrl.plugins)
              ExpressiveGroupTile(
                color: scheme.surfaceContainerLow,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.extension_rounded,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 3,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            pl.name,
                            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          if (pl.description.isNotEmpty)
                            Text(
                              pl.description,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                  ),
                            ),
                        ],
                      ),
                    ),
                    if (pl.version.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: Tooltip(
                            message: pl.version,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHigh,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                pl.version,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ),
                          ),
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
    } catch (_) {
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
    } catch (e) {
      reportCaughtError('GLOBAL_CUSTOMIZATIONS', e, null, 'DEBUG');
    }
    return items;
  }

  Widget _buildCustomizationsList(AgyController ctrl) =>
      FutureBuilder(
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

  Future<void> _createAutomationDialog(BuildContext context, AgyController ctrl) async {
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

  Widget _buildAutomationList(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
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
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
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
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            if ((t['schedule']?.toString() ?? '').isNotEmpty)
                              Text(
                                t['schedule'].toString(),
                                style: Theme.of(context).textTheme.bodySmall?.copyWith(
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
        if (ctrl.sidecars.isEmpty)
          ExpressiveCard(
            corner: 8,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            color: scheme.surfaceContainerLow,
            child: Text(
              'No active sidecars.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
            ),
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
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                ),
            ],
          ),
      ],
    );
  }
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

class _MarketplaceTab extends StatelessWidget {
  const _MarketplaceTab({
    required this.searchController,
    required this.plugins,
    required this.loading,
    required this.error,
    required this.onReload,
  });

  final TextEditingController searchController;
  final List<Map<String, dynamic>> plugins;
  final bool loading;
  final String? error;
  final VoidCallback onReload;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: AgySearchField(
                    controller: searchController,
                    hintText: 'Search Antigravity Marketplace plugins…',
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: loading ? null : onReload,
                  icon: const Icon(Icons.refresh_rounded, size: 16),
                  label: const Text('Reload'),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: ValueListenableBuilder<TextEditingValue>(
            valueListenable: searchController,
            builder: (context, value, _) => _buildResults(context, value.text),
          ),
        ),
      ],
    );
  }

  Widget _buildResults(BuildContext context, String query) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final q = query.trim().toLowerCase();
    final filtered = plugins.where((p) {
      if (q.isEmpty) return true;
      final name = p['name']?.toString().toLowerCase() ?? '';
      final desc = p['description']?.toString().toLowerCase() ?? '';
      final author = p['author']?.toString().toLowerCase() ?? '';
      final shelf = p['shelf']?.toString().toLowerCase() ?? '';
      return name.contains(q) ||
          desc.contains(q) ||
          author.contains(q) ||
          shelf.contains(q);
    }).toList();

    if (loading && plugins.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (error != null && plugins.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'Failed to load Marketplace: $error',
            textAlign: TextAlign.center,
            style: textTheme.bodySmall?.copyWith(color: scheme.error),
          ),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      itemCount: filtered.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) => _MarketplacePluginCard(filtered[index]),
    );
  }
}

class _MarketplacePluginCard extends StatelessWidget {
  const _MarketplacePluginCard(this.plugin);

  final Map<String, dynamic> plugin;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final name = plugin['name']?.toString() ?? 'Plugin';
    final author = plugin['author']?.toString() ?? '';
    final desc = plugin['description']?.toString() ?? '';
    final shelf = plugin['shelf']?.toString() ?? '';
    final repo =
        plugin['repository']?.toString() ??
        plugin['homepage']?.toString() ??
        '';
    return ExpressiveCard(
      color: scheme.surfaceContainerLow,
      corner: 8,
      padding: const EdgeInsets.all(10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.extension_rounded,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  style: textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (author.isNotEmpty || shelf.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (author.isNotEmpty)
                        Text(
                          'by $author',
                          style: textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      if (shelf.isNotEmpty)
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerHigh,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            child: Text(
                              shelf,
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
                if (desc.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    desc,
                    style: textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (repo.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  TextButton(
                    onPressed: () => launchSafeMarketplaceDocsUrl(repo),
                    child: const Text('Docs'),
                  ),
                ],
              ],
            ),
          ),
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
                              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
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
