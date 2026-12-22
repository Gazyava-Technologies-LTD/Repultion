import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../pages/chat_page.dart';
import '../pages/extensions_page.dart';
import '../pages/inspector_panel.dart';

import 'navigation.dart';
import 'layout.dart';

class MainWorkspace extends StatelessWidget {
  const MainWorkspace(
    this.shell,
    this.ctrl, {
    super.key,
    required this.showInspector,
    required this.showSidebarExpand,
    this.mergeRightEdge = false,
  });

  final bool showSidebarExpand;
  final bool mergeRightEdge;

  final ShellNavigation shell;
  final AgyController ctrl;
  final bool showInspector;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return RepaintBoundary(
      child: Material(
        color: scheme.surface,
        borderRadius: mergeRightEdge
            ? BorderRadiusDirectional.horizontal(
                start: Radius.circular(ExpressiveShape.medium),
              )
            : ExpressiveShape.radius(ExpressiveShape.medium),
        clipBehavior: Clip.hardEdge,
        child: AnimatedSwitcher(
          duration: motionDuration(context),
          switchInCurve: ExpressiveMotion.emphasizedDecelerate,
          switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
          layoutBuilder: (current, previous) {
            Widget section(Widget child, {required bool isOutgoing}) =>
                ExcludeFocus(
                  key: child.key,
                  excluding: isOutgoing,
                  child: ExcludeSemantics(
                    excluding: isOutgoing,
                    child: IgnorePointer(ignoring: isOutgoing, child: child),
                  ),
                );
            return Stack(
              alignment: Alignment.center,
              children: [
                for (final child in previous) section(child, isOutgoing: true),
                if (current != null) section(current, isOutgoing: false),
              ],
            );
          },
          transitionBuilder: (child, anim) {
            final slide = Tween<Offset>(
              begin: const Offset(0, 0.015),
              end: Offset.zero,
            ).animate(anim);
            return FadeTransition(
              opacity: anim,
              child: SlideTransition(position: slide, child: child),
            );
          },
          child: switch (shell.section) {
            ShellSection.chat => KeyedSubtree(
              key: const ValueKey('section-chat'),
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  ctrl.conversationChanges,
                  ctrl.workspaceChanges,
                  ctrl.extensionsChanges,
                ]),
                builder: (context, _) => ChatPage(
                  controller: ctrl,
                  sidebarCollapsed: showSidebarExpand,
                  onToggleSidebar: shell.toggleSidebar,
                  inspectorOpen: showInspector,
                  inspectorTab: shell.inspectorTab,
                  onOpenInspectorTab: shell.openInspectorTab,
                  onOpenReviewFile: shell.openReviewForFile,
                  onOpenPlugins: () => shell.updateShell(() {
                    shell.section = ShellSection.tools;
                    shell.extensionsTab = 1;
                    shell.focusedPluginId = null;
                  }),
                  onOpenCustomization: shell.openCustomization,
                  onOpenSidecar: shell.openSidecarPanel,
                  onOpenConversation: shell.openConversationById,
                  onOpenMcpAppInSidePane: shell.openMcpAppInSidePane,
                  onOpenSettings: () => shell.openSettings(),
                ),
              ),
            ),
            ShellSection.tools => KeyedSubtree(
              key: const ValueKey('section-tools'),
              child: ListenableBuilder(
                listenable: ctrl.extensionsChanges,
                builder: (context, _) => ExtensionsPage(
                  controller: ctrl,
                  sidebarCollapsed: showSidebarExpand,
                  initialTab: shell.extensionsTab,
                  initialPluginId: shell.focusedPluginId,
                  onPluginSelected: (id) =>
                      shell.updateShell(() => shell.focusedPluginId = id),
                  onTabChanged: (tab) => shell.updateShell(() {
                    shell.extensionsTab = tab;
                    if (tab != 1) shell.focusedPluginId = null;
                  }),
                  onOpenFile: (uri) {
                    ctrl.openFile(uri);
                    shell.updateShell(() {
                      shell.section = ShellSection.chat;
                      shell.inspectorOpen = true;
                      shell.inspectorPreferredSplitId = ctrl.splitCascadeId;
                      shell.inspectorTab = InspectorTab.files;
                    });
                  },
                  onOpenSidecar: shell.openSidecarPanel,
                  onRunSuggestedPrompt: shell.runSuggestedPrompt,
                  onToggleSidebar: shell.toggleSidebar,
                  onBackToChat: () => shell.updateShell(
                    () => shell.section = ShellSection.chat,
                  ),
                ),
              ),
            ),
          },
        ),
      ),
    );
  }
}

class WorkspacePanelSwitcher extends StatelessWidget {
  const WorkspacePanelSwitcher({
    super.key,
    required this.inspectorSelected,
    required this.onSelect,
  });

  final bool inspectorSelected;
  final ValueChanged<bool> onSelect;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    Widget tab(String label, {required bool inspector}) {
      final selected = inspector == inspectorSelected;
      return Expanded(
        child: Semantics(
          selected: selected,
          child: TextButton(
            style: TextButton.styleFrom(
              backgroundColor: selected ? scheme.secondaryContainer : null,
              foregroundColor: selected
                  ? scheme.onSecondaryContainer
                  : scheme.onSurfaceVariant,
            ),
            onPressed: () {
              if (!selected) onSelect(inspector);
            },
            child: Text(label),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: ExpressiveSpacing.extraSmall),
      child: Row(
        children: [
          tab('Split view', inspector: false),
          const SizedBox(width: ExpressiveSpacing.extraSmall),
          tab('Inspector', inspector: true),
        ],
      ),
    );
  }
}

class InspectorWorkspace extends StatelessWidget {
  const InspectorWorkspace(
    this.shell,
    this.ctrl, {
    super.key,
    required this.width,
    required this.switcher,
  });

  final ShellNavigation shell;
  final AgyController ctrl;
  final double width;
  final Widget switcher;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: RepaintBoundary(
      child: Column(
        children: [
          switcher,
          Expanded(
            child: InspectorPanel(
              controller: ctrl,
              activeTab: shell.inspectorTab,
              isTerminalVisible: shell.isTerminalVisible,
              focusDiffUri: shell.focusDiffUri,
              focusedSidecarId: shell.focusedSidecarId,
              focusedViewPath: shell.focusedSidecarViewPath,
              focusedMcpApp:
                  shell.focusedMcpApp?.sessionKey ==
                          shell.mcpAppSessionKey(ctrl)
                      ? shell.focusedMcpApp
                      : null,
              isExpandedWidth: shell.inspectorExpanded,
              onToggleExpandWidth: () => shell.updateShell(
                () => shell.inspectorExpanded = !shell.inspectorExpanded,
              ),
              onTabChanged: (tab) =>
                  shell.updateShell(() => shell.inspectorTab = tab),
              onOpenPlugins: () => shell.updateShell(() {
                shell.section = ShellSection.tools;
                shell.extensionsTab = 1;
                shell.focusedPluginId = null;
              }),
              onOpenPlugin: shell.openCustomization,
              onOpenSideQuestion: (cascadeId) => shell.openSplitConversation(
                ctrl,
                cascadeId,
                isSideQuestion: true,
              ),
              onNewSideQuestion: () {
                shell.updateShell(() {
                  shell.section = ShellSection.chat;
                  shell.inspectorPreferredSplitId = null;
                });
                ctrl.askSideQuestion('');
              },
              onClose: () =>
                  shell.updateShell(() => shell.inspectorOpen = false),
            ),
          ),
        ],
      ),
    ),
  );
}
