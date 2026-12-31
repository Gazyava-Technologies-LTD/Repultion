import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';

import 'tokens.dart';

class ExpressiveIconBadge extends StatelessWidget {
  const ExpressiveIconBadge({
    super.key,
    required this.icon,
    this.accent = ExpressiveAccent.primary,
    this.background,
    this.foreground,
    this.size = 40,
    this.iconSize = ExpressiveIconSize.medium,
    this.borderRadius,
  });

  final IconData icon;
  final ExpressiveAccent accent;
  final Color? background;
  final Color? foreground;
  final double size;
  final double iconSize;
  final BorderRadius? borderRadius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: background ?? accent.container(scheme),
        shape: RoundedRectangleBorder(
          borderRadius: borderRadius ?? BorderRadius.circular(size * 0.28),
        ),
      ),
      child: Icon(
        icon,
        size: iconSize,
        color: foreground ?? accent.onContainer(scheme),
      ),
    );
  }
}

class ExpressiveNotice extends StatelessWidget {
  const ExpressiveNotice({
    super.key,
    required this.color,
    required this.text,
    this.icon,
    this.outlined = false,
    this.textColor,
    this.action,
    this.maxLines,
    this.overflowAlignment = OverflowBarAlignment.start,
  });

  final Color color;
  final String text;
  final IconData? icon;
  final bool outlined;
  final Color? textColor;
  final Widget? action;
  final int? maxLines;
  final OverflowBarAlignment overflowAlignment;

  static const double _fillOpacity = 0.12;
  static const double _outlineOpacity = 0.32;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodyMedium?.copyWith(
      color: textColor ?? theme.colorScheme.onSurface,
    );
    final message = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (icon != null) ...[
          Padding(
            padding: const EdgeInsets.only(top: ExpressiveSpacing.hairline),
            child: Icon(icon, size: ExpressiveIconSize.inline, color: color),
          ),
          const SizedBox(width: ExpressiveSpacing.small),
        ],
        Flexible(
          child: Text(
            text,
            style: style,
            maxLines: maxLines,
            overflow: maxLines == null ? null : TextOverflow.ellipsis,
          ),
        ),
      ],
    );

    return Container(
      padding: const EdgeInsets.all(ExpressiveSpacing.medium),
      decoration: BoxDecoration(
        color: color.withValues(alpha: _fillOpacity),
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        border: outlined
            ? Border.all(color: color.withValues(alpha: _outlineOpacity))
            : null,
      ),
      child: action == null
          ? message
          : OverflowBar(
              alignment: MainAxisAlignment.spaceBetween,
              spacing: ExpressiveSpacing.medium,
              overflowSpacing: ExpressiveSpacing.extraSmall,
              overflowAlignment: overflowAlignment,
              children: [message, action!],
            ),
    );
  }
}

class ExpressiveGroup extends StatelessWidget {
  const ExpressiveGroup({
    super.key,
    required this.children,
    this.outerCorner = ExpressiveShape.extraLarge,
    this.innerCorner = ExpressiveShape.extraSmall,
    this.spacing = ExpressiveSpacing.hairline,
  });

  final List<Widget> children;
  final double outerCorner;
  final double innerCorner;
  final double spacing;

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
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < count; i++) ...[
          if (i > 0) SizedBox(height: spacing),
          _ExpressiveGroupScope(
            radius: segmentRadius(
              index: i,
              count: count,
              outerCorner: outerCorner,
              innerCorner: innerCorner,
            ),
            child: children[i],
          ),
        ],
      ],
    );
  }
}

class ExpressiveSectionHeader extends StatelessWidget {
  const ExpressiveSectionHeader(
    this.title, {
    super.key,
    this.icon,
    this.trailing,
  });

  final String title;
  final IconData? icon;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = Text(
      title,
      style: theme.textTheme.titleSmall?.copyWith(
        fontWeight: FontWeight.w700,
        color: scheme.primary,
      ),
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

class ExpressiveCard extends StatelessWidget {
  const ExpressiveCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.color,
    this.outline,
    this.corner = ExpressiveShape.extraLarge,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? outline;
  final double corner;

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

class _ExpressiveGroupScope extends InheritedWidget {
  const _ExpressiveGroupScope({required this.radius, required super.child});

  final BorderRadius radius;

  static BorderRadius? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_ExpressiveGroupScope>()
      ?.radius;

  @override
  bool updateShouldNotify(_ExpressiveGroupScope oldWidget) =>
      oldWidget.radius != radius;
}

class ExpressiveGroupTile extends StatefulWidget {
  const ExpressiveGroupTile({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.color,
    this.radius,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Color? color;
  final BorderRadius? radius;
  final EdgeInsetsGeometry padding;

  @override
  State<ExpressiveGroupTile> createState() => _ExpressiveGroupTileState();
}

class _ExpressiveGroupTileState extends State<ExpressiveGroupTile>
    with SingleTickerProviderStateMixin {
  static const Duration _minPressHold = Duration(milliseconds: 60);

  late final AnimationController _press = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 140),
  );
  late final Animation<double> _curve = CurvedAnimation(
    parent: _press,
    curve: ExpressiveMotion.emphasizedDecelerate,
  );
  bool _pressed = false;
  bool _holdElapsed = true;
  Timer? _holdTimer;

  bool get _enabled => widget.onTap != null || widget.onLongPress != null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _holdTimer?.cancel();
      _holdTimer = null;
      _holdElapsed = true;
      _press.value = _pressed && _enabled ? 1 : 0;
    }
  }

  @override
  void didUpdateWidget(covariant ExpressiveGroupTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_enabled &&
        (oldWidget.onTap != null || oldWidget.onLongPress != null)) {
      _holdTimer?.cancel();
      _holdTimer = null;
      _holdElapsed = true;
      _highlightChanged(false);
    }
  }

  @override
  void dispose() {
    _holdTimer?.cancel();
    _press.dispose();
    super.dispose();
  }

  double _pressedCorner(double corner) => switch (corner) {
    >= 999 => corner,
    >= ExpressiveShape.extraLarge => ExpressiveShape.largeIncreased,
    >= ExpressiveShape.large => ExpressiveShape.medium,
    >= ExpressiveShape.small => ExpressiveShape.extraSmall,
    _ => corner,
  };

  BorderRadius _pressedRadius(BorderRadius base) => BorderRadius.only(
    topLeft: Radius.circular(_pressedCorner(base.topLeft.x)),
    topRight: Radius.circular(_pressedCorner(base.topRight.x)),
    bottomLeft: Radius.circular(_pressedCorner(base.bottomLeft.x)),
    bottomRight: Radius.circular(_pressedCorner(base.bottomRight.x)),
  );

  void _highlightChanged(bool pressed) {
    _pressed = pressed;
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _holdTimer?.cancel();
      _holdTimer = null;
      _holdElapsed = true;
      _press.value = pressed ? 1 : 0;
    } else if (pressed) {
      _holdTimer?.cancel();
      _holdElapsed = false;
      _holdTimer = Timer(_minPressHold, () {
        _holdTimer = null;
        _holdElapsed = true;
        if (mounted && !_pressed) {
          _press.reverse();
        }
      });
      _press.forward();
    } else if (_holdElapsed) {
      _press.reverse();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final base =
        widget.radius ??
        _ExpressiveGroupScope.maybeOf(context) ??
        ExpressiveShape.radius(ExpressiveShape.extraLarge);
    final pressed = _pressedRadius(base);
    final content = Padding(padding: widget.padding, child: widget.child);

    return AnimatedBuilder(
      animation: _curve,
      builder: (context, child) {
        return ClipRRect(
          borderRadius: BorderRadius.lerp(base, pressed, _curve.value)!,
          child: child,
        );
      },
      child: Material(
        color: widget.color ?? scheme.surfaceContainerHigh,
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
              heightFactor: 1,
              child: content,
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact Material 3 Expressive tonal pill showing which model is currently
/// executing an active conversation turn.
class RunningModelBadge extends StatelessWidget {
  const RunningModelBadge({
    super.key,
    required this.modelLabel,
    required this.tooltip,
  });

  final String modelLabel;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        label: tooltip,
        child: Material(
          color: scheme.secondaryContainer.withValues(alpha: 0.72),
          shape: StadiumBorder(
            side: BorderSide(
              color: scheme.outlineVariant.withValues(alpha: 0.35),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Symbols.auto_awesome_rounded,
                  size: 12,
                  color: scheme.onSecondaryContainer,
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    modelLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSecondaryContainer,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
