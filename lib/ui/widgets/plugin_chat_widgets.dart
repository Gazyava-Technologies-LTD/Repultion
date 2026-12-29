import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../theme.dart' show kCodeFontFamily;
import 'dialog_lifecycle.dart';

typedef FocusedMcpApp = ({
  McpAppViewInfo view,
  String serverName,
  String toolName,
  String toolArgsJson,
  String? cascadeId,
  String sessionKey,
});

typedef OpenMcpAppCallback = void Function(
  McpAppViewInfo view,
  String serverName,
  String toolName, {
  String toolArgsJson,
  String? cascadeId,
});

const int _kLogoCacheMaxEntries = 64;
const int _kLogoMissingCacheMaxEntries = 128;
final LinkedHashMap<String, Uint8List> _logoBytesCache = LinkedHashMap();
final LinkedHashSet<String> _logoMissingCache = LinkedHashSet();
final _logoLoadFutures = <String, Future<Uint8List?>>{};
int _logoCacheGeneration = 0;

void clearPluginLogoCache() {
  _logoCacheGeneration++;
  _logoBytesCache.clear();
  _logoMissingCache.clear();
  _logoLoadFutures.clear();
}

void _recordMissingLogo(String cacheKey, int generation) {
  if (generation != _logoCacheGeneration) return;
  _logoMissingCache.remove(cacheKey);
  while (_logoMissingCache.length >= _kLogoMissingCacheMaxEntries) {
    _logoMissingCache.remove(_logoMissingCache.first);
  }
  _logoMissingCache.add(cacheKey);
}

String _logoCacheKey(String filePath, String? trustedRootPath) =>
    '$filePath|${trustedRootPath?.trim() ?? ''}';

@visibleForTesting
Future<Uint8List?> debugLoadLocalLogoBytes(
  String filePath, {
  String? trustedRootPath,
}) => _loadLocalLogoBytes(filePath, trustedRootPath: trustedRootPath);

Future<Uint8List?> _loadLocalLogoBytes(
  String filePath, {
  String? trustedRootPath,
}) {
  final cacheKey = _logoCacheKey(filePath, trustedRootPath);
  final cached = _logoBytesCache.remove(cacheKey);
  if (cached != null) {
    _logoBytesCache[cacheKey] = cached;
    return Future.value(cached);
  }
  if (_logoMissingCache.remove(cacheKey)) {
    _logoMissingCache.add(cacheKey);
    return Future.value(null);
  }
  final inFlight = _logoLoadFutures[cacheKey];
  if (inFlight != null) return inFlight;

  final generation = _logoCacheGeneration;
  final future = () async {
    try {
      final type = await FileSystemEntity.type(filePath, followLinks: false);
      if (type != FileSystemEntityType.file) {
        _recordMissingLogo(cacheKey, generation);
        return null;
      }
      final file = File(filePath);
      final realFile = await file.resolveSymbolicLinks();
      final rootTrimmed = trustedRootPath?.trim() ?? '';
      if (rootTrimmed.isNotEmpty) {
        final rootDir = Directory(rootTrimmed);
        if (await FileSystemEntity.type(rootTrimmed, followLinks: false) ==
            FileSystemEntityType.notFound) {
          _recordMissingLogo(cacheKey, generation);
          return null;
        }
        final realRoot = await rootDir.resolveSymbolicLinks();
        if (!p.context.isWithin(realRoot, realFile)) {
          _recordMissingLogo(cacheKey, generation);
          return null;
        }
      }
      final resolvedFile = File(realFile);
      final stat = await resolvedFile.stat();
      if (stat.size <= 0 || stat.size > 2 * 1024 * 1024) {
        _recordMissingLogo(cacheKey, generation);
        return null;
      }
      final bytes = await resolvedFile.readAsBytes();
      if (bytes.isEmpty) {
        _recordMissingLogo(cacheKey, generation);
        return null;
      }
      if (generation == _logoCacheGeneration) {
        while (_logoBytesCache.length >= _kLogoCacheMaxEntries) {
          _logoBytesCache.remove(_logoBytesCache.keys.first);
        }
        _logoBytesCache[cacheKey] = bytes;
      }
      return bytes;
    } catch (e, st) {
      reportCaughtError('PLUGIN_LOGO', e, st, 'DEBUG');
      return null;
    } finally {
      if (generation == _logoCacheGeneration) {
        _logoLoadFutures.remove(cacheKey);
      }
    }
  }();

  _logoLoadFutures[cacheKey] = future;
  return future;
}

bool _isRasterExtension(String pathOrUrl) {
  final clean = pathOrUrl.split('?').first.split('#').first.toLowerCase();
  return clean.endsWith('.png') ||
      clean.endsWith('.jpg') ||
      clean.endsWith('.jpeg') ||
      clean.endsWith('.webp');
}

/// Async-safe plugin logo avatar supporting local raster files, HTTPS URLs,
/// and Material 3 Expressive monogram/icon fallback (for SVGs or missing assets).
class PluginLogoAvatar extends StatelessWidget {
  const PluginLogoAvatar({
    super.key,
    required this.name,
    this.localPath,
    this.trustedRootPath,
    this.logoUrl,
    this.size = 36,
    this.cornerRadius,
  });

  final String name;
  final String? localPath;
  final String? trustedRootPath;
  final String? logoUrl;
  final double size;
  final double? cornerRadius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(
      cornerRadius ?? (size * 0.28).clamp(6.0, 14.0),
    );
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cachePx = boundedImageCachePxForDpr(size, dpr, maxPx: 256);

    Widget fallback() {
      final trimmed = name.trim();
      final hueIdx = trimmed.isEmpty
          ? 0
          : trimmed.codeUnits.fold<int>(0, (acc, c) => acc + c) % 4;
      final (bg, fg) = switch (hueIdx) {
        0 => (scheme.primaryContainer, scheme.onPrimaryContainer),
        1 => (scheme.secondaryContainer, scheme.onSecondaryContainer),
        2 => (scheme.tertiaryContainer, scheme.onTertiaryContainer),
        _ => (scheme.surfaceContainerHighest, scheme.onSurface),
      };
      return DecoratedBox(
        decoration: BoxDecoration(color: bg, borderRadius: radius),
        child: Center(
          child: trimmed.isEmpty
              ? Icon(Symbols.extension_rounded, size: size * 0.56, color: fg)
              : Text(
                  trimmed.characters.first.toUpperCase(),
                  style: TextStyle(
                    fontSize: (size * 0.44).clamp(10.0, 22.0),
                    fontWeight: FontWeight.w700,
                    color: fg,
                    height: 1,
                  ),
                ),
        ),
      );
    }

    final cleanLocal = localPath?.trim() ?? '';
    final cleanUrl = logoUrl?.trim() ?? '';

    Widget child;
    if (cleanLocal.isNotEmpty && _isRasterExtension(cleanLocal)) {
      final cacheKey = _logoCacheKey(cleanLocal, trustedRootPath);
      final cached = _logoBytesCache[cacheKey];
      if (cached != null) {
        child = Image.memory(
          cached,
          width: size,
          height: size,
          fit: BoxFit.contain,
          cacheWidth: cachePx,
          cacheHeight: cachePx,
          errorBuilder: (_, _, _) => fallback(),
        );
      } else if (_logoMissingCache.contains(cacheKey)) {
        child = fallback();
      } else {
        child = FutureBuilder<Uint8List?>(
          future: _loadLocalLogoBytes(
            cleanLocal,
            trustedRootPath: trustedRootPath,
          ),
          builder: (context, snapshot) {
            final bytes = snapshot.data;
            if (bytes == null) return fallback();
            return Image.memory(
              bytes,
              width: size,
              height: size,
              fit: BoxFit.contain,
              cacheWidth: cachePx,
              cacheHeight: cachePx,
              errorBuilder: (_, _, _) => fallback(),
            );
          },
        );
      }
    } else if ((cleanUrl.startsWith('https://') ||
            cleanUrl.startsWith('http://')) &&
        _isRasterExtension(cleanUrl)) {
      child = Image.network(
        cleanUrl,
        width: size,
        height: size,
        fit: BoxFit.contain,
        cacheWidth: cachePx,
        cacheHeight: cachePx,
        errorBuilder: (_, _, _) => fallback(),
      );
    } else {
      child = fallback();
    }

    return SizedBox(
      width: size,
      height: size,
      child: ClipRRect(
        borderRadius: radius,
        child: child,
      ),
    );
  }
}

final _installDialogOpen = Expando<Set<String>>();

/// Opens a confirmation dialog disclosing components and hook warnings before
/// installing a marketplace plugin, guarding against duplicate dialogs and
/// policy-disabled items.
Future<bool> confirmAndInstallMarketplaceItem(
  BuildContext context,
  AgyController ctrl, {
  required String catalogId,
  MarketplaceItem? item,
  PluginItem? previewPlugin,
  String? bundleId,
  bool isUpgrade = false,
}) async {
  final id = catalogId.trim();
  final key = id.toLowerCase();
  if (id.isEmpty || ctrl.isInstallingCatalogId(id)) return false;
  if (item?.forceDisabled == true) {
    ctrl.setInAppNotice(
      item!.disabledReason.isNotEmpty
          ? item.disabledReason
          : context.tr('This plugin is disabled by policy.'),
    );
    return false;
  }
  final navigator = Navigator.of(context, rootNavigator: true);
  final open = _installDialogOpen[navigator] ??= <String>{};
  if (!open.add(key)) return false;
  try {
    var resolvedItem = item;
    var resolvedPreview = previewPlugin;
    if (resolvedItem == null || resolvedPreview == null) {
      final lookedUp = await ctrl.lookupMarketplaceCustomization(
        id,
        includePreview: true,
      );
      resolvedItem ??= lookedUp.item;
      resolvedPreview ??= lookedUp.previewPlugin;
    }
    if (!context.mounted) return false;
    if (resolvedItem?.forceDisabled == true) {
      ctrl.setInAppNotice(
        resolvedItem!.disabledReason.isNotEmpty
            ? resolvedItem.disabledReason
            : context.tr('This plugin is disabled by policy.'),
      );
      return false;
    }
    final displayName = resolvedItem?.displayName.isNotEmpty == true
        ? resolvedItem!.displayName
        : (resolvedPreview?.effectiveDisplayName.isNotEmpty == true
              ? resolvedPreview!.effectiveDisplayName
              : id);
    final description = resolvedItem?.description.isNotEmpty == true
        ? resolvedItem!.description
        : (resolvedPreview?.description ?? '');
    final hasHooks =
        (resolvedItem?.hasHooks ?? false) ||
        (resolvedPreview?.hasHooks ?? false);
    final mcpServers =
        resolvedPreview?.mcpServers ?? const <PluginMcpServerInfo>[];
    final sidecars = resolvedPreview?.sidecars ?? const <PluginSidecarInfo>[];
    final componentSummary = resolvedPreview?.componentSummary ?? '';
    var submitted = false;
    final confirmed = await showManagedDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          final scheme = Theme.of(ctx).colorScheme;
          final textTheme = Theme.of(ctx).textTheme;
          return AlertDialog(
            scrollable: true,
            title: Text(
              isUpgrade ? ctx.tr('Update {0}?', [displayName]) : ctx.tr('Install {0}?', [displayName]),
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    id,
                    style: textTheme.labelSmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (description.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(description, style: textTheme.bodySmall),
                  ],
                  if (hasHooks) ...[
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: scheme.errorContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Symbols.warning_rounded,
                            size: 18,
                            color: scheme.onErrorContainer,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              ctx.tr('Warning: This plugin includes hooks that can run arbitrary commands.'),
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onErrorContainer,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    ctx.tr('Components'),
                    style: textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  if (componentSummary.isNotEmpty)
                    Text(
                      componentSummary,
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.primary,
                      ),
                    )
                  else if (hasHooks)
                    Text(
                      'hooks',
                      style: textTheme.bodySmall?.copyWith(color: scheme.error),
                    )
                  else
                    Text(
                      ctx.tr('Component details unavailable from preview.'),
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  if (mcpServers.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      ctx.tr('MCP servers: {0}', [mcpServers.map((s) => s.effectiveName).where((s) => s.isNotEmpty).join(', ')]),
                      style: textTheme.bodySmall,
                    ),
                  ],
                  if (sidecars.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      ctx.tr('Sidecars: {0}', [sidecars.map((s) => s.effectiveDisplayName).where((s) => s.isNotEmpty).join(', ')]),
                      style: textTheme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: submitted
                    ? null
                    : () => Navigator.of(ctx).pop(false),
                child: Text(ctx.tr('Cancel')),
              ),
              FilledButton(
                style: hasHooks
                    ? FilledButton.styleFrom(
                        backgroundColor: scheme.error,
                        foregroundColor: scheme.onError,
                      )
                    : null,
                onPressed: submitted
                    ? null
                    : () {
                        setState(() => submitted = true);
                        Navigator.of(ctx).pop(true);
                      },
                child: Text(isUpgrade ? ctx.tr('Update') : ctx.tr('Install')),
              ),
            ],
          );
        },
      ),
    );
    if (confirmed != true || !context.mounted) return false;
    final resolvedBundle = bundleId?.trim().isNotEmpty == true
        ? bundleId!.trim()
        : (resolvedItem?.bundleId.trim().isNotEmpty == true
              ? resolvedItem!.bundleId.trim()
              : null);
    return await ctrl.installMarketplaceCustomization(
      id,
      bundleId: resolvedBundle,
      isUpgrade: isUpgrade,
    );
  } finally {
    open.remove(key);
  }
}

/// Rich inline marketplace card rendered in chat for `<plugin-card catalog-id="..."/>`.
class InlinePluginMarketplaceCard extends StatefulWidget {
  const InlinePluginMarketplaceCard({
    super.key,
    required this.catalogId,
    this.controller,
    this.onOpenPlugin,
  });

  final String catalogId;
  final AgyController? controller;
  final ValueChanged<String>? onOpenPlugin;

  @override
  State<InlinePluginMarketplaceCard> createState() =>
      _InlinePluginMarketplaceCardState();
}

class _InlinePluginMarketplaceCardState
    extends State<InlinePluginMarketplaceCard> {
  MarketplaceItem? _item;
  PluginItem? _preview;
  bool _loading = false;
  bool _lookupFailed = false;
  int _lookupSeq = 0;

  @override
  void initState() {
    super.initState();
    _lookup();
  }

  @override
  void didUpdateWidget(covariant InlinePluginMarketplaceCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.catalogId != widget.catalogId ||
        oldWidget.controller != widget.controller) {
      _item = null;
      _preview = null;
      _lookupFailed = false;
      _lookup();
    }
  }

  Future<void> _lookup() async {
    final ctrl = widget.controller;
    final id = widget.catalogId.trim();
    if (ctrl == null || id.isEmpty) return;
    final seq = ++_lookupSeq;
    setState(() {
      _loading = true;
      _lookupFailed = false;
    });
    try {
      final result = await ctrl.lookupMarketplaceCustomization(id);
      if (!mounted || seq != _lookupSeq) return;
      setState(() {
        _item = result.item;
        _preview = result.previewPlugin;
        _loading = false;
        _lookupFailed = result.item == null && result.previewPlugin == null;
      });
    } catch (e, st) {
      reportCaughtError('PLUGIN_CARD_LOOKUP', e, st, 'DEBUG');
      if (!mounted || seq != _lookupSeq) return;
      setState(() {
        _loading = false;
        _lookupFailed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    if (ctrl == null) {
      return _buildCard(context, ctrl: null, installed: null, update: null);
    }
    return ListenableBuilder(
      listenable: ctrl.extensionsChanges,
      builder: (context, _) {
        final installed = ctrl.installedPluginForCatalogId(widget.catalogId);
        final update = installed != null ? ctrl.pluginUpdateFor(installed) : null;
        return _buildCard(
          context,
          ctrl: ctrl,
          installed: installed,
          update: update,
        );
      },
    );
  }

  Widget _buildCard(
    BuildContext context, {
    required AgyController? ctrl,
    required PluginItem? installed,
    required MarketplacePluginUpdateInfo? update,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final item = _item;
    final preview = installed ?? _preview;
    final isInstalling =
        ctrl?.installingCatalogIds.contains(
          widget.catalogId.trim().toLowerCase(),
        ) ??
        false;

    final displayName = installed?.effectiveDisplayName ??
        (item?.displayName.isNotEmpty == true
            ? item!.displayName
            : (_preview?.effectiveDisplayName ??
                widget.catalogId.split('/').last));
    final description = installed?.description.isNotEmpty == true
        ? installed!.description
        : (item?.description ?? _preview?.description ?? '');
    final authorName = installed?.author.name.isNotEmpty == true
        ? installed!.author.name
        : (item?.author.name ?? _preview?.author.name ?? '');
    final version = installed?.effectiveVersion.isNotEmpty == true
        ? installed!.effectiveVersion
        : (item?.version ?? _preview?.effectiveVersion ?? '');
    final kindLabel = switch (item?.kind) {
      'bundle' => context.tr('Bundle'),
      'skill' => context.tr('Skill'),
      _ => installed?.isBundle == true ? context.tr('Bundle') : context.tr('Plugin'),
    };
    final installsLabel = item != null ? formatInstallCount(item.installCount) : '';
    final componentSummary = preview?.componentSummary ?? '';
    final logoUrl = item?.effectiveLogoUrl;
    final logoPath = installed?.resolvedLogoFilePath ?? _preview?.resolvedLogoFilePath;

    final canManage = installed != null && widget.onOpenPlugin != null;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Material(
        color: installed != null && installed.enabled
            ? Color.alphaBlend(
                scheme.primaryContainer.withValues(alpha: 0.22),
                scheme.surfaceContainerLow,
              )
            : scheme.surfaceContainerLow,
        borderRadius: ExpressiveShape.radius(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: canManage
              ? () => widget.onOpenPlugin!(installed.pluginKey.encode())
              : null,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    PluginLogoAvatar(
                      name: displayName,
                      localPath: logoPath,
                      trustedRootPath: installed?.path ?? _preview?.path,
                      logoUrl: logoUrl,
                      size: 40,
                    ),
                    const SizedBox(width: 12),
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
                                displayName,
                                style: textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              _MetaPill(
                                label: kindLabel,
                                background: scheme.secondaryContainer,
                                foreground: scheme.onSecondaryContainer,
                              ),
                              if (version.isNotEmpty)
                                _MetaPill(
                                  label: 'v$version',
                                  background: scheme.surfaceContainerHigh,
                                  foreground: scheme.onSurfaceVariant,
                                ),
                              if ((item?.hasHooks ?? false) ||
                                  (preview?.hasHooks ?? false) ||
                                  (update?.customization?.hasHooks ?? false))
                                _MetaPill(
                                  label: context.tr('Hooks'),
                                  background: scheme.errorContainer,
                                  foreground: scheme.onErrorContainer,
                                ),
                              if (installed != null && installed.enabled)
                                Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    color: scheme.primary,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                            ],
                          ),
                          if (authorName.isNotEmpty || installsLabel.isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Wrap(
                              spacing: 8,
                              runSpacing: 2,
                              children: [
                                if (authorName.isNotEmpty)
                                  Text(
                                    context.tr('by {0}', [authorName]),
                                    style: textTheme.labelSmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                if (installsLabel.isNotEmpty)
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Symbols.download_rounded,
                                        size: 12,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                      const SizedBox(width: 2),
                                      Text(
                                        installsLabel,
                                        style: textTheme.labelSmall?.copyWith(
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
                if (description.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ] else if (_loading) ...[
                  const SizedBox(height: 10),
                  Text(
                    context.tr('Loading plugin details…'),
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ] else if (_lookupFailed && installed == null) ...[
                  const SizedBox(height: 8),
                  Text(
                    widget.catalogId,
                    style: textTheme.labelSmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (componentSummary.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    componentSummary,
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
                if ((installed == null && item?.forceDisabled == true) ||
                    (update?.customization?.forceDisabled == true) ||
                    (update != null && item?.forceDisabled == true)) ...[
                  const SizedBox(height: 8),
                  Text(
                    () {
                      if (update?.customization?.forceDisabled == true &&
                          update!.customization!.disabledReason.isNotEmpty) {
                        return update.customization!.disabledReason;
                      }
                      if (item?.forceDisabled == true &&
                          item!.disabledReason.isNotEmpty) {
                        return item.disabledReason;
                      }
                      return context.tr('Disabled by policy');
                    }(),
                    style: textTheme.bodySmall?.copyWith(color: scheme.error),
                  ),
                ],
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: _buildActions(
                    context,
                    ctrl: ctrl,
                    installed: installed,
                    update: update,
                    isInstalling: isInstalling,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildActions(
    BuildContext context, {
    required AgyController? ctrl,
    required PluginItem? installed,
    required MarketplacePluginUpdateInfo? update,
    required bool isInstalling,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final updateBlocked = update?.customization?.forceDisabled == true;
    final policyBlocked = (_item?.forceDisabled == true) || updateBlocked;

    if (installed == null) {
      final disabledReason = _item?.disabledReason.isNotEmpty == true
          ? _item!.disabledReason
          : context.tr('Disabled by policy');
      return [
        Tooltip(
          message: _item?.forceDisabled == true ? disabledReason : '',
          child: FilledButton.icon(
            onPressed:
                ctrl == null || isInstalling || (_item?.forceDisabled == true)
                ? null
                : () => unawaited(
                      confirmAndInstallMarketplaceItem(
                        context,
                        ctrl,
                        catalogId: widget.catalogId,
                        item: _item,
                        previewPlugin: _preview,
                      ),
                    ),
            icon: isInstalling
                ? _ReducedMotionSpinner(
                    size: 14,
                    color: scheme.onPrimary,
                    semanticLabel: context.tr('Adding plugin'),
                  )
                : const Icon(Symbols.add_rounded, size: 16),
            label: Text(isInstalling ? context.tr('Adding…') : context.tr('Add')),
          ),
        ),
        if (itemHasDocs)
          OutlinedButton.icon(
            onPressed: ctrl == null
                ? null
                : () => unawaited(
                      ctrl.openExternalPluginUrl(_item!.effectiveDocsUrl),
                    ),
            icon: const Icon(Symbols.open_in_new_rounded, size: 15),
            label: Text(context.tr('Docs')),
          ),
      ];
    }

    final actions = <Widget>[];
    if (!installed.enabled) {
      actions.add(
        FilledButton.tonalIcon(
          onPressed:
              ctrl == null ||
                  installed.forceDisabled ||
                  ctrl.isPluginToggling(installed)
              ? null
              : () => unawaited(ctrl.togglePluginEnabled(installed, true)),
          icon: const Icon(Symbols.power_settings_new_rounded, size: 16),
          label: Text(context.tr('Enable')),
        ),
      );
    } else {
      actions.add(
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: scheme.primaryContainer.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Symbols.check_circle_rounded,
                size: 14,
                color: scheme.onPrimaryContainer,
              ),
              const SizedBox(width: 5),
              Text(
                context.tr('Installed'),
                style: textTheme.labelMedium?.copyWith(
                  color: scheme.onPrimaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (installed.needsAuth) {
      actions.add(
        FilledButton.tonalIcon(
          onPressed: widget.onOpenPlugin == null
              ? null
              : () => widget.onOpenPlugin!(installed.pluginKey.encode()),
          icon: const Icon(Symbols.login_rounded, size: 16),
          label: Text(context.tr('Sign in')),
        ),
      );
    }

    if (update != null && ctrl != null) {
      final customId = update.customization?.id.trim() ?? '';
      final updateId = customId.isNotEmpty ? customId : widget.catalogId.trim();
      final updateReason =
          updateBlocked && update.customization!.disabledReason.isNotEmpty
          ? update.customization!.disabledReason
          : (_item?.forceDisabled == true && _item!.disabledReason.isNotEmpty
                ? _item!.disabledReason
                : context.tr('Disabled by policy'));
      actions.add(
        Tooltip(
          message: policyBlocked ? updateReason : '',
          child: FilledButton.tonalIcon(
            onPressed: isInstalling || policyBlocked || updateId.isEmpty
                ? null
                : () => unawaited(
                      confirmAndInstallMarketplaceItem(
                        context,
                        ctrl,
                        catalogId: updateId,
                        item: update.customization ?? _item,
                        previewPlugin: _preview,
                        isUpgrade: true,
                      ),
                    ),
            icon: const Icon(Symbols.system_update_alt_rounded, size: 16),
            label: Text(
              update.latestVersion.isNotEmpty
                  ? context.tr('Update to v{0}', [update.latestVersion])
                  : context.tr('Update'),
            ),
          ),
        ),
      );
    }

    if (widget.onOpenPlugin != null) {
      actions.add(
        OutlinedButton.icon(
          onPressed: () => widget.onOpenPlugin!(installed.pluginKey.encode()),
          icon: const Icon(Symbols.tune_rounded, size: 15),
          label: Text(context.tr('Manage')),
        ),
      );
    }

    return actions;
  }

  bool get itemHasDocs => (_item?.effectiveDocsUrl ?? '').isNotEmpty;
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({
    required this.label,
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: foreground,
              fontWeight: FontWeight.w600,
              height: 1.1,
            ),
      ),
    );
  }
}

/// Compact inline pill rendered for `[Name](customization://<dir>)` links in chat.
class InlineCustomizationPill extends StatelessWidget {
  const InlineCustomizationPill({
    super.key,
    required this.label,
    required this.dirName,
    this.controller,
    this.onTap,
  });

  final String label;
  final String dirName;
  final AgyController? controller;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final plugin = controller?.findPluginByKey(dirName);
    final isEnabled = plugin?.enabled ?? true;
    final bg = plugin != null && !isEnabled
        ? scheme.surfaceContainerHigh
        : scheme.secondaryContainer.withValues(alpha: 0.85);
    final fg = plugin != null && !isEnabled
        ? scheme.onSurfaceVariant
        : scheme.onSecondaryContainer;

    return Tooltip(
      message: context.tr('Open {0} in Plugins Manager', [label]),
      waitDuration: const Duration(milliseconds: 400),
      child: Semantics(
        button: true,
        label: context.tr('Open plugin {0}', [label]),
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(7),
          child: InkWell(
            borderRadius: BorderRadius.circular(7),
            mouseCursor: SystemMouseCursors.click,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Symbols.extension_rounded, size: 13, color: fg),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                            color: fg,
                            fontWeight: FontWeight.w600,
                            height: 1.2,
                          ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(Symbols.chevron_right_rounded, size: 13, color: fg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact inline pill rendered for `[Label](sidecar://<sidecar-id>/<view-path>)` links.
class InlineSidecarPill extends StatelessWidget {
  const InlineSidecarPill({
    super.key,
    required this.label,
    required this.sidecarId,
    required this.viewPath,
    this.controller,
    this.onTap,
  });

  final String label;
  final String sidecarId;
  final String viewPath;
  final AgyController? controller;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sidecar = controller?.sidecarItems
        .where((s) => s.sidecarId == sidecarId)
        .firstOrNull;
    final running = sidecar?.isRunning ?? false;
    final bg = scheme.tertiaryContainer.withValues(alpha: 0.85);
    final fg = scheme.onTertiaryContainer;

    return Tooltip(
      message: running ? context.tr('Open live panel: {0}', [label]) : context.tr('Open panel: {0}', [label]),
      waitDuration: const Duration(milliseconds: 400),
      child: Semantics(
        button: true,
        label: context.tr('Open sidecar panel {0}', [label]),
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(7),
          child: InkWell(
            borderRadius: BorderRadius.circular(7),
            mouseCursor: SystemMouseCursors.click,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (running) ...[
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: scheme.primary,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                  ] else ...[
                    Icon(Symbols.space_dashboard_rounded, size: 13, color: fg),
                    const SizedBox(width: 4),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                            color: fg,
                            fontWeight: FontWeight.w600,
                            height: 1.2,
                          ),
                    ),
                  ),
                  const SizedBox(width: 3),
                  Icon(Symbols.open_in_new_rounded, size: 11.5, color: fg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact inline pill rendered for `[Label](conversation://<id>)` links.
class InlineConversationPill extends StatelessWidget {
  const InlineConversationPill({
    super.key,
    required this.label,
    required this.conversationId,
    this.onTap,
  });

  final String label;
  final String conversationId;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: context.tr('Open conversation'),
      waitDuration: const Duration(milliseconds: 400),
      child: Semantics(
        button: true,
        label: context.tr('Open conversation {0}', [label]),
        child: Material(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(7),
          child: InkWell(
            borderRadius: BorderRadius.circular(7),
            mouseCursor: SystemMouseCursors.click,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Symbols.chat_bubble_rounded,
                    size: 12.5,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                            color: scheme.onSurface,
                            fontWeight: FontWeight.w600,
                            height: 1.2,
                          ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ReducedMotionSpinner extends StatelessWidget {
  const _ReducedMotionSpinner({
    required this.size,
    this.color,
    this.semanticLabel = 'In progress',
  });

  final double size;
  final Color? color;
  final String semanticLabel;

  @override
  Widget build(BuildContext context) {
    final effectiveColor = color ?? Theme.of(context).colorScheme.primary;
    return SizedBox.square(
      dimension: size,
      child: MediaQuery.disableAnimationsOf(context)
          ? Icon(
              Symbols.hourglass_top_rounded,
              size: size,
              color: effectiveColor,
              semanticLabel: context.tr(semanticLabel),
            )
          : CircularProgressIndicator(
              strokeWidth: 1.8,
              padding: EdgeInsets.zero,
              color: effectiveColor,
            ),
    );
  }
}

/// Native inline viewer card for MCP Apps (`ChatStep.mcpAppView != null`).
class McpAppInlineCard extends StatefulWidget {
  const McpAppInlineCard({
    super.key,
    required this.appView,
    required this.serverName,
    required this.toolName,
    this.toolArgsJson = '{}',
    this.cascadeId,
    this.pluginName,
    this.controller,
    this.onOpenInSidePane,
  });

  final McpAppViewInfo appView;
  final String serverName;
  final String toolName;
  final String toolArgsJson;
  final String? cascadeId;
  final String? pluginName;
  final AgyController? controller;
  final VoidCallback? onOpenInSidePane;

  @override
  State<McpAppInlineCard> createState() => _McpAppInlineCardState();
}

class _McpAppInlineCardState extends State<McpAppInlineCard> {
  bool _showRawJson = false;
  bool _rerunning = false;
  bool _loadingHtml = false;
  bool _hasOverrideResult = false;
  int _rerunSeq = 0;
  Map<String, dynamic>? _overrideStructured;
  String? _overrideText;
  String? _rerunError;

  String get _callIdentity =>
      '${widget.serverName}|${widget.toolName}|${widget.appView.resourceUri}|${widget.toolArgsJson}|${widget.cascadeId ?? ''}';

  @override
  void didUpdateWidget(covariant McpAppInlineCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldIdentity =
        '${oldWidget.serverName}|${oldWidget.toolName}|${oldWidget.appView.resourceUri}|${oldWidget.toolArgsJson}|${oldWidget.cascadeId ?? ''}';
    if (oldIdentity != _callIdentity) {
      _rerunSeq++;
      _rerunning = false;
      _hasOverrideResult = false;
      _overrideStructured = null;
      _overrideText = null;
      _rerunError = null;
    }
  }

  Future<void> _inspectHtml() async {
    final ctrl = widget.controller;
    if (ctrl == null || _loadingHtml) return;
    setState(() => _loadingHtml = true);
    try {
      final res = await ctrl.fetchMcpAppResource(
        widget.serverName,
        widget.appView.resourceUri,
      );
      if (!mounted) return;
      final html = res?.html ?? '';
      await showManagedDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Row(
            children: [
              const Icon(Symbols.code_rounded, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.appView.resourceUri,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 640,
            height: 420,
            child: html.isEmpty
                ? Center(child: Text(ctx.tr('No HTML returned for this MCP App resource.')))
                : SingleChildScrollView(
                    child: SelectableText(
                      html,
                      style: const TextStyle(
                        fontFamily: kCodeFontFamily,
                        fontSize: 12,
                        height: 1.45,
                      ),
                    ),
                  ),
          ),
          actions: [
            if (html.isNotEmpty)
              TextButton.icon(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: html));
                },
                icon: const Icon(Symbols.content_copy_rounded, size: 15),
                label: Text(ctx.tr('Copy')),
              ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(ctx.tr('Close')),
            ),
          ],
        ),
      );
    } catch (e, st) {
      reportCaughtError('MCP_APP_HTML', e, st, 'DEBUG');
    } finally {
      if (mounted) setState(() => _loadingHtml = false);
    }
  }

  Future<void> _rerun() async {
    final ctrl = widget.controller;
    if (ctrl == null || _rerunning) return;
    final seq = ++_rerunSeq;
    final identity = _callIdentity;
    bool isCurrent() => mounted && seq == _rerunSeq && identity == _callIdentity;
    setState(() {
      _rerunning = true;
      _rerunError = null;
    });
    try {
      final resp = await ctrl.launchMcpApp(
        widget.serverName,
        widget.toolName,
        argumentsJson: widget.toolArgsJson.isNotEmpty ? widget.toolArgsJson : '{}',
        cascadeId: widget.cascadeId,
      );
      if (!isCurrent()) return;
      if (resp == null) {
        setState(() {
          _rerunError = context.tr('Re-run returned no response.');
        });
        return;
      }
      final rawJson = resp['callToolResultJson']?.toString() ?? '';
      if (rawJson.trim().isEmpty) {
        setState(() {
          _rerunError = context.tr('Re-run returned an empty MCP result.');
        });
        return;
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(rawJson);
      } on FormatException {
        setState(() {
          _rerunError = context.tr('Re-run returned invalid JSON.');
        });
        return;
      }
      if (decoded is! Map<String, dynamic>) {
        setState(() {
          _rerunError = context.tr('Re-run returned an unexpected MCP result format.');
        });
        return;
      }
      final sc = decoded['structuredContent'];
      final content = decoded['content'];
      final buf = StringBuffer();
      if (content is List) {
        for (final c in content) {
          if (c is Map && c['text'] is String) {
            if (buf.isNotEmpty) buf.writeln();
            buf.write(c['text']);
          }
        }
      }
      setState(() {
        _hasOverrideResult = true;
        _overrideStructured = sc is Map<String, dynamic> ? sc : null;
        _overrideText = buf.toString();
        _rerunError = null;
      });
    } catch (e, st) {
      reportCaughtError('MCP_APP_RERUN', e, st, 'DEBUG');
      if (isCurrent()) {
        setState(() {
          _rerunError = context.tr('Re-run failed: {0}', [e]);
        });
      }
    } finally {
      if (isCurrent()) setState(() => _rerunning = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final appView = widget.appView;
    final structured = _hasOverrideResult
        ? _overrideStructured
        : appView.structuredContent;
    final textContent = _hasOverrideResult
        ? (_overrideText ?? '')
        : appView.textContent;
    final title = appView.auxPaneTitle.isNotEmpty
        ? appView.auxPaneTitle
        : (widget.toolName.isNotEmpty ? widget.toolName : context.tr('MCP App'));

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        color: scheme.surfaceContainerLow,
        borderRadius: ExpressiveShape.radius(10),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
          Container(
            color: scheme.surfaceContainer,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Symbols.widgets_rounded, size: 15, color: scheme.primary),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if ((widget.pluginName ?? '').isNotEmpty) ...[
                      const SizedBox(width: 6),
                      _MetaPill(
                        label: widget.pluginName!,
                        background: scheme.secondaryContainer,
                        foreground: scheme.onSecondaryContainer,
                      ),
                    ],
                  ],
                ),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (appView.hasAuxPaneEntrypoint &&
                        widget.onOpenInSidePane != null)
                      TextButton.icon(
                        onPressed: widget.onOpenInSidePane,
                        icon: const Icon(Symbols.view_sidebar_rounded, size: 14),
                        label: Text(context.tr('Open in Side Pane')),
                      ),
                    if (widget.controller != null)
                      TextButton.icon(
                        onPressed: _loadingHtml ? null : _inspectHtml,
                        icon: const Icon(Symbols.code_rounded, size: 14),
                        label: Text(context.tr('Inspect HTML')),
                      ),
                    if (widget.controller != null && widget.toolName.isNotEmpty)
                      TextButton.icon(
                        onPressed: _rerunning ? null : _rerun,
                        icon: _rerunning
                            ? const _ReducedMotionSpinner(size: 12)
                            : const Icon(Symbols.refresh_rounded, size: 14),
                        label: Text(context.tr('Re-run')),
                      ),
                    if (structured != null)
                      IconButton(
                        tooltip: _showRawJson ? context.tr('Structured view') : context.tr('Raw JSON'),
                        onPressed: () => setState(() => _showRawJson = !_showRawJson),
                        icon: Icon(
                          _showRawJson
                              ? Symbols.table_rows_rounded
                              : Symbols.data_object_rounded,
                          size: 15,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  appView.resourceUri,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelSmall?.copyWith(
                    fontFamily: kCodeFontFamily,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                if (_rerunError != null) ...[
                  ExpressiveNotice(
                    color: scheme.error,
                    icon: Symbols.error_rounded,
                    text: _rerunError!,
                  ),
                  const SizedBox(height: 8),
                ],
                if (structured != null && !_showRawJson)
                  _StructuredContentView(data: structured)
                else if (structured != null && _showRawJson)
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLowest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: SelectableText(
                      const JsonEncoder.withIndent('  ').convert(structured),
                      style: const TextStyle(
                        fontFamily: kCodeFontFamily,
                        fontSize: 12,
                        height: 1.4,
                      ),
                    ),
                  )
                else if (textContent.isNotEmpty)
                  SelectableText(
                    textContent,
                    style: textTheme.bodySmall?.copyWith(height: 1.45),
                  )
                else
                  Text(
                    context.tr('Interactive MCP App ready ({0}).', [widget.serverName]),
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
  }
}

class _StructuredContentView extends StatelessWidget {
  const _StructuredContentView({required this.data});

  final Map<String, dynamic> data;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final entries = data.entries.take(24).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < entries.length; i++) ...[
          if (i > 0)
            Divider(
              height: 10,
              color: scheme.outlineVariant.withValues(alpha: 0.25),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 132,
                child: Text(
                  entries[i].key,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SelectableText(
                  _formatValue(entries[i].value),
                  style: textTheme.bodySmall?.copyWith(
                    fontFamily: entries[i].value is Map || entries[i].value is List
                        ? kCodeFontFamily
                        : null,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
        ],
        if (data.length > entries.length) ...[
          const SizedBox(height: 6),
          Text(
            context.tr('+ {0} more fields', [data.length - entries.length]),
            style: textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  String _formatValue(Object? value) {
    if (value == null) return '—';
    if (value is String) return value;
    if (value is num || value is bool) return value.toString();
    return const JsonEncoder.withIndent('  ').convert(value);
  }
}

/// Parses `sidecar://<sidecar-id>/<view-path>` into `(sidecarId, viewPath)`.
/// When [knownSidecarIds] is provided, picks the longest matching registered ID
/// so single-segment sidecars with nested routes and query/fragment stay intact.
({String sidecarId, String viewPath})? parseSidecarUri(
  String rawUri, {
  Iterable<String> knownSidecarIds = const [],
}) {
  final trimmed = rawUri.trim();
  if (!trimmed.startsWith('sidecar://')) return null;
  final rest = trimmed.substring('sidecar://'.length);
  if (rest.isEmpty) return null;

  final qIdx = rest.indexOf('?');
  final hIdx = rest.indexOf('#');
  final splitIdx = switch ((qIdx >= 0, hIdx >= 0)) {
    (true, true) => qIdx < hIdx ? qIdx : hIdx,
    (true, false) => qIdx,
    (false, true) => hIdx,
    (false, false) => rest.length,
  };
  final restPath = rest.substring(0, splitIdx).replaceAll(RegExp(r'^/+'), '');
  final tailSuffix = rest.substring(splitIdx);
  if (restPath.isEmpty) return null;

  String? longestMatch;
  for (final rawId in knownSidecarIds) {
    final id = rawId.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    if (id.isEmpty) continue;
    if (restPath == id || restPath.startsWith('$id/')) {
      if (longestMatch == null || id.length > longestMatch.length) {
        longestMatch = id;
      }
    }
  }
  if (longestMatch != null) {
    final remaining = restPath.substring(longestMatch.length);
    final viewPath = remaining.isEmpty
        ? '/$tailSuffix'
        : '${remaining.startsWith('/') ? remaining : '/$remaining'}$tailSuffix';
    return (sidecarId: longestMatch, viewPath: viewPath);
  }

  final segments = restPath.split('/').where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return null;
  if (segments.length == 1) {
    return (sidecarId: segments.first, viewPath: '/$tailSuffix');
  }
  if (segments[1].contains('.') || segments[1].contains('?') || segments[1].contains('#')) {
    return (
      sidecarId: segments.first,
      viewPath: '/${segments.sublist(1).join('/')}$tailSuffix',
    );
  }
  final id = '${segments[0]}/${segments[1]}';
  final tail = segments.length > 2
      ? '/${segments.sublist(2).join('/')}$tailSuffix'
      : '/$tailSuffix';
  return (sidecarId: id, viewPath: tail);
}

/// Parses `customization://<dir>` returning the install directory name.
String? parseCustomizationDir(String rawUri) {
  final trimmed = rawUri.trim();
  if (!trimmed.startsWith('customization://')) return null;
  final rest = trimmed.substring('customization://'.length).split('?').first.split('#').first;
  final clean = safeDecodeUri(rest).replaceAll(RegExp(r'/+$'), '').trim();
  return clean.isEmpty ? null : clean;
}

/// Parses `conversation://<id>` returning the conversation ID.
String? parseConversationId(String rawUri) {
  final trimmed = rawUri.trim();
  if (!trimmed.startsWith('conversation://')) return null;
  final rest = trimmed.substring('conversation://'.length).split('?').first.split('#').first;
  final clean = safeDecodeUri(rest).replaceAll(RegExp(r'/+$'), '').trim();
  return clean.isEmpty ? null : clean;
}
