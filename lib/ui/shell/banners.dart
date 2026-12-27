import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/strings.dart';
import '../../core/agy_controller.dart';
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
                  icon: Icons.downloading_rounded,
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
                  icon: Icons.error_outline_rounded,
                  message: context.tr(error),
                  title: context.tr('Error details'),
                  onDismiss: ctrl.clearError,
                )
              : appUpdateState.showErrorBanner
              ? _ShellMessageBanner(
                  key: const ValueKey('shell_app_update_error_banner'),
                  color: scheme.error,
                  icon: Icons.error_outline_rounded,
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
              : ctrl.inAppNotice != null
              ? _ShellMessageBanner(
                  color: scheme.primary,
                  icon: Icons.notifications_active_outlined,
                  message: context.tr(ctrl.inAppNotice!),
                  title: context.tr('Notice details'),
                  onDismiss: ctrl.clearInAppNotice,
                )
              : ctrl.appUpdater.shouldShowBanner && appUpdateLatest.isNotEmpty
              ? Padding(
                  key: const ValueKey('shell_app_update_banner'),
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.primary,
                    icon: Icons.system_update_rounded,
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
                          icon: const Icon(Icons.close_rounded, size: 18),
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
                    icon: Icons.system_update_alt_rounded,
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
    this.extraAction,
    this.onDismiss,
    this.progress,
  });

  final Color color;
  final IconData icon;
  final String message;
  final String title;
  final Widget? extraAction;
  final VoidCallback? onDismiss;
  final Widget? progress;

  @override
  Widget build(BuildContext context) => Padding(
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
            onPressed: () => Clipboard.setData(ClipboardData(text: message)),
            child: Text(context.tr('Copy')),
          ),
          TextButton(
            onPressed: () => showManagedDialog<void>(
              context: context,
              builder: (context) => AlertDialog(
                scrollable: true,
                title: Text(title),
                content: SelectableText(message),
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
