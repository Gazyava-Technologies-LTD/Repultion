import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';
import 'on_screen.dart';
import 'shape_morph.dart';

class ShapeLoadingIndicator extends StatefulWidget {
  const ShapeLoadingIndicator({
    super.key,
    this.size = containerSize,
    this.color,
  });

  static const double containerSize = 48;

  // Ð²Ñ‹Ñ‚ÑÐ½ÑƒÑ‚Ñ‹Ðµ Ñ„Ð¸Ð³ÑƒÑ€Ñ‹ Ð½Ð° 45Â° Ð²Ñ‹Ð»ÐµÐ·Ð°ÑŽÑ‚ ÑƒÐ³Ð»Ð°Ð¼Ð¸ Ð·Ð° ÐºÐ²Ð°Ð´Ñ€Ð°Ñ‚, Ð¾Ñ‚ÑÑŽÐ´Ð° 38 Ð¸Ð· 48
  static const double activeScale = 38 / 48;

  final double size;

  final Color? color;

  @override
  State<ShapeLoadingIndicator> createState() => _ShapeLoadingIndicatorState();
}

class _ShapeLoadingIndicatorState extends State<ShapeLoadingIndicator>
    with TickerProviderStateMixin {
  late final ShapeMorphCycle _cycle = ShapeMorphCycle(
    vsync: this,
    asleep: _reduceMotion || !onScreen(_ticking),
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

  void _sync() => _cycle.asleep = _reduceMotion || !onScreen(_ticking);

  @override
  void dispose() {
    _ticking?.removeListener(_sync);
    _lifecycle.dispose();
    _cycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color ?? AppTheme.accent(context);
    return SizedBox.square(
      dimension: widget.size,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _reduceMotion
              ? MorphPainter.still(
                  scale: ShapeLoadingIndicator.activeScale,
                  color: color,
                )
              : MorphPainter.cycle(
                  cycle: _cycle,
                  scale: ShapeLoadingIndicator.activeScale,
                  color: color,
                ),
        ),
      ),
    );
  }
}
