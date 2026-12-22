import 'dart:async';

import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';

import 'badges.dart';

Widget buildPermissionsSection(
  BuildContext context,
  AgyController ctrl,
  List<PluginPermissionGrantInfo> grants, {
  required bool loadingGrants,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  if (loadingGrants && grants.isEmpty) {
    return ExpressiveCard(
      corner: 10,
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.all(12),
      child: const LinearProgressIndicator(),
    );
  }
  return ExpressiveGroup(
    outerCorner: 8,
    children: [
      for (final grant in grants)
        ExpressiveGroupTile(
          color: scheme.surfaceContainerLow,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        grant.actionLabel.isNotEmpty
                            ? grant.actionLabel
                            : (grant.description.isNotEmpty
                                  ? grant.description
                                  : grant.grant),
                        style: textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 6),
                      BadgeChip(
                        grant.shortScope,
                        background: scheme.surfaceContainerHigh,
                        foreground: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                  if (grant.resourceName.isNotEmpty)
                    Text(
                      grant.resourceName,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
              TextButton(
                onPressed: () =>
                    unawaited(ctrl.revokePluginPermissionGrant(grant)),
                child: Text('Revoke', style: TextStyle(color: scheme.error)),
              ),
            ],
          ),
        ),
    ],
  );
}
