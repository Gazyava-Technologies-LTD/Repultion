import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../theme.dart';

import 'controls.dart';

class AppearanceSettings extends StatelessWidget {
  const AppearanceSettings(this.ctrl, {super.key});

  final AgyController ctrl;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([ctrl.settingsChanges, ctrl.extensionsChanges]),
    builder: (context, _) => buildContent(context),
  );

  Widget buildContent(BuildContext context) {
    return pageShell(
      context,
      page: SettingsPageId.appearance,
      title: 'Appearance',
      subtitle: 'Customize theme mode, dynamic color, and chat presentation.',
      children: [
        ..._buildTheme(context),
        ..._buildChatDisplay(context),
      ],
    );
  }

  List<Widget> _buildTheme(BuildContext context) {
    final settings = ctrl.settings;
    final activePluginTheme = ctrl.activePluginTheme;
    return [
      const SettingsHeading('Theme'),
      if (activePluginTheme != null) ...[
        ExpressiveNotice(
          color: Theme.of(context).colorScheme.primary,
          icon: Icons.palette_outlined,
          text:
              'Plugin theme active: ${activePluginTheme.label.isNotEmpty ? activePluginTheme.label : activePluginTheme.id}',
          action: FilledButton.tonal(
            onPressed: () => ctrl.setActivePluginTheme(null),
            child: const Text('Reset'),
          ),
        ),
        const SizedBox(height: 8),
      ],
      SettingsGroup(
        children: [
          settingTile(
            context,
            title: 'Theme mode',
            subtitle: 'Match your operating system or force Light / Dark.',
            action: choiceGroup(
              context,
              options: const [
                ('system', 'System'),
                ('light', 'Light'),
                ('dark', 'Dark'),
              ],
              selected: settings.themeMode,
              onSelected: (v) => ctrl.updateClientSettings(
                settings.copyWith(
                  themeMode: v,
                  clearActivePluginThemeId: true,
                ),
              ),
            ),
          ),
          SettingsTile(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                MergeSemantics(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () => ctrl.updateClientSettings(
                      settings.copyWith(
                        useDynamicColor: !settings.useDynamicColor,
                        clearActivePluginThemeId: true,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Use system dynamic color',
                              style: Theme.of(context).textTheme.bodyMedium
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          ExcludeFocus(
                            child: Switch(
                              value: settings.useDynamicColor,
                              onChanged: (v) => ctrl.updateClientSettings(
                                settings.copyWith(
                                  useDynamicColor: v,
                                  clearActivePluginThemeId: true,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final (argb, label) in kAgySeedPalette)
                      _ColorOption(
                        label: label,
                        color: Color(argb),
                        selected:
                            activePluginTheme == null &&
                            settings.seedColorArgb == argb &&
                            !settings.useDynamicColor,
                        onTap: () => ctrl.updateClientSettings(
                          settings.copyWith(
                            seedColorArgb: argb,
                            useDynamicColor: false,
                            clearActivePluginThemeId: true,
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildChatDisplay(BuildContext context) {
    final settings = ctrl.settings;
    return [
      const SettingsHeading('Chat Display'),
      SettingsGroup(
        children: [
          switchTile(
            context,
            title: 'Show model thinking blocks',
            subtitle: 'Display collapsible Thought process timers in replies.',
            value: settings.showThinking,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(showThinking: v),
            ),
          ),
          switchTile(
            context,
            title: 'Show tool execution steps',
            subtitle: 'Show command runs, file reads, and MCP calls inline.',
            value: settings.showToolSteps,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(showToolSteps: v),
            ),
          ),
          switchTile(
            context,
            title: 'Show context window indicator',
            subtitle: 'Display remaining context window usage in the chat header.',
            value: settings.showContextWindow,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(showContextWindow: v),
            ),
          ),
          settingTile(
            context,
            title: 'Conversation width',
            subtitle: 'Maximum reading column width for chat messages.',
            action: choiceGroup(
              context,
              selected: settings.conversationWidth,
              options: const [
                ('compact', 'Compact'),
                ('standard', 'Standard'),
                ('wide', 'Wide'),
                ('full', 'Full'),
              ],
              onSelected: (v) => ctrl.updateClientSettings(
                settings.copyWith(conversationWidth: v),
              ),
            ),
          ),
          settingTile(
            context,
            title: 'Code font size',
            subtitle: 'Applies to code blocks, diffs, and terminal.',
            action: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: SizedBox(
                    width: 200,
                    child: Slider(
                      min: 11,
                      max: 17,
                      divisions: 6,
                      value: settings.codeFontSize.clamp(11.0, 17.0),
                      onChanged: (v) => ctrl.updateClientSettings(
                        settings.copyWith(codeFontSize: v),
                      ),
                    ),
                  ),
                ),
                Text(
                  '${settings.codeFontSize.round()}px',
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ];
  }
}

class _ColorOption extends StatelessWidget {
  const _ColorOption({
    required this.label,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationFast;
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        selected: selected,
        inMutuallyExclusiveGroup: true,
        child: InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: AnimatedContainer(
            duration: duration,
            curve: ExpressiveMotion.emphasized,
            margin: const EdgeInsets.all(4),
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(selected ? 8 : 13),
            ),
            child: AnimatedScale(
              duration: duration,
              scale: selected ? 1 : 0,
              curve: ExpressiveMotion.emphasizedDecelerate,
              child: Icon(
                Icons.check_rounded,
                size: 18,
                color: color.computeLuminance() > 0.179 ? Colors.black : Colors.white,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
