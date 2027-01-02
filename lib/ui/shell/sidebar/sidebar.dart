import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../pages/inspector_panel.dart';
import '../../widgets/account_switcher_popover.dart';
import '../../widgets/agy_animated_size.dart';
import '../../widgets/agy_search_field.dart';

import '../navigation.dart';
import 'lists.dart';
import 'controls.dart';

class AppSidebar extends StatefulWidget {
  const AppSidebar(this.shell, this.ctrl, {super.key});

  final ShellNavigation shell;
  final AgyController ctrl;

  @override
  State<AppSidebar> createState() => _AppSidebarState();
}

class _AppSidebarState extends State<AppSidebar> {
  AgyController? _slicesCtrl;
  Listenable? _slices;

  ShellNavigation get shell => widget.shell;
  AgyController get ctrl => widget.ctrl;

  Listenable _sidebarSlices() {
    if (!identical(_slicesCtrl, ctrl) || _slices == null) {
      _slicesCtrl = ctrl;
      _slices = Listenable.merge([
        ctrl.sidebarChanges,
        ctrl.serverChanges,
        ctrl.settingsChanges,
      ]);
    }
    return _slices!;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _sidebarSlices(),
    builder: (context, _) => LayoutBuilder(
      builder: (context, constraints) => _buildSidebar(context, constraints),
    ),
  );

  Widget _buildSidebar(BuildContext context, BoxConstraints constraints) {
    final top = Column(
      children: [
        SidebarToolbar(shell, ctrl),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Column(
            children: [
              navRow(
                context,
                icon: Symbols.add_rounded,
                label: context.tr('New Conversation'),
                primary: true,
                selected:
                    shell.section == ShellSection.chat &&
                    ctrl.activeCascadeId == null &&
                    ctrl.draftProject == null,
                onTap: () {
                  shell.updateShell(() => shell.section = ShellSection.chat);
                  ctrl.startNewDraft(preserveDraft: true);
                },
              ),
              const SizedBox(height: ExpressiveSpacing.small),
              navRow(
                context,
                icon: Symbols.schedule_rounded,
                label: context.tr('Automations'),
                selected:
                    shell.section == ShellSection.tools &&
                    shell.extensionsTab == 3,
                onTap: () => shell.updateShell(() {
                  shell.extensionsTab = 3;
                  shell.section = ShellSection.tools;
                }),
              ),
              const SizedBox(height: ExpressiveSpacing.hairline),
              navRow(
                context,
                icon: Symbols.extension_rounded,
                label: context.tr('Plugins'),
                selected:
                    shell.section == ShellSection.tools &&
                    shell.extensionsTab != 3,
                onTap: () => shell.updateShell(() {
                  shell.extensionsTab = 1;
                  shell.section = ShellSection.tools;
                }),
              ),
            ],
          ),
        ),
        const SizedBox(height: ExpressiveSpacing.medium),
      ],
    );
    final bottom = Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
      child: Column(
        children: [
          navRow(
            context,
            icon: Symbols.settings_rounded,
            label: context.tr('Settings'),
            selected: shell.settingsOpen,
            onTap: shell.openSettings,
          ),
          const SizedBox(height: ExpressiveSpacing.extraSmall),
          AccountSwitcherPill(
            controller: ctrl,
            onOpenSettings: () => shell.openSettings(openAccount: true),
            onOpenCluster: () => shell.openInspectorTab(InspectorTab.swarm),
          ),
        ],
      ),
    );
    Widget scrollWhenConstrained(Widget child, double heightFraction) {
      return ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: constraints.maxHeight * heightFraction,
        ),
        child: SingleChildScrollView(primary: false, child: child),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        scrollWhenConstrained(top, 0.55),
        Expanded(child: SidebarLists(shell, ctrl)),
        scrollWhenConstrained(bottom, 0.3),
      ],
    );
  }
}

class SidebarToolbar extends StatelessWidget {
  const SidebarToolbar(this.shell, this.ctrl, {super.key});

  final ShellNavigation shell;
  final AgyController ctrl;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
          child: Row(
            children: [
              IconButton(
                tooltip: context.tr('Collapse sidebar (Ctrl+B)'),
                visualDensity: VisualDensity.compact,
                onPressed: shell.toggleSidebar,
                icon: Icon(
                  Symbols.view_sidebar_rounded,
                  size: ExpressiveIconSize.small,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: shell.searchOpen
                    ? context.tr('Close search')
                    : context.tr('Search conversations'),
                visualDensity: VisualDensity.compact,
                onPressed: shell.toggleSidebarSearch,
                icon: Icon(
                  shell.searchOpen
                      ? Symbols.close_rounded
                      : Symbols.search_rounded,
                  size: ExpressiveIconSize.small,
                  color: shell.searchOpen
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
              ),
              PopupMenuButton<String>(
                popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
                    ? AnimationStyle.noAnimation
                    : null,
                tooltip: context.tr('Filter conversations'),
                icon: Icon(
                  shell.sidebarFilter == 'all'
                      ? Symbols.more_horiz_rounded
                      : Symbols.filter_list_rounded,
                  size: ExpressiveIconSize.small,
                  color: shell.sidebarFilter == 'all'
                      ? scheme.onSurfaceVariant
                      : scheme.primary,
                ),
                onSelected: (v) {
                  if (v == 'action:new_window') {
                    ctrl.openNewWindow(
                      workspaceUri: ctrl.settings.activeWorkspaceUri,
                    );
                  } else if (v == 'action:refresh') {
                    ctrl.refreshConversations();
                  } else {
                    shell.updateShell(() => shell.sidebarFilter = v);
                  }
                },
                itemBuilder: (_) => [
                  CheckedPopupMenuItem(
                    value: 'all',
                    checked: shell.sidebarFilter == 'all',
                    child: Text(context.tr('All conversations')),
                  ),
                  CheckedPopupMenuItem(
                    value: 'pinned',
                    checked: shell.sidebarFilter == 'pinned',
                    child: Text(context.tr('Pinned only')),
                  ),
                  CheckedPopupMenuItem(
                    value: 'active',
                    checked: shell.sidebarFilter == 'active',
                    child: Text(context.tr('Active / Waiting')),
                  ),
                  const PopupMenuDivider(),
                  if (ctrl.serverStatus.isRunning)
                    PopupMenuItem(
                      value: 'action:refresh',
                      child: Row(
                        children: [
                          const Icon(Symbols.refresh_rounded, size: 16),
                          const SizedBox(width: 8),
                          Flexible(child: Text(context.tr('Refresh'))),
                        ],
                      ),
                    ),
                  PopupMenuItem(
                    value: 'action:new_window',
                    child: Row(
                      children: [
                        const Icon(Symbols.open_in_new_rounded, size: 16),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            context.tr('New Window (Ctrl+Shift+N)'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),

        // Smooth collapsible search field
        AgyAnimatedSize(
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.topCenter,
          child: shell.searchOpen
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                  child: AgySearchField(
                    controller: shell.searchCtrl,
                    focusNode: shell.sidebarSearchFocus,
                    hintText: context.tr('Search conversations…'),
                    onChanged: (v) => shell.updateShell(
                      () => shell.searchQuery = v.trim(),
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}
