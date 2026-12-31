import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/strings.dart';
import '../../core/agy_controller.dart';
import '../../core/models/verification.dart';
import '../design/design.dart';
import '../widgets/agy_animated_size.dart';
import '../widgets/app_update_dialog.dart';
import '../widgets/dialog_lifecycle.dart';
import 'navigation.dart';

class ShellBanner extends StatelessWidget {
  const ShellBanner(this.ctrl, {super.key});

  final AgyController ctrl;

  static bool _showsBackendInstall(AgyController ctrl) =>
      ctrl.applyingBackendUpdate && ctrl.backendInstallStage.isNotEmpty;

  static String? visibleError(AgyController ctrl) =>
      _showsBackendInstall(ctrl) ? null : ctrl.lastError;

  static VoidCallback? _resolveOpenSettings(BuildContext context) {
    VoidCallback? resolved;
    context.visitAncestorElements((element) {
      if (element is StatefulElement) {
        if (element.state case final ShellNavigation nav) {
          resolved = () {
            if (element.mounted) unawaited(nav.openSettings());
          };
          return false;
        }
      }
      return true;
    });
    return resolved;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: ctrl.appUpdater,
      builder: (context, _) {
        final appUpdateState = ctrl.appUpdater.state;
        final appUpdateLatest = appUpdateState.result?.latestVersion ?? '';
        final error = visibleError(ctrl);
        final verification = error != null
            ? parseAccountVerificationRequired(fallbackText: error)
            : null;
        final openSettings = appUpdateState.showErrorBanner
            ? _resolveOpenSettings(context)
            : null;
        return AgyAnimatedSize(
          alignment: Alignment.topCenter,
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          child: _showsBackendInstall(ctrl)
              ? _ShellMessageBanner(
                  color: scheme.primary,
                  icon: Symbols.downloading_rounded,
                  message: context.tr(ctrl.backendInstallStage),
                  title: context.tr('Backend update'),
                  progress: SizedBox(
                    width: 120,
                    child: LinearProgressIndicator(
                      value: ctrl.backendInstallProgress,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                )
              : error != null
              ? _ShellMessageBanner(
                  color: scheme.error,
                  icon: verification != null
                      ? Symbols.verified_user_rounded
                      : Symbols.error_rounded,
                  message: verification != null
                      ? context.tr(
                          'Please verify your account to continue using Antigravity.',
                        )
                      : context.tr(error),
                  detailsText: verification != null ? error : null,
                  title: verification != null
                      ? context.tr('Verification required')
                      : context.tr('Error details'),
                  extraAction: verification != null
                      ? FilledButton.tonalIcon(
                          key: const ValueKey(
                            'shell_complete_verification_button',
                          ),
                          onPressed: () {
                            final uri = Uri.tryParse(
                              verification.validationUrl,
                            );
                            if (uri != null) {
                              unawaited(launchSafeExternalUri(uri));
                            }
                          },
                          icon: const Icon(
                            Symbols.open_in_new_rounded,
                            size: 15,
                          ),
                          label: Text(context.tr('Complete verification')),
                        )
                      : null,
                  onDismiss: ctrl.clearError,
                )
              : appUpdateState.showErrorBanner
              ? _ShellMessageBanner(
                  key: const ValueKey('shell_app_update_error_banner'),
                  color: scheme.error,
                  icon: Symbols.error_rounded,
                  message: context.tr(appUpdateState.errorMessage!),
                  title: context.tr('App update error'),
                  extraAction: openSettings != null
                      ? TextButton(
                          key: const ValueKey(
                            'shell_app_update_error_settings_button',
                          ),
                          onPressed: openSettings,
                          child: Text(context.tr('Settings')),
                        )
                      : null,
                  onDismiss: ctrl.appUpdater.dismissBanner,
                )
              : ctrl.appUpdater.shouldShowBanner && appUpdateLatest.isNotEmpty
              ? Padding(
                  key: const ValueKey('shell_app_update_banner'),
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.primary,
                    icon: Symbols.system_update_alt_rounded,
                    text: context.tr('Repultion v{0} is available', [appUpdateLatest]),
                    action: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        FilledButton.tonal(
                          key: const ValueKey('shell_app_update_button'),
                          onPressed: () =>
                              showAppUpdateDialog(context, ctrl.appUpdater),
                          child: Text(context.tr('Update')),
                        ),
                        const SizedBox(width: ExpressiveSpacing.extraSmall),
                        IconButton(
                          key: const ValueKey(
                            'shell_app_update_dismiss_button',
                          ),
                          tooltip: context.tr('Dismiss'),
                          onPressed: ctrl.appUpdater.dismissBanner,
                          icon: const Icon(Symbols.close_rounded, size: 18),
                        ),
                      ],
                    ),
                  ),
                )
              : ctrl.showBackendUpdateBanner
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.secondary,
                    icon: Symbols.system_update_alt_rounded,
                    text: ctrl.backendUpdateStatus.latestVersion.isNotEmpty
                        ? (ctrl.backendUpdateStatus.currentVersion.isNotEmpty
                              ? context.tr('Backend update available: {0} → {1}', [ctrl.backendUpdateStatus.currentVersion, ctrl.backendUpdateStatus.latestVersion])
                              : context.tr('Backend update available: {0}', [ctrl.backendUpdateStatus.latestVersion]))
                        : context.tr('A new Antigravity update is available.'),
                    action: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 216),
                      child: Wrap(
                        alignment: WrapAlignment.end,
                        spacing: ExpressiveSpacing.extraSmall,
                        children: [
                          FilledButton.tonal(
                            onPressed: ctrl.applyingBackendUpdate
                                ? null
                                : ctrl.applyBackendUpdate,
                            child: Text(
                              ctrl.applyingBackendUpdate
                                  ? (ctrl.backendInstallProgress != null
                                        ? '${(ctrl.backendInstallProgress! * 100).round()}%'
                                        : context.tr('Updating…'))
                                  : context.tr('Update LS'),
                            ),
                          ),
                          TextButton(
                            onPressed: ctrl.dismissBackendUpdateBanner,
                            child: Text(context.tr('Later')),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        );
      },
    );
  }
}

class _ShellMessageBanner extends StatelessWidget {
  const _ShellMessageBanner({
    super.key,
    required this.color,
    required this.icon,
    required this.message,
    required this.title,
    this.detailsText,
    this.extraAction,
    this.onDismiss,
    this.progress,
  });

  final Color color;
  final IconData icon;
  final String message;
  final String title;
  final String? detailsText;
  final Widget? extraAction;
  final VoidCallback? onDismiss;
  final Widget? progress;

  @override
  Widget build(BuildContext context) {
    final fullText = detailsText ?? message;
    return Padding(
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
    child: ExpressiveNotice(
      color: color,
      icon: icon,
      text: message,
      maxLines: 3,
      overflowAlignment: OverflowBarAlignment.end,
      action: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          ?progress,
          ?extraAction,
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: fullText)),
            child: Text(context.tr('Copy')),
          ),
          TextButton(
            onPressed: () => showManagedDialog<void>(
              context: context,
              builder: (context) => AlertDialog(
                scrollable: true,
                title: Text(title),
                content: SelectableText(fullText),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(context.tr('Close')),
                  ),
                ],
              ),
            ),
            child: Text(context.tr('Details')),
          ),
          if (onDismiss != null)
            TextButton(onPressed: onDismiss, child: Text(context.tr('Dismiss'))),
        ],
      ),
    ),
  );
  }
}

/// Floating bottom-right toast matching Antigravity 2.0's compact notification
/// viewport (no layout shift, no intrusive top Copy/Details/Dismiss bar).
class ShellNoticeToast extends StatelessWidget {
  const ShellNoticeToast(this.ctrl, {super.key});

  final AgyController ctrl;

  @override
  Widget build(BuildContext context) {
    final notice = ctrl.inAppNotice;
    if (notice == null || notice.isEmpty) {
      return const SizedBox.shrink();
    }
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Positioned(
      right: 16,
      bottom: 16,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Material(
          key: const ValueKey('shell_notice_toast'),
          color: scheme.surfaceContainerHigh,
          elevation: 6,
          shadowColor: Colors.black.withValues(alpha: 0.35),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(
              color: scheme.outlineVariant.withValues(alpha: 0.55),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 6, 9),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(
                  Symbols.notifications_none_rounded,
                  size: 16,
                  color: scheme.primary,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    notice,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurface,
                      height: 1.35,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: context.tr('Dismiss'),
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints: const BoxConstraints(),
                  onPressed: ctrl.clearInAppNotice,
                  icon: Icon(
                    Symbols.close_rounded,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
