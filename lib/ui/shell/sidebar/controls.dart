import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../layout.dart';

Widget sectionHeaderRow(
  BuildContext context, {
  required String title,
  required bool expanded,
  required VoidCallback onToggle,
  List<Widget> actions = const [],
}) {
  final scheme = Theme.of(context).colorScheme;
  return Padding(
    padding: const EdgeInsets.fromLTRB(8, 2, 4, 4),
    child: Row(
      children: [
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: InkWell(
              borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
              onTap: onToggle,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    AnimatedRotation(
                      turns: expanded ? 0.0 : -0.25,
                      duration: motionDuration(context),
                      curve: ExpressiveMotion.emphasizedDecelerate,
                      child: Icon(
                        Symbols.keyboard_arrow_down_rounded,
                        size: 14,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        for (var i = 0; i < actions.length; i++) ...[
          if (i > 0) const SizedBox(width: 2),
          actions[i],
        ],
      ],
    ),
  );
}

Widget navRow(
  BuildContext context, {
  required IconData icon,
  required String label,
  required bool selected,
  bool primary = false,
  required VoidCallback onTap,
}) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final foreground = switch ((primary, selected)) {
    (true, true) => scheme.onPrimaryContainer,
    (true, false) => scheme.primary,
    (false, true) => scheme.onSecondaryContainer,
    (false, false) => scheme.onSurface,
  };
  final background = switch ((primary, selected)) {
    (true, true) => scheme.primaryContainer,
    (true, false) => scheme.surfaceContainer,
    (false, true) => scheme.secondaryContainer,
    (false, false) => Colors.transparent,
  };
  final duration = motionDuration(context);
  final iconColor = primary || selected ? foreground : scheme.onSurfaceVariant;
  return Semantics(
    selected: selected,
    button: true,
    child: Material(
      color: background,
      animationDuration: duration,
      borderRadius: ExpressiveShape.radius(
        primary ? ExpressiveShape.full : ExpressiveShape.medium,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 32),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Row(
              children: [
                TweenAnimationBuilder<Color?>(
                  tween: ColorTween(end: iconColor),
                  duration: duration,
                  curve: ExpressiveMotion.emphasizedDecelerate,
                  builder: (context, color, _) => Icon(
                    icon,
                    size: ExpressiveIconSize.small,
                    color: color ?? iconColor,
                  ),
                ),
                const SizedBox(width: ExpressiveSpacing.small),
                Expanded(
                  child: AnimatedDefaultTextStyle(
                    duration: duration,
                    curve: ExpressiveMotion.emphasizedDecelerate,
                    style: (theme.textTheme.labelMedium ?? const TextStyle())
                        .copyWith(
                          fontWeight: primary || selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: foreground,
                        ),
                    child: Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
