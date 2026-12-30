import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../pages/inspector_panel.dart';
import '../../widgets/agy_animated_size.dart';

import '../navigation.dart';
import 'conversations.dart';
import 'controls.dart';
import 'project_row.dart';

class SidebarProjects extends StatefulWidget {
  const SidebarProjects(
    this.shell,
    this.ctrl,
    this.projects,
    this.convById,
    this.query, {super.key});

  final ShellNavigation shell;
  final AgyController ctrl;
  final List<ProjectItem> projects;
  final Map<String, ConversationSummary> convById;
  final String query;

  @override
  State<SidebarProjects> createState() => _SidebarProjectsState();
}

class _SidebarProjectsState extends State<SidebarProjects> {
  static const int _initialConversationLimit = 5;
  final Set<String> _expandedProjectLists = {};
  String? _lastAccountId;

  @override
  void initState() {
    super.initState();
    _lastAccountId = widget.ctrl.activeAccount.id;
    _initProjectExpansionIfNeeded();
  }

  @override
  void didUpdateWidget(covariant SidebarProjects oldWidget) {
    super.didUpdateWidget(oldWidget);
    final accountId = widget.ctrl.activeAccount.id;
    if (oldWidget.ctrl != widget.ctrl || accountId != _lastAccountId) {
      _lastAccountId = accountId;
      _expandedProjectLists.clear();
    } else {
      final liveIds = {for (final proj in widget.ctrl.projects) proj.id};
      _expandedProjectLists.retainAll(liveIds);
    }
    _initProjectExpansionIfNeeded();
  }

  void _initProjectExpansionIfNeeded() {
    final shell = widget.shell;
    final ctrl = widget.ctrl;
    if (!shell.initializedProjectExpansion && ctrl.projects.isNotEmpty) {
      shell.initializedProjectExpansion = true;
      for (final p in ctrl.projects.take(3)) {
        if (p.conversationIds.isNotEmpty) {
          shell.expandedProjects.add(p.id);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final shell = widget.shell;
    final ctrl = widget.ctrl;
    final projects = widget.projects;
    final convById = widget.convById;
    final query = widget.query;
    final scheme = Theme.of(context).colorScheme;
    final internalProjectConvIds = <String>{};
    for (final p in ctrl.projects) {
      if (p.isInternalProject &&
          p.id != 'outside-of-project' &&
          p.name.toLowerCase() != 'outside of project') {
        internalProjectConvIds.addAll(p.conversationIds);
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Collapsible Projects header with Create New Project + filter buttons
        sectionHeaderRow(
          context,
          title: context.tr('Projects'),
          expanded: shell.projectsSectionExpanded || query.isNotEmpty,
          onToggle: () => shell.updateShell(
            () => shell.projectsSectionExpanded =
                !shell.projectsSectionExpanded,
          ),
          actions: [
            IconButton(
              tooltip: context.tr('Create New Project'),
              visualDensity: VisualDensity.compact,
              iconSize: ExpressiveIconSize.small,
              onPressed: ctrl.serverStatus.isRunning
                  ? () => shell.createNewProject(ctrl)
                  : null,
              icon: const Icon(Symbols.create_new_folder_rounded),
            ),
            PopupMenuButton<String>(
              popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
                  ? AnimationStyle.noAnimation
                  : null,
              tooltip: context.tr('Project display options'),
              padding: EdgeInsets.zero,
              iconSize: 16,
              onSelected: (v) {
                shell.updateShell(() {
                  if (v == 'recent') shell.sortProjectsAlpha = false;
                  if (v == 'alpha') shell.sortProjectsAlpha = true;
                  if (v == 'empty') {
                    shell.hideEmptyProjects = !shell.hideEmptyProjects;
                  }
                });
              },
              itemBuilder: (_) => [
                CheckedPopupMenuItem(
                  value: 'recent',
                  checked: !shell.sortProjectsAlpha,
                  child: Text(context.tr('Sort by recent')),
                ),
                CheckedPopupMenuItem(
                  value: 'alpha',
                  checked: shell.sortProjectsAlpha,
                  child: Text(context.tr('Sort A–Z')),
                ),
                CheckedPopupMenuItem(
                  value: 'empty',
                  checked: shell.hideEmptyProjects,
                  child: Text(context.tr('Hide empty projects')),
                ),
              ],
              child: SizedBox(
                width: 32,
                height: 32,
                child: Icon(
                  Symbols.tune_rounded,
                  size: ExpressiveIconSize.inline,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
        AgyAnimatedSize(
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.topCenter,
          child: (shell.projectsSectionExpanded || query.isNotEmpty)
              ? () {
                  bool hasVisibleConvs(ProjectItem p) => p.conversationIds.any((
                    id,
                  ) {
                    final c = convById[id];
                    return c != null &&
                        !c.archived &&
                        !c.isHiddenFromSidebar &&
                        !internalProjectConvIds.contains(c.cascadeId);
                  });

                  final activeProjects = <ProjectItem>[];
                  final emptyProjects = <ProjectItem>[];
                  for (final proj in projects) {
                    if (hasVisibleConvs(proj)) {
                      activeProjects.add(proj);
                    } else {
                      emptyProjects.add(proj);
                    }
                  }
                  final collapseEmpty =
                      query.isEmpty &&
                      shell.sidebarFilter == 'all' &&
                      !shell.hideEmptyProjects &&
                      activeProjects.isNotEmpty &&
                      emptyProjects.length >= 2;
                  final primaryProjects = collapseEmpty
                      ? activeProjects
                      : projects;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final proj in primaryProjects)
                        ..._buildProjectGroup(
                          context,
                          shell,
                          ctrl,
                          proj,
                          convById,
                          internalProjectConvIds,
                          query,
                        ),
                      if (collapseEmpty) ...[
                        const SizedBox(height: 4),
                        InkWell(
                          borderRadius: ExpressiveShape.radius(
                            ExpressiveShape.medium,
                          ),
                          onTap: () => shell.updateShell(
                            () => shell.emptyProjectsExpanded =
                                !shell.emptyProjectsExpanded,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            child: Row(
                              children: [
                                AnimatedRotation(
                                  turns: shell.emptyProjectsExpanded
                                      ? 0.25
                                      : 0.0,
                                  duration: ExpressiveMotion.durationFast,
                                  curve: ExpressiveMotion.emphasizedDecelerate,
                                  child: Icon(
                                    Symbols.chevron_right_rounded,
                                    size: 15,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    context.tr('Empty projects ({0})', [
                                      emptyProjects.length,
                                    ]),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(
                                          color: scheme.onSurfaceVariant,
                                          fontWeight: FontWeight.w500,
                                        ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        AgyAnimatedSize(
                          duration: ExpressiveMotion.durationFast,
                          curve: ExpressiveMotion.emphasizedDecelerate,
                          alignment: Alignment.topCenter,
                          child: shell.emptyProjectsExpanded
                              ? Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    for (final proj in emptyProjects)
                                      ..._buildProjectGroup(
                                        context,
                                        shell,
                                        ctrl,
                                        proj,
                                        convById,
                                        internalProjectConvIds,
                                        query,
                                      ),
                                  ],
                                )
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ],
                  );
                }()
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  List<Widget> _buildProjectGroup(
    BuildContext context,
    ShellNavigation shell,
    AgyController ctrl,
    ProjectItem proj,
    Map<String, ConversationSummary> convById,
    Set<String> internalProjectConvIds,
    String query,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final matchingConvs = <String>{...proj.conversationIds}
        .map((id) => convById[id])
        .whereType<ConversationSummary>()
        .where((c) {
          if (c.archived ||
              c.isHiddenFromSidebar ||
              internalProjectConvIds.contains(c.cascadeId)) {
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
        })
        .toList();

    if (query.isNotEmpty &&
        matchingConvs.isEmpty &&
        !proj.name.toLowerCase().contains(query)) {
      return const [];
    }
    if (shell.sidebarFilter != 'all' && matchingConvs.isEmpty) {
      return const [];
    }

    final expanded =
        query.isNotEmpty || shell.expandedProjects.contains(proj.id);
    final showAll =
        query.isNotEmpty || _expandedProjectLists.contains(proj.id);
    final visibleConvs = showAll
        ? matchingConvs
        : matchingConvs.take(_initialConversationLimit).toList();
    final remaining = matchingConvs.length - visibleConvs.length;

    return [
      SidebarProjectRow(
        key: ValueKey(proj.id),
        controller: ctrl,
        project: proj,
        expanded: expanded,
        conversationCount: matchingConvs.length,
        onToggleExpand: () {
          final willExpand = !shell.expandedProjects.contains(proj.id);
          if (!willExpand && _expandedProjectLists.contains(proj.id)) {
            setState(() => _expandedProjectLists.remove(proj.id));
          }
          shell.updateShell(() {
            if (willExpand) {
              shell.expandedProjects.add(proj.id);
            } else {
              shell.expandedProjects.remove(proj.id);
            }
          });
          if (willExpand && proj.workspaceUris.isNotEmpty) {
            ctrl.openWorkspace(proj.workspaceUris.first);
          }
        },
        onNewConversation: () {
          shell.updateShell(() {
            shell.section = ShellSection.chat;
            shell.expandedProjects.add(proj.id);
          });
          ctrl.startNewConversationInProject(proj);
        },
        onOpenFiles: proj.workspaceUris.isNotEmpty
            ? () {
                ctrl.openWorkspace(proj.workspaceUris.first);
                shell.updateShell(() {
                  shell.section = ShellSection.chat;
                  shell.inspectorOpen = true;
                  shell.inspectorPreferredSplitId = ctrl.splitCascadeId;
                  shell.inspectorTab = InspectorTab.files;
                });
              }
            : null,
        onRevealInExplorer: proj.workspaceUris.isNotEmpty
            ? () => shell.revealInFileManager(
                fileUriToPath(proj.workspaceUris.first),
              )
            : null,
        onRefresh: ctrl.refreshConversations,
      ),
      AgyAnimatedSize(
        key: ValueKey((proj.id, 'conversations')),
        duration: ExpressiveMotion.durationFast,
        curve: ExpressiveMotion.emphasizedDecelerate,
        alignment: Alignment.topCenter,
        child: expanded
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (matchingConvs.isEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(34, 2, 10, 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              context.tr('No conversations'),
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(
                                    color: scheme.onSurfaceVariant.withValues(
                                      alpha: 0.7,
                                    ),
                                  ),
                            ),
                          ),
                          InkWell(
                            borderRadius: BorderRadius.circular(999),
                            onTap: () {
                              shell.updateShell(
                                () => shell.section = ShellSection.chat,
                              );
                              ctrl.startNewConversationInProject(proj);
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              child: Text(
                                context.tr('+ New'),
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(
                                      color: scheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  else ...[
                    Container(
                      margin: const EdgeInsets.only(left: 15, top: 2, bottom: 2),
                      padding: const EdgeInsets.only(left: 8),
                      decoration: BoxDecoration(
                        border: Border(
                          left: BorderSide(
                            color: scheme.outlineVariant.withValues(
                              alpha: 0.35,
                            ),
                            width: 1.5,
                          ),
                        ),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final c in visibleConvs)
                            SidebarChatTile(
                              shell,
                              ctrl,
                              c,
                              key: ValueKey(c.cascadeId),
                            ),
                          if (query.isEmpty &&
                              matchingConvs.length > _initialConversationLimit)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(4, 2, 10, 4),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: InkWell(
                                  borderRadius: ExpressiveShape.radius(
                                    ExpressiveShape.full,
                                  ),
                                  onTap: () => setState(() {
                                    if (showAll) {
                                      _expandedProjectLists.remove(proj.id);
                                    } else {
                                      _expandedProjectLists.add(proj.id);
                                    }
                                  }),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    child: Text(
                                      showAll
                                          ? context.tr('Show less')
                                          : context.tr('Show {0} more', [
                                              remaining,
                                            ]),
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall
                                          ?.copyWith(
                                            color: scheme.primary,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ],
              )
            : const SizedBox.shrink(),
      ),
    ];
  }
}
