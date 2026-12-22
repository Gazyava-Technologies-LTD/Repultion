import 'package:material_ui/material_ui.dart';

import '../inspector_panel.dart';

class ConversationActionsMenu extends StatelessWidget {
  const ConversationActionsMenu({
    super.key,
    required this.showTools,
    required this.hasConversation,
    required this.tools,
    required this.activeTab,
    required this.onSelected,
  });

  final bool showTools;
  final bool hasConversation;
  final Map<InspectorTab, (IconData, String)> tools;
  final InspectorTab? activeTab;
  final ValueChanged<Object> onSelected;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<Object>(
      tooltip: 'Conversation actions',
      icon: const Icon(Icons.more_horiz_rounded, size: 16),
      popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      onSelected: onSelected,
      itemBuilder: (_) => [
        if (showTools)
          for (final MapEntry(key: tab, value: (icon, label)) in tools.entries)
            PopupMenuItem(
              height: 34,
              value: tab,
              child: Row(
                children: [
                  Icon(activeTab == tab ? Icons.check_rounded : icon, size: 16),
                  const SizedBox(width: 8),
                  Expanded(child: Text(label)),
                ],
              ),
            ),
        if (hasConversation) ...[
          if (showTools) const PopupMenuDivider(),
          const PopupMenuItem(
            height: 34,
            value: 'fork',
            child: Text('Fork conversation'),
          ),
          const PopupMenuItem(
            height: 34,
            value: 'export',
            child: Text('Copy as Markdown'),
          ),
          const PopupMenuItem(
            height: 34,
            value: 'delete',
            child: Text('Delete conversation'),
          ),
        ],
      ],
    );
  }
}
