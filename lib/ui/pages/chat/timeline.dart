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
