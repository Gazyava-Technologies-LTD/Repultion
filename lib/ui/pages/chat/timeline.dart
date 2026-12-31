import 'dart:math' as math;

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

class TimelineEmptyState extends StatelessWidget {
  const TimelineEmptyState({super.key, required this.loading, this.message});

  final bool loading;
  final String? message;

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
              AgyLoadingIndicator(size: 38, color: scheme.primary),
              const SizedBox(height: 16),
            ],
            Text(
              message ??
                  (loading
                      ? context.tr('Loading conversation…')
                      : context.tr('Send a message to start this conversation.')),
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
        message: context.tr('Scroll to latest message'),
        child: FilledButton.tonal(
          onPressed: onPressed,
          style: FilledButton.styleFrom(
            shape: const CircleBorder(),
            padding: EdgeInsets.zero,
            minimumSize: const Size(36, 36),
            maximumSize: const Size(36, 36),
          ),
          child: const Icon(Symbols.arrow_downward_rounded, size: 18),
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

  final List<({int turnNumber, String preview, String entryId})> turns;
  final ValueChanged<String> onSelectTurn;

  @override
  State<ConversationTurnNavigator> createState() =>
      _ConversationTurnNavigatorState();
}

class _ConversationTurnNavigatorState extends State<ConversationTurnNavigator> {
  int? _hoveredIndex;
  int? _focusedIndex;

  Color _dotColor(ColorScheme scheme, {required bool active}) {
    final surface = scheme.surface.computeLuminance();
    double contrast(Color color) {
      final luminance = color.computeLuminance();
      return (math.max(surface, luminance) + 0.05) /
          (math.min(surface, luminance) + 0.05);
    }

    if (active) {
      if (contrast(scheme.onSurface) >= 3) return scheme.onSurface;
      return contrast(Colors.black) > contrast(Colors.white)
          ? Colors.black
          : Colors.white;
    }
    final blended = Color.lerp(scheme.surface, scheme.onSurfaceVariant, 0.78)!;
    if (contrast(blended) >= 3) return blended;
    if (contrast(scheme.onSurface) >= 3) return scheme.onSurface;
    return contrast(Colors.black) > contrast(Colors.white)
        ? Colors.black
        : Colors.white;
  }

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
      child: RepaintBoundary(
        child: Center(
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
    final active = _hoveredIndex == index || _focusedIndex == index;
    final tooltip = turn.preview.isNotEmpty
        ? context.tr('Turn {0} of {1}: {2}', [turn.turnNumber, total, turn.preview])
        : context.tr('Turn {0} of {1}', [turn.turnNumber, total]);
    return Semantics(
      button: true,
      child: Tooltip(
        message: tooltip,
        waitDuration: const Duration(milliseconds: 220),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            customBorder: const CircleBorder(),
            onHover: (hovering) {
              if (hovering) {
                if (_hoveredIndex != index) {
                  setState(() => _hoveredIndex = index);
                }
              } else if (_hoveredIndex == index) {
                setState(() => _hoveredIndex = null);
              }
            },
            onFocusChange: (focused) {
              if (focused) {
                if (_focusedIndex != index) {
                  setState(() => _focusedIndex = index);
                }
              } else if (_focusedIndex == index) {
                setState(() => _focusedIndex = null);
              }
            },
            onTap: () => widget.onSelectTurn(turn.entryId),
            child: SizedBox(
              width: 24,
              height: 12,
              child: Center(
                child: AnimatedContainer(
                  duration: duration,
                  width: active ? 8 : 6,
                  height: active ? 8 : 6,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _dotColor(scheme, active: active),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
