import 'dart:async';

import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import '../../../core/models.dart';

/// Minimal Antigravity arch emblem painted smoothly for the empty chat hero.
class AntigravityEmblemPainter extends CustomPainter {
  const AntigravityEmblemPainter({
    required this.topColor,
    required this.bottomColor,
  });

  final Color topColor;
  final Color bottomColor;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final path = Path()
      ..moveTo(w * 0.14, h * 0.88)
      ..cubicTo(w * 0.25, h * 0.56, w * 0.34, h * 0.12, w * 0.50, h * 0.12)
      ..cubicTo(w * 0.66, h * 0.12, w * 0.75, h * 0.56, w * 0.86, h * 0.88)
      ..cubicTo(w * 0.73, h * 0.78, w * 0.63, h * 0.54, w * 0.50, h * 0.54)
      ..cubicTo(w * 0.37, h * 0.54, w * 0.27, h * 0.78, w * 0.14, h * 0.88)
      ..close();

    final paint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [topColor, bottomColor],
      ).createShader(Rect.fromLTWH(0, 0, w, h))
      ..style = PaintingStyle.fill;

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant AntigravityEmblemPainter oldDelegate) =>
      topColor != oldDelegate.topColor || bottomColor != oldDelegate.bottomColor;
}

class ConversationHeading extends StatelessWidget {
  const ConversationHeading({
    super.key,
    required this.projectName,
    required this.active,
    required this.contextUsage,
    required this.showFullContext,
    this.taskTiming,
    this.isRunning = false,
    this.conversationUsage,
    this.onTapProject,
    this.onTapTitle,
    this.activeSshRemote,
    this.onTapSshRemote,
  });

  final String projectName;
  final ConversationSummary? active;
  final ContextUsage? contextUsage;
  final bool showFullContext;
  final TaskElapsedTiming? taskTiming;
  final bool isRunning;
  final StepTokenUsage? conversationUsage;
  final VoidCallback? onTapProject;
  final VoidCallback? onTapTitle;
  final RemoteHostDescriptor? activeSshRemote;
  final VoidCallback? onTapSshRemote;

  Widget _breadcrumbSegment(
    BuildContext context, {
    required String label,
    required String tooltip,
    required TextStyle? style,
    VoidCallback? onTap,
  }) {
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      ),
    );
    if (onTap == null) {
      return Tooltip(message: tooltip, child: content);
    }
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: content,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final active = this.active;
    final contextUsage = this.contextUsage;
    final sshRemote = activeSshRemote;
    return Row(
      children: [
        if (projectName.isNotEmpty)
          Flexible(
            child: _breadcrumbSegment(
              context,
              label: projectName,
              tooltip: onTapProject != null
                  ? context.tr('New conversation in {0}', [projectName])
                  : projectName,
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
              onTap: onTapProject,
            ),
          ),
        if (projectName.isNotEmpty && active != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text(
              '/',
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant.withValues(alpha: 0.5),
              ),
            ),
          ),
        if (active != null)
          Flexible(
            flex: 2,
            child: _breadcrumbSegment(
              context,
              label: active.title,
              tooltip: onTapTitle != null
                  ? context.tr('{0} — click to rename', [active.title])
                  : active.title,
              style: textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
              onTap: onTapTitle,
            ),
          ),
        if (sshRemote != null) ...[
          const SizedBox(width: 6),
          Tooltip(
            message: 'SSH: ${sshRemote.hostTarget}',
            child: Material(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(999),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onTapSshRemote,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: AgyStatusColors.positive(context),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Icon(
                        Symbols.terminal_rounded,
                        size: 12,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 4),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 110),
                        child: Text(
                          sshRemote.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.onSurface,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
        if (active?.isCloud == true) ...[
          const SizedBox(width: 6),
          Tooltip(
            message: context.tr('Cloud conversation'),
            child: Icon(
              Symbols.cloud_rounded,
              size: 15,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
        if (taskTiming != null) ...[
          const SizedBox(width: 6),
          TaskStopwatchPill(
            timing: taskTiming!,
            isRunning: isRunning,
            conversationUsage: conversationUsage,
          ),
        ],
        if (contextUsage != null && contextUsage.maxContextTokens > 0) ...[
          const SizedBox(width: 6),
          Tooltip(
            message:
                '${context.tr('Context window: {0} used / {1} max ({2} left)', [formatTokenCount(contextUsage.estimatedTokensUsed), formatTokenCount(contextUsage.maxContextTokens), formatTokenCount(contextUsage.remainingTokens)])}${contextUsage.estimatedAfterCompaction ? '\n${context.tr('Compacted since the last response; counts update after the next one.')}' : ''}',
            child: Material(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(
                        value: contextUsage.fraction,
                        strokeWidth: 2,
                        strokeAlign: CircularProgressIndicator.strokeAlignInside,
                        padding: EdgeInsets.zero,
                        backgroundColor: scheme.surfaceContainerHighest,
                        color: contextUsage.fraction > 0.85
                            ? scheme.error
                            : scheme.primary,
                      ),
                    ),
                    if (showFullContext) ...[
                      const SizedBox(width: 5),
                      Text(
                        '${(contextUsage.fraction * 100).round()}%',
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Dedicated task stopwatch pill showing elapsed time from first user input
/// to last output (ticking live while running, frozen once idle).
class TaskStopwatchPill extends StatefulWidget {
  const TaskStopwatchPill({
    super.key,
    required this.timing,
    required this.isRunning,
    this.conversationUsage,
  });

  final TaskElapsedTiming timing;
  final bool isRunning;
  final StepTokenUsage? conversationUsage;

  @override
  State<TaskStopwatchPill> createState() => _TaskStopwatchPillState();
}

class _TaskStopwatchPillState extends State<TaskStopwatchPill> {
  Timer? _timer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant TaskStopwatchPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimer();
  }

  void _syncTimer() {
    final visible = TickerMode.valuesOf(context).enabled;
    if (widget.isRunning && visible) {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = clock.now();
    final elapsed = widget.timing.elapsed(now, isRunning: widget.isRunning);
    if (elapsed == null) return const SizedBox.shrink();

    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final lang = Localizations.localeOf(context).languageCode;
    final formatted = formatStopwatchDuration(elapsed, language: lang);
    final bg = widget.isRunning
        ? scheme.secondaryContainer
        : Colors.transparent;
    final fg = widget.isRunning
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant.withValues(alpha: 0.78);

    return Tooltip(
      message: widget.timing.tooltipText(
        now,
        isRunning: widget.isRunning,
        conversationUsage: widget.conversationUsage,
        language: lang,
      ),
      child: Semantics(
        label: context.tr('Task elapsed time {0}', [formatted]),
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(999),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Symbols.timer_rounded, size: 12, color: fg),
                const SizedBox(width: 4),
                Text(
                  formatted,
                  maxLines: 1,
                  style: textTheme.labelSmall?.copyWith(
                    color: fg,
                    fontWeight: widget.isRunning
                        ? FontWeight.w600
                        : FontWeight.w500,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
