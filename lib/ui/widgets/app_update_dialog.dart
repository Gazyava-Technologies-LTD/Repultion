import 'dart:async';
import 'dart:math' as math;

import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/app_updater.dart';
import '../theme.dart' show kCodeFontFamily;
import 'dialog_lifecycle.dart';
import 'markdown_view.dart';

bool _appUpdateDialogOpen = false;

/// Strips HTML badge grids, comments, and layout tags commonly embedded in
/// GitHub Release bodies while preserving Markdown code spans and lists.
String sanitizeAppReleaseNotes(String raw) {
  var text = raw.replaceAll('\u0000', '').replaceAll('\r\n', '\n');
  final preserved = <String>[];
  text = text.replaceAllMapped(RegExp(r'```[\s\S]*?```|`[^`\n]+`'), (match) {
    final idx = preserved.length;
    preserved.add(match.group(0)!);
    return '\u0000CODE_TOKEN_$idx\u0000';
  });

  text = text
      .replaceAll(RegExp(r'<!--[\s\S]*?-->'), '')
      .replaceAll(
        RegExp(
          r'<div\b[^>]*\balign\s*=\s*["\x27]?center["\x27]?[^>]*>[\s\S]*?</div>',
          caseSensitive: false,
        ),
        '',
      )
      .replaceAll(
        RegExp(r'<table\b[^>]*>[\s\S]*?</table>', caseSensitive: false),
        '',
      )
      .replaceAll(
        RegExp(r'<picture\b[^>]*>[\s\S]*?</picture>', caseSensitive: false),
        '',
      )
      .replaceAll(
        RegExp(r'<a\b[^>]*>\s*(?:<img\b[^>]*>\s*)+</a>', caseSensitive: false),
        '',
      )
      .replaceAll(RegExp(r'\[!\[[^\]]*\]\([^)]*\)\]\([^)]*\)'), '')
      .replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), '')
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'</?p\b[^>]*>', caseSensitive: false), '\n')
      .replaceAll(
        RegExp(r'</?(?:details|summary)\b[^>]*>', caseSensitive: false),
        '\n',
      )
      .replaceAll(RegExp(r'<h[1-6]\b[^>]*>', caseSensitive: false), '\n## ')
      .replaceAll(RegExp(r'</h[1-6]>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<[a-zA-Z!/][^>]*>'), '')
      .replaceAll(RegExp(r'&nbsp;|&#160;|&#xa0;', caseSensitive: false), ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll(RegExp(r'&#39;|&apos;', caseSensitive: false), "'")
      .replaceAll('&amp;', '&')
      .replaceAll(RegExp(r'^[ \t]+$', multiLine: true), '')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();

  return text.replaceAllMapped(RegExp(r'\u0000CODE_TOKEN_(\d+)\u0000'), (match) {
    final idx = int.tryParse(match.group(1)!);
    if (idx == null || idx < 0 || idx >= preserved.length) return '';
    return preserved[idx];
  });
}

/// Presents [AppUpdateDialog] with single-instance deduplication.
Future<void> showAppUpdateDialog(
  BuildContext context,
  AppUpdateController updater,
) async {
  if (_appUpdateDialogOpen) return;
  _appUpdateDialogOpen = true;
  final latest = updater.state.result?.latestVersion ?? '';
  if (latest.isNotEmpty) {
    unawaited(updater.markAutoPromptShown(latest));
  }
  try {
    await showManagedDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AppUpdateDialog(updater: updater),
    );
  } finally {
    _appUpdateDialogOpen = false;
  }
}

/// KeqDroid-style version & update card with live status badge, circular
/// tonal refresh button, snackbar feedback, and inline update callout.
class AppVersionUpdateCard extends StatefulWidget {
  const AppVersionUpdateCard(this.updater, {super.key});

  final AppUpdateController updater;

  @override
  State<AppVersionUpdateCard> createState() => _AppVersionUpdateCardState();
}

class _AppVersionUpdateCardState extends State<AppVersionUpdateCard> {
  bool _manualChecking = false;

  Future<void> _forceCheck() async {
    if (_manualChecking) return;
    setState(() => _manualChecking = true);
    try {
      final result = await widget.updater.checkForUpdates(force: true);
      if (!mounted) return;
      final scheme = Theme.of(context).colorScheme;
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (result != null && result.updateAvailable) {
        await showAppUpdateDialog(context, widget.updater);
      } else if (widget.updater.state.phase == AppUpdatePhase.error) {
        messenger?.showSnackBar(
          SnackBar(
            content: Text(
              widget.updater.state.errorMessage ??
                  context.tr('Update check failed'),
            ),
            backgroundColor: scheme.error,
            behavior: SnackBarBehavior.floating,
            shape: ExpressiveShape.border(ExpressiveShape.medium),
            duration: const Duration(seconds: 3),
          ),
        );
      } else if (result != null) {
        messenger?.showSnackBar(
          SnackBar(
            content: Text(context.tr('You are using the latest version')),
            behavior: SnackBarBehavior.floating,
            shape: ExpressiveShape.border(ExpressiveShape.medium),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _manualChecking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.updater,
      builder: (context, _) {
        final theme = Theme.of(context);
        final scheme = theme.colorScheme;
        final textTheme = theme.textTheme;
        final reduceMotion = MediaQuery.disableAnimationsOf(context);
        final state = widget.updater.state;
        final result = state.result;
        final version = state.currentVersion.trim().isNotEmpty
            ? state.currentVersion.trim()
            : kRepultionAppVersion;
        final checking = state.isChecking || _manualChecking;
        final error = state.phase == AppUpdatePhase.error;
        final updateAvailable = state.hasUpdate && result != null;

        final Color statusColor;
        final IconData statusIcon;
        final String statusLabel;
        if (checking) {
          statusColor = scheme.onSurfaceVariant;
          statusIcon = Symbols.hourglass_empty_rounded;
          statusLabel = context.tr('Checking…');
        } else if (error) {
          statusColor = scheme.error;
          statusIcon = Symbols.error_outline_rounded;
          statusLabel = context.tr('Check failed');
        } else if (updateAvailable) {
          statusColor = scheme.primary;
          statusIcon = Symbols.system_update_rounded;
          statusLabel = context.tr('Update available');
        } else if (state.phase == AppUpdatePhase.upToDate) {
          statusColor = AgyStatusColors.positive(context);
          statusIcon = Symbols.check_circle_outline_rounded;
          statusLabel = context.tr('Up to date');
        } else {
          statusColor = scheme.onSurfaceVariant;
          statusIcon = Symbols.check_circle_outline_rounded;
          statusLabel = context.tr('Up to date');
        }

        final Widget statusIndicator = checking && !reduceMotion
            ? AgyExpressiveLoadingIndicator(
                size: ExpressiveIconSize.inline,
                contained: false,
                color: statusColor,
              )
            : Icon(
                statusIcon,
                size: ExpressiveIconSize.inline,
                color: statusColor,
              );

        final checkButton = IconButton.filledTonal(
          key: const ValueKey('about_check_updates_button'),
          onPressed: (checking || state.isBusy) ? null : _forceCheck,
          tooltip: context.tr('Check for updates'),
          icon: checking && !reduceMotion
              ? AgyExpressiveLoadingIndicator(
                  size: ExpressiveIconSize.large,
                  contained: false,
                  color: scheme.primary,
                )
              : const Icon(Symbols.refresh_rounded, size: 20),
        );

        final onContainer = scheme.onSecondaryContainer;
        final subtitleParts = <String>[
          if (updateAvailable && result.latestVersion.isNotEmpty)
            'v${result.latestVersion}',
          if (updateAvailable && result.formattedSize.isNotEmpty)
            '(${result.formattedSize})',
        ];

        return ExpressiveCard(
          key: const ValueKey('about_app_version_card'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          context.tr('App version'),
                          style: textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: scheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: ExpressiveSpacing.hairline),
                        Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: ExpressiveSpacing.small,
                          runSpacing: ExpressiveSpacing.hairline,
                          children: [
                            Text(
                              'v$version',
                              style: textTheme.bodyMedium?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                statusIndicator,
                                const SizedBox(
                                  width: ExpressiveSpacing.extraSmall,
                                ),
                                Flexible(
                                  child: Text(
                                    statusLabel,
                                    style: textTheme.labelLarge?.copyWith(
                                      color: statusColor,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: ExpressiveSpacing.small),
                  checkButton,
                ],
              ),
              if (updateAvailable) ...[
                const SizedBox(height: ExpressiveSpacing.large),
                Container(
                  key: const ValueKey('about_update_available_callout'),
                  padding: const EdgeInsets.all(ExpressiveSpacing.large),
                  decoration: BoxDecoration(
                    color: scheme.secondaryContainer,
                    borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.tr('New version available'),
                              style: textTheme.titleSmall?.copyWith(
                                color: onContainer,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: ExpressiveSpacing.hairline),
                            Text(
                              subtitleParts.join(' '),
                              style: textTheme.bodySmall?.copyWith(
                                color: onContainer.withValues(alpha: 0.75),
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: ExpressiveSpacing.medium),
                      FilledButton.icon(
                        key: const ValueKey('about_open_update_dialog_button'),
                        onPressed: () =>
                            showAppUpdateDialog(context, widget.updater),
                        icon: Icon(
                          result.openInBrowser
                              ? Symbols.open_in_new_rounded
                              : Symbols.download_rounded,
                          size: 16,
                        ),
                        label: Text(
                          result.openInBrowser
                              ? context.tr('Open release')
                              : context.tr('Update'),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// Material 3 Expressive dialog for reviewing, downloading, verifying, and
/// installing a Repultion desktop release.
class AppUpdateDialog extends StatefulWidget {
  const AppUpdateDialog({super.key, required this.updater});

  final AppUpdateController updater;

  @override
  State<AppUpdateDialog> createState() => _AppUpdateDialogState();
}

class _AppUpdateDialogState extends State<AppUpdateDialog> {
  bool _startedHere = false;
  bool _openingReleasePage = false;

  @override
  void dispose() {
    _appUpdateDialogOpen = false;
    if (_startedHere && widget.updater.state.isDownloading) {
      widget.updater.cancelDownload();
    }
    super.dispose();
  }

  Future<void> _onPrimaryPressed(AppUpdateState state) async {
    final result = state.result;
    if (result == null) return;
    if (result.openInBrowser) {
      if (_openingReleasePage) return;
      _openingReleasePage = true;
      try {
        final opened = await widget.updater.openReleasePage();
        if (opened && mounted) {
          popRouteOnce(context);
        }
      } finally {
        _openingReleasePage = false;
      }
      return;
    }
    _startedHere = true;
    final restarted = await widget.updater.downloadAndInstall();
    if (!mounted) return;
    if (!restarted) {
      _startedHere = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);

    return ListenableBuilder(
      listenable: widget.updater,
      builder: (context, _) {
        final state = widget.updater.state;
        final result = state.result;
        final release = result?.release;
        final openInBrowser = result?.openInBrowser ?? true;
        final rawNotes = release?.releaseNotes ?? '';
        final cleanedNotes = rawNotes.isNotEmpty
            ? sanitizeAppReleaseNotes(rawNotes)
            : '';
        final published = release?.publishedAt;
        final dateLabel = published == null
            ? ''
            : '${published.year.toString().padLeft(4, '0')}-'
                  '${published.month.toString().padLeft(2, '0')}-'
                  '${published.day.toString().padLeft(2, '0')}';

        return PopScope<void>(
          canPop: !state.isBusy,
          child: AlertDialog(
            scrollable: true,
            insetPadding: const EdgeInsets.all(20),
            constraints: const BoxConstraints(maxWidth: 540, minWidth: 320),
            shape: ExpressiveShape.border(ExpressiveShape.large),
            titlePadding: const EdgeInsets.fromLTRB(22, 20, 22, 0),
            contentPadding: const EdgeInsets.fromLTRB(22, 14, 22, 0),
            actionsPadding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            title: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Symbols.system_update_rounded,
                    color: scheme.onPrimaryContainer,
                    size: 20,
                  ),
                ),
                const SizedBox(width: ExpressiveSpacing.medium),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        state.isBusy ? context.tr('Updating Repultion') : context.tr('Update available'),
                        style: textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (result != null && result.latestVersion.isNotEmpty)
                        Text(
                          'v${state.currentVersion} → v${result.latestVersion}',
                          style: textTheme.bodySmall?.copyWith(
                            fontFamily: kCodeFontFamily,
                            fontWeight: FontWeight.w600,
                            color: scheme.primary,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (result != null)
                  Wrap(
                    spacing: ExpressiveSpacing.small,
                    runSpacing: ExpressiveSpacing.extraSmall,
                    children: [
                      _MetaBadge(
                        icon: openInBrowser
                            ? Symbols.open_in_new_rounded
                            : Symbols.inventory_2_rounded,
                        label:
                            !openInBrowser ||
                                (result.installKind ==
                                        AppInstallKind.linuxReadOnly &&
                                    result.isNixInstall)
                            ? context.tr(result.installKindLabel)
                            : context.tr('Manual download'),
                      ),
                      if (result.formattedSize.isNotEmpty)
                        _MetaBadge(
                          icon: Symbols.data_usage_rounded,
                          label: result.formattedSize,
                        ),
                      if (dateLabel.isNotEmpty)
                        _MetaBadge(
                          icon: Symbols.calendar_today_rounded,
                          label: dateLabel,
                        ),
                    ],
                  ),
                if (result != null &&
                    result.installKind == AppInstallKind.linuxReadOnly &&
                    result.isNixInstall) ...[
                  const SizedBox(height: ExpressiveSpacing.medium),
                  Container(
                    padding: const EdgeInsets.all(ExpressiveSpacing.medium),
                    decoration: BoxDecoration(
                      color: scheme.secondaryContainer.withValues(alpha: 0.72),
                      borderRadius: ExpressiveShape.radius(
                        ExpressiveShape.small,
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Symbols.terminal_rounded,
                          size: 18,
                          color: scheme.onSecondaryContainer,
                        ),
                        const SizedBox(width: ExpressiveSpacing.small),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                context.tr('Installed from the Nix store. Upgrade with:'),
                                style: textTheme.bodySmall?.copyWith(
                                  color: scheme.onSecondaryContainer,
                                ),
                              ),
                              const SizedBox(height: 4),
                              SelectableText(
                                'nix profile upgrade',
                                style: textTheme.bodySmall?.copyWith(
                                  fontFamily: kCodeFontFamily,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSecondaryContainer,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: ExpressiveSpacing.medium),
                Text(
                  context.tr('Release notes'),
                  style: textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                ),
                const SizedBox(height: ExpressiveSpacing.extraSmall),
                Container(
                  constraints: const BoxConstraints(maxHeight: 220),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow,
                    borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.45),
                    ),
                  ),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(ExpressiveSpacing.medium),
                    child: cleanedNotes.isNotEmpty
                        ? AgyMarkdownView(data: cleanedNotes)
                        : Text(
                            context.tr('No release notes were published for this version.'),
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                  ),
                ),
                if (state.isBusy) ...[
                  const SizedBox(height: ExpressiveSpacing.large),
                  _ProgressBlock(state: state, reduceMotion: reduceMotion),
                ],
                if (state.phase == AppUpdatePhase.error &&
                    (state.errorMessage ?? '').isNotEmpty) ...[
                  const SizedBox(height: ExpressiveSpacing.medium),
                  Container(
                    padding: const EdgeInsets.all(ExpressiveSpacing.medium),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer,
                      borderRadius: ExpressiveShape.radius(
                        ExpressiveShape.small,
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Symbols.error_rounded,
                          size: 18,
                          color: scheme.onErrorContainer,
                        ),
                        const SizedBox(width: ExpressiveSpacing.small),
                        Expanded(
                          child: Text(
                            state.errorMessage!,
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onErrorContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: state.isBusy
                    ? null
                    : () async {
                        await widget.updater.skipCurrentVersion();
                        if (context.mounted) popRouteOnce(context);
                      },
                child: Text(
                  context.tr('Skip this version'),
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
              ),
              TextButton(
                onPressed: state.isBusy
                    ? null
                    : () {
                        widget.updater.dismissBanner();
                        popRouteOnce(context);
                      },
                child: Text(context.tr('Later')),
              ),
              _buildPrimaryAction(context, state, openInBrowser),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPrimaryAction(
    BuildContext context,
    AppUpdateState state,
    bool openInBrowser,
  ) {
    final scheme = Theme.of(context).colorScheme;
    if (state.isDownloading) {
      return FilledButton(
        onPressed: widget.updater.cancelDownload,
        style: FilledButton.styleFrom(
          backgroundColor: scheme.secondaryContainer,
          foregroundColor: scheme.onSecondaryContainer,
          shape: ExpressiveShape.border(ExpressiveShape.medium),
        ),
        child: _StableActionLabel(active: context.tr('Cancel'), other: context.tr('Update')),
      );
    }

    if (state.isVerifying || state.isApplying) {
      return FilledButton(
        onPressed: null,
        style: FilledButton.styleFrom(
          shape: ExpressiveShape.border(ExpressiveShape.medium),
        ),
        child: Text(state.isVerifying ? context.tr('Verifying…') : context.tr('Installing…')),
      );
    }

    if (openInBrowser) {
      return FilledButton.icon(
        onPressed: () => unawaited(_onPrimaryPressed(state)),
        style: FilledButton.styleFrom(
          shape: ExpressiveShape.border(ExpressiveShape.medium),
        ),
        icon: const Icon(Symbols.open_in_new_rounded, size: 16),
        label: Text(context.tr('Open release page')),
      );
    }

    final actionLabel = state.phase == AppUpdatePhase.error
        ? context.tr('Retry')
        : context.tr('Update');
    return FilledButton(
      onPressed: state.hasUpdate
          ? () => unawaited(_onPrimaryPressed(state))
          : null,
      style: FilledButton.styleFrom(
        shape: ExpressiveShape.border(ExpressiveShape.medium),
      ),
      child: _StableActionLabel(active: actionLabel, other: context.tr('Cancel')),
    );
  }
}

class _MetaBadge extends StatelessWidget {
  const _MetaBadge({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: scheme.onSurfaceVariant),
          const SizedBox(width: 5),
          Text(
            label,
            style: textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _ProgressBlock extends StatelessWidget {
  const _ProgressBlock({required this.state, required this.reduceMotion});

  final AppUpdateState state;
  final bool reduceMotion;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final progress = state.isDownloading ? state.progress : null;
    final indicatorValue = progress ?? (reduceMotion ? 0.5 : null);

    final rightLabel = switch (state.phase) {
      AppUpdatePhase.downloading when progress != null =>
        '${formatByteSize(state.receivedBytes)} / '
            '${formatByteSize(state.totalBytes)} · '
            '${(progress * 100).round()}%',
      AppUpdatePhase.downloading when state.receivedBytes > 0 =>
        formatByteSize(state.receivedBytes),
      AppUpdatePhase.verifying => 'SHA-256',
      AppUpdatePhase.applying => context.tr('Restarting'),
      _ => '',
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: ExpressiveShape.radius(ExpressiveShape.extraSmall),
          child: LinearProgressIndicator(
            value: indicatorValue,
            minHeight: 6,
            backgroundColor: scheme.surfaceContainerHighest,
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: Text(
                state.stageMessage.isNotEmpty
                    ? context.tr(state.stageMessage)
                    : context.tr('Working…'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            if (rightLabel.isNotEmpty) ...[
              const SizedBox(width: ExpressiveSpacing.small),
              Text(
                rightLabel,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

class _StableActionLabel extends StatelessWidget {
  const _StableActionLabel({required this.active, required this.other});

  final String active;
  final String other;

  static double _measureWidth(
    String text,
    TextStyle style,
    TextDirection direction,
    TextScaler scaler,
    Locale? locale,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: direction,
      textScaler: scaler,
      locale: locale,
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style;
    final direction = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.maybeLocaleOf(context);
    final minWidth = math.max(
      _measureWidth(active, style, direction, scaler, locale),
      _measureWidth(other, style, direction, scaler, locale),
    );
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: minWidth),
      child: Text(active, textAlign: TextAlign.center),
    );
  }
}
