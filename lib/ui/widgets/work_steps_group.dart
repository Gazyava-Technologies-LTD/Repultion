import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models.dart';
import '../theme.dart' show kCodeFontFamily;
import 'agy_animated_size.dart';
import 'ansi_terminal_view.dart' show parseAnsiToTextSpans;
import 'chat_step_card.dart'
    show
        ChatRunningIndicator,
        ElapsedDurationLabel,
        McpServerChip,
        McpStepIndicator;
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
    this.phaseEndAt,
    this.onOpenFile,
  });

  final List<ChatStep> steps;
  final bool showThinking;
  final double codeFontSize;
  final bool isActiveTurn;
  final bool conversationRunning;
  final String? focusTitle;
  final DateTime? phaseEndAt;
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
      _localActiveStart ??= _earliestStepStart() ?? clock.now();
      _localCapturedDuration = null;
    } else if (wasLive && _localActiveStart != null) {
      final diff = clock.now().difference(_localActiveStart!);
      if (!diff.isNegative) _localCapturedDuration = diff;
    }
  }

  DateTime? _earliestStepStart() {
    DateTime? firstStart;
    for (final s in widget.steps) {
      final candidate = s.startedAt ?? s.completedAt;
      if (candidate != null &&
          (firstStart == null || candidate.isBefore(firstStart))) {
        firstStart = candidate;
      }
    }
    return firstStart;
  }

  Duration? _computeGroupDuration() {
    final firstStart = _earliestStepStart();
    DateTime? lastEnd;
    Duration summed = Duration.zero;
    for (final s in widget.steps) {
      final candidate = s.completedAt ?? s.startedAt;
      if (candidate != null &&
          (lastEnd == null || candidate.isAfter(lastEnd))) {
        lastEnd = candidate;
      }
      final d = s.effectiveThinkingDuration;
      if (d != null) summed += d;
    }
    if (_isLive) {
      final start = firstStart ?? _localActiveStart;
      if (start != null) {
        final elapsedMs = clock.now().difference(start).inMilliseconds;
        if (elapsedMs >= 0) {
          // Round to nearest whole second so 1s periodic ticks never repeat
          // or skip a second due to ±50ms event-loop jitter.
          return Duration(seconds: (elapsedMs + 500) ~/ 1000);
        }
      }
      return summed > Duration.zero ? summed : null;
    }
    final phaseEnd = widget.phaseEndAt;
    if (phaseEnd != null && (lastEnd == null || phaseEnd.isAfter(lastEnd))) {
      lastEnd = phaseEnd;
    }
    if (firstStart != null && lastEnd != null && !lastEnd.isBefore(firstStart)) {
      final span = lastEnd.difference(firstStart);
      if (span.inMilliseconds >= 500 || summed <= span) {
        return span;
      }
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
        ChatStepKind.plannerResponse => context.tr('Thinking…'),
        ChatStepKind.runCommand when running.title != 'Run Command' =>
          context.tr('Running {0}…', [running.title.toLowerCase()]),
        ChatStepKind.codeAction when running.text.isNotEmpty =>
          context.tr('Editing {0}…', [running.text]),
        ChatStepKind.viewFile when running.text.isNotEmpty =>
          context.tr('Reading {0}…', [running.text]),
        ChatStepKind.mcpTool => context.tr('Running {0}…', [
          running.mcpServerName.isNotEmpty && running.mcpToolName.isNotEmpty
              ? '${running.mcpServerName}:${running.mcpToolName}'
              : (running.mcpToolName.isNotEmpty
                    ? running.mcpToolName
                    : running.title),
        ]),
        _ => context.tr('Working…'),
      };
      return '$base$elapsedSuffix';
    }

    // Match Antigravity 2.0 completed work phase line: `Worked for 3m` / `Worked for 18s`.
    if (totalDur != null && totalDur.inMilliseconds >= 500) {
      return context.tr('Worked for {0}', [formatWorkedDuration(totalDur)]);
    }
    final summary = _compactActionSummary(steps);
    return summary.isNotEmpty ? summary : context.tr('Worked');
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
      if (reads > 0) context.tr(reads == 1 ? 'read {0} file' : 'read {0} files', [reads]),
      if (edits > 0) context.tr(edits == 1 ? 'edited {0} file' : 'edited {0} files', [edits]),
      if (cmds > 0) context.tr(cmds == 1 ? 'ran {0} command' : 'ran {0} commands', [cmds]),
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
        Semantics(
          button: !hasLiveFocusOnly,
          expanded: hasLiveFocusOnly ? null : _expanded,
          child: InkWell(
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
                      size: 16,
                      strokeWidth: 2.2,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 8),
                  ],
                  Flexible(
                    child: RepaintBoundary(
                      child: ElapsedDurationLabel(
                        active: _isLive,
                        label: _groupHeaderLabel,
                        style: textTheme.bodySmall?.copyWith(
                          color: headerColor,
                          fontWeight: FontWeight.w500,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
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
                      Symbols.keyboard_arrow_right_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
                    ),
                  ),
                ],
                if (taskStepCount > 0) ...[
                  const SizedBox(width: 10),
                  Icon(
                    Symbols.check_circle_rounded,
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

    final isInteractive =
        hasExpandableBody ||
        (step.fileUri != null && widget.onOpenFile != null);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: isInteractive,
            expanded: hasExpandableBody ? isOpen : null,
            child: InkWell(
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
      return VirtualizedStepCodeBox(
        text: step.codeOrOutput,
        fontSize: widget.codeFontSize - 1,
        diffMode: true,
        maxHeight: 260,
      );
    }

    // Terminal / Run Command or View File / MCP output: Antigravity 2.0
    // `QQd` / `zId` terminal card (`cwd $ cmd` header + divider + 300px output).
    final outputText = step.codeOrOutput.trim();
    final hasCommandHeader =
        step.kind == ChatStepKind.runCommand && step.text.isNotEmpty;

    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (hasCommandHeader)
            _TerminalCommandHeader(
              cwd: step.subtitle,
              command: step.text,
              exitCode: step.exitCode,
              fontSize: widget.codeFontSize - 1,
            ),
          if (hasCommandHeader && outputText.isNotEmpty)
            Divider(
              height: 1,
              thickness: 1,
              color: scheme.outlineVariant.withValues(alpha: 0.35),
            ),
          if (outputText.isNotEmpty)
            VirtualizedStepCodeBox(
              text: outputText,
              fontSize: widget.codeFontSize - 1,
              diffMode: false,
              maxHeight: 300,
              framed: false,
            ),
        ],
      ),
    );
  }
}

final RegExp _kWhitespaceRun = RegExp(r'\s+');
final RegExp _kHereDocOpener = RegExp(r'''^(?:@['"]|['"]|\{|\(|<<-?\s*['"]?[A-Za-z0-9_]+['"]?)$''');

/// Collapses newlines and whitespace runs into a single readable preview line
/// so `Text(..., maxLines: 1)` never renders blank or stops at a leading `\n`.
String compactStepSingleLine(String raw) {
  final collapsed = raw.trim().replaceAll(_kWhitespaceRun, ' ');
  return collapsed;
}

/// Produces a meaningful single-line preview for shell/PowerShell commands,
/// skipping leading empty lines and bare here-string delimiters like `@'`
/// so work-group rows never display `Ran @'` or blank labels.
String compactStepCommandLabel(String raw) {
  final lines = raw.replaceAll('\r\n', '\n').split('\n');
  final meaningful = <String>[];
  String? fallback;
  for (final line in lines) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    fallback ??= trimmed;
    if (_kHereDocOpener.hasMatch(trimmed)) continue;
    meaningful.add(trimmed);
    if (meaningful.length >= 2 || meaningful.join(' ').length >= 96) break;
  }
  final joined = (meaningful.isNotEmpty ? meaningful.join(' ') : (fallback ?? ''))
      .replaceAll(_kWhitespaceRun, ' ')
      .trim();
  return joined;
}

/// Segment-aware working directory shortener matching Antigravity 2.0 `cL`.
String shortenTerminalCwd(String rawCwd, {int maxChars = 24}) {
  final trimmed = rawCwd.trim();
  if (trimmed.length <= maxChars) return trimmed;
  final sep = trimmed.contains('\\') ? '\\' : '/';
  final parts = trimmed.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty).toList();
  if (parts.length <= 1) {
    return '…${trimmed.substring(trimmed.length - (maxChars - 1))}';
  }
  var dropped = false;
  while (parts.length > 1 && parts.join(sep).length > maxChars) {
    parts.removeAt(0);
    dropped = true;
  }
  final tail = parts.join(sep);
  return dropped ? '…$sep$tail' : tail;
}

class _TerminalCommandHeader extends StatefulWidget {
  const _TerminalCommandHeader({
    required this.cwd,
    required this.command,
    required this.fontSize,
    this.exitCode,
  });

  final String cwd;
  final String command;
  final double fontSize;
  final int? exitCode;

  static const double _collapsedMaxHeight = 180;

  @override
  State<_TerminalCommandHeader> createState() => _TerminalCommandHeaderState();
}

class _TerminalCommandHeaderState extends State<_TerminalCommandHeader> {
  final ScrollController _scrollCtrl = ScrollController();
  bool _expanded = false;

  bool get _isLongCommand =>
      '\n'.allMatches(widget.command).length >= 8 ||
      widget.command.length > 500;

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final shortCwd = shortenTerminalCwd(widget.cwd);
    final hasError = widget.exitCode != null && widget.exitCode != 0;
    final isLong = _isLongCommand;
    final monoStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: 1.42,
      color: scheme.onSurface,
    );
    final mutedMono = monoStyle.copyWith(color: scheme.onSurfaceVariant);

    final commandWidget = SelectableText(
      widget.command,
      style: monoStyle,
    );

    final Widget commandArea = _expanded
        ? commandWidget
        : ConstrainedBox(
            constraints: const BoxConstraints(
              maxHeight: _TerminalCommandHeader._collapsedMaxHeight,
            ),
            child: Scrollbar(
              controller: _scrollCtrl,
              thumbVisibility: isLong,
              child: SingleChildScrollView(
                controller: _scrollCtrl,
                primary: false,
                child: commandWidget,
              ),
            ),
          );

    return Container(
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (shortCwd.isNotEmpty)
            Tooltip(
              message: widget.cwd,
              child: Text('$shortCwd \$ ', style: mutedMono),
            )
          else
            Text('\$ ', style: mutedMono),
          Expanded(child: commandArea),
          const SizedBox(width: 4),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isLong)
                IconButton(
                  tooltip: _expanded
                      ? context.tr('Collapse command')
                      : context.tr('Expand command'),
                  onPressed: () => setState(() => _expanded = !_expanded),
                  iconSize: 14,
                  constraints: const BoxConstraints(),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.all(4),
                  ),
                  color: scheme.onSurfaceVariant,
                  icon: Icon(
                    _expanded
                        ? Symbols.unfold_less_rounded
                        : Symbols.unfold_more_rounded,
                  ),
                ),
              _CopyCommandIconButton(text: widget.command),
              if (hasError)
                Tooltip(
                  message: context.tr('Exit code {0}', [widget.exitCode]),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Symbols.error_rounded,
                      size: 14,
                      color: scheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CopyCommandIconButton extends StatefulWidget {
  const _CopyCommandIconButton({required this.text});

  final String text;

  @override
  State<_CopyCommandIconButton> createState() => _CopyCommandIconButtonState();
}

class _CopyCommandIconButtonState extends State<_CopyCommandIconButton> {
  bool _copied = false;
  Timer? _resetTimer;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    _resetTimer?.cancel();
    _resetTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _resetTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: _copied ? context.tr('Copied') : context.tr('Copy command'),
      onPressed: _copy,
      iconSize: 13,
      constraints: const BoxConstraints(),
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.all(4),
      ),
      color: _copied ? scheme.primary : scheme.onSurfaceVariant,
      icon: Icon(_copied ? Symbols.check_rounded : Symbols.content_copy_rounded),
    );
  }
}

/// Virtualized line renderer for expanded tool/command/diff bodies.
/// Avoids allocating N separate [SelectableText] widgets, supports horizontal
/// scrolling, strips/renders ANSI escapes and `\r` progress overwrites, and
/// caps the initial preview with `Show full` / `Copy all` actions.
class VirtualizedStepCodeBox extends StatefulWidget {
  const VirtualizedStepCodeBox({
    super.key,
    required this.text,
    required this.fontSize,
    required this.diffMode,
    required this.maxHeight,
    this.framed = true,
    this.maxPreviewLines = 200,
    this.maxPreviewChars = 20000,
  });

  final String text;
  final double fontSize;
  final bool diffMode;
  final double maxHeight;
  final bool framed;
  final int maxPreviewLines;
  final int maxPreviewChars;

  @visibleForTesting
  static int debugAnsiParseCount = 0;

  @override
  State<VirtualizedStepCodeBox> createState() =>
      _VirtualizedStepCodeBoxState();
}

typedef _CachedCodeLine = ({
  List<TextSpan>? spans,
  int plainLength,
  String plainText,
});

class _VirtualizedStepCodeBoxState extends State<VirtualizedStepCodeBox> {
  static const int _maxMeasuredLineChars = 2048;

  late List<String> _allLines;
  late List<String> _visibleLines;
  late bool _isTruncated;
  bool _showFull = false;
  bool _copied = false;
  Timer? _copyReset;

  final ScrollController _verticalCtrl = ScrollController();
  final ScrollController _horizontalCtrl = ScrollController();
  final Map<int, _CachedCodeLine> _lineCache = {};
  (bool, TextStyle, Color, TextDirection, TextScaler)? _styleCacheKey;
  double? _cachedLineWidth;

  @override
  void initState() {
    super.initState();
    _prepareLines();
  }

  @override
  void dispose() {
    _verticalCtrl.dispose();
    _horizontalCtrl.dispose();
    _copyReset?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant VirtualizedStepCodeBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.diffMode != widget.diffMode ||
        oldWidget.maxPreviewLines != widget.maxPreviewLines ||
        oldWidget.maxPreviewChars != widget.maxPreviewChars) {
      if (oldWidget.text != widget.text) _showFull = false;
      _prepareLines();
    }
  }

  void _invalidateParsedCache() {
    _lineCache.clear();
    _cachedLineWidth = null;
  }

  void _prepareLines() {
    final normalized = widget.text.replaceAll('\r\n', '\n');
    _allLines = normalized.split('\n');
    final overLines = _allLines.length > widget.maxPreviewLines;
    final overChars = normalized.length > widget.maxPreviewChars;
    _isTruncated = overLines || overChars;
    if (_showFull || !_isTruncated) {
      _visibleLines = _allLines;
    } else {
      final limited = <String>[];
      var chars = 0;
      for (final line in _allLines) {
        if (limited.length >= widget.maxPreviewLines) break;
        final remaining = widget.maxPreviewChars - chars;
        if (remaining <= 0) break;
        if (line.length > remaining) {
          limited.add(line.substring(0, remaining));
          chars += remaining;
          break;
        }
        limited.add(line);
        chars += line.length + 1;
      }
      _visibleLines = limited;
    }
    _invalidateParsedCache();
  }

  Future<void> _copyAll() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    _copyReset?.cancel();
    _copyReset = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  _CachedCodeLine _lineData(
    int index, {
    required TextStyle baseStyle,
    required TextStyle addedStyle,
    required TextStyle removedStyle,
    required bool isDark,
    required Color bg,
  }) {
    final cached = _lineCache[index];
    if (cached != null) return cached;
    final rawLine = _visibleLines[index];
    final hasAnsiOrCr = rawLine.contains('\x1b') || rawLine.contains('\r');
    final _CachedCodeLine entry;
    if (!hasAnsiOrCr) {
      entry = (spans: null, plainLength: rawLine.length, plainText: rawLine);
    } else {
      final isAdd = widget.diffMode && rawLine.startsWith('+ ');
      final isRem = widget.diffMode && rawLine.startsWith('- ');
      final lineStyle = isAdd
          ? addedStyle
          : (isRem ? removedStyle : baseStyle);
      assert(() {
        VirtualizedStepCodeBox.debugAnsiParseCount++;
        return true;
      }());
      final spans = parseAnsiToTextSpans(
        rawLine,
        liveTerminal: false,
        baseStyle: lineStyle,
        isDark: isDark,
        terminalBackground: bg,
        maxColumn: null,
      );
      final buf = StringBuffer();
      for (final span in spans) {
        if (span.text != null) buf.write(span.text);
      }
      final plain = buf.toString();
      entry = (spans: spans, plainLength: plain.length, plainText: plain);
    }
    _lineCache[index] = entry;
    return entry;
  }

  double _ensureLineWidth({
    required TextStyle baseStyle,
    required TextStyle addedStyle,
    required TextStyle removedStyle,
    required bool isDark,
    required Color bg,
    required TextDirection direction,
    required TextScaler scaler,
  }) {
    final existing = _cachedLineWidth;
    if (existing != null) return existing;

    var longestIdx = -1;
    var longestLen = 0;
    for (var i = 0; i < _visibleLines.length; i++) {
      final rawLen = _visibleLines[i].length;
      if (rawLen <= longestLen) continue;
      final data = _lineData(
        i,
        baseStyle: baseStyle,
        addedStyle: addedStyle,
        removedStyle: removedStyle,
        isDark: isDark,
        bg: bg,
      );
      if (data.plainLength > longestLen) {
        longestLen = data.plainLength;
        longestIdx = i;
      }
    }

    final double width;
    if (longestIdx == -1 || longestLen == 0) {
      width = 0.0;
    } else {
      final plain = _lineCache[longestIdx]!.plainText;
      if (plain.length <= _maxMeasuredLineChars) {
        width = TextPainter.computeWidth(
              text: TextSpan(text: plain, style: baseStyle),
              textDirection: direction,
              textScaler: scaler,
            ).ceilToDouble() +
            28;
      } else {
        var sampleLen = _maxMeasuredLineChars;
        final lastUnit = plain.codeUnitAt(sampleLen - 1);
        if (lastUnit >= 0xd800 && lastUnit <= 0xdbff) {
          sampleLen--;
        }
        final sample = plain.substring(0, sampleLen);
        final sampleWidth = TextPainter.computeWidth(
          text: TextSpan(text: sample, style: baseStyle),
          textDirection: direction,
          textScaler: scaler,
        );
        var tailHasNonAscii = false;
        for (var i = sampleLen; i < plain.length; i++) {
          if (plain.codeUnitAt(i) >= 0x80) {
            tailHasNonAscii = true;
            break;
          }
        }
        final tailWidth =
            (sampleWidth / sampleLen) *
            (plain.length - sampleLen) *
            (tailHasNonAscii ? 2.0 : 1.0);
        width = (sampleWidth + tailWidth).ceilToDouble() + 28;
      }
    }
    _cachedLineWidth = width;
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    final bg = scheme.surfaceContainerLowest;
    final added = diffAddedForeground(scheme.brightness);
    final removed = diffRemovedForeground(scheme.brightness);
    final addedBg = added.withValues(alpha: 0.14);
    final removedBg = removed.withValues(alpha: 0.14);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final lineHeight = (scaler.scale(widget.fontSize) * 1.38).ceilToDouble() + 2;
    final contentHeight = math.min(
      widget.maxHeight,
      math.max(1, _visibleLines.length) * lineHeight + 12,
    );
    final baseStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.fontSize,
      height: 1.38,
      color: scheme.onSurfaceVariant,
    );
    final addedStyle = baseStyle.copyWith(color: added);
    final removedStyle = baseStyle.copyWith(color: removed);

    final styleKey = (isDark, baseStyle, bg, direction, scaler);
    if (_styleCacheKey != styleKey) {
      _styleCacheKey = styleKey;
      _invalidateParsedCache();
    }

    final measuredLineWidth = _ensureLineWidth(
      baseStyle: baseStyle,
      addedStyle: addedStyle,
      removedStyle: removedStyle,
      isDark: isDark,
      bg: bg,
      direction: direction,
      scaler: scaler,
    );

    final list = LayoutBuilder(
      builder: (context, constraints) {
        final viewportWidth = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : measuredLineWidth;
        final scrollWidth = math.max(viewportWidth, measuredLineWidth);
        final hasHorizontalOverflow = scrollWidth > viewportWidth + 1;
        final hasVerticalOverflow =
            _visibleLines.length * lineHeight + 12 > widget.maxHeight;
        final totalBoxHeight =
            contentHeight + (hasHorizontalOverflow ? 12.0 : 0.0);
        return SizedBox(
          height: totalBoxHeight,
          child: Scrollbar(
            controller: _verticalCtrl,
            thumbVisibility: hasVerticalOverflow,
            notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
            child: Scrollbar(
              controller: _horizontalCtrl,
              thumbVisibility: hasHorizontalOverflow,
              notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
              child: SingleChildScrollView(
                controller: _horizontalCtrl,
                primary: false,
                scrollDirection: Axis.horizontal,
                padding: EdgeInsets.only(
                  bottom: hasHorizontalOverflow ? 12 : 0,
                  right: hasVerticalOverflow ? 8 : 0,
                ),
                child: SizedBox(
                  width: scrollWidth,
                  height: contentHeight,
                  child: SelectionArea(
                    child: ListView.builder(
                      controller: _verticalCtrl,
                      primary: false,
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      itemCount: _visibleLines.length,
                      itemExtent: lineHeight,
                      itemBuilder: (context, index) {
                        final rawLine = _visibleLines[index];
                        final isAdd =
                            widget.diffMode && rawLine.startsWith('+ ');
                        final isRem =
                            widget.diffMode && rawLine.startsWith('- ');
                        final lineStyle = isAdd
                            ? addedStyle
                            : (isRem ? removedStyle : baseStyle);
                        final data = _lineData(
                          index,
                          baseStyle: baseStyle,
                          addedStyle: addedStyle,
                          removedStyle: removedStyle,
                          isDark: isDark,
                          bg: bg,
                        );
                        final Widget textChild;
                        if (data.spans != null) {
                          textChild = Text.rich(
                            TextSpan(children: data.spans, style: lineStyle),
                            maxLines: 1,
                            softWrap: false,
                          );
                        } else {
                          textChild = Text(
                            data.plainText,
                            maxLines: 1,
                            softWrap: false,
                            style: lineStyle,
                          );
                        }
                        return Container(
                          color: isAdd
                              ? addedBg
                              : (isRem ? removedBg : Colors.transparent),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          alignment: Alignment.centerLeft,
                          child: textChild,
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );

    final footer = Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 2,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (_isTruncated && !_showFull)
            TextButton(
              onPressed: () {
                setState(() {
                  _showFull = true;
                  _prepareLines();
                });
              },
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(context.tr('Show full')),
            ),
          TextButton(
            onPressed: _copyAll,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(_copied ? context.tr('Copied') : context.tr('Copy all')),
          ),
        ],
      ),
    );

    final body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [list, footer],
    );

    if (!widget.framed) return body;
    return Container(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      ),
      clipBehavior: Clip.antiAlias,
      child: body,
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
            ? Symbols.chat_bubble_rounded
            : Symbols.psychology_rounded,
      ChatStepKind.viewFile => Symbols.description_rounded,
      ChatStepKind.codeAction => Symbols.edit_note_rounded,
      ChatStepKind.runCommand => Symbols.terminal_rounded,
      ChatStepKind.search => Symbols.search_rounded,
      ChatStepKind.mcpTool => Symbols.extension_rounded,
      ChatStepKind.taskBoundary => Symbols.checklist_rounded,
      _ => Symbols.handyman_rounded,
    };

    final hasCommandSummary =
        step.kind == ChatStepKind.runCommand &&
        step.title.isNotEmpty &&
        step.title != 'Run Command';

    final (primaryLabel, secondaryLabel) = _labels(context, hasCommandSummary);

    final isFileStep =
        step.kind == ChatStepKind.viewFile ||
        step.kind == ChatStepKind.codeAction;
    final isMcpStep = step.kind == ChatStepKind.mcpTool;
    return Row(
      children: [
        if (isMcpStep) ...[
          McpStepIndicator(isLive: isLive, size: 14),
          const SizedBox(width: 7),
          if (step.mcpServerName.isNotEmpty) ...[
            McpServerChip(
              serverName: step.mcpServerName,
              isLive: isLive,
            ),
            const SizedBox(width: 6),
          ],
        ] else if (isLive) ...[
          ChatRunningIndicator(
            size: 15,
            strokeWidth: 2.0,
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
        if (isMcpStep && step.mcpProgressMessage.isNotEmpty) ...[
          const SizedBox(width: 6),
          Flexible(
            flex: 2,
            child: Text(
              compactStepSingleLine(step.mcpProgressMessage),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
        if (step.kind == ChatStepKind.runCommand &&
            step.exitCode != null &&
            step.exitCode != 0) ...[
          const SizedBox(width: 6),
          Flexible(
            flex: 2,
            child: Text(
              context.tr('· Exited with code {0}', [step.exitCode]),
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
            message: context.tr('Open file'),
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: onOpenFile,
              child: Padding(
                padding: const EdgeInsets.all(3),
                child: Icon(
                  Symbols.open_in_new_rounded,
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
              Symbols.keyboard_arrow_right_rounded,
              size: 14,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
            ),
          ),
        ],
      ],
    );
  }

  (String, String) _labels(BuildContext context, bool hasCommandSummary) {
    String primaryLabel;
    String secondaryLabel = '';
    if (step.kind == ChatStepKind.plannerResponse) {
      if (isProgressUpdate) {
        primaryLabel = '';
        secondaryLabel = step.text.trim().replaceAll('\n', ' ');
      } else {
        final dur = step.effectiveThinkingDuration;
        primaryLabel = dur != null
            ? context.tr('Thought for {0}', [formatThoughtDuration(dur)])
            : context.tr('Thought process');
      }
    } else if (step.kind == ChatStepKind.viewFile) {
      primaryLabel = context.tr('Analyzed');
      secondaryLabel = step.subtitle.isNotEmpty
          ? '${step.text} #${step.subtitle}'
          : step.text;
    } else if (step.kind == ChatStepKind.codeAction) {
      primaryLabel = step.title.isNotEmpty ? context.tr(step.title) : context.tr('Edited');
      secondaryLabel = step.text;
    } else if (step.kind == ChatStepKind.runCommand) {
      primaryLabel = context.tr('Ran');
      secondaryLabel = hasCommandSummary
          ? compactStepSingleLine(
              '${step.title[0].toLowerCase()}${step.title.substring(1)}',
            )
          : compactStepCommandLabel(step.text);
    } else if (step.kind == ChatStepKind.taskBoundary) {
      primaryLabel = compactStepSingleLine(step.title);
      secondaryLabel = compactStepSingleLine(step.subtitle);
    } else {
      primaryLabel = compactStepSingleLine(step.title);
      secondaryLabel = compactStepSingleLine(step.text);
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
