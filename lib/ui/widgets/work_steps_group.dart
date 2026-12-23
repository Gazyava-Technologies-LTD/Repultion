import 'dart:math' as math;

import 'package:flutter/services.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models.dart';
import '../theme.dart' show kCodeFontFamily;
import 'agy_animated_size.dart';
import 'chat_step_card.dart' show ChatRunningIndicator, ElapsedDurationLabel;
import 'code_syntax.dart' show diffAddedForeground, diffRemovedForeground;
import 'file_icon.dart';

/// Compact, Antigravity 2.0 1:1 collapsible group of intermediate agent work
/// steps (`Worked for Xs ⌄` / `Explored N files, edited M files, ran K commands`).
///
/// Replaces stacks of oversized pill cards with a single quiet expandable line
/// and indented sub-rows with colored diffs and bounded scrollable terminal logs.
class WorkStepsGroupCard extends StatefulWidget {
  const WorkStepsGroupCard({
    super.key,
    required this.steps,
    required this.showThinking,
    required this.codeFontSize,
    required this.isActiveTurn,
    this.conversationRunning = false,
    this.focusTitle,
    this.onOpenFile,
  });

  final List<ChatStep> steps;
  final bool showThinking;
  final double codeFontSize;
  final bool isActiveTurn;
  final bool conversationRunning;
  final String? focusTitle;
  final ValueChanged<String>? onOpenFile;

  @override
  State<WorkStepsGroupCard> createState() => _WorkStepsGroupCardState();
}

class _WorkStepsGroupCardState extends State<WorkStepsGroupCard> {
  bool? _userExpandedOverride;
  final Set<int> _expandedStepIndices = <int>{};
  DateTime? _localActiveStart;
  Duration? _localCapturedDuration;
  bool get _canBeLive => widget.isActiveTurn || widget.conversationRunning;
  bool get _hasRunningStep =>
      _canBeLive && widget.steps.any((s) => s.isRunning);
  bool get _isLive => widget.isActiveTurn || _hasRunningStep;

  bool get _hasExpandableSteps => widget.steps.any((s) {
    if (s.kind == ChatStepKind.updateFocus) return false;
    if (s.kind == ChatStepKind.plannerResponse) {
      return (widget.showThinking && s.thinking.trim().isNotEmpty) ||
          s.text.trim().isNotEmpty;
    }
    return true;
  });

  bool get _expanded {
    if (!_hasExpandableSteps) return false;
    if (_userExpandedOverride != null) return _userExpandedOverride!;
    // Match Antigravity 2.0: auto-expand only the live active focus phase;
    // all completed previous phases stay collapsed as `Worked for Xm >`.
    return widget.isActiveTurn &&
        (widget.focusTitle != null && widget.focusTitle!.isNotEmpty);
  }

  @override
  void initState() {
    super.initState();
    _syncLiveTiming(wasLive: false);
  }

  @override
  void didUpdateWidget(covariant WorkStepsGroupCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final wasLive =
        oldWidget.isActiveTurn ||
        (oldWidget.conversationRunning &&
            oldWidget.steps.any((s) => s.isRunning));
    _syncLiveTiming(wasLive: wasLive);
    // When an active phase finishes, let it collapse back to `Worked for Xm >`
    // unless the user explicitly toggled it after completion.
    if (oldWidget.isActiveTurn && !widget.isActiveTurn) {
      _userExpandedOverride = null;
    }
  }

  void _syncLiveTiming({required bool wasLive}) {
    if (_isLive) {
      _localActiveStart ??= _earliestStepStart() ?? DateTime.now();
      _localCapturedDuration = null;
    } else if (wasLive && _localActiveStart != null) {
      final diff = DateTime.now().difference(_localActiveStart!);
      if (!diff.isNegative) _localCapturedDuration = diff;
    }
  }

  DateTime? _earliestStepStart() {
    DateTime? firstStart;
    for (final s in widget.steps) {
      if (s.startedAt != null &&
          (firstStart == null || s.startedAt!.isBefore(firstStart))) {
        firstStart = s.startedAt;
      }
    }
    return firstStart;
  }

  DateTime? _groupStartTime() => _earliestStepStart() ?? _localActiveStart;

  Duration? _computeGroupDuration() {
    final firstStart = _earliestStepStart();
    DateTime? lastEnd;
    Duration summed = Duration.zero;
    for (final s in widget.steps) {
      if (s.completedAt != null &&
          (lastEnd == null || s.completedAt!.isAfter(lastEnd))) {
        lastEnd = s.completedAt;
      }
      final d = s.effectiveThinkingDuration;
      if (d != null) summed += d;
    }
    if (_isLive) {
      final start = firstStart ?? _localActiveStart;
      if (start != null) {
        final elapsedMs = DateTime.now().difference(start).inMilliseconds;
        if (elapsedMs >= 0) {
          // Round to nearest whole second so 1s periodic ticks never repeat
          // or skip a second due to ±50ms event-loop jitter.
          return Duration(seconds: (elapsedMs + 500) ~/ 1000);
        }
      }
      return summed > Duration.zero ? summed : null;
    }
    if (firstStart != null && lastEnd != null && !lastEnd.isBefore(firstStart)) {
      return lastEnd.difference(firstStart);
    }
    if (_localCapturedDuration != null && _localCapturedDuration! > Duration.zero) {
      return _localCapturedDuration;
    }
    return summed > Duration.zero ? summed : null;
  }

  String _groupHeaderLabel() {
    final steps = widget.steps;
    final focus = widget.focusTitle?.trim() ?? '';
    final totalDur = _computeGroupDuration();
    final elapsedSuffix = totalDur != null && totalDur.inSeconds >= 1
        ? '  ${formatThoughtDuration(totalDur)}'
        : '';

    if (widget.isActiveTurn && focus.isNotEmpty) {
      return '$focus$elapsedSuffix';
    }

    if (_isLive) {
      if (focus.isNotEmpty) return '$focus$elapsedSuffix';
      final running = steps.lastWhere((s) => s.isRunning, orElse: () => steps.last);
      final base = switch (running.kind) {
        ChatStepKind.plannerResponse => 'Thinking…',
        ChatStepKind.runCommand when running.title != 'Run Command' =>
          'Running ${running.title.toLowerCase()}…',
        ChatStepKind.codeAction when running.text.isNotEmpty =>
          'Editing ${running.text}…',
        ChatStepKind.viewFile when running.text.isNotEmpty =>
          'Reading ${running.text}…',
        _ => 'Working…',
      };
      return '$base$elapsedSuffix';
    }

    // Match Antigravity 2.0 completed work phase line: `Worked for 3m`
    if (totalDur != null && totalDur.inMilliseconds >= 500) {
      return 'Worked for ${formatThoughtDuration(totalDur)}';
    }
    final summary = _compactActionSummary(steps);
    return summary.isNotEmpty ? summary : 'Worked for 1s';
  }

  String _compactActionSummary(List<ChatStep> steps) {
    var reads = 0;
    var edits = 0;
    var cmds = 0;
    var searches = 0;
    var mcp = 0;
    for (final s in steps) {
      switch (s.kind) {
        case ChatStepKind.viewFile:
          reads++;
        case ChatStepKind.codeAction:
          edits++;
        case ChatStepKind.runCommand:
          cmds++;
        case ChatStepKind.search:
          searches++;
        case ChatStepKind.mcpTool:
          mcp++;
        default:
          break;
      }
    }
    final parts = <String>[
      if (reads > 0) 'read $reads ${reads == 1 ? 'file' : 'files'}',
      if (edits > 0) 'edited $edits ${edits == 1 ? 'file' : 'files'}',
      if (cmds > 0) 'ran $cmds ${cmds == 1 ? 'command' : 'commands'}',
      if (searches > 0) '$searches ${searches == 1 ? 'search' : 'searches'}',
      if (mcp > 0) '$mcp MCP ${mcp == 1 ? 'call' : 'calls'}',
    ];
    if (parts.isEmpty) return '';
    final joined = parts.join(', ');
    return joined[0].toUpperCase() + joined.substring(1);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final visibleSteps = widget.steps.where((s) {
      if (s.kind == ChatStepKind.updateFocus) return false;
      if (s.kind == ChatStepKind.plannerResponse) {
        return (widget.showThinking && s.thinking.trim().isNotEmpty) ||
            s.text.trim().isNotEmpty;
      }
      return true;
    }).toList();

    final focus = widget.focusTitle?.trim() ?? '';
    final hasLiveFocusOnly =
        visibleSteps.isEmpty && widget.isActiveTurn && focus.isNotEmpty;
    if (visibleSteps.isEmpty && !hasLiveFocusOnly) {
      return const SizedBox.shrink();
    }

    final isRunning = _hasRunningStep;
    final taskStepCount = widget.steps
        .where((s) => s.kind == ChatStepKind.taskBoundary)
        .length;
    final headerColor = (_isLive && focus.isNotEmpty)
        ? scheme.onSurface.withValues(alpha: 0.88)
        : scheme.onSurfaceVariant;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: hasLiveFocusOnly
              ? null
              : () => setState(() => _userExpandedOverride = !_expanded),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isRunning && focus.isEmpty) ...[
                  ChatRunningIndicator(
                    size: 12,
                    strokeWidth: 1.8,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 8),
                ],
                Flexible(
                  child: ElapsedDurationLabel(
                    active: _isLive,
                    anchor: _groupStartTime(),
                    label: _groupHeaderLabel,
                    style: textTheme.bodySmall?.copyWith(
                      color: headerColor,
                      fontWeight: FontWeight.w500,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                if (!hasLiveFocusOnly) ...[
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: _expanded ? 0.25 : 0.0,
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : ExpressiveMotion.durationFast,
                    curve: ExpressiveMotion.emphasizedDecelerate,
                    child: Icon(
                      Icons.keyboard_arrow_right_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
                    ),
                  ),
                ],
                if (taskStepCount > 0) ...[
                  const SizedBox(width: 10),
                  Icon(
                    Icons.check_circle_outline_rounded,
                    size: 13,
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '$taskStepCount ${taskStepCount == 1 ? 'step' : 'steps'}',
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        AgyAnimatedSize(
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.topLeft,
          child: (_expanded && !hasLiveFocusOnly)
              ? Padding(
                  padding: const EdgeInsets.only(left: 12, top: 2, bottom: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final step in visibleSteps)
                        _buildCompactStepRow(context, step, scheme, textTheme),
                      if (widget.isActiveTurn &&
                          widget.focusTitle != null &&
                          widget.focusTitle!.trim().isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(6, 6, 6, 2),
                          child: Text(
                            widget.focusTitle!.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                            ),
                          ),
                        ),
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  Widget _buildCompactStepRow(
    BuildContext context,
    ChatStep step,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    final isOpen = _expandedStepIndices.contains(step.index);
    final isProgressUpdate = step.kind == ChatStepKind.plannerResponse &&
        step.text.trim().isNotEmpty;
    final hasExpandableBody = switch (step.kind) {
      ChatStepKind.plannerResponse =>
        step.thinking.trim().isNotEmpty || isProgressUpdate,
      ChatStepKind.runCommand =>
        step.codeOrOutput.trim().isNotEmpty || step.text.trim().isNotEmpty,
      ChatStepKind.codeAction => step.codeOrOutput.trim().isNotEmpty,
      ChatStepKind.viewFile => step.codeOrOutput.trim().isNotEmpty,
      ChatStepKind.mcpTool => step.codeOrOutput.trim().isNotEmpty,
      ChatStepKind.taskBoundary => step.text.trim().isNotEmpty,
      _ => step.codeOrOutput.trim().isNotEmpty,
    };

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: hasExpandableBody
                ? () {
                    setState(() {
                      if (isOpen) {
                        _expandedStepIndices.remove(step.index);
                      } else {
                        _expandedStepIndices.add(step.index);
                      }
                    });
                  }
                : (step.fileUri != null && widget.onOpenFile != null
                    ? () => widget.onOpenFile!(step.fileUri!)
                    : null),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3.5),
              child: _CompactStepHeader(
                step: step,
                isLive: _canBeLive && step.isRunning,
                isOpen: isOpen,
                isProgressUpdate: isProgressUpdate,
                hasExpandableBody: hasExpandableBody,
                onOpenFile: step.fileUri != null && widget.onOpenFile != null
                    ? () => widget.onOpenFile!(step.fileUri!)
                    : null,
              ),
            ),
          ),
          AgyAnimatedSize(
            duration: ExpressiveMotion.durationFast,
            curve: ExpressiveMotion.emphasizedDecelerate,
            alignment: Alignment.topLeft,
            child: (isOpen && hasExpandableBody)
                ? Padding(
                    padding: const EdgeInsets.only(left: 20, top: 4, bottom: 6),
                    child: _buildExpandedBody(context, step, scheme, textTheme),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  Widget _buildExpandedBody(
    BuildContext context,
    ChatStep step,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    if (step.kind == ChatStepKind.plannerResponse ||
        step.kind == ChatStepKind.taskBoundary) {
      final bodyText = step.text.trim().isNotEmpty
          ? step.text.trim()
          : step.thinking.trim();
      return Container(
        constraints: const BoxConstraints(maxHeight: 220),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        ),
        child: SingleChildScrollView(
          child: SelectableText(
            bodyText,
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.45,
            ),
          ),
        ),
      );
    }

    if (step.kind == ChatStepKind.codeAction) {
      return _VirtualizedStepCodeBox(
        text: step.codeOrOutput,
        fontSize: widget.codeFontSize - 1,
        diffMode: true,
        maxHeight: 260,
      );
    }

    // Terminal / Run Command or View File / MCP output: bounded virtualized box
    // matching Antigravity 2.0 (`cwd $ cmd` header + scrollable log).
    final shortCwd = step.subtitle.length > 36
        ? '…${step.subtitle.substring(step.subtitle.length - 35)}'
        : step.subtitle;
    final outputText = step.codeOrOutput.trim();

    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (step.kind == ChatStepKind.runCommand && step.text.isNotEmpty)
            Container(
              color: scheme.surfaceContainerLow,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                children: [
                  Expanded(
                    child: SelectableText(
                      shortCwd.isNotEmpty
                          ? '$shortCwd \$ ${step.text}'
                          : '\$ ${step.text}',
                      maxLines: 2,
                      style: TextStyle(
                        fontFamily: kCodeFontFamily,
                        fontSize: widget.codeFontSize - 1,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () => Clipboard.setData(ClipboardData(text: step.text)),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.copy_rounded,
                        size: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (outputText.isNotEmpty)
            _VirtualizedStepCodeBox(
              text: outputText,
              fontSize: widget.codeFontSize - 1,
              diffMode: false,
              maxHeight: 240,
              framed: false,
            ),
        ],
      ),
    );
  }
}

/// Virtualized line renderer for expanded `Worked` codeAction/viewFile/command
/// bodies. Avoids allocating N separate [SelectableText] widgets on expand.
class _VirtualizedStepCodeBox extends StatefulWidget {
  const _VirtualizedStepCodeBox({
    required this.text,
    required this.fontSize,
    required this.diffMode,
    required this.maxHeight,
    this.framed = true,
  });

  final String text;
  final double fontSize;
  final bool diffMode;
  final double maxHeight;
  final bool framed;

  @override
  State<_VirtualizedStepCodeBox> createState() =>
      _VirtualizedStepCodeBoxState();
}

class _VirtualizedStepCodeBoxState extends State<_VirtualizedStepCodeBox> {
  late List<String> _lines;

  @override
  void initState() {
    super.initState();
    _lines = widget.text.split('\n');
  }

  @override
  void didUpdateWidget(covariant _VirtualizedStepCodeBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      _lines = widget.text.split('\n');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final added = diffAddedForeground(scheme.brightness);
    final removed = diffRemovedForeground(scheme.brightness);
    final addedBg = added.withValues(alpha: 0.14);
    final removedBg = removed.withValues(alpha: 0.14);
    final scaler = MediaQuery.textScalerOf(context);
    final lineHeight = (scaler.scale(widget.fontSize) * 1.38).ceilToDouble() + 2;
    final contentHeight = math.min(
      widget.maxHeight,
      _lines.length * lineHeight + 12,
    );
    final baseStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: 1.38,
      color: scheme.onSurfaceVariant,
    );
    final addedStyle = baseStyle.copyWith(color: added);
    final removedStyle = baseStyle.copyWith(color: removed);

    final list = SizedBox(
      height: contentHeight,
      child: SelectionArea(
        child: ListView.builder(
          primary: false,
          padding: const EdgeInsets.symmetric(vertical: 6),
          itemCount: _lines.length,
          itemExtent: lineHeight,
          itemBuilder: (context, index) {
            final line = _lines[index];
            final isAdd = widget.diffMode && line.startsWith('+ ');
            final isRem = widget.diffMode && line.startsWith('- ');
            return Container(
              color: isAdd
                  ? addedBg
                  : (isRem ? removedBg : Colors.transparent),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              alignment: Alignment.centerLeft,
              child: Text(
                line,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: isAdd
                    ? addedStyle
                    : (isRem ? removedStyle : baseStyle),
              ),
            );
          },
        ),
      ),
    );

    if (!widget.framed) return list;
    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      ),
      clipBehavior: Clip.antiAlias,
      child: list,
    );
  }
}

class _CompactStepHeader extends StatelessWidget {
  const _CompactStepHeader({
    required this.step,
    required this.isLive,
    required this.isOpen,
    required this.isProgressUpdate,
    required this.hasExpandableBody,
    this.onOpenFile,
  });

  final ChatStep step;
  final bool isLive;
  final bool isOpen;
  final bool isProgressUpdate;
  final bool hasExpandableBody;
  final VoidCallback? onOpenFile;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final icon = switch (step.kind) {
      ChatStepKind.plannerResponse =>
        isProgressUpdate
            ? Icons.chat_bubble_outline_rounded
            : Icons.psychology_outlined,
      ChatStepKind.viewFile => Icons.description_outlined,
      ChatStepKind.codeAction => Icons.edit_note_rounded,
      ChatStepKind.runCommand => Icons.terminal_rounded,
      ChatStepKind.search => Icons.search_rounded,
      ChatStepKind.mcpTool => Icons.extension_outlined,
      ChatStepKind.taskBoundary => Icons.checklist_rounded,
      _ => Icons.handyman_outlined,
    };

    final hasCommandSummary =
        step.kind == ChatStepKind.runCommand &&
        step.title.isNotEmpty &&
        step.title != 'Run Command';

    final (primaryLabel, secondaryLabel) = _labels(hasCommandSummary);

    final isFileStep =
        step.kind == ChatStepKind.viewFile ||
        step.kind == ChatStepKind.codeAction;
    return Row(
      children: [
        if (isLive) ...[
          ChatRunningIndicator(
            size: 12,
            strokeWidth: 1.7,
            color: scheme.primary,
          ),
          const SizedBox(width: 8),
        ] else if (!isFileStep &&
            step.kind != ChatStepKind.runCommand) ...[
          Icon(
            icon,
            size: 13.5,
            color: step.kind == ChatStepKind.taskBoundary
                ? scheme.primary
                : scheme.onSurfaceVariant.withValues(alpha: 0.8),
          ),
          const SizedBox(width: 7),
        ],
        if (primaryLabel.isNotEmpty) ...[
          Flexible(
            flex: 2,
            child: Text(
              primaryLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w400,
              ),
            ),
          ),
          if (isFileStep) ...[
            const SizedBox(width: 6),
            AgyFileIcon(step.fileUri ?? step.text, size: 13.5),
          ],
          if (secondaryLabel.isNotEmpty) const SizedBox(width: 5),
        ],
        if (secondaryLabel.isNotEmpty)
          Flexible(
            flex: 3,
            child: Text(
              secondaryLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                fontFamily:
                    (step.kind == ChatStepKind.runCommand &&
                            !hasCommandSummary) ||
                        step.kind == ChatStepKind.viewFile ||
                        step.kind == ChatStepKind.codeAction
                    ? kCodeFontFamily
                    : null,
                color: step.kind == ChatStepKind.runCommand && hasCommandSummary
                    ? scheme.onSurfaceVariant
                    : scheme.onSurface.withValues(alpha: 0.9),
              ),
            ),
          ),
        if (step.kind == ChatStepKind.codeAction &&
            step.subtitle.isNotEmpty) ...[
          const SizedBox(width: 8),
          Flexible(
            flex: 2,
            child: _diffStatsBadge(step.subtitle, scheme, textTheme),
          ),
        ],
        if (step.kind == ChatStepKind.runCommand &&
            step.exitCode != null &&
            step.exitCode != 0) ...[
          const SizedBox(width: 6),
          Flexible(
            flex: 2,
            child: Text(
              '· Exited with code ${step.exitCode}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.error.withValues(alpha: 0.88),
                fontSize: 12,
              ),
            ),
          ),
        ],
        if (hasExpandableBody && isFileStep && onOpenFile != null) ...[
          const SizedBox(width: 4),
          Tooltip(
            message: 'Open file',
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: onOpenFile,
              child: Padding(
                padding: const EdgeInsets.all(3),
                child: Icon(
                  Icons.open_in_new_rounded,
                  size: 12.5,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
                ),
              ),
            ),
          ),
        ],
        if (hasExpandableBody) ...[
          const SizedBox(width: 4),
          AnimatedRotation(
            turns: isOpen ? 0.25 : 0.0,
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : ExpressiveMotion.durationFast,
            curve: ExpressiveMotion.emphasizedDecelerate,
            child: Icon(
              Icons.keyboard_arrow_right_rounded,
              size: 14,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
            ),
          ),
        ],
      ],
    );
  }

  (String, String) _labels(bool hasCommandSummary) {
    String primaryLabel;
    String secondaryLabel = '';
    if (step.kind == ChatStepKind.plannerResponse) {
      if (isProgressUpdate) {
        primaryLabel = '';
        secondaryLabel = step.text.trim().replaceAll('\n', ' ');
      } else {
        final dur = step.effectiveThinkingDuration;
        primaryLabel = dur != null
            ? 'Thought for ${formatThoughtDuration(dur)}'
            : 'Thought process';
      }
    } else if (step.kind == ChatStepKind.viewFile) {
      primaryLabel = 'Analyzed';
      secondaryLabel = step.subtitle.isNotEmpty
          ? '${step.text} #${step.subtitle}'
          : step.text;
    } else if (step.kind == ChatStepKind.codeAction) {
      primaryLabel = step.title.isNotEmpty ? step.title : 'Edited';
      secondaryLabel = step.text;
    } else if (step.kind == ChatStepKind.runCommand) {
      primaryLabel = 'Ran';
      secondaryLabel = hasCommandSummary
          ? '${step.title[0].toLowerCase()}${step.title.substring(1)}'
          : step.text;
    } else if (step.kind == ChatStepKind.taskBoundary) {
      primaryLabel = step.title;
      secondaryLabel = step.subtitle;
    } else {
      primaryLabel = step.title;
      secondaryLabel = step.text;
    }

    return (primaryLabel, secondaryLabel);
  }

  Widget _diffStatsBadge(
    String statStr,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    final parts = statStr.split(' ');
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final part in parts)
          if (part.isNotEmpty)
            Flexible(
              child: Padding(
                padding: const EdgeInsets.only(left: 4),
                child: Text(
                  part,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelSmall?.copyWith(
                    fontFamily: kCodeFontFamily,
                    fontWeight: FontWeight.w600,
                    color: part.startsWith('+')
                        ? diffAddedForeground(scheme.brightness)
                        : (part.startsWith('-')
                              ? diffRemovedForeground(scheme.brightness)
                              : scheme.onSurfaceVariant),
                  ),
                ),
              ),
            ),
      ],
    );
  }
}
