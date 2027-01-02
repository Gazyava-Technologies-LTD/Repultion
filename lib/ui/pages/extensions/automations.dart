import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart';
import '../../widgets/dialog_lifecycle.dart';

import 'controls.dart';

// Numeric five-field cron: wildcard, number, inclusive range and optional
// positive step, with comma-separated entries. Sunday can be 0 or 7.
final _cronItemPattern = RegExp(r'^(\*|\d+(?:-\d+)?)(?:/(\d+))?$');

bool _isValidFiveFieldCron(String raw) {
  final fields = raw.trim().split(RegExp(r'\s+'));
  const bounds = [(0, 59), (0, 23), (1, 31), (1, 12), (0, 7)];
  if (fields.length != bounds.length) return false;

  for (var i = 0; i < fields.length; i++) {
    final (min, max) = bounds[i];
    for (final item in fields[i].split(',')) {
      final match = _cronItemPattern.firstMatch(item);
      if (match == null) return false;
      final step = match.group(2);
      if (step != null && (int.tryParse(step) ?? 0) <= 0) return false;
      final base = match.group(1)!;
      if (base == '*') continue;
      final endpoints = base.split('-');
      final first = int.tryParse(endpoints.first);
      final last = int.tryParse(endpoints.last);
      if (first == null ||
          last == null ||
          first < min ||
          last > max ||
          first > last) {
        return false;
      }
    }
  }
  return true;
}

Future<void> _createAutomationDialog(
  VoidCallback onBackToChat,
  BuildContext context,
  AgyController ctrl,
) async {
  final cronCtrl = TextEditingController(text: '0 9 * * 1-5');
  final promptCtrl = TextEditingController();
  String? validationError;
  final created = await showManagedDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: Text(ctx.tr('New Scheduled Automation')),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: cronCtrl,
                decoration: agyFieldDecoration(
                  ctx,
                  labelText: ctx.tr('Cron schedule (5-field)'),
                  hintText: '0 9 * * 1-5',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: promptCtrl,
                maxLines: 3,
                decoration: agyFieldDecoration(
                  ctx,
                  labelText: ctx.tr('Prompt / instruction'),
                  hintText: ctx.tr('Summarize open PRs and send a brief report.'),
                ),
              ),
              if (validationError != null) ...[
                const SizedBox(height: 8),
                Text(
                  validationError!,
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(ctx, false),
            child: Text(ctx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () {
              final cron = cronCtrl.text.trim();
              final prompt = promptCtrl.text.trim();
              if (!_isValidFiveFieldCron(cron)) {
                setState(
                  () => validationError =
                      ctx.tr('Enter a valid 5-field cron expression (e.g. 0 9 * * 1-5).'),
                );
                return;
              }
              if (prompt.isEmpty) {
                setState(() => validationError = ctx.tr('Enter a prompt.'));
                return;
              }
              popRouteOnce(ctx, true);
            },
            child: Text(ctx.tr('Create via /schedule')),
          ),
        ],
      ),
    ),
  );
  final cron = cronCtrl.text.trim();
  final prompt = promptCtrl.text.trim();
  cronCtrl.dispose();
  promptCtrl.dispose();
  if (context.mounted &&
      created == true &&
      _isValidFiveFieldCron(cron) &&
      prompt.isNotEmpty) {
    onBackToChat();
    final normalizedCron = cron.split(RegExp(r'\s+')).join(' ');
    await ctrl.sendMessage('/schedule $normalizedCron $prompt');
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
      title: Text(ctx.tr('{0} logs', [sidecar.effectiveDisplayName])),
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
            ? Center(child: Text(ctx.tr('No logs recorded yet.')))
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
          child: Text(ctx.tr('Close')),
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
        context.tr('Scheduled Triggers ({0})', [ctrl.triggers.length]),
        icon: Symbols.schedule_rounded,
        trailing: FilledButton.tonalIcon(
          onPressed: ctrl.serverStatus.isRunning
              ? () => _createAutomationDialog(onBackToChat, context, ctrl)
              : null,
          icon: const Icon(Symbols.add_rounded, size: 16),
          label: Text(context.tr('New')),
        ),
      ),
      if (ctrl.triggers.isEmpty)
        ExpressiveCard(
          corner: 8,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          color: scheme.surfaceContainerLow,
          child: Text(
            context.tr('No scheduled triggers configured. Click "New" to create one via /schedule.'),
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
                                context.tr('Trigger'),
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
                  ],
                ),
              ),
          ],
        ),
      ExtensionsSectionHeader(
        context.tr('Sidecars ({0})', [ctrl.sidecars.length]),
        icon: Symbols.memory_rounded,
      ),
      if (sidecarItems.isEmpty && ctrl.sidecars.isEmpty)
        ExpressiveCard(
          corner: 8,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          color: scheme.surfaceContainerLow,
          child: Text(
            context.tr('No active sidecars.'),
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
                key: ValueKey('sidecar_card_${s.sidecarId}'),
                color: scheme.surfaceContainerLow,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: SizedBox(
                  width: double.infinity,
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
                                s.effectiveDisplayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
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
                                  context.tr(s.shortStatus),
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
                              child: Text(context.tr('Open Panel')),
                            ),
                          if (s.resolvedViewUrl() != null)
                            TextButton(
                              onPressed: () => unawaited(
                                ctrl.openExternalPluginUrl(
                                  s.resolvedViewUrl()!,
                                ),
                              ),
                              child: Text(context.tr('Web UI')),
                            ),
                          TextButton(
                            onPressed:
                                !ctrl.serverStatus.isRunning ||
                                    ctrl.isSidecarBusy(s.sidecarId)
                                ? null
                                : () => unawaited(
                                    ctrl.manageSidecar(
                                      s.sidecarId,
                                      'SIDECAR_ACTION_RESTART',
                                    ),
                                  ),
                            child: Text(context.tr('Restart')),
                          ),
                          TextButton(
                            onPressed: () => _showSidecarLogs(context, ctrl, s),
                            child: Text(context.tr('Logs')),
                          ),
                        ],
                      ),
                    ],
                  ),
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
                  '${s['name'] ?? s['id'] ?? context.tr('Sidecar')} — ${s['status'] ?? ''}',
                  style: textTheme.bodyMedium,
                ),
              ),
          ],
        ),
    ],
  );
}
