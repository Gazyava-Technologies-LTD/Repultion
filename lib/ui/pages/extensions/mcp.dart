import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../../widgets/plugin_chat_widgets.dart';

import 'controls.dart';

Widget _buildMcpRow(
  BuildContext context,
  AgyController ctrl,
  McpServerItem srv, {
  required Set<String> expandedServers,
  required StateSetter update,
  required ValueChanged<String> openPlugin,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  final owner = ctrl.findPluginForMcpServer(srv);
  final managedByPlugin = owner != null || srv.pluginName.isNotEmpty;
  final effectiveVersion = McpServerItem.formatVersionBadge(
    srv.version.isNotEmpty ? srv.version : (owner?.version ?? ''),
  );
  final toggling = ctrl.isMcpServerToggling(srv.name);
  final expanded = expandedServers.contains(srv.name);
  final badgeLabel = srv.disabled ? context.tr('Disabled') : context.tr('Enabled');
  final badgeBg = srv.disabled
      ? scheme.surfaceContainerHigh
      : scheme.secondaryContainer;
  final badgeFg = srv.disabled
      ? scheme.onSurfaceVariant
      : scheme.onSecondaryContainer;
  final tooltipMessage = owner != null
      ? context.tr('Managed by {0} plugin. Open the plugin to enable or disable it.', [owner.effectiveDisplayName])
      : context.tr('Managed by a plugin and cannot be toggled individually.');
  final statusDotColor = srv.disabled
      ? scheme.onSurfaceVariant.withValues(alpha: 0.45)
      : srv.error.isNotEmpty || srv.normalizedStatus == 'ERROR'
      ? scheme.error
      : srv.isReady
      ? scheme.primary
      : scheme.onSurfaceVariant;

  return ExpressiveGroupTile(
    color: scheme.surfaceContainerLow,
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(
              Symbols.hub_rounded,
              size: 18,
              color: srv.error.isEmpty ? scheme.onSurfaceVariant : scheme.error,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: InkWell(
                onTap: srv.tools.isEmpty
                    ? null
                    : () => update(() {
                        if (expanded) {
                          expandedServers.remove(srv.name);
                        } else {
                          expandedServers.add(srv.name);
                        }
                      }),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          srv.name,
                          style: textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (effectiveVersion.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              effectiveVersion,
                              style: textTheme.labelSmall?.copyWith(
                                fontFamily: kCodeFontFamily,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        if (owner != null)
                          InlineCustomizationPill(
                            label: owner.effectiveDisplayName,
                            dirName: owner.pluginKey.encode(),
                            controller: ctrl,
                            onTap: () {
                              openPlugin(owner.pluginKey.encode());
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: statusDotColor,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            context.tr('{0} tools · {1}', [srv.tools.length, srv.statusLabel]),
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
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
                onPressed:
                    !ctrl.serverStatus.isRunning ||
                        ctrl.isMcpServerSigningIn(srv.name)
                    ? null
                    : () => unawaited(ctrl.startMcpOAuthSignIn(srv)),
                child: Text(context.tr('Sign in')),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: context.tr('Enter OAuth code'),
                visualDensity: VisualDensity.compact,
                onPressed: !ctrl.serverStatus.isRunning
                    ? null
                    : () => unawaited(_showMcpOAuthCodeDialog(context, ctrl, srv.name)),
                icon: const Icon(Symbols.key_rounded, size: 16),
              ),
              const SizedBox(width: 4),
            ],
            if (managedByPlugin) ...[
              Tooltip(
                message: tooltipMessage,
                child: Semantics(
                  label: '$badgeLabel. $tooltipMessage',
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      badgeLabel,
                      style: textTheme.labelSmall?.copyWith(
                        color: badgeFg,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
              if (owner != null) ...[
                const SizedBox(width: 4),
                IconButton(
                  tooltip: context.tr('Open {0}', [owner.effectiveDisplayName]),
                  onPressed: () => openPlugin(owner.pluginKey.encode()),
                  icon: const Icon(Symbols.open_in_new_rounded, size: 16),
                ),
              ],
            ] else
              Tooltip(
                message: ctrl.serverStatus.isRunning
                    ? (srv.disabled
                          ? context.tr('Enable MCP server')
                          : context.tr('Disable MCP server'))
                    : context.tr('Connect to language_server'),
                child: Switch(
                  value: !srv.disabled,
                  onChanged: !ctrl.serverStatus.isRunning || toggling
                      ? null
                      : (v) => unawaited(ctrl.toggleMcpServer(srv.name, v)),
                ),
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
          if (srv.prompts.isNotEmpty || srv.isReady) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (srv.isReady)
                  ActionChip(
                    avatar: const Icon(Symbols.folder_open_rounded, size: 14),
                    label: Text(context.tr('Resources')),
                    onPressed: () => unawaited(
                      _showMcpResourcesDialog(context, ctrl, srv.name),
                    ),
                  ),
                if (srv.isReady && !managedByPlugin)
                  ActionChip(
                    avatar: const Icon(Symbols.link_off_rounded, size: 14),
                    label: Text(context.tr('Disconnect OAuth')),
                    onPressed: () async {
                      final ok = await ctrl.disconnectMcpOAuth(srv.name);
                      if (ok && context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              context.tr('MCP OAuth disconnected.'),
                            ),
                          ),
                        );
                      }
                    },
                  ),
                for (final prompt in srv.prompts)
                  ActionChip(
                    avatar: const Icon(Symbols.chat_bubble_outline_rounded, size: 14),
                    label: Text(prompt.name),
                    onPressed: () => unawaited(
                      _showMcpPromptDialog(context, ctrl, srv.name, prompt),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ],
    ),
  );
}

Widget buildMcpList(
  BuildContext context,
  AgyController ctrl, {
  required Set<String> expandedServers,
  required StateSetter update,
  required ValueChanged<String> openPlugin,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  if (ctrl.mcpLoading && ctrl.mcpServers.isEmpty) {
    return Center(
      child: MediaQuery.disableAnimationsOf(context)
          ? Icon(
              Symbols.hourglass_top_rounded,
              size: 24,
              color: scheme.primary,
              semanticLabel: context.tr('Loading MCP servers'),
            )
          : const CircularProgressIndicator(),
    );
  }
  if (ctrl.mcpServers.isEmpty) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Text(
          context.tr('No MCP servers reported by language_server.'),
          textAlign: TextAlign.center,
          style: textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }

  final userServers = ctrl.userMcpServers;
  final pluginServers = ctrl.pluginMcpServers;
  final showSplitSections =
      userServers.isNotEmpty && pluginServers.isNotEmpty;
  final restartAllButton = OutlinedButton.icon(
    onPressed: !ctrl.serverStatus.isRunning || ctrl.isReloadingAllMcpServers
        ? null
        : () => unawaited(ctrl.reloadMcpServers()),
    icon: const Icon(Symbols.restart_alt_rounded, size: 16),
    label: Text(context.tr('Restart all MCP')),
  );

  return ListView(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
    children: [
      if (showSplitSections) ...[
        ExtensionsSectionHeader(
          context.tr('User MCP Servers'),
          icon: Symbols.hub_rounded,
          trailing: restartAllButton,
        ),
        ExpressiveGroup(
          outerCorner: 8,
          children: [
            for (final srv in userServers)
              _buildMcpRow(
                context,
                ctrl,
                srv,
                expandedServers: expandedServers,
                update: update,
                openPlugin: openPlugin,
              ),
          ],
        ),
        ExtensionsSectionHeader(
          context.tr('Plugin MCP Servers'),
          icon: Symbols.extension_rounded,
        ),
        ExpressiveGroup(
          outerCorner: 8,
          children: [
            for (final srv in pluginServers)
              _buildMcpRow(
                context,
                ctrl,
                srv,
                expandedServers: expandedServers,
                update: update,
                openPlugin: openPlugin,
              ),
          ],
        ),
      ] else ...[
        ExtensionsSectionHeader(
          context.tr('MCP Servers'),
          icon: Symbols.hub_rounded,
          trailing: restartAllButton,
        ),
        ExpressiveGroup(
          outerCorner: 8,
          children: [
            for (final srv in ctrl.mcpServers)
              _buildMcpRow(
                context,
                ctrl,
                srv,
                expandedServers: expandedServers,
                update: update,
                openPlugin: openPlugin,
              ),
          ],
        ),
      ],
    ],
  );
}

Future<void> _showMcpResourcesDialog(
  BuildContext context,
  AgyController ctrl,
  String serverName,
) async {
  final future = ctrl.listMcpResources(serverName: serverName);
  await showManagedDialog<void>(
    context: context,
    builder: (dCtx) => AlertDialog(
      title: Text(dCtx.tr('MCP resources: {0}', [serverName])),
      content: SizedBox(
        width: 480,
        child: FutureBuilder<List<McpResourceItem>>(
          future: future,
          builder: (dCtx, snap) {
            if (snap.connectionState == ConnectionState.waiting) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final items = snap.data ?? const [];
            if (items.isEmpty) {
              return Text(
                dCtx.tr('No resources reported by this MCP server.'),
                style: Theme.of(dCtx).textTheme.bodySmall?.copyWith(
                  color: Theme.of(dCtx).colorScheme.onSurfaceVariant,
                ),
              );
            }
            return ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 300),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: items.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  final r = items[i];
                  return ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      r.displayLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      r.description.isNotEmpty ? r.description : r.uri,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(dCtx).textTheme.labelSmall?.copyWith(
                        fontFamily: r.description.isEmpty
                            ? kCodeFontFamily
                            : null,
                      ),
                    ),
                  );
                },
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => popRouteOnce(dCtx),
          child: Text(dCtx.tr('Close')),
        ),
      ],
    ),
  );
}

Future<void> _showMcpPromptDialog(
  BuildContext context,
  AgyController ctrl,
  String serverName,
  McpPromptItem prompt,
) async {
  final future = ctrl.getMcpPrompt(serverName: serverName, name: prompt.name);
  await showManagedDialog<void>(
    context: context,
    builder: (dCtx) => AlertDialog(
      title: Text(dCtx.tr('MCP prompt: {0}', [prompt.name])),
      content: SizedBox(
        width: 480,
        child: FutureBuilder<McpPromptResult?>(
          future: future,
          builder: (dCtx, snap) {
            if (snap.connectionState == ConnectionState.waiting) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final text = snap.data?.previewText ?? '';
            return ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 300),
              child: SingleChildScrollView(
                child: SelectableText(
                  text.isNotEmpty ? text : dCtx.tr('Empty prompt response.'),
                  style: Theme.of(dCtx).textTheme.bodySmall,
                ),
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => popRouteOnce(dCtx),
          child: Text(dCtx.tr('Close')),
        ),
      ],
    ),
  );
}

Future<void> _showMcpOAuthCodeDialog(
  BuildContext context,
  AgyController ctrl,
  String serverName,
) async {
  final codeCtrl = TextEditingController();
  try {
    final code = await showManagedDialog<String>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: Text(dCtx.tr('Complete MCP OAuth: {0}', [serverName])),
        content: TextField(
          controller: codeCtrl,
          autofocus: true,
          decoration: InputDecoration(
            hintText: dCtx.tr('Paste authorization code…'),
          ),
          onSubmitted: (v) => popRouteOnce(dCtx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(dCtx),
            child: Text(dCtx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => popRouteOnce(dCtx, codeCtrl.text.trim()),
            child: Text(dCtx.tr('Submit')),
          ),
        ],
      ),
    );
    if (code != null && code.isNotEmpty) {
      await ctrl.completeMcpOAuth(serverName, code);
    }
  } finally {
    codeCtrl.dispose();
  }
}
