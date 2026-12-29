import 'dart:async';

import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration, kCodeFontFamily;
import '../widgets/dialog_lifecycle.dart';
import '../widgets/markdown_view.dart';

import 'extensions/badges.dart';
import 'extensions/hero.dart';
import 'extensions/authentication.dart';
import 'extensions/configuration.dart';
import 'extensions/content.dart';
import 'extensions/sidecars.dart';
import 'extensions/permissions.dart';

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
  String? _lastLoadedPluginKey;
  final Map<String, TextEditingController> _varControllers = {};
  final Set<String> _dirtyVars = {};
  final Map<String, String> _lastSyncedVarValues = {};
  final Map<String, ({String value, String baseServerValue})> _savedOverrides =
      {};
  final Set<String> _revealedSecrets = {};
  int _loadSeq = 0;
  int _lastServerContext = 0;
  bool _needsReloadAfterContextChange = false;

  void _attachControllerListeners(AgyController ctrl) {
    ctrl.serverChanges.addListener(_onControllerContextChanged);
    ctrl.extensionsChanges.addListener(_onControllerContextChanged);
  }

  void _detachControllerListeners(AgyController ctrl) {
    ctrl.serverChanges.removeListener(_onControllerContextChanged);
    ctrl.extensionsChanges.removeListener(_onControllerContextChanged);
  }

  void _onControllerContextChanged() {
    final ctrl = widget.controller;
    if (ctrl.serverContext != _lastServerContext) {
      _lastServerContext = ctrl.serverContext;
      _loadSeq++;
      _fetchedPlugin = null;
      _lastLoadedPluginKey = null;
      _savedOverrides.clear();
      _needsReloadAfterContextChange = true;
      _loadingDetails = false;
      _loadingAuth = false;
      _loadingGrants = false;
      if (ctrl.serverStatus.isRunning) {
        unawaited(_loadExtras(force: true));
      } else if (mounted) {
        setState(() {});
      }
      return;
    }
    if (!ctrl.serverStatus.isRunning &&
        (_loadingDetails || _loadingAuth || _loadingGrants)) {
      _loadSeq++;
      _loadingDetails = false;
      _loadingAuth = false;
      _loadingGrants = false;
      if (mounted) {
        setState(() {});
      }
      return;
    }
    if (_needsReloadAfterContextChange &&
        ctrl.serverStatus.isRunning &&
        !_loadingDetails &&
        !_loadingAuth &&
        !_loadingGrants) {
      if (_lastLoadedPluginKey != null) {
        _needsReloadAfterContextChange = false;
      } else if (ctrl.findPluginByKey(widget.pluginKey) != null) {
        _needsReloadAfterContextChange = false;
        unawaited(_loadExtras(force: true));
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _lastServerContext = widget.controller.serverContext;
    _attachControllerListeners(widget.controller);
    _loadExtras();
  }

  @override
  void didUpdateWidget(covariant PluginDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _detachControllerListeners(oldWidget.controller);
      _lastServerContext = widget.controller.serverContext;
      _needsReloadAfterContextChange = false;
      _attachControllerListeners(widget.controller);
    }
    if (oldWidget.pluginKey != widget.pluginKey ||
        oldWidget.controller != widget.controller) {
      _fetchedPlugin = null;
      _lastLoadedPluginKey = null;
      _loadingDetails = false;
      _loadingAuth = false;
      _loadingGrants = false;
      _disposeVarControllers();
      _dirtyVars.clear();
      _lastSyncedVarValues.clear();
      _savedOverrides.clear();
      _revealedSecrets.clear();
      _loadExtras();
    }
  }

  @override
  void dispose() {
    _detachControllerListeners(widget.controller);
    _disposeVarControllers();
    super.dispose();
  }

  void _disposeVarControllers() {
    for (final c in _varControllers.values) {
      c.dispose();
    }
    _varControllers.clear();
  }

  static Map<String, dynamic> _mergeMcpUserConfig(
    Map<dynamic, dynamic> detailedMcp,
    Map<dynamic, dynamic> liveMcp,
  ) {
    final merged = <String, dynamic>{
      for (final entry in detailedMcp.entries)
        entry.key.toString(): entry.value is Map
            ? Map<String, dynamic>.from(entry.value as Map)
            : entry.value,
    };
    for (final entry in liveMcp.entries) {
      final serverKey = entry.key.toString();
      final liveServer = entry.value;
      final detailedServer = merged[serverKey];
      if (detailedServer is Map && liveServer is Map) {
        final detailedVars = detailedServer['variables'];
        final liveVars = liveServer['variables'];
        merged[serverKey] = <String, dynamic>{
          ...detailedServer.cast<String, dynamic>(),
          ...liveServer.cast<String, dynamic>(),
          if (detailedVars is Map && liveVars is Map)
            'variables': <String, dynamic>{
              ...detailedVars.cast<String, dynamic>(),
              ...liveVars.cast<String, dynamic>(),
            },
        };
      } else {
        merged[serverKey] = liveServer is Map
            ? Map<String, dynamic>.from(liveServer)
            : liveServer;
      }
    }
    return merged;
  }

  static bool _hasMissingMcpVarsConfig(PluginItem plugin) {
    final serversWithVars = plugin.mcpServers.where(
      (s) => s.variables.isNotEmpty,
    );
    if (serversWithVars.isEmpty) return false;
    final mcp = plugin.userConfig['mcp'];
    if (mcp is! Map) return true;
    for (final srv in serversWithVars) {
      final serverCfg = mcp[srv.effectiveName];
      if (serverCfg is! Map || serverCfg['variables'] is! Map) {
        return true;
      }
    }
    return false;
  }

  PluginItem _mergePluginDetails(PluginItem live, PluginItem detailed) {
    final detailedMcp = detailed.userConfig['mcp'];
    final liveMcp = live.userConfig['mcp'];
    final mergedConfig = <String, dynamic>{
      ...detailed.userConfig,
      ...live.userConfig,
      if (detailedMcp is Map && liveMcp is Map)
        'mcp': _mergeMcpUserConfig(detailedMcp, liveMcp),
    };
    final mergedAccounts = live.accounts.isNotEmpty
        ? live.accounts
        : detailed.accounts;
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
      if (fetched.sameIdentity(live)) {
        return _mergePluginDetails(live, fetched);
      }
      return live;
    }
    return live ?? fetched;
  }

  String _rawSavedVarValue(
    PluginItem plugin,
    String serverName,
    String varName,
  ) {
    final mcpMap = plugin.userConfig['mcp'];
    if (mcpMap is Map) {
      final serverCfg = mcpMap[serverName];
      if (serverCfg is Map) {
        final vars = serverCfg['variables'];
        if (vars is Map && vars[varName] != null) {
          return vars[varName].toString();
        }
      }
    }
    return '';
  }

  String _savedVarValue(PluginItem plugin, String serverName, String varName) {
    final serverValue = _rawSavedVarValue(plugin, serverName, varName);
    final key = varKey(serverName, varName);
    final override = _savedOverrides[key];
    if (override != null) {
      if (serverValue == override.baseServerValue) {
        return override.value;
      }
      _savedOverrides.remove(key);
    }
    return serverValue;
  }

  void _markVarDirty(String serverName, String varName) {
    _dirtyVars.add(varKey(serverName, varName));
  }

  void _syncVarControllers(PluginItem plugin) {
    for (final srv in plugin.mcpServers) {
      for (final v in srv.variables) {
        _controllerForVar(plugin, srv.effectiveName, v.name);
      }
    }
  }

  TextEditingController _controllerForVar(
    PluginItem plugin,
    String serverName,
    String varName,
  ) {
    final key = varKey(serverName, varName);
    final saved = _savedVarValue(plugin, serverName, varName);
    final existing = _varControllers[key];
    if (existing != null) {
      if (!_dirtyVars.contains(key) && _lastSyncedVarValues[key] != saved) {
        _lastSyncedVarValues[key] = saved;
        if (existing.text != saved) {
          existing.value = TextEditingValue(
            text: saved,
            selection: TextSelection.collapsed(offset: saved.length),
          );
        }
      }
      return existing;
    }
    final ctrl = TextEditingController(text: saved);
    _lastSyncedVarValues[key] = saved;
    _varControllers[key] = ctrl;
    return ctrl;
  }

  Future<void> _loadExtras({bool force = false}) async {
    final ctrl = widget.controller;
    final seq = ++_loadSeq;
    var plugin = ctrl.findPluginByKey(widget.pluginKey);
    final missingMcpVarsConfig =
        plugin != null && _hasMissingMcpVarsConfig(plugin);
    final needsDetailFetch =
        plugin == null ||
        plugin.readme.isEmpty ||
        missingMcpVarsConfig ||
        force;
    if (ctrl.serverStatus.isRunning && needsDetailFetch) {
      if (mounted) setState(() => _loadingDetails = true);
      try {
        final fetched = await ctrl.fetchPluginDetails(
          plugin?.pluginKey.encode() ?? widget.pluginKey,
        );
        if (!mounted || seq != _loadSeq) return;
        if (fetched != null) {
          _fetchedPlugin = fetched;
          if (force) _savedOverrides.clear();
          final resolved = _resolvePlugin() ?? fetched;
          _syncVarControllers(resolved);
          plugin = resolved;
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
    final resolvedKey = resolved.pluginKey.encode();
    if (!force && _lastLoadedPluginKey == resolvedKey) return;
    _lastLoadedPluginKey = resolvedKey;
    _needsReloadAfterContextChange = false;

    if (mounted) {
      setState(() {
        _loadingAuth = true;
        _loadingGrants = true;
      });
    }
    try {
      await Future.wait([
        ctrl.refreshPluginAuthProviders(resolvedKey).whenComplete(() {
          if (mounted && seq == _loadSeq) {
            setState(() => _loadingAuth = false);
          }
        }),
        ctrl.refreshPluginPermissionGrants(resolvedKey).whenComplete(() {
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

  bool _confirmingUninstall = false;

  Future<void> _confirmUninstall(PluginItem plugin) async {
    if (_confirmingUninstall || _busyAction) return;
    _confirmingUninstall = true;
    bool? confirmed;
    try {
      confirmed = await showManagedDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(ctx.tr('Uninstall {0}?', [plugin.effectiveDisplayName])),
          content: Text(
            ctx.tr('This removes "{0}" and disconnects its bundled skills, MCP servers, rules, and hooks.', [plugin.effectiveDirName]),
          ),
          actions: [
            TextButton(
              onPressed: () => popRouteOnce(ctx, false),
              child: Text(ctx.tr('Cancel')),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error,
                foregroundColor: Theme.of(ctx).colorScheme.onError,
              ),
              onPressed: () => popRouteOnce(ctx, true),
              child: Text(ctx.tr('Uninstall')),
            ),
          ],
        ),
      );
    } finally {
      _confirmingUninstall = false;
    }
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
    String? accountId,
    bool addAccount = false,
  }) async {
    final secretCtrl = TextEditingController();
    final submitted = await showManagedDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('Connect {0}', [provider.provider])),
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
                  labelText: ctx.tr('API key / token'),
                  hintText: ctx.tr('Paste credential'),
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
              child: Text(ctx.tr('Setup guide')),
            ),
          TextButton(
            onPressed: () => popRouteOnce(ctx),
            child: Text(ctx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => popRouteOnce(ctx, secretCtrl.text.trim()),
            child: Text(ctx.tr('Connect')),
          ),
        ],
      ),
    );
    secretCtrl.dispose();
    if (submitted == null || submitted.isEmpty || !mounted) return;
    await widget.controller.signInPluginAuthWithSecret(
      plugin: plugin.pluginKey.encode(),
      provider: provider.provider,
      secret: submitted,
      accountId: accountId,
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
        title: Text(ctx.tr('Edit account label')),
        content: TextField(
          controller: labelCtrl,
          autofocus: true,
          decoration: agyFieldDecoration(
            ctx,
            labelText: ctx.tr('Label'),
            hintText: ctx.tr('e.g. work, personal'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(ctx),
            child: Text(ctx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => popRouteOnce(ctx, labelCtrl.text.trim()),
            child: Text(ctx.tr('Save')),
          ),
        ],
      ),
    );
    labelCtrl.dispose();
    if (nextLabel == null || !mounted) return;
    await widget.controller.setPluginAuthAccountLabel(
      plugin: plugin.pluginKey.encode(),
      provider: provider.provider,
      accountId: account.accountId,
      label: nextLabel,
    );
  }

  Future<void> _showSidecarLogs(SidecarStatusItem sidecar) async {
    final logs = await widget.controller.fetchSidecarLogs(sidecar.sidecarId);
    final error = widget.controller.sidecarLogsErrorFor(sidecar.sidecarId);
    if (!mounted) return;
    await showManagedDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('{0} logs', [sidecar.effectiveDisplayName])),
        content: SizedBox(
          width: 620,
          height: 380,
          child: error != null
              ? Center(
                  child: Text(
                    error,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                  ),
                )
              : logs.trim().isEmpty
              ? Center(child: Text(ctx.tr('No logs recorded yet.')))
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
            onPressed: () => popRouteOnce(ctx),
            child: Text(ctx.tr('Close')),
          ),
        ],
      ),
    );
  }

  Future<void> _saveMcpServerVariables(
    PluginItem plugin,
    PluginMcpServerInfo srv,
  ) async {
    if (_loadingDetails || _busyAction) return;
    final changed = <String, String>{};
    final savedEntries = <(String key, String varName, String baseValue)>[];
    for (final v in srv.variables) {
      final key = varKey(srv.effectiveName, v.name);
      final current = _controllerForVar(
        plugin,
        srv.effectiveName,
        v.name,
      ).text.trim();
      final saved = _savedVarValue(plugin, srv.effectiveName, v.name);
      if (_dirtyVars.contains(key) && current != saved) {
        changed[v.name] = current;
        savedEntries.add((
          key,
          v.name,
          _rawSavedVarValue(plugin, srv.effectiveName, v.name),
        ));
      }
    }
    if (changed.isEmpty) return;
    final live = widget.controller.findLiveMcpServerForPlugin(plugin, srv);
    setState(() => _busyAction = true);
    try {
      final ok = await widget.controller.savePluginMcpVariables(
        plugin,
        srv.effectiveName,
        changed,
        liveServerName: live?.name,
      );
      if (ok && mounted) {
        for (final (key, varName, baseValue) in savedEntries) {
          final nextValue = changed[varName]!;
          _savedOverrides[key] = (value: nextValue, baseServerValue: baseValue);
          _lastSyncedVarValues[key] = nextValue;
          _dirtyVars.remove(key);
        }
      }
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
                      Symbols.extension_off_rounded,
                      size: 40,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      context.tr('No plugin found for "{0}".', [widget.pluginKey]),
                      textAlign: TextAlign.center,
                      style: textTheme.titleSmall,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      context.tr('If you just installed or created this plugin, refresh to reload discovery.'),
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
                          icon: const Icon(Symbols.refresh_rounded, size: 16),
                          label: Text(context.tr('Refresh')),
                        ),
                        OutlinedButton(
                          onPressed: widget.onBack,
                          child: Text(context.tr('Back to Plugins')),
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
            icon: const Icon(Symbols.arrow_back_rounded, size: 17),
            label: Text(context.tr('Plugins')),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          IconButton(
            tooltip: context.tr('Refresh plugin details'),
            onPressed: () {
              widget.controller.refreshPlugins();
              _loadExtras(force: true);
            },
            icon: const Icon(Symbols.refresh_rounded, size: 18),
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
    final pluginKey = plugin.pluginKey.encode();
    final authProviders = ctrl.pluginAuthProvidersFor(pluginKey);
    final permissionGrants = ctrl.pluginPermissionGrantsFor(pluginKey);
    final mcpWithVars = plugin.mcpServers
        .where((s) => s.variables.isNotEmpty)
        .toList();
    final matchedSidecars = matchSidecars(ctrl, plugin);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildTopBar(context, title: plugin.effectiveDisplayName),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
            children: [
              buildHeroCard(
                context,
                ctrl,
                plugin,
                update,
                busyAction: _busyAction,
                confirmUninstall: _confirmUninstall,
              ),
              if (plugin.suggestedPrompts.isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('Suggested Prompts'),
                  icon: Symbols.auto_awesome_rounded,
                ),
                const SizedBox(height: 6),
                buildSuggestedPrompts(
                  context,
                  plugin,
                  onRunPrompt: widget.onRunPrompt,
                ),
              ],
              if (_loadingAuth ||
                  authProviders.isNotEmpty ||
                  plugin.authRequired) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('Connected Accounts'),
                  icon: Symbols.account_circle_rounded,
                ),
                const SizedBox(height: 6),
                buildAuthSection(
                  context,
                  ctrl,
                  plugin,
                  authProviders,
                  loadingAuth: _loadingAuth,
                  promptSecretSignIn: _promptSecretSignIn,
                  promptEditAccountLabel: _promptEditAccountLabel,
                ),
              ],
              if (mcpWithVars.isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('MCP Configuration'),
                  icon: Symbols.settings_input_component_rounded,
                ),
                const SizedBox(height: 6),
                buildMcpVariablesSection(
                  context,
                  plugin,
                  mcpWithVars,
                  busyAction: _busyAction,
                  loadingDetails: _loadingDetails,
                  revealedSecrets: _revealedSecrets,
                  update: setState,
                  controllerForVar: _controllerForVar,
                  onVarChanged: _markVarDirty,
                  saveVariables: _saveMcpServerVariables,
                ),
              ],
              if (plugin.skills.isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('Skills ({0})', [plugin.skills.length]),
                  icon: Symbols.auto_fix_high_rounded,
                ),
                const SizedBox(height: 6),
                buildSkillsSection(
                  context,
                  plugin,
                  onOpenFile: widget.onOpenFile,
                ),
              ],
              if (plugin.mcpServers.isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('MCP Servers ({0})', [plugin.mcpServers.length]),
                  icon: Symbols.hub_rounded,
                ),
                const SizedBox(height: 6),
                buildMcpServersSection(context, ctrl, plugin),
              ],
              if (plugin.agents.isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('Agents ({0})', [plugin.agents.length]),
                  icon: Symbols.groups_rounded,
                ),
                const SizedBox(height: 6),
                buildAgentsSection(context, plugin),
              ],
              if (plugin.rules.isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('Rules ({0})', [plugin.rules.length]),
                  icon: Symbols.rule_rounded,
                ),
                const SizedBox(height: 6),
                buildRulesSection(
                  context,
                  plugin,
                  onOpenFile: widget.onOpenFile,
                ),
              ],
              if (plugin.hasHooks) ...[
                const SizedBox(height: 16),
                SectionTitle(context.tr('Hooks'), icon: Symbols.webhook_rounded),
                const SizedBox(height: 6),
                buildHooksSection(
                  context,
                  plugin,
                  expanded: _hooksExpanded,
                  toggle: () =>
                      setState(() => _hooksExpanded = !_hooksExpanded),
                ),
              ],
              if (matchedSidecars.isNotEmpty || plugin.sidecars.isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('UI Panels & Sidecars'),
                  icon: Symbols.space_dashboard_rounded,
                ),
                const SizedBox(height: 6),
                buildSidecarsSection(
                  context,
                  ctrl,
                  plugin,
                  matchedSidecars,
                  onOpenSidecar: widget.onOpenSidecar,
                  showLogs: _showSidecarLogs,
                ),
              ],
              if (plugin.themes.isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('Themes ({0})', [plugin.themes.length]),
                  icon: Symbols.palette_rounded,
                ),
                const SizedBox(height: 6),
                buildThemesSection(context, ctrl, plugin),
              ],
              if (_loadingGrants || permissionGrants.isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle(
                  context.tr('Permissions ({0})', [permissionGrants.length]),
                  icon: Symbols.shield_rounded,
                ),
                const SizedBox(height: 6),
                buildPermissionsSection(
                  context,
                  ctrl,
                  permissionGrants,
                  loadingGrants: _loadingGrants,
                ),
              ],
              if (plugin.readme.trim().isNotEmpty) ...[
                const SizedBox(height: 16),
                SectionTitle('README', icon: Symbols.menu_book_rounded),
                const SizedBox(height: 6),
                ExpressiveCard(
                  corner: 10,
                  color: Theme.of(context).colorScheme.surfaceContainerLow,
                  padding: const EdgeInsets.all(14),
                  child: Builder(
                    builder: (_) {
                      final pluginPath = plugin.path.trim();
                      final allowedImageBaseDir =
                          pluginPath.isNotEmpty &&
                              p.isAbsolute(pluginPath) &&
                              (p.style != p.Style.windows ||
                                  !p.isRootRelative(pluginPath))
                          ? pluginPath
                          : null;
                      return AgyMarkdownView(
                        data: plugin.readme,
                        controller: ctrl,
                        untrustedReadme: true,
                        allowedImageBaseDir: allowedImageBaseDir,
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
