import '../../../l10n/strings.dart';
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
      title: context.tr('Appearance'),
      subtitle: context.tr('Customize theme mode, dynamic color, and chat presentation.'),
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
      SettingsHeading(context.tr('Theme')),
      if (activePluginTheme != null) ...[
        ExpressiveNotice(
          color: Theme.of(context).colorScheme.primary,
          icon: Symbols.palette_rounded,
          text:
              context.tr('Plugin theme active: {0}', [activePluginTheme.label.isNotEmpty ? activePluginTheme.label : activePluginTheme.id]),
          action: FilledButton.tonal(
            onPressed: () => ctrl.setActivePluginTheme(null),
            child: Text(context.tr('Reset')),
          ),
        ),
        const SizedBox(height: 8),
      ],
      SettingsGroup(
        children: [
          settingTile(
            context,
            title: context.tr('Theme mode'),
            subtitle: context.tr('Match your operating system or force Light / Dark.'),
            action: choiceGroup(
              context,
              options: [
                ('system', context.tr('System')),
                ('light', context.tr('Light')),
                ('dark', context.tr('Dark')),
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
          settingTile(
            context,
            title: context.tr('Window header'),
            subtitle: context.tr(
              'Choose between the custom Flutter titlebar and the OS-native window bar (recommended Flutter on Hyprland/Wayland).',
            ),
            action: choiceGroup(
              context,
              options: [
                ('flutter', context.tr('Flutter')),
                ('native', context.tr('Native')),
              ],
              selected: settings.useFlutterTitleBarFor(
                Theme.of(context).platform,
              )
                  ? 'flutter'
                  : 'native',
              onSelected: (v) => ctrl.updateClientSettings(
                settings.copyWith(windowTitleBarStyle: v),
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
                              context.tr('Use system dynamic color'),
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
                        label: context.tr(label),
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
      SettingsHeading(context.tr('Chat Display')),
      SettingsGroup(
        children: [
          switchTile(
            context,
            title: context.tr('Show model thinking blocks'),
            subtitle: context.tr('Display collapsible Thought process timers in replies.'),
            value: settings.showThinking,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(showThinking: v),
            ),
          ),
          switchTile(
            context,
            title: context.tr('Show tool execution steps'),
            subtitle: context.tr('Show command runs, file reads, and MCP calls inline.'),
            value: settings.showToolSteps,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(showToolSteps: v),
            ),
          ),
          switchTile(
            context,
            title: context.tr('Show context window indicator'),
            subtitle: context.tr('Display remaining context window usage in the chat header.'),
            value: settings.showContextWindow,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(showContextWindow: v),
            ),
          ),
          settingTile(
            context,
            title: context.tr('Conversation width'),
            subtitle: context.tr('Maximum reading column width for chat messages.'),
            action: choiceGroup(
              context,
              selected: settings.conversationWidth,
              options: [
                ('compact', context.tr('Compact')),
                ('standard', context.tr('Standard')),
                ('wide', context.tr('Wide')),
                ('full', context.tr('Full')),
              ],
              onSelected: (v) => ctrl.updateClientSettings(
                settings.copyWith(conversationWidth: v),
              ),
            ),
          ),
          settingTile(
            context,
            title: context.tr('Code font size'),
            subtitle: context.tr('Applies to code blocks, diffs, and terminal.'),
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
                Symbols.check_rounded,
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
