import 'dart:async';
import 'dart:convert';

import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration, kCodeFontFamily;
import '../widgets/dialog_lifecycle.dart';
import '../widgets/markdown_view.dart';
import '../widgets/plugin_chat_widgets.dart';

/// Full Antigravity 2.0 Plugin detail page opened from the Plugins Manager
/// or via `[Name](customization://<dir>)` links in chat.
class PluginDetailView extends StatefulWidget {
  const PluginDetailView({
    super.key,
    required this.controller,
    required this.pluginKey,
    required this.onBack,
    this.onOpenFile,
    this.onOpenCustomization,
    this.onOpenSidecar,
    this.onRunPrompt,
    this.onUninstalled,
  });

  final AgyController controller;
  final String pluginKey;
  final VoidCallback onBack;
  final ValueChanged<String>? onOpenFile;
  final ValueChanged<String>? onOpenCustomization;
  final void Function(String sidecarId, String viewPath)? onOpenSidecar;
  final ValueChanged<String>? onRunPrompt;
  final VoidCallback? onUninstalled;

  @override
  State<PluginDetailView> createState() => _PluginDetailViewState();
}

class _PluginDetailViewState extends State<PluginDetailView> {
  PluginItem? _fetchedPlugin;
  bool _loadingDetails = false;
  bool _loadingAuth = false;
  bool _loadingGrants = false;
  bool _hooksExpanded = false;
  bool _busyAction = false;
  String? _lastLoadedPluginName;
  final Map<String, TextEditingController> _varControllers = {};
  final Set<String> _revealedSecrets = {};
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    _loadExtras();
  }

  @override
  void didUpdateWidget(covariant PluginDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pluginKey != widget.pluginKey ||
        oldWidget.controller != widget.controller) {
      _fetchedPlugin = null;
      _lastLoadedPluginName = null;
      _disposeVarControllers();
      _revealedSecrets.clear();
      _loadExtras();
    }
  }

  @override
  void dispose() {
    _disposeVarControllers();
    super.dispose();
  }

  void _disposeVarControllers() {
    for (final c in _varControllers.values) {
      c.dispose();
    }
    _varControllers.clear();
  }

  PluginItem _mergePluginDetails(PluginItem live, PluginItem detailed) {
    final mergedConfig = <String, dynamic>{
      ...detailed.userConfig,
      ...live.userConfig,
    };
    final mergedAccounts =
        live.accounts.isNotEmpty ? live.accounts : detailed.accounts;
    return PluginItem(
      id: live.id.isNotEmpty ? live.id : detailed.id,
      name: live.name.isNotEmpty ? live.name : detailed.name,
      description: live.description.isNotEmpty
          ? live.description
          : detailed.description,
      version: live.version.isNotEmpty ? live.version : detailed.version,
      enabled: live.enabled,
      homepage: live.homepage.isNotEmpty ? live.homepage : detailed.homepage,
      accountsCount: mergedAccounts.isNotEmpty
          ? mergedAccounts.length
          : live.accountsCount,
      dirName: live.dirName.isNotEmpty ? live.dirName : detailed.dirName,
      displayName: live.displayName.isNotEmpty
          ? live.displayName
          : detailed.displayName,
      runtimeVersion: live.runtimeVersion.isNotEmpty
          ? live.runtimeVersion
          : detailed.runtimeVersion,
      path: live.path.isNotEmpty ? live.path : detailed.path,
      readme: live.readme.isNotEmpty ? live.readme : detailed.readme,
      logo: live.logo.isNotEmpty ? live.logo : detailed.logo,
      isBuiltin: live.isBuiltin,
      isGlobal: live.isGlobal,
      forceDisabled: live.forceDisabled,
      disabledReason: live.disabledReason,
      customizationScope: live.customizationScope.isNotEmpty
          ? live.customizationScope
          : detailed.customizationScope,
      author: live.author.name.isNotEmpty || live.author.url.isNotEmpty
          ? live.author
          : detailed.author,
      repository: live.repository.isNotEmpty
          ? live.repository
          : detailed.repository,
      suggestedPrompts: live.suggestedPrompts.isNotEmpty
          ? live.suggestedPrompts
          : detailed.suggestedPrompts,
      skills: live.skills.isNotEmpty ? live.skills : detailed.skills,
      agents: live.agents.isNotEmpty ? live.agents : detailed.agents,
      rules: live.rules.isNotEmpty ? live.rules : detailed.rules,
      mcpServers: live.mcpServers.isNotEmpty
          ? live.mcpServers
          : detailed.mcpServers,
      hasHooks: live.hasHooks || detailed.hasHooks,
      hooksJson: live.hooksJson.isNotEmpty
          ? live.hooksJson
          : detailed.hooksJson,
      workflows: live.workflows.isNotEmpty
          ? live.workflows
          : detailed.workflows,
      sidecars: live.sidecars.isNotEmpty ? live.sidecars : detailed.sidecars,
      themes: live.themes.isNotEmpty ? live.themes : detailed.themes,
      authRequired: live.authRequired || detailed.authRequired,
      isAuthenticated: live.isAuthenticated,
      authorizeUri: live.authorizeUri.isNotEmpty
          ? live.authorizeUri
          : detailed.authorizeUri,
      connectUri: live.connectUri.isNotEmpty
          ? live.connectUri
          : detailed.connectUri,
      accounts: mergedAccounts,
      installedFrom: live.installedFrom ?? detailed.installedFrom,
      bundleMembers: live.bundleMembers.isNotEmpty
          ? live.bundleMembers
          : detailed.bundleMembers,
      userConfig: mergedConfig,
    );
  }

  PluginItem? _resolvePlugin() {
    final live = widget.controller.findPluginByKey(widget.pluginKey);
    final fetched = _fetchedPlugin;
    if (live != null && fetched != null) {
      if (fetched.effectiveDirName == live.effectiveDirName) {
        return _mergePluginDetails(live, fetched);
      }
      return live;
    }
    return live ?? fetched;
  }

  String _varKey(String serverName, String varName) => '$serverName::$varName';

  TextEditingController _controllerForVar(
    PluginItem plugin,
    String serverName,
    String varName,
  ) {
    final key = _varKey(serverName, varName);
    return _varControllers.putIfAbsent(key, () {
      String initial = '';
      final mcpMap = plugin.userConfig['mcp'];
      if (mcpMap is Map) {
        final serverCfg = mcpMap[serverName];
        if (serverCfg is Map) {
          final vars = serverCfg['variables'];
          if (vars is Map && vars[varName] != null) {
            initial = vars[varName].toString();
          }
        }
      }
      return TextEditingController(text: initial);
    });
  }

  Future<void> _loadExtras({bool force = false}) async {
    final ctrl = widget.controller;
    final seq = ++_loadSeq;
    var plugin = ctrl.findPluginByKey(widget.pluginKey);
    final needsDetailFetch =
        plugin == null ||
        plugin.readme.isEmpty ||
        (plugin.userConfig.isEmpty &&
            plugin.mcpServers.any((s) => s.variables.isNotEmpty)) ||
        force;
    if (ctrl.serverStatus.isRunning && needsDetailFetch) {
      if (mounted) setState(() => _loadingDetails = true);
      try {
        final fetched = await ctrl.fetchPluginDetails(
          plugin?.effectiveDirName ?? widget.pluginKey,
        );
        if (!mounted || seq != _loadSeq) return;
        if (fetched != null) {
          _fetchedPlugin = fetched;
          plugin = fetched;
        }
      } catch (e, st) {
        reportCaughtError('PLUGIN_DETAIL_FETCH', e, st, 'DEBUG');
      } finally {
        if (mounted && seq == _loadSeq) {
          setState(() => _loadingDetails = false);
        }
      }
    }

    final resolved = plugin ?? _fetchedPlugin;
    if (resolved == null || !ctrl.serverStatus.isRunning) return;
    if (!force && _lastLoadedPluginName == resolved.name) return;
    _lastLoadedPluginName = resolved.name;

    if (mounted) {
      setState(() {
        _loadingAuth = true;
        _loadingGrants = true;
      });
    }
    try {
      await Future.wait([
        ctrl.refreshPluginAuthProviders(resolved.name).whenComplete(() {
          if (mounted && seq == _loadSeq) {
            setState(() => _loadingAuth = false);
          }
        }),
        ctrl.refreshPluginPermissionGrants(resolved.name).whenComplete(() {
          if (mounted && seq == _loadSeq) {
            setState(() => _loadingGrants = false);
          }
        }),
      ]);
    } catch (e, st) {
      reportCaughtError('PLUGIN_DETAIL_EXTRAS', e, st, 'DEBUG');
      if (mounted && seq == _loadSeq) {
        setState(() {
          _loadingAuth = false;
          _loadingGrants = false;
        });
      }
    }
  }

  Future<void> _confirmUninstall(PluginItem plugin) async {
    final confirmed = await showManagedDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Uninstall ${plugin.effectiveDisplayName}?'),
        content: Text(
          'This removes "${plugin.effectiveDirName}" and disconnects its bundled skills, MCP servers, rules, and hooks.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Uninstall'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busyAction = true);
    try {
      final ok = await widget.controller.uninstallPlugin(plugin);
      if (ok && mounted) {
        (widget.onUninstalled ?? widget.onBack)();
      }
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _promptSecretSignIn(
    PluginItem plugin,
    PluginAuthProviderInfo provider, {
    bool addAccount = false,
  }) async {
    final secretCtrl = TextEditingController();
    final submitted = await showManagedDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Connect ${provider.provider}'),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (provider.description.isNotEmpty) ...[
                Text(
                  provider.description,
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
              ],
              if (provider.setupInstructions.isNotEmpty) ...[
                Text(
                  provider.setupInstructions,
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                        color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                      ),
                ),
                const SizedBox(height: 10),
              ],
              TextField(
                controller: secretCtrl,
                obscureText: true,
                autofocus: true,
                decoration: agyFieldDecoration(
                  ctx,
                  labelText: 'API key / token',
                  hintText: 'Paste credential',
                ),
              ),
            ],
          ),
        ),
        actions: [
          if (provider.setupUrl.isNotEmpty)
            TextButton(
              onPressed: () => unawaited(
                widget.controller.openExternalPluginUrl(provider.setupUrl),
              ),
              child: const Text('Setup guide'),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(secretCtrl.text.trim()),
            child: const Text('Connect'),
          ),
        ],
      ),
    );
    secretCtrl.dispose();
    if (submitted == null || submitted.isEmpty || !mounted) return;
    await widget.controller.signInPluginAuthWithSecret(
      plugin: plugin.name,
      provider: provider.provider,
      secret: submitted,
      addAccount: addAccount,
    );
  }

  Future<void> _promptEditAccountLabel(
    PluginItem plugin,
    PluginAuthProviderInfo provider,
    PluginAuthAccountInfo account,
  ) async {
    final labelCtrl = TextEditingController(text: account.label);
    final nextLabel = await showManagedDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Edit account label'),
        content: TextField(
          controller: labelCtrl,
          autofocus: true,
          decoration: agyFieldDecoration(
            ctx,
            labelText: 'Label',
            hintText: 'e.g. work, personal',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(labelCtrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    labelCtrl.dispose();
    if (nextLabel == null || !mounted) return;
    await widget.controller.setPluginAuthAccountLabel(
      plugin: plugin.name,
      provider: provider.provider,
      accountId: account.accountId,
      label: nextLabel,
    );
  }

  Future<void> _showSidecarLogs(SidecarStatusItem sidecar) async {
    final logs = await widget.controller.fetchSidecarLogs(sidecar.sidecarId);
    if (!mounted) return;
    await showManagedDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${sidecar.effectiveDisplayName} logs'),
        content: SizedBox(
          width: 620,
          height: 380,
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

  Future<void> _saveMcpServerVariables(
    PluginItem plugin,
    PluginMcpServerInfo srv,
  ) async {
    final values = <String, String>{};
    for (final v in srv.variables) {
      values[v.name] =
          _controllerForVar(plugin, srv.effectiveName, v.name).text.trim();
    }
    final live = widget.controller.mcpServers
        .where(
          (m) =>
              m.name == srv.effectiveName ||
              m.name == srv.originalServerName ||
              m.name == '${plugin.name}_${srv.originalServerName}',
        )
        .firstOrNull;
    setState(() => _busyAction = true);
    try {
      await widget.controller.savePluginMcpVariables(
        plugin,
        srv.effectiveName,
        values,
        liveServerName: live?.name,
      );
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: Listenable.merge([
        ctrl.extensionsChanges,
        ctrl.settingsChanges,
        ctrl.serverChanges,
      ]),
      builder: (context, _) {
        final plugin = _resolvePlugin();
        if (plugin == null) {
          return _buildNotFound(context);
        }
        return _buildContent(context, ctrl, plugin);
      },
    );
  }

  Widget _buildNotFound(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildTopBar(context, title: widget.pluginKey),
        Expanded(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_loadingDetails)
                    const CircularProgressIndicator()
                  else ...[
                    Icon(
                      Icons.extension_off_outlined,
                      size: 40,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'No plugin found for "${widget.pluginKey}".',
                      textAlign: TextAlign.center,
                      style: textTheme.titleSmall,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'If you just installed or created this plugin, refresh to reload discovery.',
                      textAlign: TextAlign.center,
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: () {
                            widget.controller.refreshPlugins();
                            _loadExtras(force: true);
                          },
                          icon: const Icon(Icons.refresh_rounded, size: 16),
                          label: const Text('Refresh'),
                        ),
                        OutlinedButton(
                          onPressed: widget.onBack,
                          child: const Text('Back to Plugins'),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTopBar(BuildContext context, {required String title}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
      child: Row(
        children: [
          TextButton.icon(
            onPressed: widget.onBack,
            icon: const Icon(Icons.arrow_back_rounded, size: 17),
            label: const Text('Plugins'),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
            ),
          ),
          IconButton(
            tooltip: 'Refresh plugin details',
            onPressed: () {
              widget.controller.refreshPlugins();
              _loadExtras(force: true);
            },
            icon: const Icon(Icons.refresh_rounded, size: 18),
          ),
        ],
      ),
    );
  }

  Widget _buildContent(
    BuildContext context,
    AgyController ctrl,
    PluginItem plugin,
  ) {
    final update = ctrl.pluginUpdateFor(plugin);
    final authProviders = ctrl.pluginAuthProvidersFor(plugin.name);
    final permissionGrants = ctrl.pluginPermissionGrantsFor(plugin.name);
    final mcpWithVars =
        plugin.mcpServers.where((s) => s.variables.isNotEmpty).toList();
    final matchedSidecars = _matchSidecars(ctrl, plugin);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildTopBar(context, title: plugin.effectiveDisplayName),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
            children: [
              _buildHeroCard(context, ctrl, plugin, update),
              if (plugin.suggestedPrompts.isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle('Suggested Prompts', icon: Icons.auto_awesome_outlined),
                const SizedBox(height: 6),
                _buildSuggestedPrompts(context, plugin),
              ],
              if (_loadingAuth || authProviders.isNotEmpty || plugin.authRequired) ...[
                const SizedBox(height: 16),
                _SectionTitle('Connected Accounts', icon: Icons.account_circle_outlined),
                const SizedBox(height: 6),
                _buildAuthSection(context, ctrl, plugin, authProviders),
              ],
              if (mcpWithVars.isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle('MCP Configuration', icon: Icons.settings_input_component_outlined),
                const SizedBox(height: 6),
                _buildMcpVariablesSection(context, plugin, mcpWithVars),
              ],
              if (plugin.skills.isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle(
                  'Skills (${plugin.skills.length})',
                  icon: Icons.auto_fix_high_rounded,
                ),
                const SizedBox(height: 6),
                _buildSkillsSection(context, plugin),
              ],
              if (plugin.mcpServers.isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle(
                  'MCP Servers (${plugin.mcpServers.length})',
                  icon: Icons.hub_outlined,
                ),
                const SizedBox(height: 6),
                _buildMcpServersSection(context, ctrl, plugin),
              ],
              if (plugin.agents.isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle(
                  'Agents (${plugin.agents.length})',
                  icon: Icons.groups_outlined,
                ),
                const SizedBox(height: 6),
                _buildAgentsSection(context, plugin),
              ],
              if (plugin.rules.isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle(
                  'Rules (${plugin.rules.length})',
                  icon: Icons.rule_rounded,
                ),
                const SizedBox(height: 6),
                _buildRulesSection(context, plugin),
              ],
              if (plugin.hasHooks) ...[
                const SizedBox(height: 16),
                _SectionTitle('Hooks', icon: Icons.webhook_rounded),
                const SizedBox(height: 6),
                _buildHooksSection(context, plugin),
              ],
              if (matchedSidecars.isNotEmpty || plugin.sidecars.isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle(
                  'UI Panels & Sidecars',
                  icon: Icons.space_dashboard_outlined,
                ),
                const SizedBox(height: 6),
                _buildSidecarsSection(context, ctrl, plugin, matchedSidecars),
              ],
              if (plugin.themes.isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle(
                  'Themes (${plugin.themes.length})',
                  icon: Icons.palette_outlined,
                ),
                const SizedBox(height: 6),
                _buildThemesSection(context, ctrl, plugin),
              ],
              if (_loadingGrants || permissionGrants.isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle(
                  'Permissions (${permissionGrants.length})',
                  icon: Icons.shield_outlined,
                ),
                const SizedBox(height: 6),
                _buildPermissionsSection(context, ctrl, permissionGrants),
              ],
              if (plugin.readme.trim().isNotEmpty) ...[
                const SizedBox(height: 16),
                _SectionTitle('README', icon: Icons.menu_book_outlined),
                const SizedBox(height: 6),
                ExpressiveCard(
                  corner: 10,
                  color: Theme.of(context).colorScheme.surfaceContainerLow,
                  padding: const EdgeInsets.all(14),
                  child: AgyMarkdownView(
                    data: plugin.readme,
                    controller: ctrl,
                    onOpenFile: widget.onOpenFile,
                    onOpenCustomization: widget.onOpenCustomization,
                    onOpenSidecar: widget.onOpenSidecar,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildHeroCard(
    BuildContext context,
    AgyController ctrl,
    PluginItem plugin,
    MarketplacePluginUpdateInfo? update,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final scopeLabel = plugin.isBuiltin
        ? 'Built-in'
        : (plugin.isGlobal ? 'Global' : 'Workspace');
    final isUpdating =
        update != null &&
        ctrl.installingCatalogIds.contains(
          (update.customization?.id ?? plugin.catalogId).trim().toLowerCase(),
        );

    return ExpressiveCard(
      corner: 12,
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              PluginLogoAvatar(
                name: plugin.effectiveDisplayName,
                localPath: plugin.resolvedLogoFilePath,
                trustedRootPath: plugin.path,
                size: 48,
              ),
              const SizedBox(width: 14),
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
                          style: textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (plugin.effectiveVersion.isNotEmpty)
                          _BadgeChip(
                            'v${plugin.effectiveVersion}',
                            background: scheme.surfaceContainerHigh,
                            foreground: scheme.onSurfaceVariant,
                          ),
                        _BadgeChip(
                          scopeLabel,
                          background: plugin.isBuiltin
                              ? scheme.secondaryContainer
                              : scheme.surfaceContainerHigh,
                          foreground: plugin.isBuiltin
                              ? scheme.onSecondaryContainer
                              : scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                    if (plugin.author.name.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      plugin.author.hasUrl
                          ? InkWell(
                              onTap: () => unawaited(
                                ctrl.openExternalPluginUrl(plugin.author.url),
                              ),
                              child: Text(
                                'by ${plugin.author.name}',
                                style: textTheme.labelMedium?.copyWith(
                                  color: scheme.primary,
                                  decoration: TextDecoration.underline,
                                ),
                              ),
                            )
                          : Text(
                              'by ${plugin.author.name}',
                              style: textTheme.labelMedium?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                    ],
                    if (plugin.description.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        plugin.description,
                        style: textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                          height: 1.45,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Tooltip(
                message: plugin.forceDisabled
                    ? (plugin.disabledReason.isNotEmpty
                        ? plugin.disabledReason
                        : 'Disabled by policy')
                    : (plugin.enabled ? 'Disable plugin' : 'Enable plugin'),
                child: Switch(
                  value: plugin.enabled && !plugin.forceDisabled,
                  onChanged: plugin.forceDisabled || _busyAction
                      ? null
                      : (v) => unawaited(ctrl.togglePluginEnabled(plugin, v)),
                ),
              ),
            ],
          ),
          if (plugin.forceDisabled && plugin.disabledReason.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              plugin.disabledReason,
              style: textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (update != null)
                FilledButton.tonalIcon(
                  onPressed: isUpdating
                      ? null
                      : () => unawaited(
                            ctrl.installMarketplaceCustomization(
                              update.customization?.id ?? plugin.catalogId,
                              isUpgrade: true,
                            ),
                          ),
                  icon: const Icon(Icons.system_update_alt_rounded, size: 16),
                  label: Text(
                    isUpdating
                        ? 'Updating…'
                        : (update.latestVersion.isNotEmpty
                            ? 'Update to v${update.latestVersion}'
                            : 'Update'),
                  ),
                ),
              if (plugin.homepage.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: () =>
                      unawaited(ctrl.openExternalPluginUrl(plugin.homepage)),
                  icon: const Icon(Icons.language_rounded, size: 16),
                  label: const Text('Homepage'),
                ),
              if (plugin.repository.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: () =>
                      unawaited(ctrl.openExternalPluginUrl(plugin.repository)),
                  icon: const Icon(Icons.code_rounded, size: 16),
                  label: const Text('Repository'),
                ),
              if (plugin.isBuiltin)
                Tooltip(
                  message: 'Built-in plugins cannot be uninstalled; disable them instead.',
                  child: OutlinedButton.icon(
                    onPressed: null,
                    icon: const Icon(Icons.delete_outline_rounded, size: 16),
                    label: const Text('Built-in'),
                  ),
                )
              else
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: scheme.error,
                  ),
                  onPressed: _busyAction ? null : () => _confirmUninstall(plugin),
                  icon: const Icon(Icons.delete_outline_rounded, size: 16),
                  label: const Text('Uninstall'),
                ),
            ],
          ),
          if (plugin.isBuiltin) ...[
            const SizedBox(height: 6),
            Text(
              'Built-in plugins ship with Antigravity and cannot be uninstalled. Toggle the switch to disable.',
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSuggestedPrompts(BuildContext context, PluginItem plugin) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final prompt in plugin.suggestedPrompts)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Material(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(10),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: widget.onRunPrompt == null
                    ? null
                    : () => widget.onRunPrompt!(prompt),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Row(
                    children: [
                      Icon(Icons.play_arrow_rounded, size: 18, color: scheme.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          prompt,
                          style: textTheme.bodyMedium,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Icon(
                        Icons.north_east_rounded,
                        size: 15,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildAuthSection(
    BuildContext context,
    AgyController ctrl,
    PluginItem plugin,
    List<PluginAuthProviderInfo> providers,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (_loadingAuth && providers.isEmpty) {
      return ExpressiveCard(
        corner: 10,
        color: scheme.surfaceContainerLow,
        padding: const EdgeInsets.all(12),
        child: const LinearProgressIndicator(),
      );
    }
    if (providers.isEmpty) {
      return ExpressiveCard(
        corner: 10,
        color: scheme.surfaceContainerLow,
        padding: const EdgeInsets.all(12),
        child: Text(
          plugin.needsAuth
              ? 'This plugin requires authentication.'
              : 'No auth providers reported.',
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }

    return ExpressiveGroup(
      outerCorner: 10,
      children: [
        for (final provider in providers)
          ExpressiveGroupTile(
            color: scheme.surfaceContainerLow,
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          provider.provider,
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        _BadgeChip(
                          provider.connected && !provider.needsAuth
                              ? 'Connected'
                              : (provider.signInPending ? 'Pending' : 'Not connected'),
                          background: provider.connected && !provider.needsAuth
                              ? scheme.primaryContainer
                              : scheme.errorContainer,
                          foreground: provider.connected && !provider.needsAuth
                              ? scheme.onPrimaryContainer
                              : scheme.onErrorContainer,
                        ),
                      ],
                    ),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: () {
                            if (provider.isApiKeyOrSecret) {
                              _promptSecretSignIn(
                                plugin,
                                provider,
                                addAccount: provider.connected,
                              );
                            } else {
                              unawaited(
                                ctrl.startPluginAuthSignIn(
                                  plugin: plugin.name,
                                  provider: provider.provider,
                                  addAccount: provider.connected,
                                ),
                              );
                            }
                          },
                          icon: Icon(
                            provider.connected
                                ? Icons.person_add_alt_1_rounded
                                : Icons.login_rounded,
                            size: 15,
                          ),
                          label: Text(provider.connected ? 'Add account' : 'Sign in'),
                        ),
                      ],
                    ),
                  ],
                ),
                if (provider.lastSignInError.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    provider.lastSignInError,
                    style: textTheme.bodySmall?.copyWith(color: scheme.error),
                  ),
                ],
                if (provider.accounts.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  for (final acc in provider.accounts)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainer,
                          borderRadius: BorderRadius.circular(8),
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
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(
                                      acc.displayLabel,
                                      style: textTheme.bodySmall?.copyWith(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    if (acc.isDefault)
                                      _BadgeChip(
                                        'Default',
                                        background: scheme.secondaryContainer,
                                        foreground: scheme.onSecondaryContainer,
                                      ),
                                  ],
                                ),
                                if (acc.identity.isNotEmpty &&
                                    acc.identity != acc.displayLabel)
                                  Text(
                                    acc.identity,
                                    style: textTheme.labelSmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                              ],
                            ),
                            Wrap(
                              spacing: 4,
                              runSpacing: 4,
                              children: [
                                TextButton(
                                  onPressed: () =>
                                      _promptEditAccountLabel(plugin, provider, acc),
                                  child: const Text('Label'),
                                ),
                                if (!acc.isDefault && !acc.cannotBeDefault)
                                  TextButton(
                                    onPressed: () => unawaited(
                                      ctrl.setDefaultPluginAuthAccount(
                                        plugin: plugin.name,
                                        provider: provider.provider,
                                        accountId: acc.accountId,
                                      ),
                                    ),
                                    child: const Text('Set default'),
                                  ),
                                TextButton(
                                  onPressed: () => unawaited(
                                    ctrl.signOutPluginAuthProvider(
                                      plugin: plugin.name,
                                      provider: provider.provider,
                                      accountId: acc.accountId,
                                    ),
                                  ),
                                  child: Text(
                                    'Sign out',
                                    style: TextStyle(color: scheme.error),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildMcpVariablesSection(
    BuildContext context,
    PluginItem plugin,
    List<PluginMcpServerInfo> servers,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ExpressiveGroup(
      outerCorner: 10,
      children: [
        for (final srv in servers)
          ExpressiveGroupTile(
            color: scheme.surfaceContainerLow,
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  srv.effectiveName,
                  style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                for (final v in srv.variables) ...[
                  Builder(
                    builder: (context) {
                      final key = _varKey(srv.effectiveName, v.name);
                      final revealed = _revealedSecrets.contains(key);
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: _controllerForVar(
                                      plugin,
                                      srv.effectiveName,
                                      v.name,
                                    ),
                                    obscureText: v.secret && !revealed,
                                    decoration: agyFieldDecoration(
                                      context,
                                      labelText: v.effectiveTitle,
                                      hintText: v.name,
                                    ),
                                  ),
                                ),
                                if (v.secret)
                                  IconButton(
                                    tooltip: revealed ? 'Hide secret' : 'Show secret',
                                    onPressed: () => setState(() {
                                      if (revealed) {
                                        _revealedSecrets.remove(key);
                                      } else {
                                        _revealedSecrets.add(key);
                                      }
                                    }),
                                    icon: Icon(
                                      revealed
                                          ? Icons.visibility_off_outlined
                                          : Icons.visibility_outlined,
                                      size: 18,
                                    ),
                                  ),
                              ],
                            ),
                            if (v.description.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(
                                v.description,
                                style: textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
                ],
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: FilledButton.tonalIcon(
                    onPressed: _busyAction
                        ? null
                        : () => _saveMcpServerVariables(plugin, srv),
                    icon: const Icon(Icons.save_rounded, size: 15),
                    label: const Text('Save & Restart MCP'),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildSkillsSection(BuildContext context, PluginItem plugin) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ExpressiveGroup(
      outerCorner: 10,
      children: [
        for (final skill in plugin.skills)
          ExpressiveGroupTile(
            color: scheme.surfaceContainerLow,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: InkWell(
              onTap: skill.path.isNotEmpty && widget.onOpenFile != null
                  ? () => widget.onOpenFile!(pathToFileUri(skill.path))
                  : null,
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          skill.disableSlashCommand
                              ? skill.effectiveDisplayName
                              : '/${skill.name}',
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            fontFamily: skill.disableSlashCommand
                                ? null
                                : kCodeFontFamily,
                          ),
                        ),
                        if (skill.description.isNotEmpty)
                          Text(
                            skill.description,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (skill.path.isNotEmpty && widget.onOpenFile != null)
                    Icon(
                      Icons.open_in_new_rounded,
                      size: 15,
                      color: scheme.onSurfaceVariant,
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildMcpServersSection(
    BuildContext context,
    AgyController ctrl,
    PluginItem plugin,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ExpressiveGroup(
      outerCorner: 10,
      children: [
        for (final srv in plugin.mcpServers)
          Builder(
            builder: (context) {
              final live = ctrl.mcpServers
                  .where(
                    (m) =>
                        m.name == srv.effectiveName ||
                        m.name == srv.originalServerName ||
                        m.name == '${plugin.name}_${srv.originalServerName}',
                  )
                  .firstOrNull;
              return ExpressiveGroupTile(
                color: scheme.surfaceContainerLow,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
                        Text(
                          live?.name ?? srv.effectiveName,
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          live != null
                              ? '${live.tools.length} tools · ${live.status}'
                              : (srv.serverUrl.isNotEmpty
                                  ? srv.serverUrl
                                  : srv.command),
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    Wrap(
                      spacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (live != null && live.needsAuth)
                          FilledButton.tonal(
                            onPressed: () =>
                                unawaited(ctrl.startMcpOAuthSignIn(live)),
                            child: const Text('Sign in'),
                          ),
                        IconButton(
                          tooltip: 'Restart MCP servers',
                          onPressed: () => unawaited(ctrl.reloadMcpServers()),
                          icon: const Icon(Icons.refresh_rounded, size: 17),
                        ),
                        if (live != null)
                          Switch(
                            value: !live.disabled,
                            onChanged: (v) =>
                                unawaited(ctrl.toggleMcpServer(live.name, v)),
                          ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _buildAgentsSection(BuildContext context, PluginItem plugin) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ExpressiveGroup(
      outerCorner: 10,
      children: [
        for (final agent in plugin.agents)
          ExpressiveGroupTile(
            color: scheme.surfaceContainerLow,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  agent.name,
                  style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
                if (agent.description.isNotEmpty)
                  Text(
                    agent.description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildRulesSection(BuildContext context, PluginItem plugin) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ExpressiveGroup(
      outerCorner: 10,
      children: [
        for (final rule in plugin.rules)
          ExpressiveGroupTile(
            color: scheme.surfaceContainerLow,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: InkWell(
              onTap: rule.path.isNotEmpty && widget.onOpenFile != null
                  ? () => widget.onOpenFile!(pathToFileUri(rule.path))
                  : null,
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          rule.title.isNotEmpty ? rule.title : 'AGENTS.md',
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (rule.path.isNotEmpty)
                          Text(
                            rule.path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (rule.path.isNotEmpty && widget.onOpenFile != null)
                    Icon(
                      Icons.open_in_new_rounded,
                      size: 15,
                      color: scheme.onSurfaceVariant,
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildHooksSection(BuildContext context, PluginItem plugin) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    String formatted = plugin.hooksJson;
    if (plugin.hooksJson.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(plugin.hooksJson);
        formatted = const JsonEncoder.withIndent('  ').convert(decoded);
      } catch (e, st) {
        reportCaughtError('PLUGIN_HOOKS_JSON', e, st, 'DEBUG');
      }
    }
    return ExpressiveCard(
      corner: 10,
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: plugin.hooksJson.isNotEmpty
                ? () => setState(() => _hooksExpanded = !_hooksExpanded)
                : null,
            child: Row(
              children: [
                const Expanded(child: Text('hooks.json configured')),
                if (plugin.hooksJson.isNotEmpty)
                  Icon(
                    _hooksExpanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                  ),
              ],
            ),
          ),
          if (_hooksExpanded && formatted.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLowest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                formatted,
                style: textTheme.bodySmall?.copyWith(
                  fontFamily: kCodeFontFamily,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<SidecarStatusItem> _matchSidecars(AgyController ctrl, PluginItem plugin) {
    final ids = {for (final s in plugin.sidecars) s.sidecarId};
    final prefix = '${plugin.effectiveDirName}/';
    final namePrefix = '${plugin.name}/';
    return ctrl.sidecarItems
        .where(
          (s) =>
              ids.contains(s.sidecarId) ||
              s.sidecarId.startsWith(prefix) ||
              s.sidecarId.startsWith(namePrefix) ||
              (plugin.path.isNotEmpty && s.pluginPath == plugin.path),
        )
        .toList();
  }

  Widget _buildSidecarsSection(
    BuildContext context,
    AgyController ctrl,
    PluginItem plugin,
    List<SidecarStatusItem> liveSidecars,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final entries = liveSidecars.isNotEmpty
        ? liveSidecars
        : [
            for (final s in plugin.sidecars)
              SidecarStatusItem(
                sidecarId: s.sidecarId,
                displayName: s.effectiveDisplayName,
                description: s.description,
                status: s.disabled ? 'STOPPED' : 'UNSPECIFIED',
                hasWebUi: s.hasWebUi,
                enabled: !s.disabled,
                views: s.views,
              ),
          ];

    return ExpressiveGroup(
      outerCorner: 10,
      children: [
        for (final sidecar in entries)
          ExpressiveGroupTile(
            color: scheme.surfaceContainerLow,
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          sidecar.effectiveDisplayName,
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 8),
                        _BadgeChip(
                          sidecar.shortStatus,
                          background: sidecar.isRunning
                              ? scheme.primaryContainer
                              : (sidecar.isErrored
                                  ? scheme.errorContainer
                                  : scheme.surfaceContainerHigh),
                          foreground: sidecar.isRunning
                              ? scheme.onPrimaryContainer
                              : (sidecar.isErrored
                                  ? scheme.onErrorContainer
                                  : scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                    Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      children: [
                        if (widget.onOpenSidecar != null && sidecar.hasWebUi)
                          FilledButton.tonal(
                            onPressed: () {
                              final view = sidecar.views
                                      .where((v) => v.isAuxPane)
                                      .firstOrNull
                                      ?.path ??
                                  '/';
                              widget.onOpenSidecar!(sidecar.sidecarId, view);
                            },
                            child: const Text('Open Panel'),
                          ),
                        if (sidecar.resolvedViewUrl() != null)
                          TextButton(
                            onPressed: () => unawaited(
                              ctrl.openExternalPluginUrl(
                                sidecar.resolvedViewUrl()!,
                              ),
                            ),
                            child: const Text('Web UI'),
                          ),
                        TextButton(
                          onPressed: () => unawaited(
                            ctrl.manageSidecar(
                              sidecar.sidecarId,
                              'SIDECAR_ACTION_RESTART',
                            ),
                          ),
                          child: const Text('Restart'),
                        ),
                        TextButton(
                          onPressed: () => _showSidecarLogs(sidecar),
                          child: const Text('Logs'),
                        ),
                      ],
                    ),
                  ],
                ),
                if (sidecar.description.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    sidecar.description,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (sidecar.lastError.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    sidecar.lastError,
                    style: textTheme.bodySmall?.copyWith(color: scheme.error),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildThemesSection(
    BuildContext context,
    AgyController ctrl,
    PluginItem plugin,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final activeId = ctrl.activePluginTheme?.id;

    return ExpressiveGroup(
      outerCorner: 10,
      children: [
        for (final t in plugin.themes)
          ExpressiveGroupTile(
            color: scheme.surfaceContainerLow,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final argb in [
                      t.primaryArgb,
                      t.backgroundArgb,
                      t.sidebarArgb,
                      t.cardArgb,
                    ].whereType<int>())
                      Container(
                        width: 16,
                        height: 16,
                        margin: const EdgeInsets.only(right: 4),
                        decoration: BoxDecoration(
                          color: Color(argb),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: scheme.outlineVariant.withValues(alpha: 0.6),
                          ),
                        ),
                      ),
                    const SizedBox(width: 6),
                    Text(
                      t.label.isNotEmpty ? t.label : t.id,
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (t.mode.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      _BadgeChip(
                        t.mode,
                        background: scheme.surfaceContainerHigh,
                        foreground: scheme.onSurfaceVariant,
                      ),
                    ],
                  ],
                ),
                if (activeId == t.id)
                  OutlinedButton.icon(
                    onPressed: () => unawaited(ctrl.setActivePluginTheme(null)),
                    icon: const Icon(Icons.check_rounded, size: 15),
                    label: const Text('Active · Reset'),
                  )
                else
                  FilledButton.tonal(
                    onPressed: plugin.enabled && !plugin.forceDisabled
                        ? () => unawaited(ctrl.setActivePluginTheme(t.id))
                        : null,
                    child: const Text('Apply Theme'),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildPermissionsSection(
    BuildContext context,
    AgyController ctrl,
    List<PluginPermissionGrantInfo> grants,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (_loadingGrants && grants.isEmpty) {
      return ExpressiveCard(
        corner: 10,
        color: scheme.surfaceContainerLow,
        padding: const EdgeInsets.all(12),
        child: const LinearProgressIndicator(),
      );
    }
    return ExpressiveGroup(
      outerCorner: 10,
      children: [
        for (final grant in grants)
          ExpressiveGroupTile(
            color: scheme.surfaceContainerLow,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
                          grant.actionLabel.isNotEmpty
                              ? grant.actionLabel
                              : (grant.description.isNotEmpty
                                  ? grant.description
                                  : grant.grant),
                          style: textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 6),
                        _BadgeChip(
                          grant.shortScope,
                          background: scheme.surfaceContainerHigh,
                          foreground: scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                    if (grant.resourceName.isNotEmpty)
                      Text(
                        grant.resourceName,
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
                TextButton(
                  onPressed: () =>
                      unawaited(ctrl.revokePluginPermissionGrant(grant)),
                  child: Text('Revoke', style: TextStyle(color: scheme.error)),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title, {required this.icon});

  final String title;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      header: true,
      child: Row(
        children: [
          Icon(icon, size: 16, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              title,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BadgeChip extends StatelessWidget {
  const _BadgeChip(
    this.label, {
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: foreground,
              fontWeight: FontWeight.w600,
              height: 1.15,
            ),
      ),
    );
  }
}
