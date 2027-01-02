import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../../l10n/strings.dart';
import '../../../core/agy_controller.dart';
import '../inspector_panel.dart';

class ConversationActionsMenu extends StatefulWidget {
  const ConversationActionsMenu({
    super.key,
    required this.controller,
    required this.showTools,
    required this.hasConversation,
    required this.tools,
    required this.activeTab,
    required this.onSelected,
  });

  final AgyController controller;
  final bool showTools;
  final bool hasConversation;
  final Map<InspectorTab, (IconData, String)> tools;
  final InspectorTab? activeTab;
  final ValueChanged<Object> onSelected;

  @override
  State<ConversationActionsMenu> createState() =>
      _ConversationActionsMenuState();
}

class _ConversationActionsMenuState extends State<ConversationActionsMenu> {
  ValueChanged<Object>? _selectFromOpenMenu;

  void _captureSelection() {
    final target = widget;
    final isCurrent = target.controller.captureConversationContext();
    _selectFromOpenMenu = (action) {
      if (mounted &&
          identical(widget.controller, target.controller) &&
          isCurrent()) {
        target.onSelected(action);
      }
    };
  }

  void _select(Object action) {
    final select = _selectFromOpenMenu;
    _selectFromOpenMenu = null;
    select?.call(action);
  }

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<Object>(
      tooltip: context.tr('Conversation actions'),
      icon: const Icon(Symbols.more_vert_rounded, size: 17),
      popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      onOpened: _captureSelection,
      onCanceled: () => _selectFromOpenMenu = null,
      onSelected: _select,
      itemBuilder: (_) => [
        if (widget.showTools)
          for (final MapEntry(key: tab, value: (icon, label))
              in widget.tools.entries)
            PopupMenuItem(
              height: 34,
              value: tab,
              child: Row(
                children: [
                  Icon(
                    widget.activeTab == tab ? Symbols.check_rounded : icon,
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(label)),
                ],
              ),
            ),
        if (widget.hasConversation) ...[
          if (widget.showTools) const PopupMenuDivider(),
          if (widget.controller.activeCapabilities.fork)
            PopupMenuItem(
              height: 34,
              value: 'fork',
              child: Text(context.tr('Fork conversation')),
            ),
          PopupMenuItem(
            height: 34,
            value: 'share',
            child: Text(context.tr('Share conversation')),
          ),
          PopupMenuItem(
            height: 34,
            value: 'export',
            child: Text(context.tr('Copy as Markdown')),
          ),
          PopupMenuItem(
            height: 34,
            value: 'delete',
            child: Text(context.tr('Delete conversation')),
          ),
        ],
      ],
    );
  }
}
