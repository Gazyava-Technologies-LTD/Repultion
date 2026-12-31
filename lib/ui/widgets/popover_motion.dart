import 'dart:math' as math;

import 'package:flutter/services.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

/// Smooth Material 3 Expressive entrance animation (fade + subtle scale + slide)
/// for anchored overlay popovers and side flyouts, driven purely by GPU
/// transition widgets inside a [RepaintBoundary] (zero per-frame rebuilds).
class PopoverMotion extends StatefulWidget {
  const PopoverMotion({
    super.key,
    required this.child,
    this.alignment = Alignment.bottomLeft,
    this.slideOffset = const Offset(0, 8),
    this.duration = ExpressiveMotion.durationFast,
  });

  final Widget child;
  final Alignment alignment;
  final Offset slideOffset;
  final Duration duration;

  @override
  State<PopoverMotion> createState() => _PopoverMotionState();
}

class _PopoverMotionState extends State<PopoverMotion>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration,
  );
  late final Animation<double> _curved = CurvedAnimation(
    parent: _controller,
    curve: ExpressiveMotion.spatialFastCurve,
  );
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.value = 1.0;
    } else {
      _controller.forward();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final opensAbove = AnchoredPopover.opensAboveOf(context);
    final origin = opensAbove
        ? widget.alignment
        : Alignment(widget.alignment.x, -widget.alignment.y);
    final scale = Tween<double>(begin: 0.96, end: 1.0).animate(_curved);
    final dx = widget.slideOffset.dx;
    final dy = widget.slideOffset.dy * (opensAbove ? 1 : -1);

    return RepaintBoundary(
      child: FadeTransition(
        opacity: _curved,
        child: ScaleTransition(
          scale: scale,
          alignment: origin,
          child: dx == 0 && dy == 0
              ? widget.child
              : AnimatedBuilder(
                  animation: _curved,
                  child: widget.child,
                  builder: (context, child) {
                    final inv = 1.0 - _curved.value;
                    return Transform.translate(
                      offset: Offset(dx * inv, dy * inv),
                      child: child,
                    );
                  },
                ),
        ),
      ),
    );
  }
}

/// Positions an overlay menu relative to its trigger, within the overlay.
class AnchoredPopover extends StatelessWidget {
  const AnchoredPopover({
    super.key,
    required this.layoutInfo,
    required this.child,
    this.alignRight = false,
  });

  final OverlayChildLayoutInfo layoutInfo;
  final Widget child;
  final bool alignRight;

  static bool opensAboveOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_PopoverDirection>()
          ?.opensAbove ??
      true;

  @override
  Widget build(BuildContext context) {
    final anchor = MatrixUtils.transformRect(
      layoutInfo.childPaintTransform,
      Offset.zero & layoutInfo.childSize,
    );
    final height = layoutInfo.overlaySize.height;
    const inset = _PopoverPlacement._margin + _PopoverPlacement._gap;
    final above = (anchor.top - inset).clamp(0.0, height);
    final below = (height - anchor.bottom - inset).clamp(0.0, height);
    final opensAbove = above >= below;
    return CustomSingleChildLayout(
      delegate: _PopoverPlacement(
        anchor,
        alignRight: alignRight,
        opensAbove: opensAbove,
        maxHeight: opensAbove ? above : below,
      ),
      child: _PopoverDirection(opensAbove: opensAbove, child: child),
    );
  }
}

class _PopoverDirection extends InheritedWidget {
  const _PopoverDirection({required this.opensAbove, required super.child});

  final bool opensAbove;

  @override
  bool updateShouldNotify(_PopoverDirection oldWidget) =>
      opensAbove != oldWidget.opensAbove;
}

class _PopoverPlacement extends SingleChildLayoutDelegate {
  const _PopoverPlacement(
    this.anchor, {
    required this.alignRight,
    required this.opensAbove,
    required this.maxHeight,
  });

  static const _margin = 8.0;
  static const _gap = 8.0;

  final Rect anchor;
  final bool alignRight;
  final bool opensAbove;
  final double maxHeight;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final viewport = constraints.deflate(const EdgeInsets.all(_margin));
    return BoxConstraints(
      maxWidth: viewport.maxWidth,
      maxHeight: math.min(viewport.maxHeight, maxHeight),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final left = alignRight ? anchor.right - childSize.width : anchor.left;
    final top = opensAbove
        ? anchor.top - _gap - childSize.height
        : anchor.bottom + _gap;
    return Offset(
      left.clamp(
        _margin,
        math.max(_margin, size.width - childSize.width - _margin),
      ),
      top.clamp(
        _margin,
        math.max(_margin, size.height - childSize.height - _margin),
      ),
    );
  }

  @override
  bool shouldRelayout(covariant _PopoverPlacement oldDelegate) =>
      anchor != oldDelegate.anchor ||
      alignRight != oldDelegate.alignRight ||
      opensAbove != oldDelegate.opensAbove ||
      maxHeight != oldDelegate.maxHeight;
}

/// Portal children share the shell's shortcut ancestors. Keep focus and
/// keyboard navigation inside the menu until it closes.
class PopoverFocus extends StatefulWidget {
  const PopoverFocus({super.key, required this.onDismiss, required this.child});

  final VoidCallback onDismiss;
  final Widget child;

  @override
  State<PopoverFocus> createState() => _PopoverFocusState();
}

class _PopoverFocusState extends State<PopoverFocus> {
  final _scope = FocusScopeNode(debugLabel: 'Popover');
  final _shortcuts = ShortcutManager(
    shortcuts: WidgetsApp.defaultShortcuts,
    modal: true,
  );

  @override
  void initState() {
    super.initState();
    // Wait for the portal to attach its focus scope. Preserve child autofocus.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_scope.hasFocus) _scope.requestFocus();
    });
  }

  @override
  void dispose() {
    _scope.dispose();
    _shortcuts.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Shortcuts.manager(
      manager: _shortcuts,
      child: DefaultTextEditingShortcuts(
        child: FocusScope(
          node: _scope,
          onKeyEvent: (_, event) {
            if (event.logicalKey != LogicalKeyboardKey.escape) {
              return KeyEventResult.ignored;
            }
            if (event is KeyDownEvent) widget.onDismiss();
            return KeyEventResult.handled;
          },
          child: widget.child,
        ),
      ),
    );
  }
}
