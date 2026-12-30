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
