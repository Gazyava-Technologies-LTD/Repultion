import 'dart:io' show Platform;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:flutter/scheduler.dart';

import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

Duration motionDuration(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : ExpressiveMotion.durationFast;

String openFolderLabel([TargetPlatform? platform]) =>
    switch (platform ?? defaultTargetPlatform) {
      TargetPlatform.windows => 'Open Folder in Explorer',
      TargetPlatform.macOS => 'Reveal in Finder',
      _ => 'Open Folder in File Manager',
    };

typedef WorkspaceWidths = ({double sidebar, double split, double inspector});

class WorkspaceWidthsTween extends Tween<WorkspaceWidths> {
  WorkspaceWidthsTween(WorkspaceWidths end) : super(end: end);

  @override
  WorkspaceWidths lerp(double t) => (
    sidebar: begin!.sidebar + (end!.sidebar - begin!.sidebar) * t,
    split: begin!.split + (end!.split - begin!.split) * t,
    inspector: begin!.inspector + (end!.inspector - begin!.inspector) * t,
  );
}

/// Spring-driven split workspace host with behind-workspace pre-warming:
///
/// 1. Drives sidebar, split-chat, and inspector widths together on a single
///    interruptible M3E spatial spring ([ExpressiveMotion.panelSpring]) with
///    preserved velocity across rapid toggles.
/// 2. When opening the inspector from closed with animations enabled, mounts
///    and paints it at full target width behind the opaque main workspace for
///    2 frames before starting the spring so widget inflation and Windows Skia
///    shader compilation finish BEFORE the first slide frame.
class WorkspaceSplitAnimator extends StatefulWidget {
  const WorkspaceSplitAnimator({
    super.key,
    required this.widths,
    required this.animate,
    required this.main,
    required this.sidebar,
    required this.split,
    required this.inspector,
    this.keepAliveScope,
  });

  final WorkspaceWidths widths;
  final bool animate;
  final Widget main;
  final Widget? sidebar;
  final Widget? split;
  final Widget? inspector;
  final Object? keepAliveScope;

  /// Controls whether opening the inspector from closed runs the 2-frame
  /// behind-workspace pre-warm before launching the spring. Enabled in real
  /// desktop builds (eliminating Windows Skia cold shader compile hitches);
  /// defaults off under `FLUTTER_TEST` so 2-pump widget tests settle on frame
  /// 2 unless explicitly overridden in pre-warm tests.
  @visibleForTesting
  static bool? debugEnablePreWarm;

  static bool get _preWarmEnabled =>
      debugEnablePreWarm ?? !Platform.environment.containsKey('FLUTTER_TEST');

  @override
  State<WorkspaceSplitAnimator> createState() => _WorkspaceSplitAnimatorState();
}

class _WorkspaceSplitAnimatorState extends State<WorkspaceSplitAnimator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _t = AnimationController.unbounded(
    vsync: this,
    value: 1.0,
  );
  late WorkspaceWidths _from = widget.widths;
  late WorkspaceWidths _to = widget.widths;
  int _preWarmFrames = 0;
  bool _preWarmScheduled = false;
  bool _inspectorWarmedInScope = false;
  final GlobalKey _inspectorSlotKey = GlobalKey(debugLabel: 'inspector-slot');

  WorkspaceWidths _lerp(double t) {
    double clampLerp(double a, double b) =>
        (a + (b - a) * t).clamp(0.0, double.infinity);
    return (
      sidebar: clampLerp(_from.sidebar, _to.sidebar),
      split: clampLerp(_from.split, _to.split),
      inspector: clampLerp(_from.inspector, _to.inspector),
    );
  }

  WorkspaceWidths get _currentWidths =>
      _preWarmFrames > 0 ? _from : _lerp(_t.value);

  @override
  void initState() {
    super.initState();
    if (widget.inspector != null && widget.widths.inspector > 0) {
      _inspectorWarmedInScope = true;
    }
  }

  @override
  void didUpdateWidget(WorkspaceSplitAnimator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.keepAliveScope != oldWidget.keepAliveScope) {
      _inspectorWarmedInScope = false;
    }
    if (widget.widths == _to) {
      if (widget.inspector != null && widget.widths.inspector > 0) {
        _inspectorWarmedInScope = true;
      }
      if (!widget.animate && (_preWarmFrames > 0 || _t.value != 1.0)) {
        _preWarmFrames = 0;
        _from = widget.widths;
        _t.stop();
        _t.value = 1.0;
      }
      return;
    }

    final current = _currentWidths;
    if (!widget.animate) {
      if (widget.inspector != null && widget.widths.inspector > 0) {
        _inspectorWarmedInScope = true;
      }
      _preWarmFrames = 0;
      _from = widget.widths;
      _to = widget.widths;
      _t.stop();
      _t.value = 1.0;
      return;
    }

    final openingInspectorFromClosed =
        WorkspaceSplitAnimator._preWarmEnabled &&
        !_inspectorWarmedInScope &&
        current.inspector <= 0.5 &&
        widget.widths.inspector > 0 &&
        widget.inspector != null;

    if (openingInspectorFromClosed) {
      _inspectorWarmedInScope = true;
      _from = current;
      _to = widget.widths;
      _t.stop();
      _t.value = 0.0;
      _preWarmFrames = 2;
      _schedulePreWarmTick();
      return;
    }

    // Preserve velocity when interrupting an in-flight slide.
    var v0 = 0.0;
    if (_preWarmFrames == 0 && _t.isAnimating) {
      final oldDx = (
        _to.sidebar - _from.sidebar,
        _to.split - _from.split,
        _to.inspector - _from.inspector,
      );
      final newDx = (
        widget.widths.sidebar - current.sidebar,
        widget.widths.split - current.split,
        widget.widths.inspector - current.inspector,
      );
      final newNormSq =
          newDx.$1 * newDx.$1 + newDx.$2 * newDx.$2 + newDx.$3 * newDx.$3;
      if (newNormSq > 1.0) {
        final dot =
            oldDx.$1 * newDx.$1 + oldDx.$2 * newDx.$2 + oldDx.$3 * newDx.$3;
        v0 = (_t.velocity * dot / newNormSq).clamp(-6.0, 6.0);
      }
    }

    _preWarmFrames = 0;
    _from = current;
    _to = widget.widths;
    _t.value = 0.0;
    _startSpring(velocity: v0);
  }

  void _schedulePreWarmTick() {
    if (_preWarmScheduled) return;
    _preWarmScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _preWarmScheduled = false;
      if (!mounted || _preWarmFrames <= 0) return;
      if (widget.inspector == null || _to.inspector <= 0) {
        setState(() => _preWarmFrames = 0);
        return;
      }
      _preWarmFrames--;
      if (_preWarmFrames > 0) {
        setState(() {});
        _schedulePreWarmTick();
      } else {
        setState(() {});
        _startSpring();
      }
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void _startSpring({double velocity = 0.0}) {
    ExpressiveMotion.springTo(
      _t,
      1.0,
      spring: ExpressiveMotion.panelSpring,
      velocity: velocity,
      snapToEnd: true,
      tolerance: const Tolerance(distance: 0.001, velocity: 0.01),
    );
  }

  @override
  void dispose() {
    _preWarmFrames = 0;
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final preWarming = _preWarmFrames > 0 && widget.inspector != null;
    final keyedInspector = widget.inspector == null
        ? null
        : KeyedSubtree(key: _inspectorSlotKey, child: widget.inspector!);

    final row = AnimatedBuilder(
      animation: _t,
      child: widget.main,
      builder: (context, main) {
        final current = _currentWidths;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            WorkspacePanel(
              width: current.sidebar,
              targetWidth: _to.sidebar,
              alignment: Alignment.centerRight,
              keepAlive: true,
              keepAliveScope: widget.keepAliveScope,
              child: widget.sidebar,
            ),
            Expanded(key: const ValueKey('main-workspace'), child: main!),
            WorkspacePanel(
              width: current.split,
              targetWidth: _to.split,
              alignment: Alignment.centerLeft,
              child: widget.split,
            ),
            WorkspacePanel(
              width: preWarming ? 0.0 : current.inspector,
              targetWidth: preWarming ? 0.0 : _to.inspector,
              alignment: Alignment.centerLeft,
              keepAlive: true,
              keepAliveScope: widget.keepAliveScope,
              child: preWarming ? null : keyedInspector,
            ),
          ],
        );
      },
    );

    // Always keep the same Stack/ColoredBox ancestor chain around `row` so
    // toggling preWarming on the first inspector open never remounts ChatPage
    // or loses its scroll position, search state, or focus.
    return Stack(
      fit: StackFit.expand,
      children: [
        if (preWarming)
          Positioned(
            key: const ValueKey('inspector-prewarm-underlay'),
            top: 0,
            bottom: 0,
            right: 0,
            width: _to.inspector,
            child: ExcludeFocus(
              child: ExcludeSemantics(
                child: IgnorePointer(child: keyedInspector),
              ),
            ),
          ),
        ColoredBox(
          key: const ValueKey('workspace-row-layer'),
          color: preWarming
              ? Theme.of(context).scaffoldBackgroundColor
              : Colors.transparent,
          child: row,
        ),
      ],
    );
  }
}

class WorkspacePanel extends StatefulWidget {
  const WorkspacePanel({
    super.key,
    required this.width,
    required this.targetWidth,
    required this.alignment,
    required this.child,
    this.keepAlive = false,
    this.keepAliveScope,
  });

  final double width;
  final double targetWidth;
  final Alignment alignment;
  final Widget? child;
  final bool keepAlive;
  final Object? keepAliveScope;

  @override
  State<WorkspacePanel> createState() => _WorkspacePanelState();
}

class _WorkspacePanelState extends State<WorkspacePanel> {
  ({Widget child, double width})? _closing;
  ({Widget child, double width})? _kept;

  @override
  void didUpdateWidget(WorkspacePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.keepAliveScope != oldWidget.keepAliveScope ||
        !widget.keepAlive) {
      _kept = null;
    }
    if (widget.child != null) {
      _closing = null;
      if (widget.keepAlive && widget.targetWidth > 0) {
        _kept = (child: widget.child!, width: widget.targetWidth);
      }
    } else if (oldWidget.child case final prev?) {
      if (widget.width > 0) {
        _closing = (child: prev, width: oldWidget.targetWidth);
      } else {
        _closing = null;
      }
      if (widget.keepAlive && oldWidget.targetWidth > 0) {
        _kept = (child: prev, width: oldWidget.targetWidth);
      }
    } else if (widget.width == 0) {
      _closing = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final closing = widget.child == null;
    final isHidden = widget.width <= 0.0 && closing;
    final sliding = (widget.width - widget.targetWidth).abs() > 0.5;
    final activeChild = widget.child ?? _closing?.child;
    final child = isHidden
        ? (widget.keepAlive ? _kept?.child : null)
        : (activeChild ?? _kept?.child);

    if (child == null) return SizedBox(width: widget.width);

    final layoutWidth = isHidden
        ? (_kept?.width ?? widget.targetWidth)
        : (_closing?.width ??
              (widget.targetWidth > 0
                  ? widget.targetWidth
                  : (_kept?.width ?? 0.0)));

    final edgeOpacity =
        !widget.keepAlive && closing && layoutWidth > 0
            ? (widget.width / (layoutWidth * 0.35)).clamp(0.0, 1.0)
            : 1.0;

    Widget content = OverflowBox(
      alignment: widget.alignment,
      minWidth: layoutWidth,
      maxWidth: layoutWidth,
      child: child,
    );
    if (edgeOpacity < 1.0) {
      content = Opacity(opacity: edgeOpacity, child: content);
    }

    // Keep the exact same ancestor widget chain between visible (width > 0)
    // and offstage (width == 0) so Flutter preserves the mounted Element,
    // State, RenderObject, and RepaintBoundary GPU texture without ever
    // re-inflating Sidebar or InspectorPanel on reopen.
    // Exclude semantics during active panel slides so Windows UI Automation
    // does not walk every sidebar project / inspector row on every 180Hz tick.
    return SizedBox(
      width: widget.width,
      child: Offstage(
        offstage: isHidden,
        child: TickerMode(
          enabled: !isHidden,
          child: ClipRect(
            child: IgnorePointer(
              ignoring: closing || isHidden,
              child: ExcludeSemantics(
                excluding: closing || isHidden || sliding,
                child: ExcludeFocus(
                  excluding: closing || isHidden,
                  child: content,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
