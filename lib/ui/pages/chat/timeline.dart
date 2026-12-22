import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

class TimelineEmptyState extends StatelessWidget {
  const TimelineEmptyState({super.key, required this.loading});

  final bool loading;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loading) ...[
              if (MediaQuery.disableAnimationsOf(context))
                Icon(Icons.sync_rounded, size: 24, color: scheme.primary)
              else
                ShapeLoadingIndicator(size: 24, color: scheme.primary),
              const SizedBox(height: 12),
            ],
            Text(
              loading
                  ? 'Loading conversation…'
                  : 'Send a message to start this conversation.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class ScrollToLatestButton extends StatelessWidget {
  const ScrollToLatestButton({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      right: 28,
      bottom: 14,
      child: Tooltip(
        message: 'Scroll to latest message',
        child: FilledButton.tonal(
          onPressed: onPressed,
          style: FilledButton.styleFrom(
            shape: const CircleBorder(),
            padding: EdgeInsets.zero,
            minimumSize: const Size(36, 36),
            maximumSize: const Size(36, 36),
          ),
          child: const Icon(Icons.arrow_downward_rounded, size: 18),
        ),
      ),
    );
  }
}

/// Vertical turn-dot rail along the left edge of the chat timeline (matching
/// Antigravity 2.0's `conversation-navigator`).
class ConversationTurnNavigator extends StatefulWidget {
  const ConversationTurnNavigator({
    super.key,
    required this.turns,
    required this.onSelectTurn,
  });

  final List<({int turnNumber, String preview, double targetScrollOffset})>
  turns;
  final ValueChanged<double> onSelectTurn;

  @override
  State<ConversationTurnNavigator> createState() =>
      _ConversationTurnNavigatorState();
}

class _ConversationTurnNavigatorState extends State<ConversationTurnNavigator> {
  bool _railHovered = false;
  int? _hoveredIndex;

  @override
  Widget build(BuildContext context) {
    if (widget.turns.length < 2) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final total = widget.turns.length;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);

    return Positioned(
      left: 2,
      top: 0,
      bottom: 0,
      width: 24,
      child: Center(
        child: MouseRegion(
          onEnter: (_) => setState(() => _railHovered = true),
          onExit: (_) => setState(() {
            _railHovered = false;
            _hoveredIndex = null;
          }),
          child: AnimatedOpacity(
            duration: duration,
            opacity: _railHovered ? 1.0 : 0.55,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 380),
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < total; i++)
                      _buildDot(context, scheme, i, total, duration),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDot(
    BuildContext context,
    ColorScheme scheme,
    int index,
    int total,
    Duration duration,
  ) {
    final turn = widget.turns[index];
    final hovered = _hoveredIndex == index;
    final tooltip = turn.preview.isNotEmpty
        ? 'Turn ${turn.turnNumber} of $total: ${turn.preview}'
        : 'Turn ${turn.turnNumber} of $total';
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hoveredIndex = index),
      onExit: (_) {
        if (_hoveredIndex == index) setState(() => _hoveredIndex = null);
      },
      child: Tooltip(
        message: tooltip,
        waitDuration: const Duration(milliseconds: 220),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => widget.onSelectTurn(turn.targetScrollOffset),
          child: SizedBox(
            width: 24,
            height: 12,
            child: Center(
              child: AnimatedContainer(
                duration: duration,
                width: hovered ? 8 : 6,
                height: hovered ? 8 : 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: hovered
                      ? scheme.onSurface.withValues(alpha: 0.78)
                      : scheme.onSurfaceVariant.withValues(alpha: 0.42),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
