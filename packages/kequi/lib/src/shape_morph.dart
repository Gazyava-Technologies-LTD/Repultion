import 'dart:async';
import 'dart:math' as math;

import 'package:material_3p/material_shapes.dart';
import 'package:material_ui/material_ui.dart' hide MaterialShapes, RoundedPolygon;
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';

class ShapeMorphCycle extends ChangeNotifier {
  ShapeMorphCycle({required TickerProvider vsync, this._asleep = false}) {
    _morph = AnimationController.unbounded(vsync: vsync)
      ..addListener(notifyListeners);
    _rotation = AnimationController(
      vsync: vsync,
      duration: const Duration(milliseconds: _globalRotationDurationMillis),
    )..addListener(notifyListeners);
    if (!_asleep) _start();
  }

  static const _morphIntervalMillis = 650;
  static const _globalRotationDurationMillis = 4666;
  static const _quarterRotation = 90.0;

  static final List<RoundedPolygon> shapes = [
    MaterialShapes.softBurst,
    MaterialShapes.cookie9Sided,
    MaterialShapes.pentagon,
    MaterialShapes.pill,
    MaterialShapes.sunny,
    MaterialShapes.cookie4Sided,
    MaterialShapes.oval,
  ];

  // Morph ÑÐ¾Ð¿Ð¾ÑÑ‚Ð°Ð²Ð»ÑÐµÑ‚ ÐºÑ€Ð¸Ð²Ñ‹Ðµ Ð¿ÐµÑ€ÐµÐ±Ð¾Ñ€Ð¾Ð¼, Ð¸ Ð² build Ð¸Ð»Ð¸ Ð¿ÐµÐ¹Ð½Ñ‚ÐµÑ€Ðµ Ð¾Ð½ ÑÑ‚Ñ€Ð¾Ð¸Ð»ÑÑ Ð±Ñ‹ 60 Ñ€Ð°Ð· Ð² ÑÐµÐºÑƒÐ½Ð´Ñƒ
  static final List<Morph> morphs = [
    for (var i = 0; i < shapes.length; i++)
      Morph(shapes[i], shapes[(i + 1) % shapes.length]),
  ];

  static final _spring = SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: 200,
    ratio: 0.6,
  );

  // unbounded: Ð¿Ñ€ÑƒÐ¶Ð¸Ð½Ð° Ð¿ÐµÑ€ÐµÐ»ÐµÑ‚Ð°ÐµÑ‚ Ð·Ð° 1.0, Ð¾Ð±Ñ‹Ñ‡Ð½Ñ‹Ð¹ ÐºÐ¾Ð½Ñ‚Ñ€Ð¾Ð»Ð»ÐµÑ€ ÑÑ€ÐµÐ·Ð°Ð» Ð±Ñ‹ Ð¾Ñ‚Ð´Ð°Ñ‡Ñƒ
  late final AnimationController _morph;
  late final AnimationController _rotation;
  Timer? _timer;
  int _index = 0;
  double _stepAngle = 0;

  double _rotationOffset = 0;

  // Ð²Ñ€ÐµÐ¼Ñ Ð¿Ð»Ð°Ð½Ð¸Ñ€Ð¾Ð²Ñ‰Ð¸ÐºÐ°: Ð¿Ð¾ Ð½ÐµÐ¼Ñƒ Ñ‚Ð¸ÐºÐ°ÑŽÑ‚ ÐºÐ¾Ð½Ñ‚Ñ€Ð¾Ð»Ð»ÐµÑ€Ñ‹, Ð¸ Ð² Ñ‚ÐµÑÑ‚Ð°Ñ… Ð¾Ð½Ð¾ Ð¸Ð´Ñ‘Ñ‚ Ð¿Ð¾ pump
  static Duration get _now =>
      SchedulerBinding.instance.currentSystemFrameTimeStamp;

  static int _stepsNow(Duration now) =>
      now.inMilliseconds ~/ _morphIntervalMillis;

  // Ð¾ÐºÑ€ÑƒÐ³Ð»ÑÐµÐ¼ Ðº Ð³Ñ€Ð°Ð½Ð¸Ñ†Ðµ: Ñ‡Ð°ÑÑ‹ Ð¿Ð»Ð°Ð½Ð¸Ñ€Ð¾Ð²Ñ‰Ð¸ÐºÐ° Ð¾Ñ‚ÑÑ‚Ð°ÑŽÑ‚ Ð½Ð° ÐºÐ°Ð´Ñ€, Ð¸ floor Ð´Ð°Ð» Ð±Ñ‹ Ð¿Ñ€ÐµÐ¶Ð½Ð¸Ð¹ ÑˆÐ°Ð³
  static int _stepsAtBoundary(Duration now) =>
      (now.inMilliseconds + _morphIntervalMillis ~/ 2) ~/ _morphIntervalMillis;

  Morph? _settleMorph;

  bool get isSettling => _settleMorph != null;

  Morph get morph => _settleMorph ?? morphs[_index];

  double get progress => _morph.value;

  double get degrees =>
      progress * _quarterRotation +
      _stepAngle +
      (_rotation.value + _rotationOffset) * 360;

  void settle({required VoidCallback onDone}) {
    if (isSettling) return;
    _timer?.cancel();
    _timer = null;
    _settleMorph = Morph(shapes[(_index + 1) % shapes.length], _circle);
    _rotation.stop();
    _morph
      ..value = 0
      ..animateTo(
        1,
        duration: _settleDuration,
        curve: Curves.easeOutCubic,
      ).whenComplete(() {
        // TickerFuture Ð·Ð°Ð²ÐµÑ€ÑˆÐ°ÐµÑ‚ÑÑ Ð¸ Ð¿Ñ€Ð¸ Ð¾Ñ‚Ð¼ÐµÐ½Ðµ, Ð±ÐµÐ· Ð¿Ñ€Ð¾Ð²ÐµÑ€ÐºÐ¸ onDone ÑƒÐ±Ñ€Ð°Ð» Ð±Ñ‹ ÑƒÐ¶Ðµ Ð¾Ð¶Ð¸Ð²ÑˆÑƒÑŽ Ñ„Ð¸Ð³ÑƒÑ€Ñƒ
        if (!isSettling) return;
        onDone();
      });
  }

  void resume() {
    if (!isSettling) return;
    _settleMorph = null;
    if (_asleep) {
      _morph.stop();
    } else {
      _start();
    }
  }

  bool _asleep;

  // Ð½ÐµÐ²Ð¸Ð´Ð¸Ð¼Ñ‹Ð¹ Ð¸Ð½Ð´Ð¸ÐºÐ°Ñ‚Ð¾Ñ€ ÑÐ¿Ð¸Ñ‚: Ñ‚Ð°Ð¹Ð¼ÐµÑ€ ÑˆÐ°Ð³Ð° Ð±ÑƒÐ´Ð¸Ð» Ð¿Ñ€Ð¾Ñ†ÐµÑÑ Ð¸ Ð½Ð° Ñ‡ÑƒÐ¶Ð¾Ð¹ Ð²ÐºÐ»Ð°Ð´ÐºÐµ, Ð¸ Ð² ÑÐ²Ñ‘Ñ€Ð½ÑƒÑ‚Ð¾Ð¼ Ð¿Ñ€Ð¸Ð»Ð¾Ð¶ÐµÐ½Ð¸Ð¸
  set asleep(bool value) {
    if (value == _asleep) return;
    _asleep = value;
    if (isSettling) return;
    if (value) {
      _timer?.cancel();
      _timer = null;
      _morph.stop();
      _rotation.stop();
    } else {
      _start();
    }
  }

  static final _circle = MaterialShapes.circle;

  // ÐºÑ€Ð¸Ð²Ð¾Ð¹, Ð° Ð½Ðµ Ð¿Ñ€ÑƒÐ¶Ð¸Ð½Ð¾Ð¹: ÐºÑ€Ð¸Ñ‚Ð¸Ñ‡ÐµÑÐºÐ°Ñ Ð¿Ñ€ÑƒÐ¶Ð¸Ð½Ð° Ð´Ð¾ÐµÐ·Ð¶Ð°ÐµÑ‚ Ð°ÑÐ¸Ð¼Ð¿Ñ‚Ð¾Ñ‚Ð¸Ñ‡ÐµÑÐºÐ¸, Ð¸ isDone Ð½Ð°ÑÑ‚ÑƒÐ¿Ð°Ð» Ð½Ð° ÑÐµÐºÑƒÐ½Ð´Ñƒ Ð¿Ð¾Ð·Ð¶Ðµ
  static const _settleDuration = Duration(milliseconds: 320);

  // Ñ„Ð°Ð·Ð° Ð¾Ñ‚ Ð¾Ð±Ñ‰Ð¸Ñ… Ñ‡Ð°ÑÐ¾Ð²: Ð»ÐµÐ½Ð¸Ð²Ñ‹Ðµ Ñ‚Ð°Ð¹Ð»Ñ‹ ÑƒÐ¼Ð¸Ñ€Ð°ÑŽÑ‚ Ð²Ð¼ÐµÑÑ‚Ðµ Ñ Ñ†Ð¸ÐºÐ»Ð¾Ð¼, Ð¸ Ð²ÐµÑ€Ð½ÑƒÐ²ÑˆÐ¸Ð¹ÑÑ Ð² ÐºÐ°Ð´Ñ€ Ð¾Ñ‚ÐºÐ°Ñ‚Ñ‹Ð²Ð°Ð» Ð±Ñ‹ Ð°Ð½Ð¸Ð¼Ð°Ñ†Ð¸ÑŽ
  void _start() {
    _timer?.cancel();
    final now = _now;
    final steps = _stepsNow(now);
    _index = steps % morphs.length;
    _stepAngle = (steps * _quarterRotation) % 360;
    _morph.value = 1;
    _rotationOffset =
        (now.inMilliseconds % _globalRotationDurationMillis) /
        _globalRotationDurationMillis;
    _rotation
      ..value = 0
      ..repeat();
    final untilNext =
        _morphIntervalMillis - now.inMilliseconds % _morphIntervalMillis;
    _timer = Timer(Duration(milliseconds: untilNext), () {
      _step();
      _timer = Timer.periodic(
        const Duration(milliseconds: _morphIntervalMillis),
        (_) => _step(),
      );
    });
  }

  // Ð½Ð¾Ð¼ÐµÑ€ ÑˆÐ°Ð³Ð° Ð¾Ñ‚ Ð¾Ð±Ñ‰Ð¸Ñ… Ñ‡Ð°ÑÐ¾Ð²: periodic-Ñ‚Ð°Ð¹Ð¼ÐµÑ€Ñ‹ Ñ€Ð°ÑÑ…Ð¾Ð´ÑÑ‚ÑÑ, Ð¸ ÑÐ¾ÑÐµÐ´Ð¸ Ñ€Ð°Ð·ÑŠÐµÐ·Ð¶Ð°Ð»Ð¸ÑÑŒ Ð±Ñ‹ Ð¿Ð¾ Ñ„Ð¸Ð³ÑƒÑ€Ð°Ð¼
  void _step() {
    final steps = _stepsAtBoundary(_now);
    _index = steps % morphs.length;
    _stepAngle = (steps * _quarterRotation) % 360;
    _morph
      ..value = 0
      ..animateWith(SpringSimulation(_spring, 0, 1, 0));
  }

  @override
  void dispose() {
    _timer?.cancel();
    _morph.dispose();
    _rotation.dispose();
    super.dispose();
  }
}

class MorphPainter extends CustomPainter {
  const MorphPainter({
    required Morph this._morph,
    required this._progress,
    required this._degrees,
    required this.scale,
    required this.color,
  }) : _cycle = null;

  MorphPainter.still({required this.scale, required this.color})
    : _cycle = null,
      _morph = ShapeMorphCycle.morphs.first,
      _progress = 0,
      _degrees = 0;

  const MorphPainter.cycle({
    required ShapeMorphCycle cycle,
    required this.scale,
    required this.color,
  }) : _cycle = cycle,
       _morph = null,
       _progress = 0,
       _degrees = 0,
       super(repaint: cycle);

  final ShapeMorphCycle? _cycle;
  final Morph? _morph;
  final double _progress;
  final double _degrees;
  final double scale;
  final Color color;

  Morph get morph => _cycle?.morph ?? _morph!;
  double get progress => _cycle?.progress ?? _progress;
  double get degrees => _cycle?.degrees ?? _degrees;

  @override
  void paint(Canvas canvas, Size size) {
    final side = math.min(size.width, size.height) * scale;
    if (side <= 0) return;
    canvas
      ..save()
      ..translate(size.width / 2, size.height / 2)
      ..rotate(degrees * math.pi / 180)
      ..translate(-side / 2, -side / 2)
      ..scale(side, side)
      ..drawPath(morph.toPath(progress: progress), Paint()..color = color)
      ..restore();
  }

  @override
  bool shouldRepaint(MorphPainter oldDelegate) {
    if (_cycle != null || oldDelegate._cycle != null) {
      return !identical(_cycle, oldDelegate._cycle) ||
          oldDelegate.scale != scale ||
          oldDelegate.color != color;
    }
    return oldDelegate._progress != _progress ||
        oldDelegate._degrees != _degrees ||
        oldDelegate.color != color ||
        oldDelegate.scale != scale ||
        !identical(oldDelegate._morph, _morph);
  }
}
