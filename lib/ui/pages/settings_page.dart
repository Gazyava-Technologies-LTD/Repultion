import 'dart:async';

import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../shell/layout.dart' show openFolderLabel;
import '../widgets/dialog_lifecycle.dart';

import 'settings/controls.dart';
import 'settings/categories.dart';
import 'settings/navigation.dart';
import 'settings/general.dart';
import 'settings/application.dart';
import 'settings/appearance.dart';
import 'settings/conversations.dart';
import 'settings/memrova.dart';
import 'settings/usage.dart';
import 'settings/account.dart';

export 'settings/diagnostics.dart' show redactSupportLogLine, formatSupportDiagnostics, exportSupportDiagnostics;
export 'settings/ssh.dart' show isValidSshDestination, parseSshConfigHosts, escapeAppleScriptString, buildSshLaunchCandidates, buildSshLaunchCommand, kMissingLinuxTerminalMessage;

/// Navigation stays visible while individual settings pages scroll.
class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.controller,
    required this.onBackToChat,
    this.initialOpenAccount = false,
  });

  final AgyController controller;
  final VoidCallback onBackToChat;
  final bool initialOpenAccount;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final authCodeCtrl = TextEditingController();
  final _applicationDraft = ApplicationDraft();
  final _expandedBreakdowns = <String>{};

  late SettingsPageId _activePage;
  String? _selectedProjectId;

  void _selectPage(SettingsPageId page, [String? projectId]) {
    setState(() {
      _activePage = page;
      _selectedProjectId = projectId;
    });
  }

  @override
  void initState() {
    super.initState();
    _activePage = widget.initialOpenAccount
        ? SettingsPageId.account
        : SettingsPageId.general;
  }

  @override
  void dispose() {
    authCodeCtrl.dispose();
    _applicationDraft.deviceName.dispose();
    super.dispose();
  }

  Future<void> _openInExplorer(String fsPath) async {
    try {
      await revealPathInFileManager(fsPath, isDirectory: true);
    } catch (e) {
      reportCaughtError('REVEAL_FILE', e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final scheme = Theme.of(context).colorScheme;

    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return ColoredBox(
      color: scheme.surfaceContainerLow,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            // Keep the icon and insets fixed while the label grows.
            width: (84 + MediaQuery.textScalerOf(context).scale(112))
                .clamp(216.0, 308.0),
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: SettingsNavigation(
                controller: ctrl,
                activePage: _activePage,
                selectedProjectId: _selectedProjectId,
                onSelect: _selectPage,
              ),
            ),
          ),
          Expanded(
            child: Material(
              color: scheme.surface,
              shape: BorderDirectional(
                start: BorderSide(color: Theme.of(context).dividerColor),
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  AnimatedSwitcher(
                    duration: reduceMotion ? Duration.zero : ExpressiveMotion.durationFast,
                    switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                    switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                    layoutBuilder: (current, previous) => Stack(
                      fit: StackFit.expand,
                      children: [
                        for (final page in [...previous, ?current])
                          ExcludeFocus(
                            key: page.key,
                            excluding: page != current,
                            child: ExcludeSemantics(
                              excluding: page != current,
                              child: IgnorePointer(
                                ignoring: page != current,
                                child: page,
                              ),
                            ),
                          ),
                      ],
                    ),
                    child: KeyedSubtree(
                      key: ValueKey((_activePage, _selectedProjectId)),
                      child: _buildActivePageContent(ctrl),
                    ),
                  ),
                  PositionedDirectional(
                    top: 8,
                    end: 8,
                    child: IconButton(
                      tooltip: context.tr('Close settings (Esc)'),
                      onPressed: widget.onBackToChat,
                      icon: const Icon(Symbols.close_rounded, size: 22),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActivePageContent(AgyController ctrl) {
    Widget listen(
      Listenable changes,
      Widget Function(BuildContext, AgyController) build,
    ) => ListenableBuilder(
      listenable: changes,
      builder: (context, _) => build(context, ctrl),
    );

    return switch (_activePage) {
      SettingsPageId.general => GeneralSettings(ctrl),
      SettingsPageId.application => ApplicationSettings(
        ctrl,
        _applicationDraft,
      ),
      SettingsPageId.appearance => AppearanceSettings(ctrl),
      SettingsPageId.shortcuts => listen(
        ctrl.settingsChanges,
        buildShortcutsPage,
      ),
      SettingsPageId.notifications => listen(
        ctrl.settingsChanges,
        buildNotificationsPage,
      ),
      SettingsPageId.models => listen(
        Listenable.merge([ctrl.settingsChanges, ctrl.serverChanges]),
        buildModelsPage,
      ),
      SettingsPageId.environment => listen(
        Listenable.merge([ctrl.settingsChanges, ctrl.serverChanges]),
        buildEnvironmentPage,
      ),
      SettingsPageId.browser => listen(
        ctrl.settingsChanges,
        buildBrowserPage,
      ),
      SettingsPageId.memrova => MemrovaSettings(ctrl),
      SettingsPageId.project => _projectPage(ctrl, _selectedProjectId),
      SettingsPageId.conversations => ConversationSettings(
        ctrl,
        _expandedBreakdowns,
      ),
      SettingsPageId.usage => QuotaUsageSettings(ctrl),
      SettingsPageId.account => AccountSettings(ctrl, authCodeCtrl),
    };
  }

  Widget _projectPage(AgyController ctrl, String? projectId) {
    ProjectItem? project() =>
        ctrl.visibleProjects.where((p) => p.id == projectId).firstOrNull;
    return SettingsValueBuilder(
      changes: ctrl.sidebarChanges,
      select: () {
        final proj = project();
        return (
          proj?.name,
          proj?.workspaceUris.firstOrNull,
          proj?.conversationIds.length,
        );
      },
      builder: (context) =>
          _buildProjectPage(context, ctrl, projectId, project),
    );
  }

  Future<void> _confirmProjectDeletion(
    BuildContext context,
    AgyController ctrl,
    ProjectItem project,
  ) async {
    final isCurrentContext = ctrl.captureConversationContext();
    bool isCurrentProject() =>
        mounted &&
        identical(widget.controller, ctrl) &&
        isCurrentContext() &&
        _activePage == SettingsPageId.project &&
        _selectedProjectId == project.id;

    final confirmed = await showDestructiveActionDialog(
      context: context,
      title: context.tr('Delete project?'),
      target: project.name,
      actionLabel: context.tr('Delete'),
      onConfirm: () async {
        if (!isCurrentProject() ||
            !ctrl.visibleProjects.any((p) => p.id == project.id)) {
          return false;
        }
        return ctrl.deleteProject(project.id);
      },
    );
    if (confirmed && isCurrentProject()) {
      _selectPage(SettingsPageId.general);
    }
  }

  Widget _buildProjectPage(
    BuildContext context,
    AgyController ctrl,
    String? projectId,
    ProjectItem? Function() project,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final proj = project();
    if (proj == null) {
      return pageShell(
        context,
        page: SettingsPageId.project,
        projectId: projectId,
        title: context.tr('Project'),
        subtitle: context.tr('Select a project from the left menu.'),
        children: const [],
      );
    }
    final fsPath = proj.workspaceUris.isNotEmpty
        ? fileUriToPath(proj.workspaceUris.first)
        : '';

    return pageShell(
      context,
      page: SettingsPageId.project,
      projectId: projectId,
      title: proj.name,
      subtitle: fsPath.isNotEmpty ? fsPath : context.tr('Project configuration'),
      children: [
        SettingsGroup(
          children: [
            settingTile(
              context,
              title: context.tr('Conversations'),
              subtitle: proj.conversationIds.length == 1
                  ? context.tr('1 conversation in this project')
                  : context.tr('{0} conversations in this project', [proj.conversationIds.length]),
              action: FilledButton.tonal(
                onPressed: () {
                  final current = project();
                  if (current == null) return;
                  ctrl.startNewConversationInProject(current);
                  widget.onBackToChat();
                },
                child: Text(context.tr('New Conversation')),
              ),
            ),
            if (fsPath.isNotEmpty)
              SettingsTile(
                onTap: () => _openInExplorer(fsPath),
                child: Row(
                  children: [
                    const Icon(Symbols.folder_open_rounded, size: 18),
                    const SizedBox(width: 12),
                    Expanded(child: Text(context.tr(openFolderLabel()))),
                    Icon(
                      Symbols.open_in_new_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            SettingsTile(
              onTap: () => _confirmProjectDeletion(context, ctrl, proj),
              child: Row(
                children: [
                  Icon(Symbols.delete_rounded, size: 18, color: scheme.error),
                  const SizedBox(width: 12),
                  Text(
                    context.tr('Delete Project'),
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: scheme.error,
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}
