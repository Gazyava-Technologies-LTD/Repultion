import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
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
      title: context.tr('General'),
      subtitle: context.tr('Configure agent execution, queued message delivery, and permissions.'),
      children: [
        settingTile(
          context,
          title: context.tr('Display language'),
          subtitle: context.tr('Choose the language of the Repultion interface.'),
          action: choiceGroup(
            context,
            options: const [
              ('en', 'English'),
              ('lv', 'Latviešu'),
              ('ru', 'Русский'),
            ],
            selected: ctrl.settings.uiLanguage,
            onSelected: (value) => ctrl.updateClientSettings(
              ctrl.settings.copyWith(uiLanguage: value),
            ),
          ),
        ),
        ..._buildInterfaceLayout(context),
        SettingsHeading(
          context.tr('Permissions'),
          subtitle:
              context.tr('Synced with language_server and ~/.gemini/config/config.json.'),
        ),
        SettingsGroup(
          children: [
            ..._buildPermissionPolicies(context),
            ..._buildCommandPermissions(context),
          ],
        ),
        SettingsHeading(context.tr('Privacy')),
        SettingsGroup(
          children: [
            switchTile(
              context,
              title: context.tr('Automatically load remote Markdown images'),
              subtitle: context.tr('Image hosts can see your IP address when images load.'),
              value: ctrl.settings.loadRemoteImages,
              onChanged: (value) => ctrl.updateClientSettings(
                ctrl.settings.copyWith(loadRemoteImages: value),
              ),
            ),
          ],
        ),
        ..._buildInputBox(context),
        _VoiceSettingsSection(ctrl),
      ],
    );
  }

  List<Widget> _buildInterfaceLayout(BuildContext context) {
    final settings = ctrl.settings;
    return [
      SettingsHeading(context.tr('Interface Layout')),
      LayoutBuilder(
        builder: (context, constraints) {
          final cards = [
            _layoutOptionCard(
              context,
              icon: Symbols.work_outline_rounded,
              title: context.tr('Knowledge Work'),
              description: context.tr('Simplified interface for research, writing, and everyday tasks.'),
              selected: settings.interfaceLayout == 'knowledge',
              onTap: () => ctrl.updateClientSettings(
                settings.copyWith(interfaceLayout: 'knowledge'),
              ),
            ),
            _layoutOptionCard(
              context,
              icon: Symbols.construction_rounded,
              title: context.tr('Software Engineering'),
              description: context.tr('Full interface for coding, developer tools, and managing agents.'),
              selected: settings.interfaceLayout != 'knowledge',
              onTap: () => ctrl.updateClientSettings(
                settings.copyWith(interfaceLayout: 'engineering'),
              ),
            ),
          ];
          if (constraints.maxWidth <
              MediaQuery.textScalerOf(context).scale(440)) {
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
        title: context.tr('This computer'),
        subtitle: context.tr('Controls the actions the agent can take.'),
        action: _permissionDropdown(
          context,
          value: ctrl.globalPermissionPreset,
          enabled: ctrl.serverStatus.isRunning,
          onChanged: (p) => ctrl.setPermissionPreset(p, saveAsGlobal: true),
        ),
      ),
      switchTile(
        context,
        title: context.tr('Terminal sandbox'),
        subtitle: context.tr('Isolate shell commands executed by the agent (config.json).'),
        value: gus.enableTerminalSandbox,
        onChanged: (v) => ctrl.updateGeminiUserSettings(
          gus.copyWith(enableTerminalSandbox: v),
        ),
      ),
      settingTile(
        context,
        title: context.tr('Non-workspace file access'),
        subtitle:
            context.tr('Policy for reading/writing files outside the active project.'),
        action: choiceGroup(
          context,
          options: [
            ('AGENT_SETTING_POLICY_ALLOW', context.tr('Allow')),
            ('AGENT_SETTING_POLICY_ASK', context.tr('Ask')),
            ('AGENT_SETTING_POLICY_DENY', context.tr('Deny')),
          ],
          selected: gus.nonWorkspaceFileAccessPolicy,
          onSelected: (v) => ctrl.updateGeminiUserSettings(
            gus.copyWith(nonWorkspaceFileAccessPolicy: v),
          ),
        ),
      ),
      settingTile(
        context,
        title: context.tr('Internet access policy'),
        subtitle:
            context.tr('Controls whether the agent can make outbound network requests.'),
        action: choiceGroup(
          context,
          options: [
            ('AGENT_SETTING_POLICY_ALLOW', context.tr('Allow')),
            ('AGENT_SETTING_POLICY_ASK', context.tr('Ask')),
            ('AGENT_SETTING_POLICY_DENY', context.tr('Deny')),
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
        title: context.tr('Command allowlist'),
        subtitle: context.tr('Commands always permitted without confirmation.'),
        items: gus.commandAllowlist,
        readItems: () => ctrl.geminiUserSettings.commandAllowlist,
        hintText: context.tr('e.g. git status, cargo test'),
        onChanged: (next) => ctrl.updateGeminiUserSettings(
          ctrl.geminiUserSettings.copyWith(commandAllowlist: next),
        ),
      ),
      _buildCommandListTile(
        context,
        title: context.tr('Command denylist'),
        subtitle: context.tr('Commands always blocked from execution.'),
        items: gus.commandDenylist,
        readItems: () => ctrl.geminiUserSettings.commandDenylist,
        hintText: context.tr('e.g. rm -rf, format'),
        onChanged: (next) => ctrl.updateGeminiUserSettings(
          ctrl.geminiUserSettings.copyWith(commandDenylist: next),
        ),
      ),
      settingTile(
        context,
        title: context.tr('Command auto-execution'),
        subtitle: context.tr('How aggressively the agent runs terminal commands.'),
        action: choiceGroup(
          context,
          options: [
            ('CASCADE_COMMANDS_AUTO_EXECUTION_OFF', context.tr('Off')),
            ('CASCADE_COMMANDS_AUTO_EXECUTION_AUTO', context.tr('Auto')),
            ('CASCADE_COMMANDS_AUTO_EXECUTION_EAGER', context.tr('Eager')),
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
      SettingsHeading(context.tr('Input Box')),
      SettingsGroup(
        children: [
          settingTile(
            context,
            title: context.tr('Queued messages'),
            subtitle: context.tr('Configure when follow-up messages are delivered to the running agent.'),
            action: choiceGroup(
              context,
              options: [
                ('queue', context.tr('Queue')),
                ('immediate', context.tr('Send Immediately')),
              ],
              selected: settings.queuedMessageDelivery,
              onSelected: (v) => ctrl.updateClientSettings(
                settings.copyWith(queuedMessageDelivery: v),
              ),
            ),
          ),
          settingTile(
            context,
            title: context.tr('Send message'),
            subtitle: context.tr('Choose which key sends a message in the chat composer.'),
            action: choiceGroup(
              context,
              options: const [('enter', 'Enter'), ('ctrl_enter', 'Ctrl+Enter')],
              selected: settings.sendKeyMode,
              onSelected: (v) =>
                  ctrl.updateClientSettings(settings.copyWith(sendKeyMode: v)),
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
        color: selected
            ? scheme.primaryContainer.withValues(alpha: 0.4)
            : scheme.surface,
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
                      transitionBuilder: (child, animation) =>
                          ScaleTransition(scale: animation, child: child),
                      child: Icon(
                        selected
                            ? Symbols.check_circle_rounded
                            : Symbols.circle_rounded,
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
                    color: selected
                        ? scheme.onPrimaryContainer
                        : scheme.onSurface,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  description,
                  style: text.bodySmall?.copyWith(
                    color: selected
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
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
      kPresetRequestReview => context.tr('Request Review'),
      kPresetTurbo => 'Turbo',
      _ => context.tr('Auto'),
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
        itemBuilder: (_) => [
          PopupMenuItem(
            value: kPresetRequestReview,
            child: Text(context.tr('Request Review')),
          ),
          PopupMenuItem(value: kPresetAuto, child: Text(context.tr('Auto'))),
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
                  style: Theme.of(context).textTheme.labelLarge
                      ?.copyWith(color: foreground),
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                Symbols.keyboard_arrow_down_rounded,
                size: 16,
                color: foreground,
              ),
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
    required List<String> Function() readItems,
    required String hintText,
    required ValueChanged<List<String>> onChanged,
  }) {
    final textTheme = Theme.of(context).textTheme;

    Future<void> promptAdd() async {
      if (ModalRoute.of(context)?.isCurrent != true) return;
      final textCtrl = TextEditingController();
      String? added;
      try {
        added = await showManagedDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(ctx.tr('Add to {0}', [title])),
            content: TextField(
              controller: textCtrl,
              autofocus: true,
              decoration: agyFieldDecoration(ctx, hintText: hintText),
              onSubmitted: (v) => popRouteOnce(ctx, v.trim()),
            ),
            actions: [
              TextButton(
                onPressed: () => popRouteOnce(ctx),
                child: Text(ctx.tr('Cancel')),
              ),
              FilledButton(
                onPressed: () => popRouteOnce(ctx, textCtrl.text.trim()),
                child: Text(ctx.tr('Add')),
              ),
            ],
          ),
        );
      } finally {
        textCtrl.dispose();
      }
      final currentItems = readItems();
      if (context.mounted &&
          added != null &&
          added.isNotEmpty &&
          !currentItems.contains(added)) {
        onChanged([...currentItems, added]);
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
              icon: const Icon(Symbols.add_rounded, size: 16),
              label: Text(context.tr('Add')),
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
                      style: textTheme.labelSmall?.copyWith(
                        fontFamily: kCodeFontFamily,
                      ),
                    ),
                    onDeleted: () => onChanged(
                      readItems().where((x) => x != item).toList(),
                    ),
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

class _VoiceSettingsSection extends StatefulWidget {
  const _VoiceSettingsSection(this.ctrl);

  final AgyController ctrl;

  @override
  State<_VoiceSettingsSection> createState() => _VoiceSettingsSectionState();
}

class _VoiceSettingsSectionState extends State<_VoiceSettingsSection> {
  static const _languages = <(String, String)>[
    ('auto', 'Auto'),
    ('ru', 'Russian'),
    ('lv', 'Latvian'),
    ('en', 'English'),
    ('uk', 'Ukrainian'),
    ('de', 'German'),
    ('es', 'Spanish'),
    ('fr', 'French'),
    ('zh', 'Chinese'),
    ('ja', 'Japanese'),
  ];


  void _scheduleStatusRefresh() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(widget.ctrl.refreshVoiceStatus());
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _scheduleStatusRefresh();
  }

  @override
  void didUpdateWidget(covariant _VoiceSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ctrl != widget.ctrl) {
      _scheduleStatusRefresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.ctrl;
    return ListenableBuilder(
      listenable: Listenable.merge([ctrl.settingsChanges, ctrl.voiceChanges]),
      builder: (context, _) {
        final settings = ctrl.settings;
        final status = ctrl.voiceStatus;
        final error = ctrl.voiceError;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingsHeading(
              context.tr('Voice Input'),
              subtitle: context.tr(
                'Live speech dictation and two-way Voice mode streamed through Antigravity language_server.',
              ),
            ),
            SettingsGroup(
              children: [
                if (error != null && error.isNotEmpty)
                  _buildErrorTile(context, ctrl, error),
                _buildMicrophoneTile(context, ctrl, settings, status),
                _buildLanguageTile(context, ctrl, settings),
                _buildVoiceModeVoiceTile(context, ctrl, settings),
                _buildVoiceModeSpeedTile(context, ctrl, settings),
              ],
            ),
          ],
        );
      },
    );
  }

  Widget _buildErrorTile(
    BuildContext context,
    AgyController ctrl,
    String error,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return SettingsTile(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(Symbols.error_rounded, size: 16, color: scheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: Tooltip(
              message: error,
              child: Text(
                error,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: scheme.error),
              ),
            ),
          ),
          IconButton(
            tooltip: context.tr('Dismiss error'),
            visualDensity: VisualDensity.compact,
            onPressed: ctrl.dismissVoiceError,
            icon: Icon(
              Symbols.close_rounded,
              size: 16,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMicrophoneTile(
    BuildContext context,
    AgyController ctrl,
    ClientSettings settings,
    VoiceStatus status,
  ) {
    final seenIds = <String>{};
    final devices = <VoiceInputDevice>[
      for (final d in status.devices)
        if (d.id.isNotEmpty && seenIds.add(d.id)) d,
    ];
    final currentId = settings.voiceInputDevice ?? '';
    final selectedDevice = devices.where((d) => d.id == currentId).firstOrNull;
    final label = currentId.isEmpty
        ? context.tr('System default')
        : (selectedDevice?.name.isNotEmpty == true
              ? selectedDevice!.name
              : currentId);

    return settingTile(
      context,
      title: context.tr('Microphone'),
      subtitle: context.tr('Input device used when recording voice messages.'),
      action: Wrap(
        spacing: 4,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _buildMenuButton<String>(
            context,
            label: label,
            initialValue: currentId,
            onSelected: (v) => ctrl.updateClientSettings(
              v.isEmpty
                  ? ctrl.settings.copyWith(clearVoiceInputDevice: true)
                  : ctrl.settings.copyWith(voiceInputDevice: v),
            ),
            items: [
              PopupMenuItem<String>(
                value: '',
                child: Text(context.tr('System default')),
              ),
              if (currentId.isNotEmpty && selectedDevice == null)
                PopupMenuItem<String>(value: currentId, child: Text(currentId)),
              for (final d in devices)
                PopupMenuItem<String>(
                  value: d.id,
                  child: Text(d.name.isNotEmpty ? d.name : d.id),
                ),
            ],
          ),
          IconButton(
            tooltip: context.tr('Refresh microphones'),
            visualDensity: VisualDensity.compact,
            onPressed: () => unawaited(ctrl.refreshVoiceStatus()),
            icon: const Icon(Symbols.refresh_rounded, size: 18),
          ),
        ],
      ),
    );
  }

  Widget _buildLanguageTile(
    BuildContext context,
    AgyController ctrl,
    ClientSettings settings,
  ) {
    final current = settings.voiceLanguage;
    final label =
        _languages
            .where((entry) => entry.$1 == current)
            .map((entry) => context.tr(entry.$2))
            .firstOrNull ??
        current;
    return settingTile(
      context,
      title: context.tr('Language'),
      subtitle: context.tr('Language hint passed to speech recognition.'),
      action: _buildMenuButton<String>(
        context,
        label: label,
        initialValue: current,
        onSelected: (v) => ctrl.updateClientSettings(
          ctrl.settings.copyWith(voiceLanguage: v),
        ),
        items: [
          for (final entry in _languages)
            PopupMenuItem<String>(value: entry.$1, child: Text(context.tr(entry.$2))),
        ],
      ),
    );
  }

  Widget _buildVoiceModeVoiceTile(
    BuildContext context,
    AgyController ctrl,
    ClientSettings settings,
  ) {
    final current = settings.voiceModeVoice;
    final currentLower = current.trim().toLowerCase();
    final matchedPreset = kVoiceModePresets
        .where(
          (p) =>
              p.name.toLowerCase() ==
              (currentLower.isEmpty ? 'fola' : currentLower),
        )
        .firstOrNull;
    final label = current.trim().isEmpty
        ? context.tr('Default (Fola)')
        : (matchedPreset?.name ?? current);
    final canPreview = isOfficialVoicePreset(current);
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return settingTile(
      context,
      title: context.tr('Voice mode voice'),
      subtitle: matchedPreset != null
          ? '${context.tr('Assistant voice used in two-way Voice mode sessions.')} · ${context.tr(matchedPreset.tone)}'
          : context.tr('Assistant voice used in two-way Voice mode sessions.'),
      action: Wrap(
        spacing: 4,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _buildMenuButton<String>(
            context,
            label: label,
            initialValue: current,
            onSelected: (v) {
              ctrl.updateClientSettings(
                ctrl.settings.copyWith(voiceModeVoice: v),
              );
              if (isOfficialVoicePreset(v)) {
                ctrl.previewVoicePreset(v);
              }
            },
            items: [
              PopupMenuItem<String>(
                value: '',
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(context.tr('Default (Fola)')),
                    Text(
                      context.tr('Clear and friendly'),
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              for (final preset in kVoiceModePresets)
                PopupMenuItem<String>(
                  value: preset.name,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(preset.name),
                      Text(
                        context.tr(preset.tone),
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
          if (canPreview)
            Tooltip(
              message: context.tr('Preview voice'),
              child: IconButton(
                key: const ValueKey('voice_preset_preview_button'),
                visualDensity: VisualDensity.compact,
                onPressed: () => ctrl.previewVoicePreset(current),
                icon: Icon(
                  Symbols.volume_up_rounded,
                  size: 18,
                  color: scheme.primary,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildVoiceModeSpeedTile(
    BuildContext context,
    AgyController ctrl,
    ClientSettings settings,
  ) {
    final current = settings.voiceModeSpeed;
    String formatSpeed(double speed) =>
        (speed - speed.roundToDouble()).abs() < 0.01
        ? '${speed.toStringAsFixed(1)}x'
        : '${speed.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), '')}x';
    return settingTile(
      context,
      title: context.tr('Voice mode speed'),
      subtitle: context.tr('Speech playback speed during Voice mode responses.'),
      action: _buildMenuButton<double>(
        context,
        label: formatSpeed(current),
        initialValue: current,
        onSelected: ctrl.setVoiceModeSpeed,
        items: [
          for (final speed in kVoiceModeSpeeds)
            PopupMenuItem<double>(value: speed, child: Text(formatSpeed(speed))),
        ],
      ),
    );
  }

  Widget _buildMenuButton<T>(
    BuildContext context, {
    required String label,
    required T initialValue,
    required ValueChanged<T> onSelected,
    required List<PopupMenuEntry<T>> items,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: PopupMenuButton<T>(
        popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : null,
        initialValue: initialValue,
        onSelected: onSelected,
        itemBuilder: (_) => items,
        child: Container(
          constraints: const BoxConstraints(minHeight: 32),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelLarge
                      ?.copyWith(color: scheme.onSurface),
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                Symbols.keyboard_arrow_down_rounded,
                size: 16,
                color: scheme.onSurface,
              ),
            ],
          ),
        ),
      ),
    );
  }

}
