import '../../l10n/strings.dart';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Calm M3 circular loading indicator that stops ticking under reduced motion,
/// disabled [TickerMode], or hidden app lifecycle states.
class AgyLoadingIndicator extends StatefulWidget {
  const AgyLoadingIndicator({
    super.key,
    this.size = 32,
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
    final strokeWidth =
        widget.strokeWidth ?? (widget.size * 0.115).clamp(2.2, 3.6);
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

/// Material Design 3 Expressive morphing-shape loading indicator.
///
/// Cycles smoothly through soft rounded M3 Expressive silhouettes (4-lobe
/// clover, squircle, 6-lobe scallop, rounded triangle) inside an optional
/// circular `primaryContainer` badge, and stops ticking automatically under
/// reduced motion, disabled [TickerMode], or hidden app lifecycle states.
class AgyExpressiveLoadingIndicator extends StatefulWidget {
  const AgyExpressiveLoadingIndicator({
    super.key,
    this.size = 28,
    this.contained = true,
    this.color,
    this.containerColor,
    this.semanticsLabel,
  });

  final double size;
  final bool contained;
  final Color? color;
  final Color? containerColor;
  final String? semanticsLabel;

  @override
  State<AgyExpressiveLoadingIndicator> createState() =>
      _AgyExpressiveLoadingIndicatorState();
}

class _AgyExpressiveLoadingIndicatorState
    extends State<AgyExpressiveLoadingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2600),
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
    final scheme = Theme.of(context).colorScheme;
    final shapeColor = widget.color ??
        (widget.contained ? scheme.onPrimaryContainer : scheme.primary);
    final bgColor = widget.contained
        ? (widget.containerColor ?? scheme.primaryContainer)
        : null;

    return Semantics(
      label: widget.semanticsLabel ?? 'Working',
      child: SizedBox.square(
        dimension: widget.size,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _ExpressiveMorphPainter(
              progress: _reduceMotion ? null : _controller,
              shapeColor: shapeColor,
              containerColor: bgColor,
            ),
          ),
        ),
      ),
    );
  }
}

class _ExpressiveMorphPainter extends CustomPainter {
  _ExpressiveMorphPainter({
    required this.progress,
    required this.shapeColor,
    required this.containerColor,
  }) : super(repaint: progress);

  final Animation<double>? progress;
  final Color shapeColor;
  final Color? containerColor;

  static const int _shapeCount = 4;
  static const int _samples = 72;

  static double _radiusForShape(int shapeIndex, double theta) {
    return switch (shapeIndex % _shapeCount) {
      // 0: Soft 4-lobe M3 clover
      0 => 0.82 + 0.20 * math.cos(4 * theta),
      // 1: Soft rounded squircle
      1 => math.pow(
        math.pow(math.cos(theta).abs(), 3.6) +
            math.pow(math.sin(theta).abs(), 3.6),
        -1 / 3.6,
      ).toDouble() * 0.88,
      // 2: Soft 6-lobe M3 scalloped flower
      2 => 0.86 + 0.14 * math.cos(6 * theta),
      // 3: Soft rounded 3-lobe / soft diamond
      _ => 0.84 + 0.18 * math.cos(3 * theta),
    };
  }

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final outerRadius = math.min(size.width, size.height) / 2;
    if (outerRadius <= 0) return;

    if (containerColor != null) {
      canvas.drawCircle(
        center,
        outerRadius,
        Paint()
          ..color = containerColor!
          ..style = PaintingStyle.fill
          ..isAntiAlias = true,
      );
    }

    final shapeRadius = containerColor != null
        ? outerRadius * 0.76
        : outerRadius * 0.94;
    final t = progress?.value ?? 0.0;
    final scaled = t * _shapeCount;
    final fromIdx = scaled.floor() % _shapeCount;
    final toIdx = (fromIdx + 1) % _shapeCount;
    final localT = scaled - scaled.floor();
    final easedT = Curves.easeInOutCubicEmphasized.transform(localT);
    // Gentle continuous rotation with an expressive impulse per morph step.
    final rotation =
        (t * math.pi * 2) + (easedT * (math.pi / 4));

    final path = Path();
    for (var i = 0; i <= _samples; i++) {
      final theta = (i / _samples) * math.pi * 2;
      final r0 = _radiusForShape(fromIdx, theta);
      final r1 = _radiusForShape(toIdx, theta);
      final r = (r0 + (r1 - r0) * easedT) * shapeRadius;
      final angle = theta + rotation;
      final x = center.dx + r * math.cos(angle);
      final y = center.dy + r * math.sin(angle);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    path.close();

    canvas.drawPath(
      path,
      Paint()
        ..color = shapeColor
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(covariant _ExpressiveMorphPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.shapeColor != shapeColor ||
      oldDelegate.containerColor != containerColor;
}

/// 2×2 four-dot activity indicator matching Antigravity's sidebar generating
/// spinner. Automatically pauses animation under reduced motion, disabled
/// [TickerMode], or hidden app lifecycle states.
class AgyFourDotSpinner extends StatefulWidget {
  const AgyFourDotSpinner({
    super.key,
    this.size = 16,
    this.color,
    this.semanticsLabel,
  });

  final double size;
  final Color? color;
  final String? semanticsLabel;

  @override
  State<AgyFourDotSpinner> createState() => _AgyFourDotSpinnerState();
}

class _AgyFourDotSpinnerState extends State<AgyFourDotSpinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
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
    final color = widget.color ?? Theme.of(context).colorScheme.onSurfaceVariant;
    return Semantics(
      label: widget.semanticsLabel ?? context.tr('Generating response'),
      child: SizedBox.square(
        dimension: widget.size,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _FourDotPainter(
              progress: _reduceMotion ? null : _controller,
              color: color,
            ),
          ),
        ),
      ),
    );
  }
}

class _FourDotPainter extends CustomPainter {
  _FourDotPainter({required this.progress, required this.color})
    : super(repaint: progress);

  final Animation<double>? progress;
  final Color color;

  // Clockwise traversal: top-left, top-right, bottom-right, bottom-left.
  static const List<Offset> _positions = [
    Offset(0.27, 0.27),
    Offset(0.73, 0.27),
    Offset(0.73, 0.73),
    Offset(0.27, 0.73),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final side = math.min(size.width, size.height);
    if (side <= 0) return;
    final radius = (side * 0.165).clamp(1.6, 3.4);
    final t = progress?.value;
    final paint = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    for (var i = 0; i < 4; i++) {
      final double alpha;
      if (t == null) {
        // Static reduced-motion pattern.
        alpha = 0.72;
      } else {
        final phase = (t * 4.0 - i) % 4.0;
        final wave = 0.5 + 0.5 * math.cos(phase * math.pi / 2.0);
        alpha = 0.26 + 0.74 * wave;
      }
      paint.color = color.withValues(alpha: alpha);
      canvas.drawCircle(
        Offset(_positions[i].dx * size.width, _positions[i].dy * size.height),
        radius,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _FourDotPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color;
}
