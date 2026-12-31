import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/chat.dart';
import '../../l10n/strings.dart';
import '../design/tokens.dart';

/// Displays the live composer status label following Antigravity 2.0
/// (`ref_ui/main.js` `Psd` / `Qsd` / `Rsd` / `Vsd` / `Ysd` / `mIe`).
///
/// Priority matches Antigravity 2.0:
/// 1. [isCanceling] (`CASCADE_RUN_STATUS_CANCELING`): `Canceling`.
/// 2. [executionStatus] (`ExecutionStatus.initialization` or custom status).
/// 3. [modelRequestStatus] (`ExecutionStatus.model_request`):
///    - `Model unavailable, retrying in {0}s (attempt {1}/{2})`
///    - `Model unavailable, retrying in {0}s`
///    - `Model unavailable, retrying (attempt {0}/{1})`
///    - `Model unavailable, retrying`
/// 4. [activeHook] (`hookName == 'context_summary'`):
///    - if `startedAt` is present: hidden for the first 5s (avoids flicker on
///      no-op checks), `Compacting` for 5s..29s, `Compacting · Xs` / `Xm Ys`
///      from 30s onwards.
///    - if `startedAt` is omitted: `Compacting` immediately.
/// 5. [isCheckpointCompacting] (last trajectory step is an active
///    `CORTEX_STEP_TYPE_CHECKPOINT` step): `Compacting` immediately.
/// 6. [fallbackText] (`Working…`, `{0} task running`, `Subagent running…`).
class ComposerStatusText extends StatefulWidget {
  const ComposerStatusText({
    super.key,
    required this.fallbackText,
    this.isCanceling = false,
    this.executionStatus = '',
    this.modelRequestStatus,
    this.activeHook,
    this.isCheckpointCompacting = false,
    this.maxLines = 1,
    this.style,
    this.clock,
  });

  final String fallbackText;
  final bool isCanceling;
  final String executionStatus;
  final ModelRequestStatus? modelRequestStatus;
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

  bool get _needsRetryCountdown {
    final retryAt = widget.modelRequestStatus?.retryAt;
    return retryAt != null && _now().isBefore(retryAt);
  }

  bool get _needsHookTimer =>
      widget.activeHook?.isCompacting == true &&
      widget.activeHook?.startedAt != null;

  bool get _needsTickTimer => _needsRetryCountdown || _needsHookTimer;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant ComposerStatusText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeHook != widget.activeHook ||
        oldWidget.modelRequestStatus != widget.modelRequestStatus) {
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
        if (!_needsTickTimer) {
          _tickTimer?.cancel();
          _tickTimer = null;
        }
      });
    } else {
      _tickTimer?.cancel();
      _tickTimer = null;
    }
  }

  ({String text, String phaseKey, bool tabular}) _resolve(
    BuildContext context,
  ) {
    if (widget.isCanceling) {
      return (
        text: context.tr('Canceling'),
        phaseKey: 'canceling',
        tabular: false,
      );
    }

    final exec = widget.executionStatus.trim();
    if (exec.isNotEmpty) {
      return (text: context.tr(exec), phaseKey: 'exec:$exec', tabular: false);
    }

    final modelReq = widget.modelRequestStatus;
    if (modelReq != null) {
      final seconds = modelReq.retrySecondsRemaining(_now());
      final hasAttempts = modelReq.hasAttempts;
      final String text;
      if (seconds > 0 && hasAttempts) {
        text = context.tr(
          'Model unavailable, retrying in {0}s (attempt {1}/{2})',
          [seconds, modelReq.attempt, modelReq.maxAttempts],
        );
      } else if (seconds > 0) {
        text = context.tr('Model unavailable, retrying in {0}s', [seconds]);
      } else if (hasAttempts) {
        text = context.tr('Model unavailable, retrying (attempt {0}/{1})', [
          modelReq.attempt,
          modelReq.maxAttempts,
        ]);
      } else {
        text = context.tr('Model unavailable, retrying');
      }
      return (
        text: text,
        phaseKey: 'model_request',
        tabular: seconds > 0 || hasAttempts,
      );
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
