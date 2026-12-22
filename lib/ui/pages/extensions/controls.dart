import 'package:material_ui/material_ui.dart';

class SmallChip extends StatelessWidget {
  const SmallChip(this.label, this.bg, this.fg, {super.key});

  final String label;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.labelSmall?.copyWith(color: fg),
    ),
  );
}

class ExtensionsSectionHeader extends StatelessWidget {
  const ExtensionsSectionHeader(
    this.title, {
    super.key,
    required this.icon,
    this.trailing,
  });

  final String title;
  final IconData icon;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final heading = Semantics(
      header: true,
      child: Row(
        children: [
          Icon(icon, size: 16, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(child: Text(title, style: theme.textTheme.titleSmall)),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(4, 10, 4, 6),
      child: trailing == null
          ? heading
          : Row(
              children: [
                Expanded(child: heading),
                const SizedBox(width: 8),
                trailing!,
              ],
            ),
    );
  }
}
