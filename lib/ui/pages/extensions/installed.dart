import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/agy_search_field.dart';
import '../../widgets/plugin_chat_widgets.dart';

import 'controls.dart';

Widget buildPluginsList(
  BuildContext context,
  AgyController ctrl, {
  required VoidCallback browseMarketplace,
  required TextEditingController search,
  required String filter,
  required ValueChanged<String> onFilter,
  required ValueChanged<String> selectPlugin,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  if (ctrl.pluginsLoading && ctrl.plugins.isEmpty) {
    return Center(
      child: MediaQuery.disableAnimationsOf(context)
          ? Icon(
              Symbols.hourglass_top_rounded,
              size: 24,
              color: scheme.primary,
              semanticLabel: context.tr('Loading plugins'),
            )
          : const CircularProgressIndicator(),
    );
  }
  if (ctrl.plugins.isEmpty) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              context.tr('No plugins installed.'),
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              onPressed: browseMarketplace,
              icon: const Icon(Symbols.storefront_rounded, size: 16),
              label: Text(context.tr('Browse Marketplace')),
            ),
          ],
        ),
      ),
    );
  }

  final isRunning = ctrl.serverStatus.isRunning;

  return ValueListenableBuilder<TextEditingValue>(
    valueListenable: search,
    builder: (context, queryVal, _) {
      final q = queryVal.text.trim().toLowerCase();
      final filtered = ctrl.plugins.where((pl) {
        if (filter == 'enabled' && !pl.enabled) return false;
        if (filter == 'disabled' && pl.enabled) return false;
        if (filter == 'builtin' && !pl.isBuiltin) return false;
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
              icon: Symbols.system_update_alt_rounded,
              text:
                  context.tr(ctrl.pluginUpdates.length == 1 ? '{0} plugin update available' : '{0} plugin updates available', [ctrl.pluginUpdates.length]),
              action: Wrap(
                spacing: 6,
                children: [
                  FilledButton.tonal(
                    onPressed: !isRunning || ctrl.isUpdatingAllPlugins
                        ? null
                        : () => unawaited(
                            ctrl.updateAllPlugins(serverRunning: isRunning),
                          ),
                    child: Text(
                      ctrl.isUpdatingAllPlugins ? context.tr('Updating…') : context.tr('Update All'),
                    ),
                  ),
                  TextButton(
                    onPressed: () => unawaited(
                      ctrl.dismissPluginUpdates(
                        ctrl.pluginUpdates.map((u) => u.pluginId).toList(),
                      ),
                    ),
                    child: Text(context.tr('Dismiss')),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
          AgySearchField(
            controller: search,
            hintText: context.tr('Search installed plugins…'),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (key, label) in [
                ('all', context.tr('All')),
                ('enabled', context.tr('Enabled')),
                ('disabled', context.tr('Disabled')),
                ('builtin', context.tr('Built-in')),
              ])
                ChoiceChip(
                  label: Text(label),
                  selected: filter == key,
                  onSelected: (_) => onFilter(key),
                ),
            ],
          ),
          const SizedBox(height: 6),
          ExtensionsSectionHeader(
            context.tr('Installed Plugins'),
            icon: Symbols.extension_rounded,
          ),
          if (filtered.isEmpty)
            ExpressiveCard(
              corner: 8,
              color: scheme.surfaceContainerLow,
              padding: const EdgeInsets.all(14),
              child: Text(
                context.tr('No plugins match the current filter.'),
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
                    onOpen: () => selectPlugin(pl.pluginKey.encode()),
                    onToggle:
                        !isRunning ||
                            pl.forceDisabled ||
                            ctrl.isPluginToggling(pl)
                        ? null
                        : (v) => unawaited(ctrl.togglePluginEnabled(pl, v)),
                    switchTooltip: !isRunning
                        ? context.tr('Connect to language_server')
                        : (pl.forceDisabled
                              ? (pl.disabledReason.isNotEmpty
                                    ? pl.disabledReason
                                    : context.tr('Disabled by policy'))
                              : (pl.enabled
                                    ? context.tr('Disable plugin')
                                    : context.tr('Enable plugin'))),
                  ),
              ],
            ),
        ],
      );
    },
  );
}

class _InstalledPluginTile extends StatelessWidget {
  const _InstalledPluginTile({
    required this.plugin,
    required this.update,
    required this.onOpen,
    required this.onToggle,
    required this.switchTooltip,
  });

  final PluginItem plugin;
  final MarketplacePluginUpdateInfo? update;
  final VoidCallback onOpen;
  final ValueChanged<bool>? onToggle;
  final String switchTooltip;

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
                        SmallChip(
                          plugin.effectiveVersion,
                          scheme.surfaceContainerHigh,
                          scheme.onSurfaceVariant,
                        ),
                      if (plugin.isBuiltin)
                        SmallChip(
                          context.tr('Built-in'),
                          scheme.secondaryContainer,
                          scheme.onSecondaryContainer,
                        ),
                      if (plugin.needsAuth)
                        SmallChip(
                          context.tr('Sign in'),
                          scheme.errorContainer,
                          scheme.onErrorContainer,
                        ),
                      if (update != null)
                        SmallChip(
                          update!.latestVersion.isNotEmpty
                              ? context.tr('Update v{0}', [update!.latestVersion])
                              : context.tr('Update'),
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
            Tooltip(
              message: switchTooltip,
              child: Switch(
                value: plugin.enabled && !plugin.forceDisabled,
                onChanged: onToggle,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
