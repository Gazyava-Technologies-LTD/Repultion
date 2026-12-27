import '../../l10n/strings.dart';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Calm M3 circular loading indicator that stops ticking under reduced motion,
/// disabled [TickerMode], or hidden app lifecycle states.
class AgyLoadingIndicator extends StatefulWidget {
  const AgyLoadingIndicator({
    super.key,
    this.size = 28,
    this.color,
    this.strokeWidth,
    this.semanticsLabel,
  });

  final double size;
  final Color? color;
  final double? strokeWidth;
  final String? semanticsLabel;

  @override
  State<AgyLoadingIndicator> createState() => _AgyLoadingIndicatorState();
}

class _AgyLoadingIndicatorState extends State<AgyLoadingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );
  late final AppLifecycleListener _lifecycle;
  ValueListenable<TickerModeData>? _ticking;
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: (_) => _sync());
  }

  void _followTickerMode() {
    final next = TickerMode.getValuesNotifier(context);
    if (next != _ticking) {
      _ticking?.removeListener(_sync);
      _ticking = next..addListener(_sync);
    }
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _followTickerMode();
  }

  @override
  void activate() {
    super.activate();
    _followTickerMode();
  }

  void _sync() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final visible =
        lifecycle == null ||
        lifecycle == AppLifecycleState.resumed ||
        lifecycle == AppLifecycleState.inactive;
    final active = !_reduceMotion && (_ticking?.value.enabled ?? true) && visible;
    if (active) {
      if (!_controller.isAnimating) {
        _controller.repeat();
      }
    } else if (_controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _ticking?.removeListener(_sync);
    _lifecycle.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color ?? Theme.of(context).colorScheme.primary;
    final strokeWidth = widget.strokeWidth ?? (widget.size * 0.1).clamp(2.0, 3.2);
    return Semantics(
      label: widget.semanticsLabel ?? context.tr('Loading'),
      child: SizedBox.square(
        dimension: widget.size,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _ArcSpinnerPainter(
              progress: _reduceMotion ? null : _controller,
              color: color,
              strokeWidth: strokeWidth,
            ),
          ),
        ),
      ),
    );
  }
}

class _ArcSpinnerPainter extends CustomPainter {
  _ArcSpinnerPainter({
    required this.progress,
    required this.color,
    required this.strokeWidth,
  }) : super(repaint: progress);

  final Animation<double>? progress;
  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = (math.min(size.width, size.height) - strokeWidth) / 2;
    if (radius <= 0) return;

    final trackPaint = Paint()
      ..color = color.withValues(alpha: 0.16)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    canvas.drawCircle(center, radius, trackPaint);

    final arcPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    final t = progress?.value ?? 0.0;
    final startAngle = -math.pi / 2 + (t * math.pi * 2);
    final sweepAngle = progress == null
        ? math.pi * 0.9
        : math.pi * (0.65 + 0.35 * math.sin(t * math.pi * 2));
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      startAngle,
      sweepAngle,
      false,
      arcPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _ArcSpinnerPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.color != color ||
      oldDelegate.strokeWidth != strokeWidth;
}
