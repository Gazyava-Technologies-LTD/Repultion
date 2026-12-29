import 'dart:math' as math;

import '../../../l10n/strings.dart';
import '../../design/design.dart';

import 'package:material_ui/material_ui.dart';

import '../../../core/models.dart';
import '../../widgets/file_icon.dart';

class MentionCandidate {
  const MentionCandidate({
    required this.category,
    required this.label,
    required this.subtitle,
    required this.insertText,
    required this.icon,
    this.filePath,
    this.isDirectory = false,
  });

  final String category;
  final String label;
  final String subtitle;
  final String insertText;
  final IconData icon;
  final String? filePath;
  final bool isDirectory;
}

const suggestionListPadding = 4.0;

double suggestionRowHeight(BuildContext context) {
  final textTheme = Theme.of(context).textTheme;
  final scaler = MediaQuery.textScalerOf(context);
  final body = textTheme.bodySmall;
  final label = textTheme.labelSmall;
  final bodyHeight = scaler.scale(body?.fontSize ?? 12) * (body?.height ?? 1.4);
  final labelHeight =
      scaler.scale(label?.fontSize ?? 11) * (label?.height ?? 1.4);
  return math.max(16, math.max(bodyHeight, labelHeight)).ceilToDouble() + 14;
}

class _ComposerSuggestionRow extends StatelessWidget {
  const _ComposerSuggestionRow({
    required this.selected,
    required this.icon,
    required this.onTap,
    required this.onHover,
    required this.title,
    required this.subtitle,
    this.category,
    this.leadingOverride,
  });

  final bool selected;
  final IconData icon;
  final VoidCallback onTap;
  final VoidCallback onHover;
  final String title;
  final String subtitle;
  final String? category;
  final Widget? leadingOverride;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final textTheme = Theme.of(context).textTheme;
    final primaryColor = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurface;
    final secondaryColor = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      child: ClipRRect(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
        child: Container(
          color: selected ? scheme.secondaryContainer : Colors.transparent,
          child: Material(
            type: MaterialType.transparency,
            child: MouseRegion(
              onHover: (_) => onHover(),
              child: Semantics(
                selected: selected,
                liveRegion: selected,
                child: InkWell(
                  onTap: onTap,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    child: Row(
                      children: [
                        AnimatedScale(
                          scale: selected ? 1.12 : 1,
                          duration: reduceMotion
                              ? Duration.zero
                              : ExpressiveMotion.durationFast,
                          curve: ExpressiveMotion.emphasizedDecelerate,
                          child:
                              leadingOverride ??
                              Icon(icon, size: 16, color: secondaryColor),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: LayoutBuilder(
                            builder: (context, constraints) {
                              final scale =
                                  MediaQuery.textScalerOf(context).scale(12) /
                                  12;
                              final showCategory =
                                  category != null &&
                                  constraints.maxWidth >= 148 * scale;
                              final categoryWidth = math.min(
                                80.0,
                                constraints.maxWidth * 0.32,
                              );
                              final labelWidth =
                                  constraints.maxWidth -
                                  (showCategory ? categoryWidth + 8 : 0);
                              final showSubtitle =
                                  subtitle.isNotEmpty &&
                                  labelWidth >= 140 * scale;
                              final detailStyle = textTheme.labelSmall
                                  ?.copyWith(color: secondaryColor);

                              return Row(
                                children: [
                                  ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxWidth: showSubtitle
                                          ? labelWidth - 48 * scale
                                          : labelWidth,
                                    ),
                                    child: Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: textTheme.bodySmall?.copyWith(
                                        fontWeight: FontWeight.w600,
                                        color: primaryColor,
                                      ),
                                    ),
                                  ),
                                  if (showSubtitle) ...[
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        subtitle,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: detailStyle,
                                      ),
                                    ),
                                  ] else if (showCategory)
                                    const Spacer(),
                                  if (showCategory) ...[
                                    const SizedBox(width: 8),
                                    ConstrainedBox(
                                      constraints: BoxConstraints(
                                        maxWidth: categoryWidth,
                                      ),
                                      child: Text(
                                        category!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: detailStyle,
                                      ),
                                    ),
                                  ],
                                ],
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class MentionSuggestions extends StatelessWidget {
  const MentionSuggestions({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.maxHeight,
    required this.scrollController,
    required this.onSelected,
    required this.onHoverIndex,
  });

  final List<MentionCandidate> items;
  final int selectedIndex;
  final double maxHeight;
  final ScrollController scrollController;
  final ValueChanged<MentionCandidate> onSelected;
  final ValueChanged<int> onHoverIndex;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: scheme.surfaceContainerHigh,
        elevation: 4,
        shadowColor: Colors.black.withValues(alpha: 0.32),
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: ListView.builder(
            controller: scrollController,
            primary: false,
            shrinkWrap: true,
            itemExtent: suggestionRowHeight(context),
            padding: const EdgeInsets.symmetric(
              vertical: suggestionListPadding,
            ),
            itemCount: items.length,
            itemBuilder: (context, index) {
              final item = items[index];
              final selected =
                  index == selectedIndex.clamp(0, items.length - 1);
              return _ComposerSuggestionRow(
                selected: selected,
                icon: item.icon,
                leadingOverride: item.filePath != null
                    ? AgyFileIcon(
                        item.filePath!,
                        isDirectory: item.isDirectory,
                        size: 16,
                      )
                    : null,
                onTap: () => onSelected(item),
                onHover: () => onHoverIndex(index),
                title: item.label,
                subtitle: item.subtitle,
                category: context.tr(item.category),
              );
            },
          ),
        ),
      ),
    );
  }
}

class SlashSuggestions extends StatelessWidget {
  const SlashSuggestions({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.maxHeight,
    required this.scrollController,
    required this.onSelected,
    required this.onHoverIndex,
  });

  final List<SlashCommandItem> items;
  final int selectedIndex;
  final double maxHeight;
  final ScrollController scrollController;
  final ValueChanged<SlashCommandItem> onSelected;
  final ValueChanged<int> onHoverIndex;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: scheme.surfaceContainerHigh,
        elevation: 4,
        shadowColor: Colors.black.withValues(alpha: 0.32),
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: ListView.builder(
            controller: scrollController,
            primary: false,
            shrinkWrap: true,
            itemExtent: suggestionRowHeight(context),
            padding: const EdgeInsets.symmetric(
              vertical: suggestionListPadding,
            ),
            itemCount: items.length,
            itemBuilder: (context, index) {
              final cmd = items[index];
              final selected =
                  index == selectedIndex.clamp(0, items.length - 1);
              return _ComposerSuggestionRow(
                selected: selected,
                icon: slashCommandIcon(cmd),
                onTap: () => onSelected(cmd),
                onHover: () => onHoverIndex(index),
                title: cmd.displayName,
                subtitle: cmd.category == 'builtin'
                    ? context.tr(cmd.description)
                    : cmd.description,
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Resolves the Antigravity 2.0 icon for a slash command, skill, workflow, or MCP prompt.
IconData slashCommandIcon(SlashCommandItem cmd) {
  final name = cmd.displayName.toLowerCase();
  if (name == 'btw') return Symbols.add_comment_rounded;
  if (name == 'goal' || name == 'schedule' || name == 'automation') {
    return Symbols.timer_rounded;
  }
  if (name == 'browser') return Symbols.language_rounded;
  if (name == 'plan' || name == 'grill-me') return Symbols.checklist_rounded;
  if (name == 'compact') return Symbols.compress_rounded;
  if (name == 'swarm' || name == 'teamwork') return Symbols.groups_rounded;
  if (name == 'learn') return Symbols.school_rounded;
  if (name == 'boost') return Symbols.rocket_launch_rounded;
  if (name == 'run-workflow') return Symbols.play_circle_rounded;
  if (name == 'generative_ui') return Symbols.widgets_rounded;
  if (name == 'agy-customizations') return Symbols.tune_rounded;
  if (name == 'antigravity-guide') return Symbols.menu_book_rounded;
  if (name == 'plugin') return Symbols.extension_rounded;
  if (name == 'theme') return Symbols.palette_rounded;
  if (cmd.category == 'mcp') return Symbols.chat_bubble_rounded;
  if (cmd.category == 'workflow') return Symbols.account_tree_rounded;
  if (cmd.category == 'skill') return Symbols.auto_awesome_rounded;
  return Symbols.bolt_rounded;
}
