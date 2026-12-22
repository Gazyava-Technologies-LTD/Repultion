import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../widgets/agy_animated_size.dart';
import '../widgets/app_update_dialog.dart';

class ShellBanner extends StatelessWidget {
  const ShellBanner(this.ctrl, {super.key});

  final AgyController ctrl;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: ctrl.appUpdater,
      builder: (context, _) {
        final appUpdateState = ctrl.appUpdater.state;
        final appUpdateLatest = appUpdateState.result?.latestVersion ?? '';
        return AgyAnimatedSize(
          alignment: Alignment.topCenter,
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          child: ctrl.applyingBackendUpdate && ctrl.backendInstallStage.isNotEmpty
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.primary,
                    icon: Icons.downloading_rounded,
                    text: ctrl.backendInstallStage,
                    action: SizedBox(
                      width: 120,
                      child: LinearProgressIndicator(
                        value: ctrl.backendInstallProgress,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                )
              : ctrl.lastError != null
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.error,
                    icon: Icons.error_outline_rounded,
                    text: ctrl.lastError!,
                    action: TextButton(
                      onPressed: ctrl.clearError,
                      child: const Text('Dismiss'),
                    ),
                  ),
                )
              : ctrl.inAppNotice != null
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.primary,
                    icon: Icons.notifications_active_outlined,
                    text: ctrl.inAppNotice!,
                    action: TextButton(
                      onPressed: ctrl.clearInAppNotice,
                      child: const Text('Dismiss'),
                    ),
                  ),
                )
              : ctrl.appUpdater.shouldShowBanner && appUpdateLatest.isNotEmpty
              ? Padding(
                  key: const ValueKey('shell_app_update_banner'),
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                  child: ExpressiveNotice(
                    color: scheme.primary,
                    icon: Icons.system_update_rounded,
                    text: 'Repultion v$appUpdateLatest is available',
                    action: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        FilledButton.tonal(
                          key: const ValueKey('shell_app_update_button'),
                          onPressed: () =>
                              showAppUpdateDialog(context, ctrl.appUpdater),
                          child: const Text('Update'),
                        ),
                        const SizedBox(width: ExpressiveSpacing.extraSmall),
                        IconButton(
                          key: const ValueKey('shell_app_update_dismiss_button'),
                          tooltip: 'Dismiss',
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
                              ? 'Backend update available: ${ctrl.backendUpdateStatus.currentVersion} → ${ctrl.backendUpdateStatus.latestVersion}'
                              : 'Backend update available: ${ctrl.backendUpdateStatus.latestVersion}')
                        : 'A new Antigravity update is available.',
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
                                        : 'Updating…')
                                  : 'Update LS',
                            ),
                          ),
                          TextButton(
                            onPressed: ctrl.dismissBackendUpdateBanner,
                            child: const Text('Later'),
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
