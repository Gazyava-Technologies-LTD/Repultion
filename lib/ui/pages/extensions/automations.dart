import 'dart:async';

import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart';
import '../../widgets/dialog_lifecycle.dart';

import 'controls.dart';

Future<void> _createAutomationDialog(
  VoidCallback onBackToChat,
  BuildContext context,
  AgyController ctrl,
) async {
  final cronCtrl = TextEditingController(text: '0 9 * * 1-5');
  final promptCtrl = TextEditingController();
  final created = await showManagedDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('New Scheduled Automation'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: cronCtrl,
              decoration: agyFieldDecoration(
                ctx,
                labelText: 'Cron schedule (5-field)',
                hintText: '0 9 * * 1-5',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: promptCtrl,
              maxLines: 3,
              decoration: agyFieldDecoration(
                ctx,
                labelText: 'Prompt / instruction',
                hintText: 'Summarize open PRs and send a brief report.',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Create via /schedule'),
        ),
      ],
    ),
  );
  final cron = cronCtrl.text.trim();
  final prompt = promptCtrl.text.trim();
  cronCtrl.dispose();
  promptCtrl.dispose();
  if (context.mounted && created == true && prompt.isNotEmpty) {
    onBackToChat();
    await ctrl.sendMessage('/schedule $cron $prompt');
  }
}

Future<void> _showSidecarLogs(
  BuildContext context,
  AgyController ctrl,
  SidecarStatusItem sidecar,
) async {
  final logs = await ctrl.fetchSidecarLogs(sidecar.sidecarId);
  final error = ctrl.sidecarLogsErrorFor(sidecar.sidecarId);
  if (!context.mounted) return;
  await showManagedDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('${sidecar.effectiveDisplayName} logs'),
      content: SizedBox(
        width: 600,
        height: 360,
        child: error != null
            ? Center(
                child: Text(
                  error,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                ),
              )
            : logs.trim().isEmpty
            ? const Center(child: Text('No logs recorded yet.'))
            : SingleChildScrollView(
                child: SelectableText(
                  logs,
                  style: const TextStyle(
                    fontFamily: kCodeFontFamily,
                    fontSize: 12,
                    height: 1.4,
                  ),
                ),
              ),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('Close'),
        ),
      ],
    ),
  );
}

Widget buildAutomationList(
  BuildContext context,
  AgyController ctrl, {
  required VoidCallback onBackToChat,
  required void Function(String, String)? onOpenSidecar,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  final sidecarItems = ctrl.sidecarItems;

  return ListView(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
    children: [
      ExtensionsSectionHeader(
        'Scheduled Triggers (${ctrl.triggers.length})',
        icon: Icons.schedule_rounded,
        trailing: FilledButton.tonalIcon(
          onPressed: ctrl.serverStatus.isRunning
              ? () => _createAutomationDialog(onBackToChat, context, ctrl)
              : null,
          icon: const Icon(Icons.add_rounded, size: 16),
          label: const Text('New'),
        ),
      ),
      if (ctrl.triggers.isEmpty)
        ExpressiveCard(
          corner: 8,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          color: scheme.surfaceContainerLow,
          child: Text(
            'No scheduled triggers configured. Click "New" to create one via /schedule.',
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        )
      else
        ExpressiveGroup(
          outerCorner: 8,
          children: [
            for (final t in ctrl.triggers)
              ExpressiveGroupTile(
                color: scheme.surfaceContainerLow,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            t['name']?.toString() ??
                                t['id']?.toString() ??
                                'Trigger',
                            style: textTheme.titleSmall,
                          ),
                          if ((t['schedule']?.toString() ?? '').isNotEmpty)
                            Text(
                              t['schedule'].toString(),
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: ctrl.serverStatus.isRunning
                          ? () {
                              final prompt =
                                  t['prompt']?.toString() ??
                                  t['name']?.toString() ??
                                  '';
                              if (prompt.isNotEmpty) {
                                onBackToChat();
                                ctrl.sendMessage(prompt);
                              }
                            }
                          : null,
                      child: const Text('Run now'),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ExtensionsSectionHeader(
        'Sidecars (${ctrl.sidecars.length})',
        icon: Icons.memory_rounded,
      ),
      if (sidecarItems.isEmpty && ctrl.sidecars.isEmpty)
        ExpressiveCard(
          corner: 8,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          color: scheme.surfaceContainerLow,
          child: Text(
            'No active sidecars.',
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        )
      else if (sidecarItems.isNotEmpty)
        ExpressiveGroup(
          outerCorner: 8,
          children: [
            for (final s in sidecarItems)
              ExpressiveGroupTile(
                color: scheme.surfaceContainerLow,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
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
                              s.effectiveDisplayName,
                              style: textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: s.isRunning
                                    ? scheme.primaryContainer
                                    : (s.isErrored
                                          ? scheme.errorContainer
                                          : scheme.surfaceContainerHigh),
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Text(
                                s.shortStatus,
                                style: textTheme.labelSmall?.copyWith(
                                  color: s.isRunning
                                      ? scheme.onPrimaryContainer
                                      : (s.isErrored
                                            ? scheme.onErrorContainer
                                            : scheme.onSurfaceVariant),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (s.description.isNotEmpty)
                          Text(
                            s.description,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                    Wrap(
                      spacing: 4,
                      children: [
                        if (onOpenSidecar != null && s.hasWebUi)
                          FilledButton.tonal(
                            onPressed: () {
                              final view =
                                  s.views
                                      .where((v) => v.isAuxPane)
                                      .firstOrNull
                                      ?.path ??
                                  '/';
                              onOpenSidecar(s.sidecarId, view);
                            },
                            child: const Text('Open Panel'),
                          ),
                        if (s.resolvedViewUrl() != null)
                          TextButton(
                            onPressed: () => unawaited(
                              ctrl.openExternalPluginUrl(s.resolvedViewUrl()!),
                            ),
                            child: const Text('Web UI'),
                          ),
                        TextButton(
                          onPressed: () => unawaited(
                            ctrl.manageSidecar(
                              s.sidecarId,
                              'SIDECAR_ACTION_RESTART',
                            ),
                          ),
                          child: const Text('Restart'),
                        ),
                        TextButton(
                          onPressed: () => _showSidecarLogs(context, ctrl, s),
                          child: const Text('Logs'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        )
      else
        ExpressiveGroup(
          outerCorner: 8,
          children: [
            for (final s in ctrl.sidecars)
              ExpressiveGroupTile(
                color: scheme.surfaceContainerLow,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Text(
                  '${s['name'] ?? s['id'] ?? 'Sidecar'} — ${s['status'] ?? ''}',
                  style: textTheme.bodyMedium,
                ),
              ),
          ],
        ),
    ],
  );
}
