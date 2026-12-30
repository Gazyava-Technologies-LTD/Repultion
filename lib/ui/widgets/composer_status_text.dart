import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/chat.dart';
import '../../l10n/strings.dart';
import '../design/tokens.dart';

/// Displays the live composer status label (`Working…`, `Compacting`,
/// `Compacting · 35s`, `Resuming…`, etc.) following Antigravity 2.0
/// (`ref_ui/main.js` `Vsd` / `Ysd` / `iIe`).
///
/// Priority matches Antigravity 2.0:
/// 1. [executionStatus] (e.g. initialization / model retry message)
/// 2. [activeHook] (`hookName == 'context_summary'`):
///    - if `startedAt` is present: hidden for the first 5s (avoids flicker on
///      no-op checks), `Compacting` for 5s..29s, `Compacting · Xs` / `Xm Ys`
///      from 30s onwards.
///    - if `startedAt` is omitted: `Compacting` immediately.
/// 3. [isCheckpointCompacting] (last trajectory step is an active
///    `CORTEX_STEP_TYPE_CHECKPOINT` step): `Compacting` immediately.
/// 4. [fallbackText] (`Working…`, `{0} task running`, `Subagent running…`).
class ComposerStatusText extends StatefulWidget {
  const ComposerStatusText({
    super.key,
    required this.fallbackText,
    this.executionStatus = '',
    this.activeHook,
    this.isCheckpointCompacting = false,
    this.maxLines = 1,
    this.style,
    this.clock,
  });

  final String fallbackText;
  final String executionStatus;
  final ActiveHookStatus? activeHook;
  final bool isCheckpointCompacting;
  final int maxLines;
  final TextStyle? style;

  /// Optional clock override for deterministic unit/widget testing.
  final DateTime Function()? clock;

  static const Duration hookDelay = Duration(seconds: 5);
  static const Duration hookElapsedThreshold = Duration(seconds: 30);

  @override
  State<ComposerStatusText> createState() => _ComposerStatusTextState();
}

class _ComposerStatusTextState extends State<ComposerStatusText> {
  Timer? _tickTimer;

  DateTime _now() => (widget.clock ?? DateTime.now)();

  bool get _needsTickTimer =>
      widget.activeHook?.isCompacting == true &&
      widget.activeHook?.startedAt != null;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant ComposerStatusText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeHook != widget.activeHook) {
      _syncTimer();
    }
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    _tickTimer = null;
    super.dispose();
  }

  void _syncTimer() {
    if (_needsTickTimer) {
      _tickTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() {});
      });
    } else {
      _tickTimer?.cancel();
      _tickTimer = null;
    }
  }

  ({String text, String phaseKey, bool tabular}) _resolve(
    BuildContext context,
  ) {
    final exec = widget.executionStatus.trim();
    if (exec.isNotEmpty) {
      final localized = context.tr(exec);
      return (text: localized, phaseKey: 'exec:$exec', tabular: false);
    }
    final hook = widget.activeHook;
    if (hook != null && hook.isCompacting) {
      final startedAt = hook.startedAt;
      if (startedAt == null) {
        return (
          text: context.tr('Compacting'),
          phaseKey: 'compacting',
          tabular: false,
        );
      }
      final elapsed = _now().difference(startedAt);
      if (elapsed >= ComposerStatusText.hookElapsedThreshold) {
        return (
          text: context.tr('Compacting · {0}', [
            formatCompactingElapsed(elapsed),
          ]),
          phaseKey: 'compacting',
          tabular: true,
        );
      }
      if (elapsed >= ComposerStatusText.hookDelay) {
        return (
          text: context.tr('Compacting'),
          phaseKey: 'compacting',
          tabular: false,
        );
      }
    }
    if (widget.isCheckpointCompacting) {
      return (
        text: context.tr('Compacting'),
        phaseKey: 'compacting',
        tabular: false,
      );
    }
    return (
      text: widget.fallbackText,
      phaseKey: 'fallback:${widget.fallbackText}',
      tabular: false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final resolved = _resolve(context);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final baseStyle = widget.style;
    final effectiveStyle = resolved.tabular
        ? (baseStyle ?? const TextStyle()).copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
          )
        : baseStyle;

    return AnimatedSwitcher(
      duration: reduceMotion ? Duration.zero : ExpressiveMotion.durationFast,
      switchInCurve: ExpressiveMotion.emphasizedDecelerate,
      switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [...previousChildren, ?currentChild],
      ),
      child: Text(
        resolved.text,
        key: ValueKey(resolved.phaseKey),
        maxLines: widget.maxLines,
        overflow: TextOverflow.ellipsis,
        style: effectiveStyle,
      ),
    );
  }
}
