import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

/// Descriptor for a single option inside [ExpressiveSlidingToggle].
class ExpressiveToggleOption<T> {
  const ExpressiveToggleOption({
    required this.value,
    required this.label,
    this.icon,
    this.tooltip,
  });

  final T value;
  final String label;
  final IconData? icon;
  final String? tooltip;
}

/// High-refresh-rate (120Hz/180Hz/240Hz+) M3 Expressive segmented toggle with a
/// physics-driven sliding pill indicator.
///
/// The indicator is driven by a [SpringSimulation] attached to a vsync
/// [AnimationController] and moved via GPU [Transform.translate] inside a
/// [RepaintBoundary], avoiding layout passes during animation frames while
/// preserving velocity across rapid consecutive taps.
class ExpressiveSlidingToggle<T> extends StatefulWidget {
  const ExpressiveSlidingToggle({
    super.key,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.expand = true,
    this.compact = false,
    this.trackColor,
    this.indicatorColor,
    this.selectedForegroundColor,
    this.unselectedForegroundColor,
    this.corner = ExpressiveShape.full,
  });

  final List<ExpressiveToggleOption<T>> options;
  final T selected;
  final ValueChanged<T> onSelected;
  final bool expand;
  final bool compact;
  final Color? trackColor;
  final Color? indicatorColor;
  final Color? selectedForegroundColor;
  final Color? unselectedForegroundColor;
  final double corner;

  @override
  State<ExpressiveSlidingToggle<T>> createState() =>
      _ExpressiveSlidingToggleState<T>();
}

class _ExpressiveSlidingToggleState<T>
    extends State<ExpressiveSlidingToggle<T>>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pos;
  int? _pressedIndex;

  int _selectedIndex(T value) =>
      widget.options.indexWhere((o) => o.value == value);

  int _indexFor(T value) {
    final idx = _selectedIndex(value);
    return idx < 0 ? 0 : idx;
  }

  @override
  void initState() {
    super.initState();
    _pos = AnimationController.unbounded(
      vsync: this,
      value: _indexFor(widget.selected).toDouble(),
    );
  }

  @override
  void didUpdateWidget(covariant ExpressiveSlidingToggle<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldRawIdx = _selectedIndex(oldWidget.selected);
    final newRawIdx = _selectedIndex(widget.selected);
    if (newRawIdx < 0) return;
    final maxIdx = math.max(0, widget.options.length - 1).toDouble();
    final clampedTarget = newRawIdx.toDouble().clamp(0.0, maxIdx);
    if (oldRawIdx < 0) {
      _pos.stop();
      _pos.value = clampedTarget;
      return;
    }
    if ((_pos.value - clampedTarget).abs() < 0.0005 && !_pos.isAnimating) {
      return;
    }
    if (oldRawIdx == newRawIdx &&
        widget.options.length == oldWidget.options.length) {
      return;
    }
    final disableAnimations =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (disableAnimations) {
      _pos.stop();
      _pos.value = clampedTarget;
    } else {
      final sim = SpringSimulation(
        ExpressiveMotion.springSpatialFast,
        _pos.value.clamp(0.0, maxIdx),
        clampedTarget,
        _pos.velocity,
        tolerance: const Tolerance(distance: 0.002, velocity: 0.005),
      );
      _pos.animateWith(sim);
    }
  }

  @override
  void dispose() {
    _pos.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final count = widget.options.length;
    if (count == 0) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final direction = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);

    final trackBg = widget.trackColor ?? scheme.surfaceContainer;
    final indicatorBg = widget.indicatorColor ?? scheme.secondaryContainer;
    final activeFg =
        widget.selectedForegroundColor ?? scheme.onSecondaryContainer;
    final inactiveFg =
        widget.unselectedForegroundColor ?? scheme.onSurfaceVariant;
    final textStyle =
        (widget.compact
            ? theme.textTheme.labelSmall
            : theme.textTheme.labelMedium) ??
        const TextStyle(fontSize: 12);
    final iconSize = widget.compact ? 14.0 : 16.0;
    final minHeight = widget.compact ? 28.0 : 34.0;
    const trackInset = 3.0;
    final outerRadius = ExpressiveShape.radius(widget.corner);
    final innerRadius = widget.corner == ExpressiveShape.full
        ? ExpressiveShape.radius(ExpressiveShape.full)
        : ExpressiveShape.radius(math.max(2.0, widget.corner - 2.0));

    return RepaintBoundary(
      child: LayoutBuilder(
        builder: (context, constraints) {
          double desiredSlotWidth = 0;
          if (!widget.expand) {
            for (final opt in widget.options) {
              final textW = TextPainter.computeWidth(
                text: TextSpan(
                  text: opt.label,
                  style: textStyle.copyWith(fontWeight: FontWeight.w600),
                ),
                textScaler: scaler,
                textDirection: direction,
              );
              final iconW = opt.icon != null ? iconSize + 5.0 : 0.0;
              final hPad = widget.compact ? 18.0 : 26.0;
              desiredSlotWidth = math.max(
                desiredSlotWidth,
                textW + iconW + hPad,
              );
            }
          }

          final hasBoundedWidth =
              constraints.hasBoundedWidth && constraints.maxWidth.isFinite;
          final maxAvailable = hasBoundedWidth
              ? constraints.maxWidth
              : (desiredSlotWidth * count + trackInset * 2);
          final totalWidth = widget.expand && hasBoundedWidth
              ? maxAvailable
              : math.min(
                  maxAvailable,
                  math.max(48.0 * count, desiredSlotWidth * count + trackInset * 2),
                );
          final innerWidth = math.max(0.0, totalWidth - trackInset * 2);
          final slotWidth = count > 0 ? innerWidth / count : 0.0;
          final isRtl = direction == TextDirection.rtl;

          return Container(
            width: totalWidth,
            padding: const EdgeInsets.all(trackInset),
            decoration: BoxDecoration(
              color: trackBg,
              borderRadius: outerRadius,
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.32),
              ),
            ),
            child: AnimatedBuilder(
              animation: _pos,
              builder: (context, _) {
                final hasSelection = _selectedIndex(widget.selected) >= 0;
                final posValue = _pos.value.clamp(
                  0.0,
                  math.max(0, count - 1).toDouble(),
                );
                final visualIndex = isRtl ? (count - 1 - posValue) : posValue;
                final isPressed = _pressedIndex != null;

                return Stack(
                  children: [
                    // Sliding pill indicator moved strictly on GPU via Transform.
                    // Hidden when selected does not match any option (e.g. unset state).
                    if (hasSelection)
                      Positioned.fill(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Transform.translate(
                            offset: Offset(visualIndex * slotWidth, 0),
                            child: AnimatedScale(
                              scale: isPressed ? 0.96 : 1.0,
                              duration: disableAnimations
                                  ? Duration.zero
                                  : const Duration(milliseconds: 90),
                              curve: ExpressiveMotion.emphasizedDecelerate,
                              child: Container(
                                width: slotWidth,
                                decoration: BoxDecoration(
                                  color: indicatorBg,
                                  borderRadius: innerRadius,
                                  boxShadow: [
                                    BoxShadow(
                                      color: scheme.shadow.withValues(
                                        alpha:
                                            theme.brightness == Brightness.dark
                                            ? 0.22
                                            : 0.08,
                                      ),
                                      blurRadius: 4,
                                      offset: const Offset(0, 1),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    Row(
                      mainAxisSize: MainAxisSize.max,
                      children: [
                        for (var i = 0; i < count; i++)
                          _buildSlot(
                            context,
                            index: i,
                            option: widget.options[i],
                            activeWeight: hasSelection
                                ? (1.0 - (posValue - i).abs()).clamp(0.0, 1.0)
                                : 0.0,
                            selected: widget.options[i].value == widget.selected,
                            activeFg: activeFg,
                            inactiveFg: inactiveFg,
                            textStyle: textStyle,
                            iconSize: iconSize,
                            minHeight: minHeight,
                            radius: innerRadius,
                          ),
                      ],
                    ),
                  ],
                );
              },
            ),
          );
        },
      ),
    );
  }

  Widget _buildSlot(
    BuildContext context, {
    required int index,
    required ExpressiveToggleOption<T> option,
    required double activeWeight,
    required bool selected,
    required Color activeFg,
    required Color inactiveFg,
    required TextStyle textStyle,
    required double iconSize,
    required double minHeight,
    required BorderRadius radius,
  }) {
    final fg = Color.lerp(inactiveFg, activeFg, activeWeight) ?? activeFg;
    final weight = activeWeight >= 0.5 ? FontWeight.w600 : FontWeight.w500;

    Widget content = ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: widget.compact ? 6 : 10,
          vertical: widget.compact ? 4 : 5,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (option.icon != null) ...[
              Icon(option.icon, size: iconSize, color: fg),
              const SizedBox(width: 5),
            ],
            Flexible(
              child: Text(
                option.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: textStyle.copyWith(color: fg, fontWeight: weight),
              ),
            ),
          ],
        ),
      ),
    );

    if (option.tooltip != null) {
      content = Tooltip(message: option.tooltip!, child: content);
    }

    return Expanded(
      child: Semantics(
        selected: selected,
        button: true,
        inMutuallyExclusiveGroup: true,
        child: Material(
          color: Colors.transparent,
          borderRadius: radius,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            borderRadius: radius,
            onHighlightChanged: (down) {
              if (!mounted) return;
              if (down && _pressedIndex != index) {
                setState(() => _pressedIndex = index);
              } else if (!down && _pressedIndex == index) {
                setState(() => _pressedIndex = null);
              }
            },
            onTap: () {
              if (option.value != widget.selected) {
                widget.onSelected(option.value);
              }
            },
            child: content,
          ),
        ),
      ),
    );
  }
}

/// Smooth GPU-composited fade + subtle slide transition between tab or mode
/// bodies, isolated in a [RepaintBoundary] for consistent 180Hz+ frame pacing.
class ExpressiveFadeSlideSwitcher extends StatelessWidget {
  const ExpressiveFadeSlideSwitcher({
    super.key,
    required this.child,
    this.duration = ExpressiveMotion.durationFast,
    this.slideOffset = const Offset(0, 0.016),
    this.fillStack = true,
  });

  final Widget child;
  final Duration duration;
  final Offset slideOffset;
  final bool fillStack;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return RepaintBoundary(
      child: AnimatedSwitcher(
        duration: reduceMotion ? Duration.zero : duration,
        switchInCurve: ExpressiveMotion.spatialFastCurve,
        switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
        layoutBuilder: (current, previous) {
          Widget wrap(Widget page, {required bool active}) => ExcludeFocus(
            key: page.key,
            excluding: !active,
            child: ExcludeSemantics(
              excluding: !active,
              child: IgnorePointer(ignoring: !active, child: page),
            ),
          );
          return Stack(
            fit: fillStack ? StackFit.expand : StackFit.loose,
            alignment: Alignment.topCenter,
            children: [
              for (final prev in previous) wrap(prev, active: false),
              if (current != null) wrap(current, active: true),
            ],
          );
        },
        transitionBuilder: (child, animation) {
          if (reduceMotion) return child;
          final isIncoming = child.key == this.child.key;
          if (!isIncoming || slideOffset == Offset.zero) {
            return FadeTransition(opacity: animation, child: child);
          }
          return FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: slideOffset,
                end: Offset.zero,
              ).animate(animation),
              child: child,
            ),
          );
        },
        child: child,
      ),
    );
  }
}
