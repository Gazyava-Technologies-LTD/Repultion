import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/plugin_chat_widgets.dart';

import 'badges.dart';

Widget buildHeroCard(
  BuildContext context,
  AgyController ctrl,
  PluginItem plugin,
  MarketplacePluginUpdateInfo? update, {
  required bool busyAction,
  required ValueChanged<PluginItem> confirmUninstall,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  final scopeLabel = plugin.isBuiltin
      ? context.tr('Built-in')
      : (plugin.isGlobal ? context.tr('Global') : context.tr('Workspace'));
  final updateCatalogId = () {
    if (update == null) return '';
    final customId = update.customization?.id.trim() ?? '';
    if (customId.isNotEmpty) return customId;
    final pluginCat = plugin.catalogId.trim();
    if (pluginCat.isNotEmpty) return pluginCat;
    return update.pluginId.trim();
  }();
  final isUpdating =
      updateCatalogId.isNotEmpty &&
      ctrl.installingCatalogIds.contains(updateCatalogId.toLowerCase());
  final isToggling = ctrl.isPluginToggling(plugin);

  return ExpressiveCard(
    corner: 10,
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
                        BadgeChip(
                          'v${plugin.effectiveVersion}',
                          background: scheme.surfaceContainerHigh,
                          foreground: scheme.onSurfaceVariant,
                        ),
                      BadgeChip(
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
                              context.tr('by {0}', [plugin.author.name]),
                              style: textTheme.labelMedium?.copyWith(
                                color: scheme.primary,
                                decoration: TextDecoration.underline,
                              ),
                            ),
                          )
                        : Text(
                            context.tr('by {0}', [plugin.author.name]),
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
              message: !ctrl.serverStatus.isRunning
                  ? context.tr('Connect to language_server')
                  : (plugin.forceDisabled
                        ? (plugin.disabledReason.isNotEmpty
                              ? plugin.disabledReason
                              : context.tr('Disabled by policy'))
                        : (plugin.enabled ? context.tr('Disable plugin') : context.tr('Enable plugin'))),
              child: Switch(
                value: plugin.enabled && !plugin.forceDisabled,
                onChanged:
                    !ctrl.serverStatus.isRunning ||
                        plugin.forceDisabled ||
                        busyAction ||
                        isToggling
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
        if (update?.customization?.forceDisabled == true &&
            !(plugin.forceDisabled &&
                plugin.disabledReason ==
                    update!.customization!.disabledReason)) ...[
          const SizedBox(height: 10),
          Text(
            update!.customization!.disabledReason.isNotEmpty
                ? update.customization!.disabledReason
                : context.tr('Update disabled by policy'),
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
              Builder(
                builder: (context) {
                  final updateBlocked =
                      update.customization?.forceDisabled == true;
                  final updateReason =
                      updateBlocked &&
                          update.customization!.disabledReason.isNotEmpty
                      ? update.customization!.disabledReason
                      : context.tr('Update disabled by policy');
                  return Tooltip(
                    message: updateBlocked ? updateReason : '',
                    child: FilledButton.tonalIcon(
                      onPressed:
                          isUpdating ||
                              updateCatalogId.isEmpty ||
                              updateBlocked
                          ? null
                          : () => unawaited(
                              confirmAndInstallMarketplaceItem(
                                context,
                                ctrl,
                                catalogId: updateCatalogId,
                                item: update.customization,
                                isUpgrade: true,
                              ),
                            ),
                      icon: const Icon(
                        Icons.system_update_alt_rounded,
                        size: 16,
                      ),
                      label: Text(
                        isUpdating
                            ? context.tr('Updating…')
                            : (update.latestVersion.isNotEmpty
                                  ? context.tr('Update to v{0}', [update.latestVersion])
                                  : context.tr('Update')),
                      ),
                    ),
                  );
                },
              ),
            if (plugin.homepage.isNotEmpty)
              OutlinedButton.icon(
                onPressed: () =>
                    unawaited(ctrl.openExternalPluginUrl(plugin.homepage)),
                icon: const Icon(Icons.language_rounded, size: 16),
                label: Text(context.tr('Homepage')),
              ),
            if (plugin.repository.isNotEmpty)
              OutlinedButton.icon(
                onPressed: () =>
                    unawaited(ctrl.openExternalPluginUrl(plugin.repository)),
                icon: const Icon(Icons.code_rounded, size: 16),
                label: Text(context.tr('Repository')),
              ),
            if (plugin.isBuiltin)
              Tooltip(
                message: context.tr('Built-in plugins cannot be uninstalled; disable them instead.'),
                child: OutlinedButton.icon(
                  onPressed: null,
                  icon: const Icon(Icons.delete_outline_rounded, size: 16),
                  label: Text(context.tr('Built-in')),
                ),
              )
            else
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(foregroundColor: scheme.error),
                onPressed: busyAction ? null : () => confirmUninstall(plugin),
                icon: const Icon(Icons.delete_outline_rounded, size: 16),
                label: Text(context.tr('Uninstall')),
              ),
          ],
        ),
        if (plugin.isBuiltin) ...[
          const SizedBox(height: 6),
          Text(
            context.tr('Built-in plugins ship with Antigravity and cannot be uninstalled. Toggle the switch to disable.'),
            style: textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    ),
  );
}

Widget buildSuggestedPrompts(
  BuildContext context,
  PluginItem plugin, {
  required ValueChanged<String>? onRunPrompt,
}) {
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
              onTap: onRunPrompt == null ? null : () => onRunPrompt(prompt),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.play_arrow_rounded,
                      size: 18,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(child: Text(prompt, style: textTheme.bodyMedium)),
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
