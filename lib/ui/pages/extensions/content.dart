import 'dart:async';
import 'dart:convert';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../theme.dart' show kCodeFontFamily;

import 'badges.dart';

Widget buildSkillsSection(
  BuildContext context,
  PluginItem plugin, {
  required ValueChanged<String>? onOpenFile,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  return ExpressiveGroup(
    outerCorner: 8,
    children: [
      for (final skill in plugin.skills)
        ExpressiveGroupTile(
          color: scheme.surfaceContainerLow,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: InkWell(
            onTap: skill.path.isNotEmpty && onOpenFile != null
                ? () => onOpenFile(pathToFileUri(skill.path))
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
                if (skill.path.isNotEmpty && onOpenFile != null)
                  Icon(
                    Symbols.open_in_new_rounded,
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

Widget buildRulesSection(
  BuildContext context,
  PluginItem plugin, {
  required ValueChanged<String>? onOpenFile,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  return ExpressiveGroup(
    outerCorner: 8,
    children: [
      for (final rule in plugin.rules)
        ExpressiveGroupTile(
          color: scheme.surfaceContainerLow,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: InkWell(
            onTap: rule.path.isNotEmpty && onOpenFile != null
                ? () => onOpenFile(pathToFileUri(rule.path))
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
                if (rule.path.isNotEmpty && onOpenFile != null)
                  Icon(
                    Symbols.open_in_new_rounded,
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

Widget buildMcpServersSection(
  BuildContext context,
  AgyController ctrl,
  PluginItem plugin,
) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  return ExpressiveGroup(
    outerCorner: 8,
    children: [
      for (final srv in plugin.mcpServers)
        Builder(
          builder: (context) {
            final live = ctrl.findLiveMcpServerForPlugin(plugin, srv);
            final serverName = (live?.name ?? '').trim().isNotEmpty
                ? live!.name.trim()
                : (srv.serverName.trim().isNotEmpty
                      ? srv.serverName.trim()
                      : (srv.originalServerName.trim().isNotEmpty
                            ? (plugin.name.isNotEmpty
                                  ? '${plugin.name}_${srv.originalServerName.trim()}'
                                  : '${plugin.effectiveDirName}_${srv.originalServerName.trim()}')
                            : ''));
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
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            live?.name ?? srv.effectiveName,
                            style: textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if ((live?.version.isNotEmpty == true) ||
                              plugin.version.isNotEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHigh,
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Text(
                                McpServerItem.formatVersionBadge(
                                  live?.version.isNotEmpty == true
                                      ? live!.version
                                      : plugin.version,
                                ),
                                style: textTheme.labelSmall?.copyWith(
                                  fontFamily: kCodeFontFamily,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
                      Text(
                        live != null
                            ? context.tr('{0} tools · {1}', [live.tools.length, live.statusLabel])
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
                          onPressed:
                              !ctrl.serverStatus.isRunning ||
                                  ctrl.isMcpServerSigningIn(live.name)
                              ? null
                              : () => unawaited(ctrl.startMcpOAuthSignIn(live)),
                          child: Text(context.tr('Sign in')),
                        ),
                      IconButton(
                        tooltip: serverName.isNotEmpty
                            ? context.tr('Restart {0}', [serverName])
                            : context.tr('Restart MCP server'),
                        onPressed:
                            !ctrl.serverStatus.isRunning ||
                                serverName.isEmpty ||
                                ctrl.isMcpServerReloading(serverName)
                            ? null
                            : () => unawaited(
                                ctrl.reloadMcpServers(serverName: serverName),
                              ),
                        icon: const Icon(Symbols.refresh_rounded, size: 17),
                      ),
                      if (live != null)
                        Tooltip(
                          message:
                              context.tr('Managed by this plugin. Use the plugin switch above to enable or disable.'),
                          child: Semantics(
                            label:
                                context.tr('{0}. Managed by this plugin.', [live.disabled ? context.tr('Disabled') : context.tr('Enabled')]),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: live.disabled
                                    ? scheme.surfaceContainerHigh
                                    : scheme.secondaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                live.disabled ? context.tr('Disabled') : context.tr('Enabled'),
                                style: textTheme.labelSmall?.copyWith(
                                  color: live.disabled
                                      ? scheme.onSurfaceVariant
                                      : scheme.onSecondaryContainer,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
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

Widget buildAgentsSection(BuildContext context, PluginItem plugin) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  return ExpressiveGroup(
    outerCorner: 8,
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
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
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

Widget buildHooksSection(
  BuildContext context,
  PluginItem plugin, {
  required bool expanded,
  required VoidCallback toggle,
}) {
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
          onTap: plugin.hooksJson.isNotEmpty ? toggle : null,
          child: Row(
            children: [
              Expanded(child: Text(context.tr('hooks.json configured'))),
              if (plugin.hooksJson.isNotEmpty)
                Icon(
                  expanded
                      ? Symbols.expand_less_rounded
                      : Symbols.expand_more_rounded,
                  size: 18,
                ),
            ],
          ),
        ),
        if (expanded && formatted.isNotEmpty) ...[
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

Widget buildThemesSection(
  BuildContext context,
  AgyController ctrl,
  PluginItem plugin,
) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  final activeId = ctrl.activePluginTheme?.id;

  return ExpressiveGroup(
    outerCorner: 8,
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
                  Flexible(
                    child: Text(
                      t.label.isNotEmpty ? t.label : t.id,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (t.mode.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Flexible(
                      child: BadgeChip(
                        t.mode,
                        background: scheme.surfaceContainerHigh,
                        foreground: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
              if (activeId == t.id)
                OutlinedButton.icon(
                  onPressed: () => unawaited(ctrl.setActivePluginTheme(null)),
                  icon: const Icon(Symbols.check_rounded, size: 15),
                  label: Text(context.tr('Active · Reset')),
                )
              else
                FilledButton.tonal(
                  onPressed: plugin.enabled && !plugin.forceDisabled
                      ? () => unawaited(ctrl.setActivePluginTheme(t.id))
                      : null,
                  child: Text(context.tr('Apply Theme')),
                ),
            ],
          ),
        ),
    ],
  );
}
