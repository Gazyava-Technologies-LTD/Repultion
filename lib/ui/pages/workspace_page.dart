import 'package:file_picker/file_picker.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration, kCodeFontFamily;
import '../widgets/agy_search_field.dart';
import '../widgets/editor_tools.dart';
import '../widgets/file_icon.dart';
import 'git_action_feedback.dart';

class WorkspacePage extends StatefulWidget {
  const WorkspacePage({super.key, required this.controller});

  final AgyController controller;

  @override
  State<WorkspacePage> createState() => _WorkspacePageState();
}

class _WorkspacePageState extends State<WorkspacePage> {
  final TextEditingController _editorCtrl = TextEditingController();
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _commitMsgCtrl = TextEditingController();
  String? _lastSyncedFileUri;
  int _sidebarTab = 0; // 0 = Files, 1 = Git/VCS
  bool _gitActionPending = false;

  @override
  void didUpdateWidget(covariant WorkspacePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      _lastSyncedFileUri = null;
    }
  }

  @override
  void dispose() {
    _editorCtrl.dispose();
    _searchCtrl.dispose();
    _commitMsgCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickWorkspace() async {
    final uri = await FilePicker.pickDirectory(
      dialogTitle: 'Select workspace folder',
    );
    if (mounted && uri != null) {
      await widget.controller.openWorkspace(uri.toString());
    }
  }

  Future<void> _commit(AgyController ctrl) async {
    final message = _commitMsgCtrl.text;
    if (!_canRunGitAction(ctrl) || message.trim().isEmpty) return;
    final workspace = ctrl.settings.activeWorkspaceUri;
    final generation = ctrl.workspaceGeneration;
    setState(() => _gitActionPending = true);
    final failure = await runGitActionForFeedback(
      ctrl,
      'Commit',
      () => ctrl.gitCommit(message.trim()),
    );
    if (!mounted) return;
    setState(() => _gitActionPending = false);
    if (!_isCurrentWorkspace(ctrl, workspace, generation)) return;
    if (failure != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(failure)));
    } else if (_commitMsgCtrl.text == message) {
      _commitMsgCtrl.clear();
    }
  }

  Future<void> _generateCommitMessage(AgyController ctrl) async {
    if (!_canRunGitAction(ctrl)) return;
    final workspace = ctrl.settings.activeWorkspaceUri;
    final generation = ctrl.workspaceGeneration;
    final original = _commitMsgCtrl.text;
    setState(() => _gitActionPending = true);
    try {
      final message = await ctrl.generateCommitMessage();
      if (_isCurrentWorkspace(ctrl, workspace, generation) &&
          _commitMsgCtrl.text == original &&
          message != null &&
          message.isNotEmpty) {
        _commitMsgCtrl.text = message;
      }
    } finally {
      if (mounted) setState(() => _gitActionPending = false);
    }
  }

  bool _canRunGitAction(AgyController ctrl) =>
      identical(widget.controller, ctrl) &&
      ctrl.serverStatus.isRunning &&
      !_gitActionPending;

  bool _isCurrentWorkspace(
    AgyController ctrl,
    String? workspace,
    int generation,
  ) =>
      mounted &&
      identical(widget.controller, ctrl) &&
      ctrl.workspaceGeneration == generation &&
      ctrl.settings.activeWorkspaceUri == workspace;

  void _syncEditorIfNeeded(AgyController ctrl) {
    final uri = ctrl.openedFileUri;
    syncFileEditorText(
      _editorCtrl,
      ctrl.openedFileContent,
      sameFile: _lastSyncedFileUri == uri,
      preserveDirty: ctrl.openedFileDirty,
    );
    _lastSyncedFileUri = uri;
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: Listenable.merge([ctrl.workspaceChanges, ctrl.serverChanges]),
      builder: (context, _) => _buildWorkspace(context, ctrl),
    );
  }

  Widget _buildWorkspace(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    _syncEditorIfNeeded(ctrl);

    return LayoutBuilder(
      builder: (context, constraints) {
        final stacked = constraints.maxWidth < 620;
        final actions = ColoredBox(
          color: scheme.surfaceContainerLow,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
            child: _sidebarActions(ctrl),
          ),
        );
        final divider = Divider.createBorderSide(context);
        final sidebar = Material(
          color: scheme.surfaceContainerLow,
          child: Container(
            foregroundDecoration: BoxDecoration(
              border: BorderDirectional(
                bottom: stacked ? divider : BorderSide.none,
                end: stacked ? BorderSide.none : divider,
              ),
            ),
            padding: EdgeInsetsDirectional.only(
              bottom: stacked ? divider.width : 0,
              end: stacked ? 0 : divider.width,
            ),
            child: CustomScrollView(
              slivers: [
                if (!stacked && constraints.maxHeight >= 320)
                  PinnedHeaderSliver(child: actions)
                else
                  SliverToBoxAdapter(child: actions),
                if (_sidebarTab == 0)
                  ..._buildFilesSidebar(context, ctrl)
                else
                  _buildVcsSidebar(context, ctrl),
              ],
            ),
          ),
        );
        return Material(
          color: scheme.surface,
          borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
          clipBehavior: Clip.antiAlias,
          child: Flex(
            direction: stacked ? Axis.vertical : Axis.horizontal,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                flex: stacked ? 1 : 0,
                child: SizedBox(width: stacked ? null : 288, child: sidebar),
              ),
              Expanded(child: _WorkspaceEditor(ctrl, _editorCtrl)),
            ],
          ),
        );
      },
    );
  }

  Widget _sidebarActions(AgyController ctrl) {
    final changeCount =
        ctrl.vcsState.workingChanges.length +
        ctrl.vcsState.stagedChanges.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: TextButton.icon(
                onPressed: _pickWorkspace,
                icon: const Icon(Icons.folder_open_rounded, size: 18),
                label: const Text(
                  'Open folder',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            const SizedBox(width: ExpressiveSpacing.extraSmall),
            IconButton(
              tooltip: 'Refresh directory',
              onPressed: ctrl.currentDirUri != null
                  ? () => ctrl.loadDirectory(ctrl.currentDirUri!)
                  : null,
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        const SizedBox(height: ExpressiveSpacing.extraSmall),
        SegmentedButton<int>(
          segments: [
            const ButtonSegment(
              value: 0,
              label: Text('Files'),
              icon: Icon(Icons.folder_outlined, size: 16),
            ),
            ButtonSegment(
              value: 1,
              label: Text('Git ($changeCount)'),
              icon: const Icon(Icons.commit_rounded, size: 16),
            ),
          ],
          expandedInsets: EdgeInsets.zero,
          showSelectedIcon: false,
          selected: {_sidebarTab},
          onSelectionChanged: (selection) =>
              setState(() => _sidebarTab = selection.first),
        ),
      ],
    );
  }

  List<Widget> _buildFilesSidebar(BuildContext context, AgyController ctrl) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final currentPath = ctrl.currentDirUri != null
        ? fileUriToPath(ctrl.currentDirUri!)
        : '';
    final parentDir = currentPath.isNotEmpty ? p.dirname(currentPath) : '';
    final canGoUp = parentDir.isNotEmpty && parentDir != currentPath;

    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
        sliver: SliverToBoxAdapter(
          child: AgySearchField(
            controller: _searchCtrl,
            hintText: 'Search files…',
            onSubmitted: ctrl.searchFilesInWorkspace,
            onChanged: (value) {
              if (value.isEmpty) ctrl.searchFilesInWorkspace('');
            },
          ),
        ),
      ),
      if (currentPath.isNotEmpty)
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
          sliver: SliverToBoxAdapter(
            child: Row(
              children: [
                if (canGoUp)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    tooltip: 'Parent directory',
                    onPressed: () =>
                        ctrl.loadDirectory(pathToFileUri(parentDir)),
                    icon: const Icon(Icons.arrow_upward_rounded),
                  ),
                Expanded(
                  child: Tooltip(
                    message: currentPath,
                    child: Text(
                      currentPath,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      if (ctrl.searchResults.isNotEmpty)
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
          sliver: SliverList.list(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 2),
                child: Text(
                  'Search results (${ctrl.searchResults.length})',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              for (final uri in ctrl.searchResults.take(8))
                _fileRow(
                  context,
                  uri: uri,
                  label: fileUriToPath(uri),
                  selected: uri == ctrl.openedFileUri,
                  onTap: () => ctrl.openFile(uri),
                ),
              const Divider(height: 8),
            ],
          ),
        ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
        sliver: SliverList.builder(
          itemCount: ctrl.dirEntries.length,
          itemBuilder: (context, index) {
            final entry = ctrl.dirEntries[index];
            return _fileRow(
              context,
              uri: entry.uri,
              label: entry.name,
              isDirectory: entry.isDirectory,
              selected: entry.uri == ctrl.openedFileUri,
              onTap: () {
                if (entry.isDirectory) {
                  ctrl.loadDirectory(entry.uri);
                } else {
                  ctrl.openFile(entry.uri);
                }
              },
            );
          },
        ),
      ),
    ];
  }

  Widget _fileRow(
    BuildContext context, {
    required String uri,
    required String label,
    required bool selected,
    bool isDirectory = false,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    const radius = BorderRadius.all(Radius.circular(6));
    return Semantics(
      selected: selected,
      button: true,
      child: Tooltip(
        message: fileUriToPath(uri),
        child: Ink(
          decoration: BoxDecoration(
            color: selected ? scheme.secondaryContainer : null,
            borderRadius: radius,
          ),
          child: InkWell(
            borderRadius: radius,
            onTap: onTap,
            child: Container(
              constraints: const BoxConstraints(minHeight: 28),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              child: Row(
                children: [
                  AgyFileIcon(uri, isDirectory: isDirectory),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: selected ? scheme.onSecondaryContainer : null,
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

  Widget _buildVcsSidebar(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final vcs = ctrl.vcsState;
    final canRunGitAction = _canRunGitAction(ctrl);
    return SliverPadding(
      padding: const EdgeInsets.all(8),
      sliver: SliverList.list(
        children: [
          if (vcs.currentRef.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Icon(
                    Icons.account_tree_rounded,
                    size: 16,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      vcs.currentRef,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelLarge
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                  Text(
                    '↑${vcs.commitsAhead} ↓${vcs.commitsBehind}',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          TextField(
            controller: _commitMsgCtrl,
            minLines: 1,
            maxLines: 2,
            decoration: agyFieldDecoration(
              context,
              hintText: 'Commit message…',
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: canRunGitAction ? () => _commit(ctrl) : null,
                  child: const Text('Commit'),
                ),
              ),
              const SizedBox(width: 6),
              IconButton(
                tooltip: 'Generate commit message',
                onPressed: canRunGitAction
                    ? () => _generateCommitMessage(ctrl)
                    : null,
                icon: const Icon(Icons.auto_awesome_rounded, size: 18),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            'Staged (${vcs.stagedChanges.length})',
            style: Theme.of(context).textTheme.labelMedium
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
          for (final c in vcs.stagedChanges)
            ListTile(
              dense: true,
              minTileHeight: 32,
              contentPadding: EdgeInsets.zero,
              title: Text(
                c.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              trailing: IconButton(
                iconSize: 16,
                tooltip: 'Unstage',
                onPressed: canRunGitAction ? () => ctrl.gitUnstage(c.path) : null,
                icon: const Icon(Icons.remove_rounded),
              ),
            ),
          const SizedBox(height: 8),
          Text(
            'Changes (${vcs.workingChanges.length})',
            style: Theme.of(context).textTheme.labelMedium
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
          for (final c in vcs.workingChanges)
            ListTile(
              dense: true,
              minTileHeight: 32,
              contentPadding: EdgeInsets.zero,
              title: Text(
                c.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              trailing: IconButton(
                iconSize: 16,
                tooltip: 'Stage',
                onPressed: canRunGitAction ? () => ctrl.gitStage(c.path) : null,
                icon: const Icon(Icons.add_rounded),
              ),
            ),
        ],
      ),
    );
  }
}

class _WorkspaceEditor extends StatelessWidget {
  const _WorkspaceEditor(this.ctrl, this.editorController);

  final AgyController ctrl;
  final TextEditingController editorController;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([ctrl.workspaceChanges, ctrl.settingsChanges]),
    builder: (context, _) => _buildEditor(context),
  );

  Widget _buildEditor(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fileUri = ctrl.openedFileUri;
    return Column(
      children: [
        _editorToolbar(context, fileUri),
        if (ctrl.openedFileReadOnlyEncoding)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text('Not UTF-8, editing disabled'),
          ),
        Expanded(
          child: fileUri == null
              ? Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(ExpressiveSpacing.large),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.description_outlined,
                          color: scheme.onSurfaceVariant,
                          size: 28,
                        ),
                        const SizedBox(height: ExpressiveSpacing.medium),
                        Text(
                          ctrl.settings.activeWorkspaceUri == null
                              ? 'Open a workspace folder to browse files and Git status'
                              : 'Choose a file in the explorer',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : ColoredBox(
                  color: scheme.surfaceContainerLowest,
                  child: Padding(
                    padding: const EdgeInsets.all(ExpressiveSpacing.medium),
                    child: TextField(
                      controller: editorController,
                      readOnly:
                          ctrl.openedFileReadOnlyEncoding ||
                          ctrl.openedFileKind == FilePreviewKind.binary ||
                          ctrl.openedFileKind == FilePreviewKind.image,
                      onChanged: ctrl.updateOpenedFileContent,
                      expands: true,
                      maxLines: null,
                      minLines: null,
                      textAlignVertical: TextAlignVertical.top,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontFamily: kCodeFontFamily,
                        fontSize: ctrl.settings.codeFontSize,
                        height: 1.45,
                      ),
                      decoration: const InputDecoration(
                        border: InputBorder.none,
                        contentPadding: EdgeInsets.zero,
                      ),
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  Widget _editorToolbar(BuildContext context, String? fileUri) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final filePath = fileUri == null ? null : fileUriToPath(fileUri);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(bottom: Divider.createBorderSide(context)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final labelSize = MediaQuery.textScalerOf(context).scale(14);
            final compact = constraints.maxWidth < 150 + labelSize * 11;
            final title = Row(
              children: [
                if (fileUri != null)
                  AgyFileIcon(fileUri)
                else
                  Icon(
                    Icons.description_outlined,
                    size: ExpressiveIconSize.inline,
                    color: scheme.onSurfaceVariant,
                  ),
                const SizedBox(width: ExpressiveSpacing.small),
                Expanded(
                  child: Tooltip(
                    message: filePath ?? '',
                    child: Text(
                      filePath == null
                          ? 'Select a file to view or edit'
                          : p.basename(filePath),
                      maxLines: compact ? 2 : 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                ),
              ],
            );
            final save = FilledButton.tonalIcon(
              onPressed: fileUri != null && ctrl.openedFileDirty
                  ? ctrl.saveOpenedFile
                  : null,
              icon: const Icon(Icons.save_outlined, size: 16),
              label: const Text('Save'),
            );
            final modified = ctrl.openedFileDirty
                ? Text(
                    'Modified',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.primary,
                    ),
                  )
                : null;
            if (compact) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  title,
                  const SizedBox(height: ExpressiveSpacing.extraSmall),
                  Wrap(
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: ExpressiveSpacing.small,
                    children: [?modified, save],
                  ),
                ],
              );
            }
            return Row(
              children: [
                Expanded(child: title),
                const SizedBox(width: ExpressiveSpacing.small),
                if (modified != null) ...[
                  modified,
                  const SizedBox(width: ExpressiveSpacing.small),
                ],
                save,
              ],
            );
          },
        ),
      ),
    );
  }
}
