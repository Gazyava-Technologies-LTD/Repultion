import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/dialog_lifecycle.dart';

import 'badges.dart';

Future<void> _confirmRevokeGrant(
  BuildContext context,
  AgyController ctrl,
  PluginPermissionGrantInfo grant,
) async {
  final label = grant.actionLabel.isNotEmpty
      ? grant.actionLabel
      : (grant.description.isNotEmpty ? grant.description : grant.grant);
  var submitted = false;
  final confirmed = await showManagedDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: Text(ctx.tr('Revoke permission?')),
        content: Text(
          ctx.tr('Revoke "{0}"{1}?', [label, grant.resourceName.isNotEmpty ? ctx.tr(' for {0}', [grant.resourceName]) : '']),
        ),
        actions: [
          TextButton(
            onPressed: submitted ? null : () => popRouteOnce(ctx, false),
            child: Text(ctx.tr('Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: submitted
                ? null
                : () {
                    setState(() => submitted = true);
                    popRouteOnce(ctx, true);
                  },
            child: Text(ctx.tr('Revoke')),
          ),
        ],
      ),
    ),
  );
  if (confirmed != true || !context.mounted) return;
  await ctrl.revokePluginPermissionGrant(grant);
}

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
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        grant.actionLabel.isNotEmpty
                            ? grant.actionLabel
                            : (grant.description.isNotEmpty
                                  ? grant.description
                                  : grant.grant),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      BadgeChip(
                        context.tr(grant.shortScope),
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
                onPressed:
                    !ctrl.serverStatus.isRunning ||
                        ctrl.isPluginPermissionGrantRevoking(grant)
                    ? null
                    : () => unawaited(
                        _confirmRevokeGrant(context, ctrl, grant),
                      ),
                child: Text(context.tr('Revoke'), style: TextStyle(color: scheme.error)),
              ),
            ],
          ),
        ),
    ],
  );
}
