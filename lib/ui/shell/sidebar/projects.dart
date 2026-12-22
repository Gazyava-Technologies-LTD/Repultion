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

class SidebarProjects extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Collapsible Projects header with Create New Project + filter buttons
        sectionHeaderRow(
          context,
          title: 'Projects',
          expanded: shell.projectsSectionExpanded || query.isNotEmpty,
          onToggle: () => shell.updateShell(
            () => shell.projectsSectionExpanded =
                !shell.projectsSectionExpanded,
          ),
          actions: [
            IconButton(
              tooltip: 'Create New Project',
              visualDensity: VisualDensity.compact,
              iconSize: ExpressiveIconSize.small,
              onPressed: ctrl.serverStatus.isRunning
                  ? () => shell.createNewProject(ctrl)
                  : null,
              icon: const Icon(Icons.create_new_folder_outlined),
            ),
            PopupMenuButton<String>(
              popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
                  ? AnimationStyle.noAnimation
                  : null,
              tooltip: 'Project display options',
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
                  child: const Text('Sort by recent'),
                ),
                CheckedPopupMenuItem(
                  value: 'alpha',
                  checked: shell.sortProjectsAlpha,
                  child: const Text('Sort A–Z'),
                ),
                CheckedPopupMenuItem(
                  value: 'empty',
                  checked: shell.hideEmptyProjects,
                  child: const Text('Hide empty projects'),
                ),
              ],
              child: SizedBox(
                width: 32,
                height: 32,
                child: Icon(
                  Icons.tune_rounded,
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
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final proj in projects)
                      ..._buildProjectGroup(
                        context,
                        ctrl,
                        proj,
                        convById,
                        query,
                      ),
                  ],
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  List<Widget> _buildProjectGroup(
    BuildContext context,
    AgyController ctrl,
    ProjectItem proj,
    Map<String, ConversationSummary> convById,
    String query,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final matchingConvs = <String>{...proj.conversationIds}
        .map((id) => convById[id])
        .whereType<ConversationSummary>()
        .where((c) => query.isEmpty || c.title.toLowerCase().contains(query))
        .toList();

    if (query.isNotEmpty &&
        matchingConvs.isEmpty &&
        !proj.name.toLowerCase().contains(query)) {
      return const [];
    }

    if (!shell.initializedProjectExpansion && ctrl.projects.isNotEmpty) {
      shell.initializedProjectExpansion = true;
      for (final p in ctrl.projects.take(3)) {
        if (p.conversationIds.isNotEmpty) {
          shell.expandedProjects.add(p.id);
        }
      }
    }

    final expanded =
        query.isNotEmpty || shell.expandedProjects.contains(proj.id);

    return [
      SidebarProjectRow(
        key: ValueKey(proj.id),
        controller: ctrl,
        project: proj,
        expanded: expanded,
        conversationCount: matchingConvs.length,
        onToggleExpand: () {
          shell.updateShell(() {
            if (shell.expandedProjects.contains(proj.id)) {
              shell.expandedProjects.remove(proj.id);
            } else {
              shell.expandedProjects.add(proj.id);
            }
          });
          if (proj.workspaceUris.isNotEmpty) {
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
                              'No conversations',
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
                                '+ New',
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
                  else
                    for (final c in matchingConvs.take(15))
                      Padding(
                        key: ValueKey(c.cascadeId),
                        padding: const EdgeInsets.only(left: 14),
                        child: SidebarChatTile(shell, ctrl, c),
                      ),
                ],
              )
            : const SizedBox.shrink(),
      ),
    ];
  }
}
