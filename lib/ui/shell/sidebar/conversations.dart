import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/agy_animated_size.dart';
import '../../widgets/conversation_delete_dialog.dart';

import '../navigation.dart';
import 'controls.dart';
import 'conversation_tile.dart';

class SidebarConversations extends StatelessWidget {
  const SidebarConversations(
    this.shell,
    this.ctrl,
    this.unassignedConvs,
    this.query, {super.key});

  final ShellNavigation shell;
  final AgyController ctrl;
  final List<ConversationSummary> unassignedConvs;
  final String query;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Collapsible Conversations header with `+` (New Conversation without project)
        sectionHeaderRow(
          context,
          title: context.tr('Conversations'),
          expanded: shell.conversationsSectionExpanded || query.isNotEmpty,
          onToggle: () => shell.updateShell(
            () => shell.conversationsSectionExpanded =
                !shell.conversationsSectionExpanded,
          ),
          actions: [
            IconButton(
              tooltip: context.tr('New Conversation'),
              visualDensity: VisualDensity.compact,
              iconSize: ExpressiveIconSize.small,
              onPressed: () {
                shell.updateShell(() => shell.section = ShellSection.chat);
                ctrl.startNewDraft(preserveDraft: true);
              },
              icon: const Icon(Symbols.add_rounded),
            ),
          ],
        ),
        AgyAnimatedSize(
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.topCenter,
          child: (shell.conversationsSectionExpanded || query.isNotEmpty)
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final c in unassignedConvs)
                      SidebarChatTile(
                        shell,
                        ctrl,
                        c,
                        key: ValueKey(c.cascadeId),
                      ),
                  ],
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

class SidebarChatTile extends StatelessWidget {
  const SidebarChatTile(
    this.shell,
    this.ctrl,
    this.item, {
    super.key,
    this.projectLabel,
  });

  final ShellNavigation shell;
  final AgyController ctrl;
  final ConversationSummary item;
  final String? projectLabel;

  @override
  Widget build(BuildContext context) => SidebarConversationTile(
    key: ValueKey(item.cascadeId),
    controller: ctrl,
    item: item,
    projectLabel: projectLabel,
    selected:
        shell.section == ShellSection.chat &&
        item.cascadeId == ctrl.activeCascadeId,
    onTap: () {
      shell.updateShell(() => shell.section = ShellSection.chat);
      ctrl.selectConversation(item.cascadeId);
    },
    onOpenInSplit: () => shell.openSplitConversation(ctrl, item.cascadeId),
    onPinExtraPane: ctrl.splitCascadeId != null &&
            ctrl.splitCascadeId != item.cascadeId &&
            ctrl.activeCascadeId != item.cascadeId
        ? () => shell.pinExtraConversation(ctrl, item.cascadeId)
        : null,
    onTogglePin: () => ctrl.updateConversationAnnotations(
      item.cascadeId,
      pinned: !item.pinned,
    ),
    onRename: () => shell.promptRename(context, ctrl, item),
    onFork: item.isCloud
        ? null
        : () {
            shell.updateShell(() => shell.section = ShellSection.chat);
            ctrl.forkConversation(item.cascadeId);
          },
    onCopyMarkdown: () =>
        shell.copyConversationMarkdown(context, ctrl, item.cascadeId),
    onDelete: (isCurrent) => confirmConversationDeletion(
      context,
      ctrl,
      item.cascadeId,
      item.title,
      isSourceCurrent: isCurrent,
    ),
  );
}
