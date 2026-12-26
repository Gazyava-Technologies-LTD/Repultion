import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart';

import 'controls.dart';
import 'diagnostics.dart';

Widget buildShortcutsPage(BuildContext context, AgyController ctrl) {
  final scheme = Theme.of(context).colorScheme;
  final ctrlEnter = ctrl.settings.sendKeyMode == 'ctrl_enter';
  final rows = [
    ('Command palette', 'Ctrl + K'),
    ('New conversation', 'Ctrl + N'),
    ('New window', 'Ctrl + Shift + N'),
    ('Settings', 'Ctrl + ,'),
    ('Toggle sidebar', 'Ctrl + B'),
    ('Toggle inspector', r'Ctrl + \'),
    ('Terminal', 'Ctrl + J'),
    ('Overview', 'Ctrl + Shift + O'),
    ('Find in chat or editor', 'Ctrl + F'),
    ('Save in editor', 'Ctrl + S'),
    ('Send message', ctrlEnter ? 'Ctrl + Enter' : 'Enter'),
    ('Insert new line', ctrlEnter ? 'Enter' : 'Shift + Enter'),
    ('Close settings / return to chat', 'Esc'),
    ('Slash commands', '/'),
    ('Mention file or folder', '@'),
  ];
  return pageShell(
    context,
    page: SettingsPageId.shortcuts,
    title: 'Shortcuts',
    subtitle: 'Keyboard shortcuts across Repultion.',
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
    title: 'Notifications',
    subtitle: 'Choose when Repultion alerts you.',
    children: [
      SettingsGroup(
        children: [
          switchTile(
            context,
            title: 'Agent completed task',
            subtitle: 'Alert when an active agent run finishes responding.',
            value: settings.notifyTaskComplete,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(notifyTaskComplete: v),
            ),
          ),
          switchTile(
            context,
            title: 'Permission & question prompts',
            subtitle: 'Alert when the agent is waiting for your confirmation.',
            value: settings.notifyPermissionPrompt,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(notifyPermissionPrompt: v),
            ),
          ),
          switchTile(
            context,
            title: 'Notification sounds',
            subtitle: 'Play a system chime for alerts (synced with config.json).',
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
                'Test alerts & sound',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              action: FilledButton.tonal(
                onPressed: ctrl.triggerTestNotification,
                child: const Text('Test'),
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
  final selected = ctrl.selectedModelOption;

  return pageShell(
    context,
    page: SettingsPageId.models,
    title: 'Models',
    subtitle: 'Inspect live quota usage and choose your default model.',
    children: [
      if (ctrl.quotaGroups.isNotEmpty) ...[
        const SettingsHeading('Usage & Quotas'),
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
                              b.shortWindowLabel,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          Text(
                            '${(b.remainingFraction * 100).round()}% left',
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
      SettingsHeading('Available Models (${ctrl.models.length})'),
      if (groups.isEmpty)
        ExpressiveCard(
          color: Colors.transparent,
          corner: 10,
          padding: const EdgeInsets.all(12),
          child: Text(
            'No models loaded from language_server yet.',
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
                onTap: () => ctrl.selectModel(g.defaultVariant),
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
                      Icon(Icons.check_rounded, size: 17, color: scheme.primary),
                  ],
                ),
              ),
          ],
        ),
    ],
  );
}

Widget buildEnvironmentPage(BuildContext context, AgyController ctrl) {
  final unavailableReason = ctrl.cloudUnavailableReason?.trim();
  final hasUnavailable =
      unavailableReason != null && unavailableReason.isNotEmpty;
  final capsuleCount = ctrl.cloudEnvironments.where((e) => e.isCapsule).length;
  final backendSubtitle = !ctrl.serverStatus.isRunning
      ? 'Start language_server to check Cloud availability.'
      : (hasUnavailable
            ? unavailableReason
            : (ctrl.cloudEnvironments.isNotEmpty
                  ? 'Ready: ${ctrl.cloudEnvironments.map((e) => e.displayLabel).join(', ')}'
                  : 'Ready: Antigravity Cloud (ACE on-demand)'));
  final targetSubtitle = hasUnavailable
      ? unavailableReason
      : (capsuleCount > 0
            ? '$capsuleCount Capsule environment(s) + ACE Cloud ready.'
            : 'Local machine or Antigravity Cloud sandbox (ACE on-demand).');
  return pageShell(
    context,
    page: SettingsPageId.environment,
    title: 'Environment',
    subtitle: 'Execution targets, Cloud availability, and language_server diagnostics.',
    children: [
      const SettingsHeading('Default Execution Target'),
      SettingsGroup(
        children: [
          settingTile(
            context,
            title: 'New conversations run on',
            subtitle: targetSubtitle,
            action: choiceGroup(
              context,
              options: const [
                ('local', 'This Computer'),
                ('cloud', 'Cloud'),
              ],
              selected: ctrl.executionMode,
              onSelected: ctrl.setExecutionMode,
            ),
          ),
          settingTile(
            context,
            title: 'Cloud sandbox backend',
            subtitle: backendSubtitle,
            action: TextButton(
              onPressed: ctrl.serverStatus.isRunning
                  ? ctrl.refreshCloudEnvironments
                  : null,
              child: const Text('Re-check'),
            ),
          ),
        ],
      ),
      SettingsHeading(
        'Language Server Logs (${ctrl.logs.length})',
        action: FilledButton.tonalIcon(
          onPressed: () => exportSupportLogs(context, ctrl),
          icon: const Icon(Icons.download_rounded, size: 16),
          label: const Text('Download Logs for Support', textAlign: TextAlign.center),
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
    title: 'Browser & Billing',
    subtitle: 'Real standalone backend flags stored in ~/.gemini/config/config.json.',
    children: [
      SettingsGroup(
        children: [
          switchTile(
            context,
            title: 'Use AI Credits',
            subtitle:
                'Allow overage usage with Google AI Credits when plan quota is exhausted.',
            value: gus.useAiCredits,
            onChanged: (v) => ctrl.updateGeminiUserSettings(
              gus.copyWith(useAiCredits: v),
            ),
          ),
          SettingsTile(
            child: settingLabel(
              context,
              'Browser subagent',
              'Managed directly by language_server. Use /browser in chat or install the Chrome DevTools plugin under Plugins.',
            ),
          ),
        ],
      ),
    ],
  );
}
