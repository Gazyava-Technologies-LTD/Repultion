import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';

import '../navigation.dart';
import 'projects.dart';
import 'conversations.dart';

class SidebarLists extends StatelessWidget {
  const SidebarLists(this.shell, this.ctrl, {super.key});

  final ShellNavigation shell;
  final AgyController ctrl;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final query = shell.searchQuery.toLowerCase();
    final convById = {for (final c in ctrl.conversations) c.cascadeId: c};
    final internalProjectConvIds = <String>{};
    for (final p in ctrl.projects) {
      if (p.isInternalProject &&
          p.id != 'outside-of-project' &&
          p.name.toLowerCase() != 'outside of project') {
        internalProjectConvIds.addAll(p.conversationIds);
      }
    }
    bool isVisibleConversation(ConversationSummary c) =>
        !c.archived &&
        !c.isHiddenFromSidebar &&
        !internalProjectConvIds.contains(c.cascadeId);

    var visibleProjects = List<ProjectItem>.from(ctrl.visibleProjects);
    if (shell.hideEmptyProjects) {
      visibleProjects = visibleProjects
          .where(
            (p) => p.conversationIds.any((id) {
              final c = convById[id];
              return c != null && isVisibleConversation(c);
            }),
          )
          .toList();
    }
    if (shell.sortProjectsAlpha) {
      visibleProjects.sort(
        (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      );
    }

    final assignedIds = <String>{};
    for (final p in ctrl.visibleProjects) {
      assignedIds.addAll(p.conversationIds);
    }
    bool matchesFilter(ConversationSummary c) {
      if (!isVisibleConversation(c)) {
        return false;
      }
      if (query.isNotEmpty && !c.title.toLowerCase().contains(query)) {
        return false;
      }
      if (shell.sidebarFilter == 'pinned') return c.pinned;
      if (shell.sidebarFilter == 'active') {
        return ctrl.isConversationActiveForFilter(c);
      }
      return true;
    }

    final pinnedConvs = ctrl.conversations
        .where((c) => c.pinned && !c.archived)
        .where(matchesFilter)
        .toList();
    final unassignedConvs = ctrl.conversations
        .where(
          (c) => !c.pinned && !c.archived && !assignedIds.contains(c.cascadeId),
        )
        .where(matchesFilter)
        .toList();

    final children = <Widget>[
      if (pinnedConvs.isNotEmpty) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: Text(
            context.tr('Pinned'),
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        for (final c in pinnedConvs)
          SidebarChatTile(shell, ctrl, c, key: ValueKey(c.cascadeId)),
        const SizedBox(height: ExpressiveSpacing.small),
      ],
      SidebarProjects(shell, ctrl, visibleProjects, convById, query),
      const SizedBox(height: ExpressiveSpacing.small),
      SidebarConversations(shell, ctrl, unassignedConvs, query),
      if (visibleProjects.isEmpty &&
          unassignedConvs.isEmpty &&
          pinnedConvs.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 24, 12, 12),
          child: Text(
            ctrl.serverStatus.isRunning
                ? context.tr('No conversations yet')
                : context.tr('Waiting for language_server…'),
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
    ];
    return ListView(
      key: const PageStorageKey('sidebar-conversations'),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      children: children,
    );
  }
}
