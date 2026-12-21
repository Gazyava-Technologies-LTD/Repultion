import 'dart:async';

import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../theme.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../../widgets/permission_picker_popover.dart';

import 'controls.dart';

class GeneralSettings extends StatelessWidget {
  const GeneralSettings(this.ctrl, {super.key});

  final AgyController ctrl;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([ctrl.settingsChanges, ctrl.serverChanges]),
    builder: (context, _) => buildContent(context),
  );

  Widget buildContent(BuildContext context) {
    return pageShell(
      context,
      page: SettingsPageId.general,
      title: 'General',
      subtitle:
          'Configure agent execution, queued message delivery, and permissions.',
      children: [
        ..._buildInterfaceLayout(context),
        const SettingsHeading(
          'Permissions',
          subtitle:
              'Synced with language_server and ~/.gemini/config/config.json.',
        ),
        SettingsGroup(
          children: [
            ..._buildPermissionPolicies(context),
            ..._buildCommandPermissions(context),
          ],
        ),
        ..._buildInputBox(context),
      ],
    );
  }

  List<Widget> _buildInterfaceLayout(BuildContext context) {
    final settings = ctrl.settings;
    return [
      const SettingsHeading('Interface Layout'),
      LayoutBuilder(
        builder: (context, constraints) {
          final cards = [
            _layoutOptionCard(
              context,
              icon: Icons.work_outline_rounded,
              title: 'Knowledge Work',
              description:
                  'Simplified interface for research, writing, and everyday tasks.',
              selected: settings.interfaceLayout == 'knowledge',
              onTap: () => ctrl.updateClientSettings(
                settings.copyWith(interfaceLayout: 'knowledge'),
              ),
            ),
            _layoutOptionCard(
              context,
              icon: Icons.construction_outlined,
              title: 'Software Engineering',
              description:
                  'Full interface for coding, developer tools, and managing agents.',
              selected: settings.interfaceLayout != 'knowledge',
              onTap: () => ctrl.updateClientSettings(
                settings.copyWith(interfaceLayout: 'engineering'),
              ),
            ),
          ];
          if (constraints.maxWidth < MediaQuery.textScalerOf(context).scale(440)) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: cards,
            );
          }
          return IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [for (final card in cards) Expanded(child: card)],
            ),
          );
        },
      ),
    ];
  }

  List<Widget> _buildPermissionPolicies(BuildContext context) {
    final gus = ctrl.geminiUserSettings;
    return [
      settingTile(
        context,
        title: 'This computer',
        subtitle: 'Controls the actions the agent can take.',
        action: _permissionDropdown(
          context,
          value: ctrl.globalPermissionPreset,
          enabled: ctrl.serverStatus.isRunning,
          onChanged: (p) =>
              ctrl.setPermissionPreset(p, saveAsGlobal: true),
        ),
      ),
      switchTile(
        context,
        title: 'Terminal sandbox',
        subtitle: 'Isolate shell commands executed by the agent (config.json).',
        value: gus.enableTerminalSandbox,
        onChanged: (v) => ctrl.updateGeminiUserSettings(
          gus.copyWith(enableTerminalSandbox: v),
        ),
      ),
      settingTile(
        context,
        title: 'Non-workspace file access',
        subtitle: 'Policy for reading/writing files outside the active project.',
        action: choiceGroup(
          context,
          options: const [
            ('AGENT_SETTING_POLICY_ALLOW', 'Allow'),
            ('AGENT_SETTING_POLICY_ASK', 'Ask'),
            ('AGENT_SETTING_POLICY_DENY', 'Deny'),
          ],
          selected: gus.nonWorkspaceFileAccessPolicy,
          onSelected: (v) => ctrl.updateGeminiUserSettings(
            gus.copyWith(nonWorkspaceFileAccessPolicy: v),
          ),
        ),
      ),
      settingTile(
        context,
        title: 'Internet access policy',
        subtitle: 'Controls whether the agent can make outbound network requests.',
        action: choiceGroup(
          context,
          options: const [
            ('AGENT_SETTING_POLICY_ALLOW', 'Allow'),
            ('AGENT_SETTING_POLICY_ASK', 'Ask'),
            ('AGENT_SETTING_POLICY_DENY', 'Deny'),
          ],
          selected: gus.internetAccessPolicy,
          onSelected: (v) => ctrl.updateGeminiUserSettings(
            gus.copyWith(internetAccessPolicy: v),
          ),
        ),
      ),
    ];
  }

  List<Widget> _buildCommandPermissions(BuildContext context) {
    final gus = ctrl.geminiUserSettings;
    return [
      _buildCommandListTile(
        context,
        title: 'Command allowlist',
        subtitle: 'Commands always permitted without confirmation.',
        items: gus.commandAllowlist,
        hintText: 'e.g. git status, cargo test',
        onChanged: (next) => ctrl.updateGeminiUserSettings(
          gus.copyWith(commandAllowlist: next),
        ),
      ),
      _buildCommandListTile(
        context,
        title: 'Command denylist',
        subtitle: 'Commands always blocked from execution.',
        items: gus.commandDenylist,
        hintText: 'e.g. rm -rf, format',
        onChanged: (next) => ctrl.updateGeminiUserSettings(
          gus.copyWith(commandDenylist: next),
        ),
      ),
      settingTile(
        context,
        title: 'Command auto-execution',
        subtitle: 'How aggressively the agent runs terminal commands.',
        action: choiceGroup(
          context,
          options: const [
            ('CASCADE_COMMANDS_AUTO_EXECUTION_OFF', 'Off'),
            ('CASCADE_COMMANDS_AUTO_EXECUTION_AUTO', 'Auto'),
            ('CASCADE_COMMANDS_AUTO_EXECUTION_EAGER', 'Eager'),
          ],
          selected: gus.autoExecutionPolicy,
          onSelected: (v) => ctrl.updateGeminiUserSettings(
            gus.copyWith(autoExecutionPolicy: v),
          ),
        ),
      ),
    ];
  }

  List<Widget> _buildInputBox(BuildContext context) {
    final settings = ctrl.settings;
    return [
      const SettingsHeading('Input Box'),
      SettingsGroup(
        children: [
          settingTile(
            context,
            title: 'Queued messages',
            subtitle: 'Configure when follow-up messages are delivered to the running agent.',
            action: choiceGroup(
              context,
              options: const [
                ('queue', 'Queue'),
                ('immediate', 'Send Immediately'),
              ],
              selected: settings.queuedMessageDelivery,
              onSelected: (v) => ctrl.updateClientSettings(
                settings.copyWith(queuedMessageDelivery: v),
              ),
            ),
          ),
          settingTile(
            context,
            title: 'Send message',
            subtitle: 'Choose which key sends a message in the chat composer.',
            action: choiceGroup(
              context,
              options: const [
                ('enter', 'Enter'),
                ('ctrl_enter', 'Ctrl+Enter'),
              ],
              selected: settings.sendKeyMode,
              onSelected: (v) => ctrl.updateClientSettings(
                settings.copyWith(sendKeyMode: v),
              ),
            ),
          ),
        ],
      ),
    ];
  }

  Widget _layoutOptionCard(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String description,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationFast;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: selected ? scheme.primaryContainer.withValues(alpha: 0.4) : scheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
            color: selected ? scheme.primary : Theme.of(context).dividerColor,
          ),
        ),
        animationDuration: duration,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Icon(icon, size: 20, color: scheme.primary),
                    AnimatedSwitcher(
                      duration: duration,
                      switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                      transitionBuilder: (child, animation) => ScaleTransition(
                        scale: animation,
                        child: child,
                      ),
                      child: Icon(
                        selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                        key: ValueKey(selected),
                        color: selected ? scheme.primary : scheme.outline,
                        size: 20,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  title,
                  style: text.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: selected ? scheme.onPrimaryContainer : scheme.onSurface,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  description,
                  style: text.bodySmall?.copyWith(
                    color: selected ? scheme.onPrimaryContainer : scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _permissionDropdown(
    BuildContext context, {
    required String value,
    required bool enabled,
    required ValueChanged<String> onChanged,
  }) {
    final scheme = Theme.of(context).colorScheme;
    String labelFor(String preset) => switch (preset) {
          kPresetRequestReview => 'Request Review',
          kPresetTurbo => 'Turbo',
          _ => 'Auto',
        };
    final foreground = enabled
        ? scheme.onSurface
        : scheme.onSurface.withValues(alpha: 0.38);
    return Material(
      color: enabled ? scheme.surfaceContainerHigh : scheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: PopupMenuButton<String>(
        popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : null,
        enabled: enabled,
        initialValue: value,
        onSelected: onChanged,
        itemBuilder: (_) => const [
          PopupMenuItem(
            value: kPresetRequestReview,
            child: Text('Request Review'),
          ),
          PopupMenuItem(value: kPresetAuto, child: Text('Auto')),
          PopupMenuItem(value: kPresetTurbo, child: Text('Turbo')),
        ],
        child: Container(
          constraints: const BoxConstraints(minHeight: 32),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  labelFor(value),
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: foreground,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: foreground),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCommandListTile(
    BuildContext context, {
    required String title,
    required String subtitle,
    required List<String> items,
    required String hintText,
    required ValueChanged<List<String>> onChanged,
  }) {
    final textTheme = Theme.of(context).textTheme;

    Future<void> promptAdd() async {
      final ctrl = TextEditingController();
      final added = await showManagedDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Add to $title'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: agyFieldDecoration(ctx, hintText: hintText),
            onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
              child: const Text('Add'),
            ),
          ],
        ),
      );
      ctrl.dispose();
      if (context.mounted && added != null && added.isNotEmpty && !items.contains(added)) {
        onChanged([...items, added]);
      }
    }

    return SettingsTile(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          settingsActionRow(
            label: settingLabel(context, title, subtitle),
            action: TextButton.icon(
              onPressed: promptAdd,
              icon: const Icon(Icons.add_rounded, size: 16),
              label: const Text('Add'),
            ),
          ),
          if (items.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final item in items)
                  InputChip(
                    label: Text(
                      item,
                      style: textTheme.labelSmall?.copyWith(fontFamily: kCodeFontFamily),
                    ),
                    onDeleted: () =>
                        onChanged(items.where((x) => x != item).toList()),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

// Keep edits and expanded sections when moving between settings pages.
