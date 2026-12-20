library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'expressive.dart';
import 'expressive_elements.dart';
import 'tv_focus.dart';

class ExpressiveGroup extends StatelessWidget {
  final List<Widget> children;

  final double outerCorner;

  final double innerCorner;

  final double spacing;

  const ExpressiveGroup({
    super.key,
    required this.children,
    this.outerCorner = ExpressiveShape.extraLarge,
    this.innerCorner = ExpressiveShape.extraSmall,
    this.spacing = ExpressiveSpacing.hairline,
  });

  static BorderRadius segmentRadius({
    required int index,
    required int count,
    double outerCorner = ExpressiveShape.extraLarge,
    double innerCorner = ExpressiveShape.extraSmall,
  }) {
    final outer = Radius.circular(outerCorner);
    final inner = Radius.circular(innerCorner);
    final isFirst = index == 0;
    final isLast = index == count - 1;
    return BorderRadius.only(
      topLeft: isFirst ? outer : inner,
      topRight: isFirst ? outer : inner,
      bottomLeft: isLast ? outer : inner,
      bottomRight: isLast ? outer : inner,
    );
  }

  @override
  Widget build(BuildContext context) {
    final count = children.length;
    if (count == 0) return const SizedBox.shrink();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < count; i++) ...[
          if (i > 0) SizedBox(height: spacing),
          ExpressiveGroupSegment(
            index: i,
            count: count,
            outerCorner: outerCorner,
            innerCorner: innerCorner,
            child: children[i],
          ),
        ],
      ],
    );
  }
}

// ÑÑ‚Ñ€Ð¾ÐºÐ° Ð³Ñ€ÑƒÐ¿Ð¿Ñ‹ Ñ‚Ð°Ð¼, Ð³Ð´Ðµ ÑÐ°Ð¼Ñƒ Ð³Ñ€ÑƒÐ¿Ð¿Ñƒ Ð¾Ð´Ð½Ð¸Ð¼ Column Ð½Ðµ ÑÐ¾Ð±Ñ€Ð°Ñ‚ÑŒ: Ð² ÑÐ¿Ð¸ÑÐºÐµ Ñ Ð¿ÐµÑ€ÐµÐ½Ð¾ÑÐ¾Ð¼
class ExpressiveGroupSegment extends StatelessWidget {
  const ExpressiveGroupSegment({
    super.key,
    required this.index,
    required this.count,
    required this.child,
    this.outerCorner = ExpressiveShape.extraLarge,
    this.innerCorner = ExpressiveShape.extraSmall,
    this.radius,
  });

  final int index;
  final int count;
  final Widget child;
  final double outerCorner;
  final double innerCorner;

  // ÑƒÐ³Ð»Ñ‹ Ð² Ð´Ð²Ð¸Ð¶ÐµÐ½Ð¸Ð¸, ÐºÐ¾Ð³Ð´Ð° Ð¼ÐµÑÑ‚Ð¾ Ð² Ð³Ñ€ÑƒÐ¿Ð¿Ðµ Ð¸Ñ… ÑƒÐ¶Ðµ Ð½Ðµ Ð·Ð°Ð´Ð°Ñ‘Ñ‚
  final BorderRadius? radius;

  @override
  Widget build(BuildContext context) {
    final radius =
        this.radius ??
        ExpressiveGroup.segmentRadius(
          index: index,
          count: count,
          outerCorner: outerCorner,
          innerCorner: innerCorner,
        );
    return _ExpressiveGroupScope(
      radius: radius,
      child: TvFocusHighlight(radius: radius, child: child),
    );
  }
}

class ExpressiveSectionHeader extends StatelessWidget {
  final String title;
  final IconData? icon;

  final Widget? trailing;

  const ExpressiveSectionHeader(
    this.title, {
    super.key,
    this.icon,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = Text(
      title,
      style: theme.textTheme
          .emphasized(theme.textTheme.titleSmall)
          ?.copyWith(color: scheme.primary),
    );

    final heading = Semantics(
      header: true,
      child: icon == null
          ? label
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ExpressiveIconBadge(
                  icon: icon!,
                  size: 28,
                  iconSize: ExpressiveIconSize.inline,
                ),
                const SizedBox(width: ExpressiveSpacing.small),
                Flexible(child: label),
              ],
            ),
    );

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(8, 20, 8, 8),
      child: trailing == null
          ? heading
          : OverflowBar(
              alignment: MainAxisAlignment.spaceBetween,
              spacing: ExpressiveSpacing.medium,
              overflowSpacing: ExpressiveSpacing.small,
              children: [heading, trailing!],
            ),
    );
  }
}

// Ð²Ð½ÑƒÑ‚Ñ€Ð¸ Material: ListTile Ñ€Ð¸ÑÑƒÐµÑ‚ Ð²ÑÐ¿Ð»ÐµÑÐº Ð½Ð° Ð±Ð»Ð¸Ð¶Ð°Ð¹ÑˆÐµÐ¼ Material-Ð¿Ñ€ÐµÐ´ÐºÐµ
class ExpressiveCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;

  final Color? outline;

  final double corner;

  const ExpressiveCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.color,
    this.outline,
    this.corner = ExpressiveShape.extraLarge,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: color ?? scheme.surfaceContainerHigh,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: ExpressiveShape.radius(corner),
        side: outline == null
            ? BorderSide.none
            : BorderSide(color: outline!, width: 1.5),
      ),
      child: Padding(padding: padding, child: child),
    );
  }
}

class ExpressiveActionTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;
  final ExpressiveAccent accent;
  final bool danger;

  final bool selected;

  const ExpressiveActionTile({
    super.key,
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.accent = ExpressiveAccent.secondary,
    this.danger = false,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final selectedColor = danger
        ? scheme.errorContainer
        : scheme.secondaryContainer;
    final onSelected = danger
        ? scheme.onErrorContainer
        : scheme.onSecondaryContainer;

    final Color iconBg;
    final Color iconFg;
    final Color titleColor;
    if (selected) {
      iconBg = onSelected.withValues(alpha: 0.12);
      iconFg = onSelected;
      titleColor = onSelected;
    } else if (danger) {
      iconBg = scheme.errorContainer;
      iconFg = scheme.onErrorContainer;
      titleColor = scheme.error;
    } else {
      iconBg = accent.container(scheme);
      iconFg = accent.onContainer(scheme);
      titleColor = scheme.onSurface;
    }
    final selectionIndicator = selected
        ? Icon(
            Icons.check_rounded,
            size: ExpressiveIconSize.medium,
            color: onSelected,
          )
        : const SizedBox.square(dimension: ExpressiveIconSize.medium);

    return Semantics(
      selected: selected ? true : null,
      child: ExpressiveGroupTile(
        onTap: onTap,
        color: selected ? selectedColor : null,
        child: Row(
          children: [
            ExpressiveIconBadge(
              icon: icon,
              background: iconBg,
              foreground: iconFg,
            ),
            const SizedBox(width: ExpressiveSpacing.medium),
            Expanded(
              child: _ExpressiveTileText(
                title: title,
                subtitle: subtitle,
                titleColor: titleColor,
                subtitleColor: selected ? onSelected : scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: ExpressiveSpacing.medium),
            if (MediaQuery.maybeDisableAnimationsOf(context) ?? false)
              selectionIndicator
            else
              AnimatedSwitcher(
                duration: ExpressiveMotion.durationFast,
                switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                child: selectionIndicator,
              ),
          ],
        ),
      ),
    );
  }
}

class _ExpressiveTileText extends StatelessWidget {
  const _ExpressiveTileText({
    required this.title,
    required this.subtitle,
    required this.titleColor,
    required this.subtitleColor,
  });

  final String title;
  final String? subtitle;
  final Color titleColor;
  final Color subtitleColor;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: textTheme.titleMedium?.copyWith(color: titleColor)),
        if (subtitle case final subtitle?) ...[
          const SizedBox(height: ExpressiveSpacing.hairline),
          Text(
            subtitle,
            style: textTheme.bodyMedium?.copyWith(color: subtitleColor),
          ),
        ],
      ],
    );
  }
}

class _ExpressiveGroupScope extends InheritedWidget {
  final BorderRadius radius;

  const _ExpressiveGroupScope({required this.radius, required super.child});

  static BorderRadius? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_ExpressiveGroupScope>()
      ?.radius;

  @override
  bool updateShouldNotify(_ExpressiveGroupScope oldWidget) =>
      oldWidget.radius != radius;
}

// unbounded: SpringSimulation Ð¿ÐµÑ€ÐµÐ»ÐµÑ‚Ð°ÐµÑ‚ Ñ†ÐµÐ»ÑŒ, bounded-ÐºÐ¾Ð½Ñ‚Ñ€Ð¾Ð»Ð»ÐµÑ€ ÑÑ€ÐµÐ·Ð°Ð» Ð±Ñ‹ Ð¾Ñ‚ÑÐºÐ¾Ðº
class ExpressiveGroupTile extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  final Color? color;

  final BorderRadius? radius;

  final EdgeInsetsGeometry padding;

  const ExpressiveGroupTile({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.color,
    this.radius,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
  });

  @override
  State<ExpressiveGroupTile> createState() => _ExpressiveGroupTileState();
}

class _ExpressiveGroupTileState extends State<ExpressiveGroupTile>
    with SingleTickerProviderStateMixin {
  late final AnimationController _press = AnimationController.unbounded(
    vsync: this,
  );
  Timer? _release;
  bool _pressed = false;

  bool get _enabled => widget.onTap != null || widget.onLongPress != null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _release?.cancel();
      _press.value = _pressed && _enabled ? 1 : 0;
    }
  }

  @override
  void didUpdateWidget(covariant ExpressiveGroupTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_enabled &&
        (oldWidget.onTap != null || oldWidget.onLongPress != null)) {
      _highlightChanged(false);
    }
  }

  @override
  void dispose() {
    _release?.cancel();
    _press.dispose();
    super.dispose();
  }

  void _springTo(double target) {
    ExpressiveMotion.springTo(
      _press,
      target,
      spring: ExpressiveMotion.spatialFast,
      snapToEnd: true,
    );
  }

  void _highlightChanged(bool pressed) {
    _release?.cancel();
    _pressed = pressed;
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _press.value = pressed ? 1 : 0;
    } else if (pressed) {
      _springTo(1);
    } else if (_enabled && _press.isAnimating && _press.value < 0.25) {
      _release = Timer(const Duration(milliseconds: 48), () => _springTo(0));
    } else {
      _springTo(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final base =
        widget.radius ??
        _ExpressiveGroupScope.maybeOf(context) ??
        ExpressiveShape.radius(ExpressiveShape.extraLarge);
    final pressed = ExpressiveShape.pressedRadius(base);
    final content = Padding(padding: widget.padding, child: widget.child);

    return AnimatedBuilder(
      animation: _press,
      builder: (context, child) {
        final t = _press.value.clamp(0.0, 1.0);
        return ClipRRect(
          borderRadius: BorderRadius.lerp(base, pressed, t)!,
          child: child,
        );
      },
      child: Material(
        color:
            TvFocusHighlight.containerOf(context) ??
            widget.color ??
            scheme.surfaceContainerHigh,
        child: InkWell(
          onTap: widget.onTap,
          onLongPress: widget.onLongPress == null
              ? null
              : () {
                  _highlightChanged(false);
                  widget.onLongPress?.call();
                },
          onHighlightChanged: _enabled ? _highlightChanged : null,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: _enabled ? ExpressiveSpacing.extraExtraLarge : 0,
            ),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: 1,
              heightFactor: 1,
              child: content,
            ),
          ),
        ),
      ),
    );
  }
}

class ExpressiveListSegment extends StatefulWidget {
  final Widget child;

  final BorderRadius radius;

  final bool selected;

  final Color color;
  final Color selectedColor;

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  final VoidCallback? onSecondaryTap;

  final Color? splashColor;
  final Color? highlightColor;

  static const double selectedCorner = ExpressiveShape.large;

  static const double innerCorner = ExpressiveShape.extraSmall;

  static const double outerCorner = ExpressiveShape.large;

  static const double gap = ExpressiveSpacing.extraSmall;

  const ExpressiveListSegment({
    super.key,
    required this.child,
    required this.radius,
    required this.color,
    required this.selectedColor,
    this.selected = false,
    this.onTap,
    this.onLongPress,
    this.onSecondaryTap,
    this.splashColor,
    this.highlightColor,
  });

  // Ð½Ð°Ñ‡Ð°Ð»Ð¾ Ð¸ ÐºÐ¾Ð½ÐµÑ†, Ð° Ð½Ðµ Ð»ÐµÐ²Ð¾ Ð¸ Ð¿Ñ€Ð°Ð²Ð¾: Ð² Ñ„Ð°Ñ€ÑÐ¸ ÑÐµÑ‚ÐºÐ° Ð·ÐµÑ€ÐºÐ°Ð»Ð¸Ñ‚ÑÑ
  static BorderRadiusDirectional segmentRadius({
    required int index,
    required int count,
    int columns = 1,
    double? endCorner,
  }) {
    final row = index ~/ columns;
    final col = index % columns;
    final rows = (count + columns - 1) ~/ columns;

    final isTop = row == 0;
    final isLastRow = row == rows - 1;
    final isBottom = isLastRow || index + columns >= count;
    final isStart = col == 0;
    final isEnd = col == columns - 1 || index == count - 1;

    const outer = Radius.circular(outerCorner);
    const inner = Radius.circular(innerCorner);
    final end = isLastRow && endCorner != null
        ? Radius.circular(endCorner)
        : outer;
    return BorderRadiusDirectional.only(
      topStart: isTop && isStart ? outer : inner,
      topEnd: isTop && isEnd ? outer : inner,
      bottomStart: isBottom && isStart ? end : inner,
      bottomEnd: isBottom && isEnd ? end : inner,
    );
  }

  // Ð¿Ð¾Ð»Ñ Ñ‚Ð¾Ð¶Ðµ Ð½Ð°Ð¿Ñ€Ð°Ð²Ð»ÐµÐ½Ð½Ñ‹Ðµ, Ð¸Ð½Ð°Ñ‡Ðµ Ð² Ñ„Ð°Ñ€ÑÐ¸ Ð·Ð°Ð·Ð¾Ñ€ Ð¼ÐµÐ¶Ð´Ñƒ ÐºÐ¾Ð»Ð¾Ð½ÐºÐ°Ð¼Ð¸ Ð´Ð²Ð¾Ð¸Ñ‚ÑÑ
  static EdgeInsetsDirectional segmentMargin({
    required int index,
    int columns = 1,
    double spacing = gap,
  }) {
    final half = spacing / 2;
    if (columns == 1) {
      return EdgeInsetsDirectional.fromSTEB(spacing, half, spacing, half);
    }
    final col = index % columns;
    return EdgeInsetsDirectional.fromSTEB(
      col == 0 ? spacing : half,
      half,
      col == columns - 1 ? spacing : half,
      half,
    );
  }

  @override
  State<ExpressiveListSegment> createState() => _ExpressiveListSegmentState();
}

class _ExpressiveListSegmentState extends State<ExpressiveListSegment>
    with TickerProviderStateMixin {
  late final AnimationController _shape = AnimationController.unbounded(
    vsync: this,
  )..value = widget.selected ? 1 : 0;
  late final AnimationController _tint = AnimationController.unbounded(
    vsync: this,
  )..value = widget.selected ? 1 : 0;
  late final Listenable _merged = Listenable.merge([_shape, _tint]);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _shape.value = _tint.value = widget.selected ? 1 : 0;
    }
  }

  @override
  void didUpdateWidget(covariant ExpressiveListSegment oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selected == widget.selected) return;
    final target = widget.selected ? 1.0 : 0.0;
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _shape.value = _tint.value = target;
      return;
    }
    ExpressiveMotion.springTo(
      _shape,
      target,
      spring: ExpressiveMotion.spatialDefault,
      snapToEnd: true,
    );
    ExpressiveMotion.springTo(
      _tint,
      target,
      spring: ExpressiveMotion.effectsDefault,
      snapToEnd: true,
    );
  }

  @override
  void dispose() {
    _shape.dispose();
    _tint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final selectedRadius = ExpressiveShape.radius(
      ExpressiveListSegment.selectedCorner,
    );

    final body = AnimatedBuilder(
      animation: _merged,
      builder: (context, child) {
        final shape = _shape.value.clamp(0.0, 1.0);
        final tint = _tint.value.clamp(0.0, 1.0);
        return ClipRRect(
          borderRadius: BorderRadius.lerp(
            widget.radius,
            selectedRadius,
            shape,
          )!,
          child: Material(
            color:
                TvFocusHighlight.containerOf(context) ??
                Color.lerp(widget.color, widget.selectedColor, tint),
            child: child,
          ),
        );
      },
      child: InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        onSecondaryTap: widget.onSecondaryTap,
        splashColor: widget.splashColor,
        highlightColor: widget.highlightColor,
        child: widget.child,
      ),
    );
    return TvFocus.enabled
        ? TvFocusHighlight(radius: widget.radius, child: body)
        : body;
  }
}

class ExpressiveSwitchTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final EdgeInsetsGeometry padding;

  const ExpressiveSwitchTile({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabled = onChanged != null;
    final disabled = scheme.onSurface.withValues(alpha: 0.38);
    final label = Row(
      children: [
        ExpressiveIconBadge(
          icon: icon,
          foreground: enabled ? null : disabled,
          background: enabled ? null : scheme.onSurface.withValues(alpha: 0.12),
          accent: value
              ? ExpressiveAccent.tertiary
              : ExpressiveAccent.secondary,
        ),
        const SizedBox(width: ExpressiveSpacing.medium),
        Expanded(
          child: _ExpressiveTileText(
            title: title,
            subtitle: subtitle,
            titleColor: enabled ? scheme.onSurface : disabled,
            subtitleColor: enabled ? scheme.onSurfaceVariant : disabled,
          ),
        ),
      ],
    );
    final toggle = ExcludeFocus(
      child: Switch(value: value, onChanged: onChanged),
    );

    return MergeSemantics(
      child: ExpressiveGroupTile(
        padding: padding,
        onTap: enabled ? () => onChanged!(!value) : null,
        child: LayoutBuilder(
          builder: (context, constraints) {
            const inlineControlsWidth = 136;
            final titleSize = theme.textTheme.titleMedium?.fontSize ?? 16;
            final minInlineWidth =
                inlineControlsWidth +
                6 * MediaQuery.textScalerOf(context).scale(titleSize);
            if (constraints.maxWidth < minInlineWidth) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  label,
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: toggle,
                  ),
                ],
              );
            }
            return Row(
              children: [
                Expanded(child: label),
                const SizedBox(width: ExpressiveSpacing.medium),
                toggle,
              ],
            );
          },
        ),
      ),
    );
  }
}
