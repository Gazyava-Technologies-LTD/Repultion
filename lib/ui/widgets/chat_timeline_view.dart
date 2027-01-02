import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show ValueListenable, precisionErrorTolerance;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart'
    show HardwareKeyboard, LogicalKeyboardKey;
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models.dart';

typedef _ExtentEstimate = ({
  int textLength,
  int checklistLength,
  int mediaLength,
  bool waitingForInteraction,
  int widthBucket,
  int textScaleBucket,
  bool showActionBar,
  double extent,
});

typedef _GroupExtentEstimate = ({
  int groupLength,
  int widthBucket,
  int textScaleBucket,
  bool isActiveTurn,
  bool focusNonEmpty,
  double extent,
});

class ChatTimelineEntry {
  const ChatTimelineEntry.single(this.step)
    : workGroup = null,
      focusTitle = null,
      phaseEndAt = null;
  const ChatTimelineEntry.workGroup(
    this.workGroup, {
    this.focusTitle,
    this.phaseEndAt,
  }) : step = null;

  final ChatStep? step;
  final List<ChatStep>? workGroup;
  final String? focusTitle;
  final DateTime? phaseEndAt;

  static final _stepExtentCache = Expando<_ExtentEstimate>('stepExtentCache');
  static final _groupExtentCache = Expando<_GroupExtentEstimate>(
    'groupExtentCache',
  );

  @visibleForTesting
  static int debugEstimateComputeCount = 0;

  static Map<ChatTimelineEntry, String> idsFor(
    Iterable<ChatTimelineEntry> entries,
  ) {
    final counts = <String, int>{};
    return {for (final entry in entries) entry: entry.baseIdAndCount(counts)};
  }

  /// Assigns a deterministic unique ID for this entry using [counts] to
  /// disambiguate duplicate base IDs across a timeline sequence.
  String baseIdAndCount(Map<String, int> counts) {
    final first = step ?? workGroup!.first;
    final kind = step == null ? 'work' : 'step';
    final id = first.index >= 0
        ? '${kind}_${first.index}'
        : first.messageId.isNotEmpty
        ? '${kind}_message_${Uri.encodeComponent(first.messageId)}'
        : '${kind}_local';
    final count = counts.update(id, (count) => count + 1, ifAbsent: () => 0);
    return count == 0 ? id : '$id:$count';
  }

  double estimateExtent({
    required double width,
    required double textScale,
    required bool isActiveTurn,
    required bool showActionBar,
  }) {
    final widthBucket = (width / 8).floor();
    // Keep the bucket granularity aligned with _measurementScope's
    // (MediaQuery.textScalerOf(context).scale(14) * 4).round().
    final textScaleBucket = (textScale * 14 * 4).round();
    final step = this.step;
    if (step == null) {
      final group = workGroup!;
      final first = group.first;
      final focusNonEmpty = focusTitle?.isNotEmpty ?? false;
      final cached = _groupExtentCache[first];
      if (cached != null &&
          cached.groupLength == group.length &&
          cached.widthBucket == widthBucket &&
          cached.textScaleBucket == textScaleBucket &&
          cached.isActiveTurn == isActiveTurn &&
          cached.focusNonEmpty == focusNonEmpty) {
        return cached.extent;
      }
      assert(() {
        debugEstimateComputeCount++;
        return true;
      }());
      final hasToolSteps = group.any(
        (s) => s.kind != ChatStepKind.updateFocus,
      );
      final expanded = hasToolSteps && isActiveTurn && focusNonEmpty;
      final extent = (36 + (expanded ? 40 * group.length : 0)) * textScale;
      _groupExtentCache[first] = (
        groupLength: group.length,
        widthBucket: widthBucket,
        textScaleBucket: textScaleBucket,
        isActiveTurn: isActiveTurn,
        focusNonEmpty: focusNonEmpty,
        extent: extent,
      );
      return extent;
    }

    final textLength = step.text.length;
    final checklistLength = step.checklistItems.length;
    final mediaLength = step.mediaBase64.length;
    final waitingForInteraction = step.waitingForInteraction;
    final cached = _stepExtentCache[step];
    if (cached != null &&
        cached.textLength == textLength &&
        cached.checklistLength == checklistLength &&
        cached.mediaLength == mediaLength &&
        cached.waitingForInteraction == waitingForInteraction &&
        cached.widthBucket == widthBucket &&
        cached.textScaleBucket == textScaleBucket &&
        cached.showActionBar == showActionBar) {
      return cached.extent;
    }
    assert(() {
      debugEstimateComputeCount++;
      return true;
    }());

    final columns = math.max(12, ((width - 32) / (8 * textScale)).floor());
    var lines = 0;
    var inFence = false;
    var fences = 0;
    final effectiveText = step.kind == ChatStepKind.userInput
        ? step.displayUserText
        : step.text;
    var start = 0;
    final totalLen = effectiveText.length;
    while (start <= totalLen) {
      final nl = effectiveText.indexOf('\n', start);
      final end = nl == -1 ? totalLen : nl;
      var nonWs = start;
      while (nonWs < end) {
        final cu = effectiveText.codeUnitAt(nonWs);
        if (cu != 0x20 && cu != 0x09 && cu != 0x0d) break;
        nonWs++;
      }
      final isFence =
          end - nonWs >= 3 &&
          ((effectiveText.codeUnitAt(nonWs) == 0x60 &&
                  effectiveText.codeUnitAt(nonWs + 1) == 0x60 &&
                  effectiveText.codeUnitAt(nonWs + 2) == 0x60) ||
              (effectiveText.codeUnitAt(nonWs) == 0x7e &&
                  effectiveText.codeUnitAt(nonWs + 1) == 0x7e &&
                  effectiveText.codeUnitAt(nonWs + 2) == 0x7e));
      if (isFence) {
        inFence = !inFence;
        if (inFence) fences++;
      } else {
        final lineLen = end - start;
        lines += inFence ? 1 : math.max(1, (lineLen / columns).ceil());
      }
      if (nl == -1) break;
      start = nl + 1;
    }
    final images = step.mediaBase64.where((item) => item.isImage).length;
    final imageSize = step.kind == ChatStepKind.userInput ? 120.0 : 180.0;
    final imageColumns = math.max(1, (width / (imageSize + 8)).floor());
    final extent =
        (28 +
                lines * 21 +
                fences * 42 +
                checklistLength * 30 +
                (showActionBar ? 38 : 0) +
                (waitingForInteraction ? 84 : 0)) *
            textScale +
        (images / imageColumns).ceil() * (imageSize + 8);
    _stepExtentCache[step] = (
      textLength: textLength,
      checklistLength: checklistLength,
      mediaLength: mediaLength,
      waitingForInteraction: waitingForInteraction,
      widthBucket: widthBucket,
      textScaleBucket: textScaleBucket,
      showActionBar: showActionBar,
      extent: extent,
    );
    return extent;
  }
}

class _PrefixOffsetsNotifier extends ChangeNotifier
    implements ValueListenable<List<double>> {
  _PrefixOffsetsNotifier(this._value);

  List<double> _value;

  @override
  List<double> get value => _value;

  set value(List<double> next) {
    _value = next;
    notifyListeners();
  }

  /// Updates the cached prefix offsets during build without notifying listeners.
  void replaceQuietly(List<double> next) {
    _value = next;
  }
}

/// A lazy timeline with entry IDs and builder indices ordered newest first.
class ChatTimelineView extends StatefulWidget {
  const ChatTimelineView({
    super.key,
    required this.scopeId,
    required this.scrollController,
    required this.padding,
    required this.entryIds,
    required this.estimateExtent,
    required this.itemBuilder,
    this.maxContentWidth = double.infinity,
    this.separatorExtent = 10,
    this.onUserScrollGesture,
  });

  final Object? scopeId;
  final SmoothScrollController scrollController;
  final EdgeInsets padding;
  final List<String> entryIds;
  final double Function(int reverseIndex) estimateExtent;
  final IndexedWidgetBuilder itemBuilder;
  final double maxContentWidth;
  final double separatorExtent;
  final VoidCallback? onUserScrollGesture;

  @override
  ChatTimelineViewState createState() => ChatTimelineViewState();
}

class ChatTimelineViewState extends State<ChatTimelineView> {
  final _heights = <String, double>{};
  final _pendingHeights = <String, double>{};
  final _metricsChanges = ValueNotifier<int>(0);
  final _prefixOffsets = _PrefixOffsetsNotifier(const [0]);
  final _mountedBoxes = <String, _ExtentBox>{};
  List<String> _cachedIds = const [];
  List<String>? _lastBuiltIds;
  double? _lastSeparatorExtent;
  Map<Key, int> _cachedIndexByKey = const {};
  Map<String, int> _cachedIndexById = const {};
  List<double> _cachedExtents = const [];
  (Object?, int, int)? _measurementScope;
  Object _measurementGeneration = Object();
  bool _measurementScheduled = false;
  int _buildToken = 0;
  (int, int, int)? _cachedLayoutKey;
  Widget? _cachedLayoutChild;

  /// Returns the scroll offset from the bottom (newest-first) edge for [id],
  /// including bottom padding, separators, and measured heights where known.
  double? offsetForEntryId(String id) {
    final index = _cachedIndexById[id];
    final prefixes = _prefixOffsets.value;
    if (index == null || index >= prefixes.length - 1) return null;
    return widget.padding.bottom + prefixes[index];
  }

  /// Scrolls the currently mounted entry with [id] into view using its layout
  /// box, returning `false` when the entry is outside the sliver's active range.
  bool ensureEntryVisible(
    String id, {
    double alignment = 1.0,
    Duration duration = Duration.zero,
    Curve curve = Curves.easeOutCubic,
  }) {
    final controller = widget.scrollController;
    final box = _mountedBoxes[id];
    if (controller.positions.length != 1 || box == null || !box.attached) {
      return false;
    }
    unawaited(
      controller.position.ensureVisible(
        box,
        alignment: alignment,
        duration: duration,
        curve: curve,
      ),
    );
    return true;
  }

  void _attachBox(String id, _ExtentBox box) {
    _mountedBoxes[id] = box;
  }

  void _detachBox(String id, _ExtentBox box) {
    if (identical(_mountedBoxes[id], box)) {
      _mountedBoxes.remove(id);
    }
  }

  void _reportExtent(Object generation, String id, double extent) {
    if (generation != _measurementGeneration ||
        (_pendingHeights[id] ?? _heights[id]) == extent) {
      return;
    }
    _pendingHeights[id] = extent;
    _scheduleMeasurements();
  }

  void _scheduleMeasurements() {
    if (_pendingHeights.isEmpty ||
        _measurementScheduled ||
        widget.scrollController.isThumbDragActive) {
      return;
    }
    _measurementScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measurementScheduled = false;
      if (!mounted ||
          _pendingHeights.isEmpty ||
          widget.scrollController.isThumbDragActive) {
        return;
      }
      _applyPendingHeights();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _applyPendingHeights() {
    if (_pendingHeights.isEmpty) return;
    final ids = _cachedIds;
    final indexById = _cachedIndexById;
    final extents = _cachedExtents;
    final currentPrefixes = _prefixOffsets.value;
    if (currentPrefixes.length != ids.length + 1 ||
        extents.length != ids.length) {
      _heights.addAll(_pendingHeights);
      _pendingHeights.clear();
      return;
    }
    var minChangedIndex = ids.length;
    _pendingHeights.forEach((id, extent) {
      if (_heights[id] == extent) return;
      _heights[id] = extent;
      final idx = indexById[id];
      if (idx != null) {
        extents[idx] = extent;
        if (idx < minChangedIndex) minChangedIndex = idx;
      }
    });
    _pendingHeights.clear();
    if (minChangedIndex >= ids.length) return;
    final updated = List<double>.of(currentPrefixes, growable: false);
    for (var i = minChangedIndex; i < ids.length; i++) {
      final separator = i == ids.length - 1 ? 0.0 : widget.separatorExtent;
      updated[i + 1] = updated[i] + extents[i] + separator;
    }
    _prefixOffsets.value = updated;
  }

  @override
  void dispose() {
    _mountedBoxes.clear();
    _prefixOffsets.dispose();
    _metricsChanges.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final buildToken = ++_buildToken;
    return LayoutBuilder(
      builder: (context, constraints) {
        final contentWidth = math.min(
          constraints.maxWidth - widget.padding.horizontal,
          widget.maxContentWidth,
        );
        final widthBucket = (contentWidth / 8).floor();
        final textScaleBucket =
            (MediaQuery.textScalerOf(context).scale(14) * 4).round();
        final layoutKey = (buildToken, widthBucket, textScaleBucket);
        if (_cachedLayoutKey == layoutKey && _cachedLayoutChild != null) {
          return _cachedLayoutChild!;
        }
        final scope = (widget.scopeId, widthBucket, textScaleBucket);
        final scopeChanged = scope != _measurementScope;
        if (scopeChanged) {
          _measurementScope = scope;
          _measurementGeneration = Object();
          _heights.clear();
          _pendingHeights.clear();
        }

        final ids = widget.entryIds;
        final Map<Key, int> indexByKey;
        if (!scopeChanged &&
            identical(ids, _lastBuiltIds) &&
            widget.separatorExtent == _lastSeparatorExtent) {
          indexByKey = _cachedIndexByKey;
        } else {
          final nextIndexByKey = <Key, int>{};
          final indexById = <String, int>{};
          final extents = List<double>.filled(ids.length, 0.0);
          final prefixOffsets = List<double>.filled(ids.length + 1, 0.0);
          for (var index = 0; index < ids.length; index++) {
            final id = ids[index];
            nextIndexByKey[ValueKey('entry_$id')] = index;
            indexById[id] = index;
            final extent = _heights[id] ?? widget.estimateExtent(index);
            extents[index] = extent;
            final separator = index == ids.length - 1
                ? 0.0
                : widget.separatorExtent;
            prefixOffsets[index + 1] = prefixOffsets[index] + extent + separator;
          }
          _lastBuiltIds = ids;
          _lastSeparatorExtent = widget.separatorExtent;
          _cachedIds = List<String>.of(ids, growable: false);
          _cachedIndexByKey = nextIndexByKey;
          _cachedIndexById = indexById;
          _cachedExtents = extents;
          _prefixOffsets.replaceQuietly(prefixOffsets);
          indexByKey = nextIndexByKey;
        }

        final controller = widget.scrollController;
        final columnMaxWidth = widget.maxContentWidth.isFinite
            ? widget.maxContentWidth + widget.padding.horizontal
            : double.infinity;
        final built = Listener(
          behavior: HitTestBehavior.translucent,
          onPointerSignal: (event) {
            final keys = HardwareKeyboard.instance.logicalKeysPressed;
            final isCtrl =
                keys.contains(LogicalKeyboardKey.controlLeft) ||
                keys.contains(LogicalKeyboardKey.controlRight);
            if (event is PointerScrollEvent &&
                event.scrollDelta.dy != 0 &&
                !isCtrl) {
              widget.onUserScrollGesture?.call();
              // Forward wheel scrolling from the empty left/right margins to
              // the centered timeline column. When the pointer is over the
              // column itself, Scrollable registers first with the resolver
              // and handles the event without double-scrolling.
              GestureBinding.instance.pointerSignalResolver.register(event, (
                resolved,
              ) {
                if (resolved is! PointerScrollEvent) return;
                if (controller.positions.length != 1) return;
                final position = controller.position;
                if (!position.hasPixels || !position.hasContentDimensions) {
                  return;
                }
                position.pointerScroll(-resolved.scrollDelta.dy);
              });
            }
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              NotificationListener<ScrollMetricsNotification>(
                onNotification: (notification) {
                  if (notification.depth == 0) _metricsChanges.value++;
                  return false;
                },
                child: NotificationListener<ScrollStartNotification>(
                  onNotification: (notification) {
                    if (notification.depth == 0 &&
                        notification.dragDetails != null) {
                      widget.onUserScrollGesture?.call();
                    }
                    return false;
                  },
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: columnMaxWidth),
                      child: SizedBox.expand(
                        // Tight (width, height) turns this RepaintBoundary into
                        // a true Flutter relayout boundary: while side panels
                        // slide on wide windows, columnMaxWidth is unchanged so
                        // CustomScrollView and every ChatStepCard skip layout
                        // and repaint completely (GPU layer offset shift only).
                        child: RepaintBoundary(
                          child: ScrollConfiguration(
                            behavior: ScrollConfiguration.of(context)
                                .copyWith(scrollbars: false),
                            child: CustomScrollView(
                              key: ValueKey((widget.scopeId, controller)),
                              controller: controller,
                              primary: false,
                              reverse: true,
                              scrollCacheExtent:
                                  const ScrollCacheExtent.pixels(600),
                              slivers: [
                                SliverPadding(
                                  padding: widget.padding,
                                  sliver: SliverList.builder(
                                    itemCount: ids.length,
                                    findChildIndexCallback: (key) =>
                                        indexByKey[key],
                                    itemBuilder: (context, index) {
                                      final id = ids[index];
                                      return Padding(
                                        key: ValueKey('entry_$id'),
                                        padding: EdgeInsets.only(
                                          top: index == ids.length - 1
                                              ? 0
                                              : widget.separatorExtent,
                                        ),
                                        child: _MeasureExtent(
                                          id: id,
                                          generation: _measurementGeneration,
                                          onExtent: _reportExtent,
                                          onAttach: _attachBox,
                                          onDetach: _detachBox,
                                          child: widget.itemBuilder(
                                            context,
                                            index,
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                bottom: 0,
                right: 0,
                width: 14,
                child: _TimelineScrollbar(
                  scopeId: widget.scopeId,
                  controller: controller,
                  metricsChanges: _metricsChanges,
                  prefixOffsets: _prefixOffsets,
                  verticalPadding: widget.padding.vertical,
                  onUserScrollGesture: widget.onUserScrollGesture,
                  onDragEnd: _scheduleMeasurements,
                ),
              ),
            ],
          ),
        );
        _cachedLayoutKey = layoutKey;
        return _cachedLayoutChild = built;
      },
    );
  }
}

/// Geometry in the scrollbar rail's local coordinate space.
class TimelineScrollbarMetrics {
  const TimelineScrollbarMetrics({
    required this.trackRect,
    required this.thumbRect,
    required this.isDragging,
    required this.dragOffset,
  });

  final Rect trackRect;
  final Rect thumbRect;
  final bool isDragging;
  final double? dragOffset;
}

class TimelineScrollbarPainter extends CustomPainter {
  const TimelineScrollbarPainter(this.metrics, this.color);

  final TimelineScrollbarMetrics metrics;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRRect(
      RRect.fromRectAndRadius(metrics.thumbRect, const Radius.circular(3.5)),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(TimelineScrollbarPainter oldDelegate) =>
      metrics.thumbRect != oldDelegate.metrics.thumbRect ||
      color != oldDelegate.color;
}

class _ThumbDrag {
  _ThumbDrag({
    required this.pointer,
    required this.track,
    required this.thumbHeight,
    required this.grabOffset,
    required this.prefixOffsets,
    required this.verticalPadding,
    required this.initialMaxExtent,
    required this.viewportHeight,
    required this.fraction,
  });

  final int pointer;
  final Rect track;
  final double thumbHeight;
  final double grabOffset;
  final List<double> prefixOffsets;
  final double verticalPadding;
  final double initialMaxExtent;
  final double viewportHeight;
  double fraction;

  double get travel => track.height - thumbHeight;
  double get totalExtent => _timelineExtent(
    prefixOffsets,
    verticalPadding,
    viewportHeight,
    initialMaxExtent,
  );
  double get scrollExtent => totalExtent - viewportHeight;
}

double _timelineExtent(
  List<double> prefixOffsets,
  double padding,
  double viewport,
  double maxExtent,
) {
  final estimated = prefixOffsets.last + padding;
  return estimated > viewport ? estimated : viewport + maxExtent;
}

class _TimelineScrollbar extends StatefulWidget {
  const _TimelineScrollbar({
    required this.scopeId,
    required this.controller,
    required this.metricsChanges,
    required this.prefixOffsets,
    required this.verticalPadding,
    required this.onUserScrollGesture,
    required this.onDragEnd,
  });

  final Object? scopeId;
  final SmoothScrollController controller;
  final Listenable metricsChanges;
  final ValueListenable<List<double>> prefixOffsets;
  final double verticalPadding;
  final VoidCallback? onUserScrollGesture;
  final VoidCallback onDragEnd;

  @override
  State<_TimelineScrollbar> createState() => _TimelineScrollbarState();
}

class _TimelineScrollbarState extends State<_TimelineScrollbar> {
  _ThumbDrag? _drag;
  _ThumbDrag? _oldestEdge;
  late Listenable _mergedListenable;

  Listenable _buildMergedListenable() => Listenable.merge([
    widget.controller,
    widget.metricsChanges,
    widget.prefixOffsets,
  ]);

  @override
  void initState() {
    super.initState();
    _mergedListenable = _buildMergedListenable();
  }

  ScrollPosition? get _position {
    final controller = widget.controller;
    if (controller.positions.length != 1) return null;
    final position = controller.position;
    return position.hasContentDimensions ? position : null;
  }

  @override
  void didUpdateWidget(covariant _TimelineScrollbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.metricsChanges != widget.metricsChanges ||
        oldWidget.prefixOffsets != widget.prefixOffsets) {
      _mergedListenable = _buildMergedListenable();
    }
    if (oldWidget.scopeId != widget.scopeId ||
        oldWidget.controller != widget.controller) {
      if (_drag != null) oldWidget.controller.setThumbDragActive(false);
      _drag = null;
      _oldestEdge = null;
    }
  }

  @override
  void dispose() {
    if (_drag != null) widget.controller.setThumbDragActive(false);
    _drag = null;
    _oldestEdge = null;
    super.dispose();
  }

  void _startDrag(PointerDownEvent event, TimelineScrollbarMetrics metrics) {
    final position = _position;
    if (_drag != null || position == null || event.buttons != kPrimaryButton) {
      return;
    }

    final track = metrics.trackRect;
    final thumb = metrics.thumbRect;
    final travel = track.height - thumb.height;
    if (travel <= 0) return;
    final y = event.localPosition.dy;
    final isOnThumb = y >= thumb.top && y <= thumb.bottom;
    widget.controller.cancelWheel();
    widget.onUserScrollGesture?.call();
    widget.controller.setThumbDragActive(true);
    _oldestEdge = null;
    position.jumpTo(position.pixels);
    final drag = _ThumbDrag(
      pointer: event.pointer,
      track: track,
      thumbHeight: thumb.height,
      grabOffset: isOnThumb ? y - thumb.top : thumb.height / 2,
      prefixOffsets: widget.prefixOffsets.value,
      verticalPadding: widget.verticalPadding,
      initialMaxExtent: position.maxScrollExtent,
      viewportHeight: position.viewportDimension,
      fraction: (thumb.top - track.top) / travel,
    );
    setState(() => _drag = drag);
    if (!isOnThumb) _moveDrag(event);
  }

  void _moveDrag(PointerEvent event) {
    final drag = _drag;
    final position = _position;
    if (drag == null || event.pointer != drag.pointer || position == null) {
      return;
    }
    final travel = event.localPosition.dy - drag.track.top - drag.grabOffset;
    final fraction = travel <= precisionErrorTolerance
        ? 0.0
        : travel >= drag.travel - precisionErrorTolerance
        ? 1.0
        : travel / drag.travel;
    if (fraction == drag.fraction) return;
    final towardOldest = fraction < drag.fraction;
    setState(() => drag.fraction = fraction);
    _oldestEdge = fraction == 0 ? drag : null;
    final maxExtent = position.maxScrollExtent;
    final double target;
    if (fraction == 0) {
      target = maxExtent;
      _followOldestEdge(drag, position, target);
    } else if (fraction == 1) {
      target = 0;
    } else {
      final logicalOffset = (1 - fraction) * drag.scrollExtent;
      final mapped = logicalOffset / drag.scrollExtent * maxExtent;
      // The sliver can revise its extent as differently sized children enter layout.
      target =
          (towardOldest
                  ? math.max(mapped, position.pixels)
                  : math.min(mapped, position.pixels))
              .clamp(0.0, maxExtent);
    }
    if (target != position.pixels) position.jumpTo(target);
  }

  void _followOldestEdge(
    _ThumbDrag drag,
    ScrollPosition position,
    double previousTarget,
  ) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _oldestEdge != drag || _position != position) return;
      final target = position.maxScrollExtent;
      if (target == position.pixels ||
          (_drag == null &&
              (position.pixels != previousTarget ||
                  position.isScrollingNotifier.value))) {
        _oldestEdge = null;
        return;
      }
      position.jumpTo(target);
      _followOldestEdge(drag, position, target);
    });
  }

  void _endDrag(PointerEvent event) {
    if (event.pointer != _drag?.pointer) return;
    widget.controller.setThumbDragActive(false);
    setState(() => _drag = null);
    widget.onDragEnd();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => ListenableBuilder(
      listenable: _mergedListenable,
      builder: (context, _) {
        final drag = _drag;
        final position = _position;
        final maxExtent = position?.maxScrollExtent ?? 0;
        final viewport = position?.viewportDimension ?? 0;
        if (drag == null &&
            (maxExtent <= 0 || viewport <= 0 || constraints.maxHeight <= 8)) {
          return const SizedBox.shrink();
        }

        final track =
            drag?.track ??
            Rect.fromLTRB(
              0,
              4,
              constraints.maxWidth,
              constraints.maxHeight - 4,
            );
        final totalExtent =
            drag?.totalExtent ??
            _timelineExtent(
              widget.prefixOffsets.value,
              widget.verticalPadding,
              viewport,
              maxExtent,
            );
        final thumbHeight =
            drag?.thumbHeight ??
            (track.height * viewport / totalExtent).clamp(
              math.min(32.0, track.height),
              track.height,
            );
        final fraction =
            drag?.fraction ??
            (1 - position!.pixels / maxExtent).clamp(0.0, 1.0);
        final metrics = TimelineScrollbarMetrics(
          trackRect: track,
          thumbRect: Rect.fromLTWH(
            track.center.dx - 3.5,
            track.top + fraction * (track.height - thumbHeight),
            7,
            thumbHeight,
          ),
          isDragging: drag != null,
          dragOffset: drag?.grabOffset,
        );
        final color = _thumbColor(Theme.of(context).colorScheme);
        return MouseRegion(
          cursor: drag != null
              ? SystemMouseCursors.grabbing
              : SystemMouseCursors.click,
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) => _startDrag(event, metrics),
            onPointerSignal: (event) {
              final position = _position;
              if (_drag != null || position == null) return;
              if (event is PointerScrollEvent && event.scrollDelta.dy != 0) {
                GestureBinding.instance.pointerSignalResolver.register(event, (
                  _,
                ) {
                  widget.onUserScrollGesture?.call();
                  position.pointerScroll(-event.scrollDelta.dy);
                });
              } else if (event is PointerScrollInertiaCancelEvent) {
                position.pointerScroll(0);
              }
            },
            onPointerMove: _moveDrag,
            onPointerUp: _endDrag,
            onPointerCancel: _endDrag,
            child: CustomPaint(
              key: const ValueKey('chat_timeline_scrollbar'),
              painter: TimelineScrollbarPainter(metrics, color),
            ),
          ),
        );
      },
    ),
  );

  Color _thumbColor(ColorScheme scheme) {
    final surface = scheme.surface.computeLuminance();
    double contrast(Color color) {
      final luminance = color.computeLuminance();
      return (math.max(surface, luminance) + 0.05) /
          (math.min(surface, luminance) + 0.05);
    }

    final blended = Color.lerp(scheme.surface, scheme.onSurfaceVariant, 0.78)!;
    if (contrast(blended) >= 3) return blended;
    if (contrast(scheme.onSurface) >= 3) return scheme.onSurface;
    return contrast(Colors.black) > contrast(Colors.white)
        ? Colors.black
        : Colors.white;
  }
}

typedef _ExtentCallback = void Function(
  Object generation,
  String id,
  double extent,
);

typedef _BoxLifecycleCallback = void Function(String id, _ExtentBox box);

class _MeasureExtent extends SingleChildRenderObjectWidget {
  const _MeasureExtent({
    required this.id,
    required this.generation,
    required this.onExtent,
    required this.onAttach,
    required this.onDetach,
    required super.child,
  });

  final String id;
  final Object generation;
  final _ExtentCallback onExtent;
  final _BoxLifecycleCallback onAttach;
  final _BoxLifecycleCallback onDetach;

  @override
  _ExtentBox createRenderObject(BuildContext context) =>
      _ExtentBox(id, generation, onExtent, onAttach, onDetach);

  @override
  void updateRenderObject(BuildContext context, _ExtentBox renderObject) {
    renderObject.update(id, generation, onExtent, onAttach, onDetach);
  }
}

class _ExtentBox extends RenderProxyBox {
  _ExtentBox(
    this._id,
    this._generation,
    this._onExtent,
    this._onAttach,
    this._onDetach,
  );

  String _id;
  Object _generation;
  _ExtentCallback _onExtent;
  _BoxLifecycleCallback _onAttach;
  _BoxLifecycleCallback _onDetach;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _onAttach(_id, this);
  }

  @override
  void detach() {
    _onDetach(_id, this);
    super.detach();
  }

  void update(
    String id,
    Object generation,
    _ExtentCallback onExtent,
    _BoxLifecycleCallback onAttach,
    _BoxLifecycleCallback onDetach,
  ) {
    final oldId = _id;
    _onExtent = onExtent;
    _onAttach = onAttach;
    _onDetach = onDetach;
    if (oldId != id && attached) {
      _onDetach(oldId, this);
    }
    if (oldId == id && _generation == generation) return;
    _id = id;
    _generation = generation;
    if (attached) {
      _onAttach(_id, this);
    }
    markNeedsLayout();
  }

  @override
  void performLayout() {
    super.performLayout();
    _onExtent(_generation, _id, size.height);
  }
}
