import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/agy_search_field.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../../widgets/plugin_chat_widgets.dart';

import 'controls.dart';

Widget buildMarketplaceTab(
  BuildContext context,
  AgyController ctrl, {
  required ValueChanged<String> openPlugin,
  required TextEditingController search,
  required String sortOrder,
  required String selectedShelfId,
  required ValueChanged<String> onSort,
  required ValueChanged<String> onShelf,
  required VoidCallback reload,
}) {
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
                  constraints: const BoxConstraints(
                    minWidth: 220,
                    maxWidth: 520,
                  ),
                  child: AgySearchField(
                    controller: search,
                    hintText: context.tr('Search Antigravity Marketplace plugins…'),
                  ),
                ),
                PopupMenuButton<String>(
                  initialValue: sortOrder,
                  tooltip: context.tr('Sort marketplace'),
                  onSelected: (sort) {
                    onSort(sort);
                    reload();
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'MARKETPLACE_SORT_MOST_INSTALLED',
                      child: Text(context.tr('Most installed')),
                    ),
                    PopupMenuItem(
                      value: 'MARKETPLACE_SORT_NEWEST',
                      child: Text(context.tr('Newest')),
                    ),
                    PopupMenuItem(
                      value: 'MARKETPLACE_SORT_NAME',
                      child: Text(context.tr('Name')),
                    ),
                  ],
                  child: Material(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: ExpressiveShape.radius(8),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 34),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Symbols.sort_rounded, size: 16),
                            const SizedBox(width: 5),
                            Text(switch (sortOrder) {
                              'MARKETPLACE_SORT_NEWEST' => context.tr('Newest'),
                              'MARKETPLACE_SORT_NAME' => context.tr('Name'),
                              _ => context.tr('Most installed'),
                            }, style: textTheme.labelMedium),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: loading ? null : () => reload(),
                  icon: const Icon(Symbols.refresh_rounded, size: 16),
                  label: Text(context.tr('Reload')),
                ),
                OutlinedButton.icon(
                  onPressed: () =>
                      unawaited(_showCustomMarketplacesDialog(context, ctrl)),
                  icon: const Icon(Symbols.storefront_rounded, size: 16),
                  label: Text(context.tr('Sources')),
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
                      label: Text(context.tr('All')),
                      selected: selectedShelfId.isEmpty,
                      onSelected: (_) {
                        onShelf('');
                        reload();
                      },
                    ),
                    for (final shelf in shelves)
                      ChoiceChip(
                        label: Text(shelf.displayName),
                        selected: selectedShelfId == shelf.id,
                        onSelected: (_) {
                          onShelf(shelf.id);
                          reload();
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
                        Symbols.hourglass_top_rounded,
                        size: 24,
                        color: scheme.primary,
                        semanticLabel: context.tr('Loading Marketplace'),
                      )
                    : const CircularProgressIndicator(),
              )
            : (error != null && items.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          context.tr('Failed to load Marketplace: {0}', [error]),
                          textAlign: TextAlign.center,
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.error,
                          ),
                        ),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                      children: [
                        if (error != null) ...[
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: ExpressiveNotice(
                              color: scheme.error,
                              icon: Symbols.error_rounded,
                              text: context.tr('Failed to load Marketplace: {0}', [error]),
                              action: TextButton(
                                onPressed: () => reload(),
                                child: Text(context.tr('Retry')),
                              ),
                            ),
                          ),
                        ],
                        if (featured.isNotEmpty &&
                            search.text.trim().isEmpty &&
                            selectedShelfId.isEmpty) ...[
                          ExtensionsSectionHeader(
                            context.tr('Featured'),
                            icon: Symbols.star_rounded,
                          ),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              spacing: 10,
                              children: [
                                for (final card in featured)
                                  SizedBox(
                                    width: 260,
                                    child: Material(
                                      color: scheme.secondaryContainer
                                          .withValues(alpha: 0.45),
                                      clipBehavior: Clip.antiAlias,
                                      shape: RoundedRectangleBorder(
                                        borderRadius: ExpressiveShape.radius(
                                          10,
                                        ),
                                      ),
                                      child: InkWell(
                                        onTap: _featuredCardTapAction(
                                          context,
                                          ctrl,
                                          card,
                                          items: items,
                                          shelves: shelves,
                                          onShelf: onShelf,
                                          reload: reload,
                                        ),
                                        child: Padding(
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
                                                        fontWeight:
                                                            FontWeight.w700,
                                                      ),
                                                ),
                                              Text(
                                                card.displayName,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: textTheme.titleSmall
                                                    ?.copyWith(
                                                      fontWeight:
                                                          FontWeight.w700,
                                                    ),
                                              ),
                                              if (card
                                                  .description
                                                  .isNotEmpty) ...[
                                                const SizedBox(height: 4),
                                                Text(
                                                  card.description,
                                                  maxLines: 2,
                                                  overflow:
                                                      TextOverflow.ellipsis,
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
                              openPlugin(dir);
                            },
                            onPreview: () =>
                                _showMarketplacePreview(context, ctrl, item),
                          ),
                          const SizedBox(height: 8),
                        ],
                      ],
                    )),
      ),
    ],
  );
}

VoidCallback? _featuredCardTapAction(
  BuildContext context,
  AgyController ctrl,
  MarketplaceFeaturedCard card, {
  required List<MarketplaceItem> items,
  required List<MarketplaceShelfGroup> shelves,
  required ValueChanged<String> onShelf,
  required VoidCallback reload,
}) {
  final cardId = card.id.trim().toLowerCase();
  final matchingShelf = shelves
      .where((s) => cardId.isNotEmpty && s.id.trim().toLowerCase() == cardId)
      .firstOrNull;
  if (matchingShelf != null) {
    return () {
      onShelf(matchingShelf.id);
      reload();
    };
  }
  final targetId = card.memberIds.isNotEmpty
      ? card.memberIds.first.trim()
      : card.id.trim();
  if (targetId.isEmpty) return null;
  final targetLower = targetId.toLowerCase();
  final item = items
      .where((it) => it.id.trim().toLowerCase() == targetLower)
      .firstOrNull;
  if (item != null) {
    return () => unawaited(_showMarketplacePreview(context, ctrl, item));
  }
  if (card.memberIds.length == 1) {
    return () => unawaited(
      _showMarketplacePreview(
        context,
        ctrl,
        MarketplaceItem(
          id: targetId,
          displayName: card.displayName.isNotEmpty
              ? card.displayName
              : targetId,
          description: card.description,
        ),
      ),
    );
  }
  return null;
}

Future<void> _showMarketplacePreview(
  BuildContext context,
  AgyController ctrl,
  MarketplaceItem item,
) async {
  final result = await ctrl.lookupMarketplaceCustomization(
    item.id,
    includePreview: true,
  );
  if (!context.mounted) return;
  final preview = result.previewPlugin;
  final hasHooks = item.hasHooks || (preview?.hasHooks ?? false);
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
              if (item.description.isNotEmpty) Text(item.description),
              if (item.forceDisabled) ...[
                const SizedBox(height: 10),
                Text(
                  item.disabledReason.isNotEmpty
                      ? item.disabledReason
                      : ctx.tr('Disabled by policy'),
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.error,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              if (hasHooks) ...[
                const SizedBox(height: 10),
                Text(
                  ctx.tr('Warning: This plugin includes hooks that can run arbitrary commands.'),
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.error,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              if (preview != null && preview.componentSummary.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  preview.componentSummary,
                  style: Theme.of(ctx).textTheme.labelMedium
                      ?.copyWith(color: Theme.of(ctx).colorScheme.primary),
                ),
              ],
              if (preview != null && preview.mcpServers.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  ctx.tr('MCP servers: {0}', [preview.mcpServers.map((s) => s.effectiveName).where((s) => s.isNotEmpty).join(', ')]),
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
              ],
              if (preview != null && preview.sidecars.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  ctx.tr('Sidecars: {0}', [preview.sidecars.map((s) => s.effectiveDisplayName).where((s) => s.isNotEmpty).join(', ')]),
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
              ],
              if (preview != null && preview.suggestedPrompts.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  ctx.tr('Suggested prompts'),
                  style: Theme.of(ctx).textTheme.labelMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                for (final sp in preview.suggestedPrompts)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Text(
                      '• $sp',
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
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
            child: Text(ctx.tr('Docs')),
          ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: Text(ctx.tr('Close')),
        ),
        if ((item.marketplace.isNotEmpty
                ? ctrl.installedPluginForMarketplace(
                    item.id,
                    marketplace: item.marketplace,
                  )
                : ctrl.installedPluginForCatalogId(item.id)) ==
            null)
          FilledButton(
            onPressed: item.forceDisabled
                ? null
                : () {
                    Navigator.of(ctx).pop();
                    unawaited(
                      confirmAndInstallMarketplaceItem(
                        context,
                        ctrl,
                        catalogId: item.id,
                        item: item,
                        previewPlugin: preview,
                        bundleId: item.bundleId.isNotEmpty
                            ? item.bundleId
                            : null,
                      ),
                    );
                  },
            child: Text(ctx.tr('Install')),
          ),
      ],
    ),
  );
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
    final installed = item.marketplace.isNotEmpty
        ? controller.installedPluginForMarketplace(
            item.id,
            marketplace: item.marketplace,
          )
        : controller.installedPluginForCatalogId(item.id);
    final update = installed != null
        ? controller.pluginUpdateFor(installed)
        : null;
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
                    SmallChip(
                      switch (item.kind) {
                        'bundle' => context.tr('Bundle'),
                        'skill' => context.tr('Skill'),
                        _ => context.tr('Plugin'),
                      },
                      scheme.secondaryContainer,
                      scheme.onSecondaryContainer,
                    ),
                    if (item.version.isNotEmpty)
                      SmallChip(
                        'v${item.version}',
                        scheme.surfaceContainerHigh,
                        scheme.onSurfaceVariant,
                      ),
                    if (item.hasHooks)
                      SmallChip(
                        context.tr('Hooks'),
                        scheme.errorContainer,
                        scheme.onErrorContainer,
                      ),
                    if (item.forceDisabled)
                      SmallChip(
                        context.tr('Disabled by policy'),
                        scheme.errorContainer,
                        scheme.onErrorContainer,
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
                          context.tr('by {0}', [item.author.name]),
                          style: textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      if (item.shelf.isNotEmpty)
                        SmallChip(
                          item.shelf,
                          scheme.surfaceContainerHigh,
                          scheme.onSurfaceVariant,
                        ),
                      if (installs.isNotEmpty)
                        Text(
                          context.tr('{0} installs', [installs]),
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
                if (item.forceDisabled ||
                    (update?.customization?.forceDisabled ?? false)) ...[
                  const SizedBox(height: 6),
                  Text(
                    () {
                      if (update?.customization?.forceDisabled == true &&
                          update!.customization!.disabledReason.isNotEmpty) {
                        return update.customization!.disabledReason;
                      }
                      if (item.forceDisabled &&
                          item.disabledReason.isNotEmpty) {
                        return item.disabledReason;
                      }
                      return context.tr('Disabled by policy');
                    }(),
                    style: textTheme.bodySmall?.copyWith(color: scheme.error),
                  ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (installed == null)
                      Tooltip(
                        message: item.forceDisabled
                            ? (item.disabledReason.isNotEmpty
                                  ? item.disabledReason
                                  : context.tr('Disabled by policy'))
                            : '',
                        child: FilledButton.icon(
                          onPressed: installing || item.forceDisabled
                              ? null
                              : () => unawaited(
                                  confirmAndInstallMarketplaceItem(
                                    context,
                                    controller,
                                    catalogId: item.id,
                                    item: item,
                                    bundleId: item.bundleId.isNotEmpty
                                        ? item.bundleId
                                        : null,
                                  ),
                                ),
                          icon: installing
                              ? SizedBox.square(
                                  dimension: 14,
                                  child: MediaQuery.disableAnimationsOf(context)
                                      ? Icon(
                                          Symbols.hourglass_top_rounded,
                                          size: 14,
                                          color: scheme.onPrimary,
                                          semanticLabel: context.tr('Adding plugin'),
                                        )
                                      : CircularProgressIndicator(
                                          strokeWidth: 2,
                                          padding: EdgeInsets.zero,
                                          color: scheme.onPrimary,
                                        ),
                                )
                              : const Icon(Symbols.add_rounded, size: 15),
                          label: Text(installing ? context.tr('Adding…') : context.tr('Add')),
                        ),
                      )
                    else ...[
                      OutlinedButton.icon(
                        onPressed: () =>
                            onManagePlugin(installed.pluginKey.encode()),
                        icon: const Icon(Symbols.tune_rounded, size: 15),
                        label: Text(context.tr('Installed · Manage')),
                      ),
                      if (update != null)
                        Builder(
                          builder: (context) {
                            final custom = update.customization;
                            final customId = custom?.id.trim() ?? '';
                            final updateId = customId.isNotEmpty
                                ? customId
                                : item.id.trim();
                            final updateBlocked =
                                (custom?.forceDisabled ?? false) ||
                                item.forceDisabled;
                            final updateReason =
                                custom?.forceDisabled == true &&
                                    custom!.disabledReason.isNotEmpty
                                ? custom.disabledReason
                                : (item.disabledReason.isNotEmpty
                                      ? item.disabledReason
                                      : context.tr('Disabled by policy'));
                            final updateBundleId =
                                custom?.bundleId.trim().isNotEmpty == true
                                ? custom!.bundleId.trim()
                                : (item.bundleId.trim().isNotEmpty
                                      ? item.bundleId.trim()
                                      : null);
                            return Tooltip(
                              message: updateBlocked ? updateReason : '',
                              child: FilledButton.tonal(
                                onPressed:
                                    installing ||
                                        updateBlocked ||
                                        updateId.isEmpty
                                    ? null
                                    : () => unawaited(
                                        confirmAndInstallMarketplaceItem(
                                          context,
                                          controller,
                                          catalogId: updateId,
                                          item: custom ?? item,
                                          bundleId: updateBundleId,
                                          isUpgrade: true,
                                        ),
                                      ),
                                child: Text(context.tr('Update')),
                              ),
                            );
                          },
                        ),
                    ],
                    TextButton(
                      onPressed: onPreview,
                      child: Text(context.tr('Preview')),
                    ),
                    if (item.effectiveDocsUrl.isNotEmpty)
                      TextButton(
                        onPressed: () => unawaited(
                          launchSafeMarketplaceDocsUrl(item.effectiveDocsUrl),
                        ),
                        child: Text(context.tr('Docs')),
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

Future<void> _showCustomMarketplacesDialog(
  BuildContext context,
  AgyController ctrl,
) async {
  unawaited(ctrl.refreshCustomMarketplaces());
  final sourceCtrl = TextEditingController();
  final refCtrl = TextEditingController();
  var busy = false;
  try {
    await showManagedDialog<void>(
      context: context,
      builder: (dCtx) => StatefulBuilder(
        builder: (dCtx, setDialogState) => ListenableBuilder(
          listenable: ctrl.extensionsChanges,
          builder: (dCtx, _) {
            final sources = ctrl.customMarketplaces;
            final scheme = Theme.of(dCtx).colorScheme;
            final textTheme = Theme.of(dCtx).textTheme;
            return AlertDialog(
              title: Text(dCtx.tr('Custom marketplaces')),
              content: SizedBox(
                width: 480,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: TextField(
                            controller: sourceCtrl,
                            decoration: InputDecoration(
                              hintText: dCtx.tr('Git URL or path'),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 2,
                          child: TextField(
                            controller: refCtrl,
                            decoration: InputDecoration(
                              hintText: dCtx.tr('Git ref (optional)'),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonal(
                          onPressed: busy
                              ? null
                              : () async {
                                  final src = sourceCtrl.text.trim();
                                  if (src.isEmpty) return;
                                  setDialogState(() => busy = true);
                                  final ok = await ctrl.addCustomMarketplace(
                                    source: src,
                                    gitRef: refCtrl.text.trim(),
                                  );
                                  if (ok) {
                                    sourceCtrl.clear();
                                    refCtrl.clear();
                                  }
                                  if (dCtx.mounted) {
                                    setDialogState(() => busy = false);
                                  }
                                },
                          child: Text(dCtx.tr('Add')),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (ctrl.customMarketplacesLoading && sources.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Center(child: CircularProgressIndicator()),
                      )
                    else if (sources.isEmpty)
                      Text(
                        dCtx.tr('No custom marketplaces configured.'),
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      )
                    else
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 260),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: sources.length,
                          separatorBuilder: (_, _) => const Divider(height: 1),
                          itemBuilder: (_, i) {
                            final m = sources[i];
                            return ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                m.name.isNotEmpty ? m.name : m.source,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                m.source,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    tooltip: dCtx.tr('Sync'),
                                    iconSize: 16,
                                    onPressed: () => unawaited(
                                      ctrl.syncCustomMarketplace(m.name),
                                    ),
                                    icon: const Icon(Symbols.sync_rounded),
                                  ),
                                  IconButton(
                                    tooltip: dCtx.tr('Remove'),
                                    iconSize: 16,
                                    onPressed: () => unawaited(
                                      ctrl.removeCustomMarketplace(m.name),
                                    ),
                                    icon: const Icon(Symbols.delete_rounded),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => popRouteOnce(dCtx),
                  child: Text(dCtx.tr('Close')),
                ),
              ],
            );
          },
        ),
      ),
    );
  } finally {
    sourceCtrl.dispose();
    refCtrl.dispose();
  }
}
