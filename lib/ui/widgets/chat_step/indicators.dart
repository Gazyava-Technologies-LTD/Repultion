part of '../chat_step_card.dart';

@visibleForTesting
DateTime Function()? debugRelativeAgeNow;

class _MinuteTicker {
  Timer? _timer;
  final Set<VoidCallback> _listeners = {};

  void addListener(VoidCallback listener) {
    if (_listeners.add(listener) && _timer == null) {
      _timer = Timer.periodic(const Duration(minutes: 1), (_) {
        for (final callback in List<VoidCallback>.of(_listeners)) {
          callback();
        }
      });
    }
  }

  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
    if (_listeners.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }
}

final _sharedMinuteTicker = _MinuteTicker();

class _RelativeAgeLabel extends StatefulWidget {
  const _RelativeAgeLabel({required this.timestamp, this.style});

  final DateTime timestamp;
  final TextStyle? style;

  @override
  State<_RelativeAgeLabel> createState() => _RelativeAgeLabelState();
}

class _RelativeAgeLabelState extends State<_RelativeAgeLabel> {
  bool _subscribed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (visible && !_subscribed) {
      _sharedMinuteTicker.addListener(_onTick);
      _subscribed = true;
    } else if (!visible && _subscribed) {
      _sharedMinuteTicker.removeListener(_onTick);
      _subscribed = false;
    }
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (_subscribed) {
      _sharedMinuteTicker.removeListener(_onTick);
      _subscribed = false;
    }
    super.dispose();
  }

  String _format() {
    final now = (debugRelativeAgeNow ?? DateTime.now)().toUtc();
    final diff = now.difference(widget.timestamp.toUtc());
    if (diff.isNegative || diff.inMinutes < 1) return context.tr('just now');
    if (diff.inMinutes < 60) return context.tr('{0}m ago', [diff.inMinutes]);
    if (diff.inHours < 24) return context.tr('{0}h ago', [diff.inHours]);
    return context.tr('{0}d ago', [diff.inDays]);
  }

  @override
  Widget build(BuildContext context) => Text(_format(), style: widget.style);
}
class ChatRunningIndicator extends StatelessWidget {
  const ChatRunningIndicator({
    super.key,
    required this.size,
    required this.strokeWidth,
    required this.color,
  });

  final double size;
  final double strokeWidth;
  final Color color;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: AgyLoadingIndicator(
      size: size,
      strokeWidth: strokeWidth,
      color: color,
      semanticsLabel: context.tr('In progress'),
    ),
  );
}

class ElapsedDurationLabel extends StatefulWidget {
  const ElapsedDurationLabel({
    super.key,
    required this.active,
    required this.label,
    this.style,
  });

  final bool active;
  final String Function() label;
  final TextStyle? style;

  @override
  State<ElapsedDurationLabel> createState() => _ElapsedDurationLabelState();
}

class _ElapsedDurationLabelState extends State<ElapsedDurationLabel> {
  Timer? _timer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant ElapsedDurationLabel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimer();
  }

  void _syncTimer() {
    final visible = TickerMode.valuesOf(context).enabled;
    if (widget.active && visible) {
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
    final base = widget.style;
    final effectiveStyle = (base ?? const TextStyle()).copyWith(
      fontFeatures: base?.fontFeatures ?? const [FontFeature.tabularFigures()],
    );
    return Text(
      widget.label(),
      style: effectiveStyle,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

class _ToolPillHeader extends StatelessWidget {
  const _ToolPillHeader({
    required this.step,
    required this.isLive,
    required this.expanded,
    required this.hasBody,
  });

  final ChatStep step;
  final bool isLive;
  final bool expanded;
  final bool hasBody;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isAskQuestion =
        step.rawType.toUpperCase().contains('ASK_QUESTION') ||
        resolveAskQuestionSpec(step) != null;
    final icon = isAskQuestion
        ? Symbols.help_outline_rounded
        : (step.isUrlArtifact
              ? Symbols.link_rounded
              : switch (step.kind) {
                  ChatStepKind.runCommand => Symbols.terminal_rounded,
                  ChatStepKind.viewFile => Symbols.visibility_rounded,
                  ChatStepKind.codeAction => Symbols.edit_note_rounded,
                  ChatStepKind.mcpTool => Symbols.extension_rounded,
                  ChatStepKind.search => Symbols.search_rounded,
                  _ => Symbols.handyman_rounded,
                });

    final stepDur = step.effectiveThinkingDuration;
    final isMcp = step.kind == ChatStepKind.mcpTool;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // The icon, gaps, and disclosure arrow take at most 79 logical pixels.
          final labelWidth = (constraints.maxWidth - 80).clamp(
            0.0,
            double.infinity,
          );
          return Row(
            children: [
              if (isMcp)
                McpStepIndicator(isLive: isLive, size: 18)
              else if (isLive)
                ChatRunningIndicator(
                  size: 18,
                  strokeWidth: 2.3,
                  color: scheme.primary,
                )
              else
                Icon(icon, size: 17, color: scheme.primary),
              const SizedBox(width: 10),
              if (isMcp && step.mcpServerName.isNotEmpty) ...[
                McpServerChip(
                  serverName: step.mcpServerName,
                  isLive: isLive,
                ),
                const SizedBox(width: 6),
              ],
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: labelWidth * (step.subtitle.isEmpty ? 0.60 : 0.38),
                ),
                child: Text(
                  switch (step.title) {
                    'Run Command' || 'Read File' || 'Write File' ||
                    'Create File' || 'List Directory' || 'MCP Tool' ||
                    'Created' || 'Edited' || 'Deleted' || 'Artifact' ||
                    'Steps' || 'Focus' => context.tr(step.title),
                    _ => step.title,
                  },
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelLarge
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              if (step.text.isNotEmpty) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    step.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ] else
                const Spacer(),
              if (isMcp && isLive && step.startedAt != null) ...[
                const SizedBox(width: 8),
                ElapsedDurationLabel(
                  active: true,
                  label: () {
                    final d = DateTime.now().difference(step.startedAt!);
                    return d.inSeconds >= 1 ? formatThoughtDuration(d) : '';
                  },
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: scheme.primary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ] else if (stepDur != null && !isLive) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: labelWidth * 0.15),
                  child: Text(
                    formatThoughtDuration(stepDur),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
              if (step.subtitle.isNotEmpty) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: labelWidth * 0.25),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      step.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ],
              if (step.exitCode != null) ...[
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: labelWidth * 0.20),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: step.exitCode == 0
                          ? scheme.tertiaryContainer
                          : scheme.errorContainer,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      context.tr('exit {0}', [step.exitCode]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: step.exitCode == 0
                            ? scheme.onTertiaryContainer
                            : scheme.onErrorContainer,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ],
              if (hasBody) ...[
                const SizedBox(width: 4),
                Icon(
                  expanded
                      ? Symbols.expand_less_rounded
                      : Symbols.expand_more_rounded,
                  size: 18,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _ChecklistActiveDots extends StatelessWidget {
  const _ChecklistActiveDots({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => AgyFourDotSpinner(
    size: 12,
    color: color,
    semanticsLabel: context.tr('In progress'),
  );
}

/// Link card for Antigravity `.url.json` / `.url` artifacts (`VGb`/`FJ`/`NJ`
/// in `ref_ui/main.js`). Shows the clean artifact name (without `.url.json`),
/// link icon, resolved host/URL, optional summary, and Open / Copy actions.
class _UrlArtifactCard extends StatefulWidget {
  const _UrlArtifactCard({
    required this.step,
    required this.controller,
    required this.onOpenFile,
  });

  final ChatStep step;
  final AgyController? controller;
  final ValueChanged<String>? onOpenFile;

  @override
  State<_UrlArtifactCard> createState() => _UrlArtifactCardState();
}

class _UrlArtifactCardState extends State<_UrlArtifactCard> {
  String? _resolvedUrl;
  bool _copied = false;
  Timer? _copyTimer;
  int _resolveSeq = 0;

  @override
  void initState() {
    super.initState();
    _syncUrl();
  }

  @override
  void didUpdateWidget(covariant _UrlArtifactCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.step.fileUri != widget.step.fileUri ||
        oldWidget.step.artifactUrl != widget.step.artifactUrl ||
        !identical(oldWidget.controller, widget.controller)) {
      _syncUrl();
    }
  }

  @override
  void dispose() {
    _copyTimer?.cancel();
    super.dispose();
  }

  void _syncUrl() {
    // Invalidate pending reads even if the new widget supplies an inline URL
    // (or there is no controller/URI to resolve).
    final seq = ++_resolveSeq;
    final inline = widget.step.artifactUrl.trim();
    if (inline.isNotEmpty) {
      _resolvedUrl = inline;
      return;
    }
    _resolvedUrl = null;
    final uri = widget.step.fileUri;
    final ctrl = widget.controller;
    if (uri == null || uri.isEmpty || ctrl == null) return;
    unawaited(
      ctrl
          .resolveUrlArtifact(uri)
          .then((url) {
            if (!mounted || seq != _resolveSeq || url == null) return;
            setState(() => _resolvedUrl = url);
          })
          .catchError((Object e, StackTrace st) {
            reportCaughtError('URL_ARTIFACT_CARD', e, st, 'DEBUG');
          }),
    );
  }

  Future<void> _open() async {
    final uri = widget.step.fileUri;
    final ctrl = widget.controller;
    if (ctrl != null && uri != null && uri.isNotEmpty) {
      // A URL previously resolved from disk may have changed since rendering.
      // Only a URL explicitly supplied with the artifact is authoritative.
      final opened = await ctrl.openUrlArtifact(
        uri,
        knownUrl: widget.step.artifactUrl,
      );
      if (opened) return;
    }
    if (uri != null && uri.isNotEmpty) {
      widget.onOpenFile?.call(uri);
    }
  }

  Future<void> _copyLink() async {
    var url = _resolvedUrl;
    final uri = widget.step.fileUri;
    final ctrl = widget.controller;
    if (ctrl != null && uri != null && uri.isNotEmpty) {
      final seq = ++_resolveSeq;
      url = await ctrl.resolveUrlArtifact(
        uri,
        knownUrl: widget.step.artifactUrl,
      );
      if (!mounted || seq != _resolveSeq) return;
      setState(() => _resolvedUrl = url);
    }
    if (url == null || url.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    setState(() => _copied = true);
    _copyTimer?.cancel();
    _copyTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final fallbackName = fileUriToPath(widget.step.fileUri ?? '')
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.isNotEmpty)
        .lastOrNull ?? '';
    final label = stripUrlArtifactExtension(
      widget.step.text.isNotEmpty ? widget.step.text : fallbackName,
    );
    final url = _resolvedUrl;
    final hostLabel = url != null ? (Uri.tryParse(url)?.host ?? url) : '';
    final summary = widget.step.artifactSummary.trim();

    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _open,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer,
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
                ),
                child: Icon(
                  Symbols.link_rounded,
                  size: 18,
                  color: scheme.onSecondaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label.isNotEmpty ? label : context.tr('Artifact'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (summary.isNotEmpty || hostLabel.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        summary.isNotEmpty ? summary : hostLabel,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: _copied
                    ? context.tr('Copied')
                    : context.tr('Copy link'),
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: _copyLink,
                icon: Icon(
                  _copied ? Symbols.check_rounded : Symbols.content_copy_rounded,
                ),
              ),
              IconButton(
                tooltip: context.tr('Open'),
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: _open,
                icon: const Icon(Symbols.open_in_new_rounded),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Animated indicator for MCP tool steps (e.g. `rea`, `github`, `gdrive`):
/// renders a smooth pulsing ring + spinning indicator while executing and
/// morphs into a crisp MCP icon when done.
class McpStepIndicator extends StatefulWidget {
  const McpStepIndicator({
    super.key,
    required this.isLive,
    this.size = 16,
  });

  final bool isLive;
  final double size;

  @override
  State<McpStepIndicator> createState() => _McpStepIndicatorState();
}

class _McpStepIndicatorState extends State<McpStepIndicator>
    with SingleTickerProviderStateMixin {
  AnimationController? _pulseCtrl;

  void _syncController(bool animate) {
    if (animate) {
      _pulseCtrl ??= AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 1100),
      )..repeat(reverse: true);
      if (!_pulseCtrl!.isAnimating) {
        _pulseCtrl!.repeat(reverse: true);
      }
    } else {
      _pulseCtrl?.stop();
      _pulseCtrl?.dispose();
      _pulseCtrl = null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncController(widget.isLive && !MediaQuery.disableAnimationsOf(context));
  }

  @override
  void didUpdateWidget(covariant McpStepIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncController(widget.isLive && !MediaQuery.disableAnimationsOf(context));
  }

  @override
  void dispose() {
    _pulseCtrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduced = MediaQuery.disableAnimationsOf(context);
    final Widget content;
    if (widget.isLive) {
      final ctrl = _pulseCtrl;
      content = ctrl != null
          ? AnimatedBuilder(
              key: const ValueKey('mcp_live'),
              animation: ctrl,
              builder: (context, child) {
                final glowAlpha = 0.12 + 0.22 * Curves.easeInOut.transform(ctrl.value);
                final scale = 0.96 + 0.08 * Curves.easeInOut.transform(ctrl.value);
                return Transform.scale(
                  scale: scale,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: scheme.primary.withValues(alpha: glowAlpha),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: child,
                    ),
                  ),
                );
              },
              child: ChatRunningIndicator(
                size: widget.size,
                strokeWidth: 2.0,
                color: scheme.primary,
              ),
            )
          : ChatRunningIndicator(
              key: const ValueKey('mcp_live_static'),
              size: widget.size,
              strokeWidth: 2.0,
              color: scheme.primary,
            );
    } else {
      content = Icon(
        Symbols.extension_rounded,
        key: const ValueKey('mcp_done'),
        size: widget.size,
        color: scheme.primary.withValues(alpha: 0.88),
      );
    }
    return RepaintBoundary(
      child: AnimatedSwitcher(
        duration: reduced ? Duration.zero : ExpressiveMotion.durationFast,
        switchInCurve: ExpressiveMotion.emphasizedDecelerate,
        switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
        child: content,
      ),
    );
  }
}

/// Compact server badge (`rea`, `context7`, etc.) with live pulse highlight
/// while an MCP tool call is executing.
class McpServerChip extends StatelessWidget {
  const McpServerChip({
    super.key,
    required this.serverName,
    required this.isLive,
  });

  final String serverName;
  final bool isLive;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduced = MediaQuery.disableAnimationsOf(context);
    return AnimatedContainer(
      duration: reduced ? Duration.zero : ExpressiveMotion.durationFast,
      curve: ExpressiveMotion.emphasizedDecelerate,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: isLive
            ? scheme.primaryContainer
            : scheme.surfaceContainerHigh,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.extraSmall),
        border: Border.all(
          color: isLive
              ? scheme.primary.withValues(alpha: 0.45)
              : scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Text(
        serverName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: textTheme.labelSmall?.copyWith(
          fontFamily: kCodeFontFamily,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: isLive
              ? scheme.onPrimaryContainer
              : scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
