import 'package:flutter/services.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart';
import '../../widgets/dialog_lifecycle.dart';

import 'controls.dart';
import 'diagnostics.dart';

Widget buildShortcutsPage(BuildContext context, AgyController ctrl) {
  final scheme = Theme.of(context).colorScheme;
  final ctrlEnter = ctrl.settings.sendKeyMode == 'ctrl_enter';
  final rows = [
    (context.tr('Command palette'), 'Ctrl + K'),
    (context.tr('New conversation'), 'Ctrl + N'),
    (context.tr('New window'), 'Ctrl + Shift + N'),
    (context.tr('Settings'), 'Ctrl + ,'),
    (context.tr('Toggle sidebar'), 'Ctrl + B'),
    (context.tr('Toggle inspector'), r'Ctrl + \'),
    (context.tr('Terminal'), 'Ctrl + J'),
    (context.tr('Overview'), 'Ctrl + Shift + O'),
    (context.tr('Find in chat or editor'), 'Ctrl + F'),
    (context.tr('Save in editor'), 'Ctrl + S'),
    (context.tr('Send message'), ctrlEnter ? 'Ctrl + Enter' : 'Enter'),
    (context.tr('Insert new line'), ctrlEnter ? 'Enter' : 'Shift + Enter'),
    (context.tr('Close settings / return to chat'), 'Esc'),
    (context.tr('Slash commands'), '/'),
    (context.tr('Mention file or folder'), '@'),
  ];
  return pageShell(
    context,
    page: SettingsPageId.shortcuts,
    title: context.tr('Shortcuts'),
    subtitle: context.tr('Keyboard shortcuts across Repultion.'),
    children: [
      SettingsGroup(
        children: [
          for (final r in rows)
            SettingsTile(
              child: settingsActionRow(
                label: Text(r.$1, style: Theme.of(context).textTheme.bodyMedium),
                action: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    r.$2,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                          fontFamily: kCodeFontFamily,
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ],
  );
}

Widget buildNotificationsPage(BuildContext context, AgyController ctrl) {
  final settings = ctrl.settings;
  final gus = ctrl.geminiUserSettings;
  return pageShell(
    context,
    page: SettingsPageId.notifications,
    title: context.tr('Notifications'),
    subtitle: context.tr('Choose when Repultion alerts you.'),
    children: [
      SettingsGroup(
        children: [
          switchTile(
            context,
            title: context.tr('Agent completed task'),
            subtitle: context.tr('Alert when an active agent run finishes responding.'),
            value: settings.notifyTaskComplete,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(notifyTaskComplete: v),
            ),
          ),
          switchTile(
            context,
            title: context.tr('Permission & question prompts'),
            subtitle: context.tr('Alert when the agent is waiting for your confirmation.'),
            value: settings.notifyPermissionPrompt,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(notifyPermissionPrompt: v),
            ),
          ),
          switchTile(
            context,
            title: context.tr('Notification sounds'),
            subtitle: context.tr(
              'Play Antigravity notification sounds for alerts (synced with config.json).',
            ),
            value: settings.notifySound,
            onChanged: (v) {
              ctrl.updateClientSettings(settings.copyWith(notifySound: v));
              ctrl.updateGeminiUserSettings(
                gus.copyWith(enableSoundsForSpecialEvents: v),
              );
            },
          ),
          SettingsTile(
            child: settingsActionRow(
              label: Text(
                context.tr('Test alerts & sound'),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              action: FilledButton.tonal(
                onPressed: ctrl.triggerTestNotification,
                child: Text(context.tr('Test')),
              ),
            ),
          ),
        ],
      ),
    ],
  );
}

Widget buildModelsPage(BuildContext context, AgyController ctrl) {
  final scheme = Theme.of(context).colorScheme;
  final groups = ModelFamilyGroup.fromModels(ctrl.models);
  final selected = ctrl.defaultSelectedModelOption;

  return pageShell(
    context,
    page: SettingsPageId.models,
    title: context.tr('Models'),
    subtitle: context.tr('Inspect live quota usage and choose your default model.'),
    children: [
      if (ctrl.quotaGroups.isNotEmpty) ...[
        SettingsHeading(context.tr('Usage & Quotas')),
        SettingsGroup(
          children: [
            for (final qg in ctrl.quotaGroups)
              SettingsTile(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      qg.displayName,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                    const SizedBox(height: 8),
                    for (final b in qg.buckets) ...[
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              context.tr(b.shortWindowLabel),
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          Text(
                            context.tr('{0}% left', [(b.remainingFraction * 100).round()]),
                            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(5),
                        child: LinearProgressIndicator(
                          value: b.remainingFraction.clamp(0.0, 1.0),
                          minHeight: 5,
                          backgroundColor: scheme.surfaceContainerHighest,
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ],
      SettingsHeading(context.tr('Available Models ({0})', [ctrl.models.length])),
      if (groups.isEmpty)
        ExpressiveCard(
          color: Colors.transparent,
          corner: 10,
          padding: const EdgeInsets.all(12),
          child: Text(
            context.tr('No models loaded from language_server yet.'),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
          ),
        )
      else
        SettingsGroup(
          children: [
            for (final g in groups)
              SettingsTile(
                color: selected?.familyName == g.familyName
                    ? scheme.secondaryContainer.withValues(alpha: 0.55)
                    : Colors.transparent,
                onTap: () => ctrl.selectDefaultModel(g.defaultVariant),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            g.familyName,
                            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          if (g.variants.length > 1)
                            Text(
                              g.variants
                                  .map((v) => v.variantLabel)
                                  .where((s) => s.isNotEmpty)
                                  .join(' • '),
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                  ),
                            ),
                        ],
                      ),
                    ),
                    if (selected?.familyName == g.familyName)
                      Icon(Symbols.check_rounded, size: 17, color: scheme.primary),
                  ],
                ),
              ),
          ],
        ),
      ExpressiveSectionHeader(
        context.tr('Custom Models'),
        trailing: FilledButton.tonalIcon(
          key: const ValueKey('add_custom_model_button'),
          onPressed: () => _showCustomModelDialog(context, ctrl),
          icon: const Icon(Symbols.add_rounded, size: 16),
          label: Text(context.tr('Add custom model')),
        ),
      ),
      if (ctrl.uiPreferencesReadFailed)
        ExpressiveCard(
          key: const ValueKey('ui_prefs_corrupted_banner'),
          color: scheme.errorContainer.withValues(alpha: 0.45),
          corner: 10,
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Icon(
                Symbols.warning_rounded,
                size: 18,
                color: scheme.error,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  context.tr(
                    'UI preferences file could not be read. Saving custom models is disabled until preferences are reset (a backup copy is kept).',
                  ),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onErrorContainer,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                key: const ValueKey('reset_ui_prefs_button'),
                onPressed: ctrl.resetCorruptedUiPreferences,
                child: Text(context.tr('Reset preferences')),
              ),
            ],
          ),
        ),
      if (ctrl.customModels.isEmpty)
        ExpressiveCard(
          color: Colors.transparent,
          corner: 10,
          padding: const EdgeInsets.all(12),
          child: Text(
            context.tr('No custom models configured yet.'),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        )
      else
        SettingsGroup(
          children: [
            for (final cm in ctrl.customModels)
              SettingsTile(
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            cm.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          Text(
                            cm.baseModelId.isNotEmpty
                                ? '${cm.modelName} · ${cm.baseModelId}'
                                : cm.modelName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: context.tr('Edit'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _showCustomModelDialog(
                        context,
                        ctrl,
                        existing: cm,
                      ),
                      icon: const Icon(Symbols.edit_rounded, size: 16),
                    ),
                    IconButton(
                      tooltip: context.tr('Remove custom model'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => ctrl.removeCustomModel(cm.label),
                      icon: Icon(
                        Symbols.delete_rounded,
                        size: 16,
                        color: scheme.error,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
    ],
  );
}

Future<void> _showCustomModelDialog(
  BuildContext context,
  AgyController ctrl, {
  CustomModelConfig? existing,
}) async {
  final labelCtrl = TextEditingController(text: existing?.label ?? '');
  final modelNameCtrl = TextEditingController(text: existing?.modelName ?? '');
  final baseIdCtrl = TextEditingController(text: existing?.baseModelId ?? '');
  try {
    final saved = await showManagedDialog<CustomModelConfig>(
      context: context,
      builder: (dialogCtx) {
        String? validationError;
        return StatefulBuilder(
          builder: (dialogCtx, setDialogState) => AlertDialog(
            title: Text(
              existing == null
                  ? dialogCtx.tr('Add custom model')
                  : dialogCtx.tr('Edit custom model'),
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    key: const ValueKey('custom_model_label_field'),
                    controller: labelCtrl,
                    onChanged: (_) {
                      if (validationError != null) {
                        setDialogState(() => validationError = null);
                      }
                    },
                    decoration: InputDecoration(
                      labelText: dialogCtx.tr('Display name'),
                      hintText: 'My Custom Model',
                      errorText: validationError,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    key: const ValueKey('custom_model_name_field'),
                    controller: modelNameCtrl,
                    decoration: InputDecoration(
                      labelText: dialogCtx.tr('Model name'),
                      hintText: 'gemini-custom-preview',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    key: const ValueKey('custom_model_base_field'),
                    controller: baseIdCtrl,
                    decoration: InputDecoration(
                      labelText: dialogCtx.tr('Base model (optional)'),
                      hintText: ctrl.models.isNotEmpty
                          ? ctrl.models.first.id
                          : '',
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogCtx).pop(),
                child: Text(dialogCtx.tr('Cancel')),
              ),
              FilledButton(
                key: const ValueKey('custom_model_save_button'),
                onPressed: () {
                  final label = labelCtrl.text.trim();
                  final name = modelNameCtrl.text.trim();
                  if (label.isEmpty || name.isEmpty) return;
                  final duplicate = ctrl.customModels.any(
                    (c) =>
                        c.label == label &&
                        (existing == null || c.label != existing.label),
                  );
                  if (duplicate) {
                    setDialogState(
                      () => validationError = dialogCtx.tr(
                        'A custom model with this name already exists.',
                      ),
                    );
                    return;
                  }
                  final candidate = CustomModelConfig(
                    label: label,
                    modelName: name,
                    baseModelId: baseIdCtrl.text.trim(),
                    thinkingLevel: existing?.thinkingLevel ?? '',
                  );
                  if (!ctrl.saveCustomModel(
                    candidate,
                    oldLabel: existing?.label,
                  )) {
                    setDialogState(
                      () => validationError =
                          ctrl.lastError ??
                          dialogCtx.tr('Failed to save custom model.'),
                    );
                    return;
                  }
                  Navigator.of(dialogCtx).pop(candidate);
                },
                child: Text(dialogCtx.tr('Save')),
              ),
            ],
          ),
        );
      },
    );
    if (saved != null) {
      // Saved inside dialog before closing so failed writes keep the dialog open.
    }
  } finally {
    labelCtrl.dispose();
    modelNameCtrl.dispose();
    baseIdCtrl.dispose();
  }
}

Widget buildEnvironmentPage(BuildContext context, AgyController ctrl) {
  final unavailableReason = ctrl.cloudUnavailableReason?.trim();
  final hasUnavailable =
      unavailableReason != null && unavailableReason.isNotEmpty;
  final capsuleCount = ctrl.cloudEnvironments.where((e) => e.isCapsule).length;
  final backendSubtitle = !ctrl.serverStatus.isRunning
      ? context.tr('Start language_server to check Cloud availability.')
      : (hasUnavailable
            ? unavailableReason
            : (ctrl.cloudEnvironments.isNotEmpty
                  ? context.tr('Ready: {0}', [
                      ctrl.cloudEnvironments
                          .map((e) => e.displayLabel)
                          .join(', '),
                    ])
                  : context.tr('Ready: Antigravity Cloud (ACE on-demand)')));
  final targetSubtitle = hasUnavailable
      ? unavailableReason
      : (capsuleCount > 0
            ? context.tr('{0} Capsule environment(s) + ACE Cloud ready.', [
                capsuleCount,
              ])
            : context.tr(
                'Local machine or Antigravity Cloud sandbox (ACE on-demand).',
              ));
  return pageShell(
    context,
    page: SettingsPageId.environment,
    title: context.tr('Environment'),
    subtitle: context.tr('Execution targets, Cloud availability, and language_server diagnostics.'),
    children: [
      SettingsHeading(context.tr('Default Execution Target')),
      SettingsGroup(
        children: [
          settingTile(
            context,
            title: context.tr('New conversations run on'),
            subtitle: targetSubtitle,
            action: choiceGroup(
              context,
              options: [
                ('local', context.tr('This Computer')),
                ('cloud', context.tr('Cloud')),
              ],
              selected: ctrl.executionMode,
              onSelected: ctrl.setExecutionMode,
            ),
          ),
          settingTile(
            context,
            title: context.tr('Cloud sandbox backend'),
            subtitle: backendSubtitle,
            action: TextButton(
              onPressed: ctrl.serverStatus.isRunning
                  ? ctrl.refreshCloudEnvironments
                  : null,
              child: Text(context.tr('Re-check')),
            ),
          ),
        ],
      ),
      SettingsHeading(
        context.tr('Language Server Logs ({0})', [ctrl.logs.length]),
        action: Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            OutlinedButton.icon(
              onPressed: ctrl.serverStatus.isRunning
                  ? () async {
                      final uri = await ctrl.createDebugBundle();
                      if (!context.mounted) return;
                      if (uri != null && uri.isNotEmpty) {
                        await Clipboard.setData(ClipboardData(text: uri));
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              context.tr('Debug bundle created: {0}', [uri]),
                            ),
                            duration: const Duration(seconds: 3),
                          ),
                        );
                      } else if (ctrl.lastError != null) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(ctrl.lastError!),
                            duration: const Duration(seconds: 3),
                          ),
                        );
                      }
                    }
                  : null,
              icon: const Icon(Symbols.bug_report_rounded, size: 16),
              label: Text(context.tr('Create Debug Bundle')),
            ),
            FilledButton.tonalIcon(
              onPressed: () => exportSupportLogs(context, ctrl),
              icon: const Icon(Symbols.download_rounded, size: 16),
              label: Text(
                context.tr('Download Logs for Support'),
                textAlign: TextAlign.center,
              ),
            ),
          ],
        ),
      ),
      logsCard(context, ctrl, SettingsPageId.environment),
    ],
  );
}

Widget buildBrowserPage(BuildContext context, AgyController ctrl) {
  final gus = ctrl.geminiUserSettings;
  return pageShell(
    context,
    page: SettingsPageId.browser,
    title: context.tr('Browser & Billing'),
    subtitle: context.tr('Real standalone backend flags stored in ~/.gemini/config/config.json.'),
    children: [
      SettingsGroup(
        children: [
          switchTile(
            context,
            title: context.tr('Use AI Credits'),
            subtitle:
                context.tr('Allow overage usage with Google AI Credits when plan quota is exhausted.'),
            value: gus.useAiCredits,
            onChanged: (v) => ctrl.updateGeminiUserSettings(
              gus.copyWith(useAiCredits: v),
            ),
          ),
          SettingsTile(
            child: settingLabel(
              context,
              context.tr('Browser subagent'),
              context.tr('Managed directly by language_server. Use /browser in chat or install the Chrome DevTools plugin under Plugins.'),
            ),
          ),
        ],
      ),
    ],
  );
}
