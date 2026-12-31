import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';

import '../navigation.dart';
import 'controls.dart';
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
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      child: ExpressiveSlidingToggle<bool>(
        compact: true,
        options: [
          ExpressiveToggleOption(
            value: false,
            label: context.tr('Projects'),
            icon: Symbols.folder_rounded,
          ),
          ExpressiveToggleOption(
            value: true,
            label: context.tr('Recent'),
            icon: Symbols.history_rounded,
          ),
        ],
        selected: shell.sidebarGroupByTime,
        onSelected: (groupByTime) {
          if (shell.sidebarGroupByTime != groupByTime) {
            shell.updateShell(() => shell.sidebarGroupByTime = groupByTime);
          }
        },
      ),
    );
  }

  List<(Key, Widget Function(BuildContext))> _buildRecentTimeGroupedBuilders(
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

    final todayKey = context.tr('Today');
    final yesterdayKey = context.tr('Yesterday');
    final weekKey = context.tr('Previous 7 days');
    final olderKey = context.tr('Older');
    final buckets = <String, List<ConversationSummary>>{
      todayKey: [],
      yesterdayKey: [],
      weekKey: [],
      olderKey: [],
    };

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

    final builders = <(Key, Widget Function(BuildContext))>[];
    var emittedBucket = false;
    for (final entry in buckets.entries) {
      if (entry.value.isEmpty) continue;
      final addGap = emittedBucket;
      emittedBucket = true;
      final label = entry.key;
      final headerKey = ValueKey('recent_bucket_$label');
      builders.add((
        headerKey,
        (ctx) => Padding(
          key: headerKey,
          padding: EdgeInsets.fromLTRB(12, addGap ? 12 : 4, 12, 4),
          child: Text(
            label,
            style: Theme.of(ctx).textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.2,
            ),
          ),
        ),
      ));
      for (final c in entry.value) {
        final projLabel = _projectNameFor(c, projectNameByConvId);
        final rowKey = ValueKey('recent_${c.cascadeId}');
        builders.add((
          rowKey,
          (_) => SidebarChatTile(
            shell,
            ctrl,
            c,
            key: rowKey,
            projectLabel: projLabel,
          ),
        ));
      }
    }
    return builders;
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

    // Build virtualized lazy item builders with stable keys + findChildIndexCallback
    // so large conversation histories (200+ chats) only build visible rows while
    // preserving tile State (context menus, hover) across live list reorders.
    final itemBuilders = <(Key, Widget Function(BuildContext))>[];

    if (hasAnyContent) {
      const key = ValueKey('sidebar-view-mode-switch');
      itemBuilders.add((
        key,
        (ctx) => KeyedSubtree(key: key, child: _viewModeSwitch(ctx)),
      ));
    }

    if (activeNowConvs.isNotEmpty) {
      const headerKey = ValueKey('sidebar-active-now-header');
      itemBuilders.add((
        headerKey,
        (ctx) => Padding(
          key: headerKey,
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
                ctx.tr('Active now'),
                style: Theme.of(ctx).textTheme.labelSmall?.copyWith(
                  color: scheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ));
      for (final c in activeNowConvs) {
        final projLabel = _projectNameFor(c, projectNameByConvId);
        final rowKey = ValueKey('active_${c.cascadeId}');
        itemBuilders.add((
          rowKey,
          (_) => SidebarChatTile(
            shell,
            ctrl,
            c,
            key: rowKey,
            projectLabel: projLabel,
          ),
        ));
      }
      const gapKey = ValueKey('sidebar-active-now-gap');
      itemBuilders.add((
        gapKey,
        (_) => const SizedBox(key: gapKey, height: ExpressiveSpacing.small),
      ));
    }

    if (pinnedConvs.isNotEmpty) {
      const headerKey = ValueKey('sidebar-pinned-header');
      itemBuilders.add((
        headerKey,
        (ctx) => Padding(
          key: headerKey,
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: Text(
            ctx.tr('Pinned'),
            style: Theme.of(ctx).textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ));
      for (final c in pinnedConvs) {
        final projLabel = shell.sidebarGroupByTime
            ? _projectNameFor(c, projectNameByConvId)
            : null;
        final rowKey = ValueKey('pinned_${c.cascadeId}');
        itemBuilders.add((
          rowKey,
          (_) => SidebarChatTile(
            shell,
            ctrl,
            c,
            key: rowKey,
            projectLabel: projLabel,
          ),
        ));
      }
      const gapKey = ValueKey('sidebar-pinned-gap');
      itemBuilders.add((
        gapKey,
        (_) => const SizedBox(key: gapKey, height: ExpressiveSpacing.small),
      ));
    }

    if (shell.sidebarGroupByTime) {
      itemBuilders.addAll(
        _buildRecentTimeGroupedBuilders(
          context,
          allMatchingConvs.where((c) => !c.pinned).toList(),
          projectNameByConvId,
        ),
      );
    } else {
      const projectsKey = ValueKey('sidebar-projects-section');
      itemBuilders.add((
        projectsKey,
        (_) => SidebarProjects(
          shell,
          ctrl,
          visibleProjects,
          convById,
          query,
          key: projectsKey,
        ),
      ));
      const projectsGapKey = ValueKey('sidebar-projects-gap');
      itemBuilders.add((
        projectsGapKey,
        (_) => const SizedBox(
          key: projectsGapKey,
          height: ExpressiveSpacing.small,
        ),
      ));
      final conversationsExpanded =
          shell.conversationsSectionExpanded || query.isNotEmpty;
      const convHeaderKey = ValueKey('sidebar-conversations-header');
      itemBuilders.add((
        convHeaderKey,
        (ctx) => KeyedSubtree(
          key: convHeaderKey,
          child: sectionHeaderRow(
            ctx,
            title: ctx.tr('Conversations'),
            expanded: conversationsExpanded,
            onToggle: () => shell.updateShell(
              () => shell.conversationsSectionExpanded =
                  !shell.conversationsSectionExpanded,
            ),
            actions: [
              IconButton(
                tooltip: ctx.tr('New Conversation'),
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
        ),
      ));
      if (conversationsExpanded) {
        for (final c in unassignedConvs) {
          final rowKey = ValueKey(c.cascadeId);
          itemBuilders.add((
            rowKey,
            (_) => SidebarChatTile(
              shell,
              ctrl,
              c,
              key: rowKey,
            ),
          ));
        }
      }
    }

    if (visibleProjects.isEmpty &&
        unassignedConvs.isEmpty &&
        pinnedConvs.isEmpty &&
        allMatchingConvs.isEmpty) {
      const emptyKey = ValueKey('sidebar-empty-state');
      itemBuilders.add((
        emptyKey,
        (ctx) => Padding(
          key: emptyKey,
          padding: const EdgeInsets.fromLTRB(12, 24, 12, 12),
          child: Text(
            ctrl.serverStatus.isRunning
                ? ctx.tr('No conversations yet')
                : ctx.tr('Waiting for language_server…'),
            textAlign: TextAlign.center,
            style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      ));
    }

    final indexByKey = <Key, int>{
      for (var i = 0; i < itemBuilders.length; i++) itemBuilders[i].$1: i,
    };

    return SmoothScroll(
      builder: (context, scrollCtrl) => ListView.builder(
        key: const PageStorageKey('sidebar-conversations'),
        controller: scrollCtrl,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        itemCount: itemBuilders.length,
        findChildIndexCallback: (key) => indexByKey[key],
        itemBuilder: (ctx, index) => itemBuilders[index].$2(ctx),
      ),
    );
  }
}
