import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';

import 'badges.dart';

List<SidecarStatusItem> matchSidecars(AgyController ctrl, PluginItem plugin) {
  final ids = {for (final s in plugin.sidecars) s.sidecarId};
  final prefix = '${plugin.effectiveDirName}/';
  final namePrefix = '${plugin.name}/';
  return ctrl.sidecarItems.where((s) {
    if (plugin.path.isNotEmpty && s.pluginPath == plugin.path) return true;
    if (s.pluginPath.isNotEmpty &&
        plugin.path.isNotEmpty &&
        s.pluginPath != plugin.path) {
      return false;
    }
    if (ids.contains(s.sidecarId)) return true;
    if (s.pluginPath.isNotEmpty && s.pluginPath != plugin.path) return false;
    return s.sidecarId.startsWith(prefix) || s.sidecarId.startsWith(namePrefix);
  }).toList();
}

Widget buildSidecarsSection(
  BuildContext context,
  AgyController ctrl,
  PluginItem plugin,
  List<SidecarStatusItem> liveSidecars, {
  required void Function(String, String)? onOpenSidecar,
  required ValueChanged<SidecarStatusItem> showLogs,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  final entries = liveSidecars.isNotEmpty
      ? liveSidecars
      : [
          for (final s in plugin.sidecars)
            SidecarStatusItem(
              sidecarId: s.sidecarId,
              displayName: s.effectiveDisplayName,
              description: s.description,
              status: s.disabled ? 'STOPPED' : 'UNSPECIFIED',
              hasWebUi: s.hasWebUi,
              enabled: !s.disabled,
              views: s.views,
            ),
        ];

  return ExpressiveGroup(
    outerCorner: 8,
    children: [
      for (final sidecar in entries)
        ExpressiveGroupTile(
          color: scheme.surfaceContainerLow,
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        sidecar.effectiveDisplayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      BadgeChip(
                        context.tr(sidecar.shortStatus),
                        background: sidecar.isRunning
                            ? scheme.primaryContainer
                            : (sidecar.isErrored
                                  ? scheme.errorContainer
                                  : scheme.surfaceContainerHigh),
                        foreground: sidecar.isRunning
                            ? scheme.onPrimaryContainer
                            : (sidecar.isErrored
                                  ? scheme.onErrorContainer
                                  : scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    children: [
                      if (onOpenSidecar != null && sidecar.hasWebUi)
                        FilledButton.tonal(
                          onPressed: () {
                            final view =
                                sidecar.views
                                    .where((v) => v.isAuxPane)
                                    .firstOrNull
                                    ?.path ??
                                '/';
                            onOpenSidecar(sidecar.sidecarId, view);
                          },
                          child: Text(context.tr('Open Panel')),
                        ),
                      if (sidecar.resolvedViewUrl() != null)
                        TextButton(
                          onPressed: () => unawaited(
                            ctrl.openExternalPluginUrl(
                              sidecar.resolvedViewUrl()!,
                            ),
                          ),
                          child: Text(context.tr('Web UI')),
                        ),
                      TextButton(
                        onPressed:
                            !ctrl.serverStatus.isRunning ||
                                ctrl.isSidecarBusy(sidecar.sidecarId)
                            ? null
                            : () => unawaited(
                                ctrl.manageSidecar(
                                  sidecar.sidecarId,
                                  'SIDECAR_ACTION_RESTART',
                                ),
                              ),
                        child: Text(context.tr('Restart')),
                      ),
                      TextButton(
                        onPressed: () => showLogs(sidecar),
                        child: Text(context.tr('Logs')),
                      ),
                    ],
                  ),
                ],
              ),
              if (sidecar.description.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  sidecar.description,
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              if (sidecar.lastError.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  sidecar.lastError,
                  style: textTheme.bodySmall?.copyWith(color: scheme.error),
                ),
              ],
            ],
          ),
        ),
    ],
  );
}
