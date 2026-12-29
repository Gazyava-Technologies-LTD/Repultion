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

  String? _projectNameFor(
    ConversationSummary c,
    Map<String, String> projectNameByConvId,
  ) {
    final mapped = projectNameByConvId[c.cascadeId];
    if (mapped != null && mapped.isNotEmpty) return mapped;
    final ws = c.workspaceName.trim();
    return ws.isNotEmpty ? ws : null;
  }

  Widget _viewModeSwitch(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    Widget pill({
      required String label,
      required IconData icon,
      required bool selected,
      required VoidCallback onTap,
    }) {
      return Expanded(
        child: Semantics(
          selected: selected,
          button: true,
          child: Material(
            color: selected ? scheme.secondaryContainer : Colors.transparent,
            borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      icon,
                      size: 14,
                      color: selected
                          ? scheme.onSecondaryContainer
                          : scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelSmall?.copyWith(
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: selected
                              ? scheme.onSecondaryContainer
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      child: Container(
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: scheme.surfaceContainer,
          borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
        ),
        child: Row(
          children: [
            pill(
              label: context.tr('Projects'),
              icon: Symbols.folder_rounded,
              selected: !shell.sidebarGroupByTime,
              onTap: () {
                if (shell.sidebarGroupByTime) {
                  shell.updateShell(() => shell.sidebarGroupByTime = false);
                }
              },
            ),
            const SizedBox(width: 2),
            pill(
              label: context.tr('Recent'),
              icon: Symbols.history_rounded,
              selected: shell.sidebarGroupByTime,
              onTap: () {
                if (!shell.sidebarGroupByTime) {
                  shell.updateShell(() => shell.sidebarGroupByTime = true);
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildRecentTimeGrouped(
    BuildContext context,
    List<ConversationSummary> convs,
    Map<String, String> projectNameByConvId,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    final yesterdayStart = todayStart.subtract(const Duration(days: 1));
    final weekStart = todayStart.subtract(const Duration(days: 7));

    final sorted = List<ConversationSummary>.from(convs)
      ..sort((a, b) {
        final ta = a.lastModifiedTime ?? a.createdTime;
        final tb = b.lastModifiedTime ?? b.createdTime;
        if (ta == null && tb == null) return 0;
        if (ta == null) return 1;
        if (tb == null) return -1;
        return tb.compareTo(ta);
      });

    final buckets = <String, List<ConversationSummary>>{
      context.tr('Today'): [],
      context.tr('Yesterday'): [],
      context.tr('Previous 7 days'): [],
      context.tr('Older'): [],
    };
    final todayKey = context.tr('Today');
    final yesterdayKey = context.tr('Yesterday');
    final weekKey = context.tr('Previous 7 days');
    final olderKey = context.tr('Older');

    for (final c in sorted) {
      final dt = (c.lastModifiedTime ?? c.createdTime)?.toLocal();
      if (dt == null || dt.isBefore(weekStart)) {
        buckets[olderKey]!.add(c);
      } else if (!dt.isBefore(todayStart)) {
        buckets[todayKey]!.add(c);
      } else if (!dt.isBefore(yesterdayStart)) {
        buckets[yesterdayKey]!.add(c);
      } else {
        buckets[weekKey]!.add(c);
      }
    }

    final out = <Widget>[];
    for (final entry in buckets.entries) {
      if (entry.value.isEmpty) continue;
      if (out.isNotEmpty) out.add(const SizedBox(height: 8));
      out.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: Text(
            entry.key,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.2,
            ),
          ),
        ),
      );
      for (final c in entry.value) {
        out.add(
          SidebarChatTile(
            shell,
            ctrl,
            c,
            key: ValueKey('recent_${c.cascadeId}'),
            projectLabel: _projectNameFor(c, projectNameByConvId),
          ),
        );
      }
    }
    return out;
  }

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
    final projectNameByConvId = <String, String>{};
    for (final p in ctrl.visibleProjects) {
      for (final id in p.conversationIds) {
        assignedIds.add(id);
        projectNameByConvId.putIfAbsent(id, () => p.name);
      }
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

    final allMatchingConvs = ctrl.conversations.where(matchesFilter).toList();
    final activeNowConvs = allMatchingConvs.where((c) {
      final ind = ctrl.indicatorFor(c);
      return ind == ConversationIndicator.generating ||
          ind == ConversationIndicator.waitingForUser;
    }).toList();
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

    final hasAnyContent =
        visibleProjects.isNotEmpty ||
        allMatchingConvs.isNotEmpty ||
        pinnedConvs.isNotEmpty;

    final children = <Widget>[
      if (hasAnyContent) _viewModeSwitch(context),
      if (activeNowConvs.isNotEmpty) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
          child: Row(
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: scheme.primary,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                context.tr('Active now'),
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
        for (final c in activeNowConvs)
          SidebarChatTile(
            shell,
            ctrl,
            c,
            key: ValueKey('active_${c.cascadeId}'),
            projectLabel: _projectNameFor(c, projectNameByConvId),
          ),
        const SizedBox(height: ExpressiveSpacing.small),
      ],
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
          SidebarChatTile(
            shell,
            ctrl,
            c,
            key: ValueKey('pinned_${c.cascadeId}'),
            projectLabel: shell.sidebarGroupByTime
                ? _projectNameFor(c, projectNameByConvId)
                : null,
          ),
        const SizedBox(height: ExpressiveSpacing.small),
      ],
      if (shell.sidebarGroupByTime) ...[
        ..._buildRecentTimeGrouped(
          context,
          allMatchingConvs.where((c) => !c.pinned).toList(),
          projectNameByConvId,
        ),
      ] else ...[
        SidebarProjects(shell, ctrl, visibleProjects, convById, query),
        const SizedBox(height: ExpressiveSpacing.small),
        SidebarConversations(shell, ctrl, unassignedConvs, query),
      ],
      if (visibleProjects.isEmpty &&
          unassignedConvs.isEmpty &&
          pinnedConvs.isEmpty &&
          allMatchingConvs.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 24, 12, 12),
          child: Text(
            ctrl.serverStatus.isRunning
                ? context.tr('No conversations yet')
                : context.tr('Waiting for language_server…'),
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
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
