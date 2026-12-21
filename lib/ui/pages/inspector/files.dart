import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/agy_search_field.dart';
import '../../widgets/chat_composer_shortcuts.dart';
import '../../widgets/code_syntax.dart';
import '../../widgets/file_icon.dart';
import '../../widgets/markdown_view.dart';

import 'navigation.dart';

typedef _FileTreeRow = ({WorkspaceEntry? entry, String directory, int depth});

class _WorkspaceFileTree extends ChangeNotifier {
  _WorkspaceFileTree(this.rootUri, this._generation);

  // The pane can be removed while the same workspace remains open.
  static final _trees = Expando<_WorkspaceFileTree>();
  static final _listeningControllers = Expando<bool>();
  static const _maxCollapsedDirectories = 32;
  static const _maxCollapsedEntries = 4096;

  static String? _workspaceRoot(AgyController ctrl) {
    final workspace = ctrl.settings.activeWorkspaceUri;
    return workspace != null && workspace.isNotEmpty
        ? workspace
        : ctrl.currentDirUri;
  }

  static _WorkspaceFileTree? forController(AgyController ctrl) {
    final root = _workspaceRoot(ctrl);
    if (root == null) {
      _trees[ctrl] = null;
      return null;
    }
    final cached = _trees[ctrl];
    if (cached != null && cached.isCurrent(ctrl)) return cached;
    if (_listeningControllers[ctrl] != true) {
      _listeningControllers[ctrl] = true;
      ctrl.cacheEvictionSignal.addListener(() => _trees[ctrl] = null);
    }
    return _trees[ctrl] = _WorkspaceFileTree(root, ctrl.workspaceGeneration);
  }

  final String rootUri;
  final int _generation;
  final _children = <String, List<WorkspaceEntry>>{};
  final _expanded = <String>{};
  final _requests = <String, Object>{};
  final _failed = <String>{};
  List<WorkspaceEntry>? _rowsRoot;
  List<_FileTreeRow>? _rows;
  bool refreshing = false;

  bool isCurrent(AgyController ctrl) =>
      identical(_trees[ctrl], this) &&
      ctrl.workspaceGeneration == _generation &&
      _workspaceRoot(ctrl) == rootUri;

  bool isExpanded(String uri) => _expanded.contains(uri);
  bool isLoading(String uri) => _requests.containsKey(uri);
  bool hasFailed(String uri) => _failed.contains(uri);

  bool needsRootLoad(AgyController ctrl) =>
      isCurrent(ctrl) &&
      !ctrl.isInTray &&
      ctrl.currentDirUri != rootUri &&
      ctrl.serverStatus.isRunning &&
      !_children.containsKey(rootUri) &&
      !hasFailed(rootUri) &&
      !isLoading(rootUri) &&
      !refreshing;

  List<_FileTreeRow> rows(AgyController ctrl) {
    final root = ctrl.currentDirUri == rootUri
        ? ctrl.dirEntries
        : _children[rootUri] ?? const <WorkspaceEntry>[];
    final cached = _rows;
    if (cached != null && identical(root, _rowsRoot)) return cached;
    final rows = <_FileTreeRow>[];
    final ancestors = <String>{rootUri};
    final visibleDirectories = <String>{rootUri};

    void addChildren(
      String directory,
      List<WorkspaceEntry> entries,
      int depth,
    ) {
      for (final entry in entries) {
        rows.add((entry: entry, directory: directory, depth: depth));
        if (!entry.isDirectory ||
            !isExpanded(entry.uri) ||
            !ancestors.add(entry.uri)) {
          continue;
        }
        visibleDirectories.add(entry.uri);
        final children = _children[entry.uri];
        if (children == null || children.isEmpty) {
          rows.add((entry: null, directory: entry.uri, depth: depth + 1));
        } else {
          addChildren(entry.uri, children, depth + 1);
        }
        ancestors.remove(entry.uri);
      }
    }

    addChildren(rootUri, root, 0);
    _pruneCollapsed(visibleDirectories);
    _rowsRoot = root;
    return _rows = rows;
  }

  void _pruneCollapsed(Set<String> visibleDirectories) {
    final collapsed = _children.keys
        .where((uri) => !visibleDirectories.contains(uri))
        .toList();
    var dirs = collapsed.length;
    var entries = collapsed.fold(
      0,
      (total, uri) => total + _children[uri]!.length,
    );
    for (final uri in collapsed) {
      if (dirs <= _maxCollapsedDirectories && entries <= _maxCollapsedEntries) {
        break;
      }
      entries -= _children.remove(uri)!.length;
      _expanded.remove(uri);
      dirs--;
    }
    _failed.removeWhere((uri) {
      if (visibleDirectories.contains(uri)) return false;
      _expanded.remove(uri);
      return true;
    });
  }

  void openEntry(AgyController ctrl, WorkspaceEntry entry) {
    if (!isCurrent(ctrl)) return;
    if (!entry.isDirectory) {
      ctrl.openFile(entry.uri);
      return;
    }
    _rows = null;
    if (!_expanded.remove(entry.uri)) {
      _expanded.add(entry.uri);
      final cached = _children.remove(entry.uri);
      if (cached != null) _children[entry.uri] = cached;
      load(ctrl, entry.uri);
    }
    rows(ctrl);
    notifyListeners();
  }

  Future<void> load(AgyController ctrl, String directory) async {
    if (!isCurrent(ctrl) ||
        ctrl.isInTray ||
        !ctrl.serverStatus.isRunning ||
        _children.containsKey(directory) ||
        isLoading(directory)) {
      return;
    }
    final request = Object();
    _requests[directory] = request;
    _failed.remove(directory);
    notifyListeners();
    try {
      final response = await ctrl.rpc('ReadDir', {
        'uri': directory,
        'userInitiated': true,
      });
      if (!isCurrent(ctrl) || _requests[directory] != request) return;
      _children[directory] =
          (response['entries'] as List? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(WorkspaceEntry.fromJson)
              .where((entry) => entry.uri.isNotEmpty && entry.uri != directory)
              .toList()
            ..sort((left, right) {
              if (left.isDirectory != right.isDirectory) {
                return left.isDirectory ? -1 : 1;
              }
              return left.name.toLowerCase().compareTo(
                right.name.toLowerCase(),
              );
            });
      _rows = null;
      rows(ctrl);
    } catch (error) {
      if (!isCurrent(ctrl) || _requests[directory] != request) return;
      reportCaughtError('WORKSPACE_TREE_READ_DIR', error, null, 'DEBUG');
      if (directory == rootUri || isExpanded(directory)) _failed.add(directory);
    } finally {
      if (_requests[directory] == request) {
        _requests.remove(directory);
        if (isCurrent(ctrl)) notifyListeners();
      }
    }
  }

  Future<void> refresh(AgyController ctrl) async {
    if (!isCurrent(ctrl) || !ctrl.serverStatus.isRunning || refreshing) return;
    _children.clear();
    _expanded.clear();
    _requests.clear();
    _failed.clear();
    _rows = null;
    _rowsRoot = null;
    refreshing = true;
    notifyListeners();
    try {
      await ctrl.loadDirectory(rootUri);
    } finally {
      refreshing = false;
      if (isCurrent(ctrl)) notifyListeners();
    }
  }
}

class InspectorFilesTab extends StatelessWidget {
  const InspectorFilesTab(this.ctrl, this.state, {super.key});

  static const _treeIndent = 14.0;

  final AgyController ctrl;
  final InspectorSession state;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      ctrl.workspaceChanges,
      ctrl.conversationChanges,
      ctrl.settingsChanges,
      ctrl.serverChanges,
      ctrl.cacheEvictionSignal,
      ctrl.trayMode,
    ]),
    builder: (context, _) {
      final tree = _WorkspaceFileTree.forController(ctrl);
      if (tree == null) return _buildContent(context, null);
      if (tree.needsRootLoad(ctrl)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted && tree.needsRootLoad(ctrl)) {
            tree.load(ctrl, tree.rootUri);
          }
        });
      }
      return ListenableBuilder(
        listenable: tree,
        builder: (context, _) => _buildContent(context, tree),
      );
    },
  );

  Widget _buildContent(BuildContext context, _WorkspaceFileTree? tree) {
    final scheme = Theme.of(context).colorScheme;
    final searchScope = state.currentFileSearchScope(ctrl);
    final searchRequest = state.workspaceSearchRequest;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _directoryToolbar(context, tree),
          const SizedBox(height: 4),
          _searchBar(context),
          const SizedBox(height: 4),
          if (state.workspaceGrepMode &&
              (state.grepSearching || state.grepHits.isNotEmpty)) ...[
            _grepResults(context, searchRequest, searchScope),
            Divider(height: 1, color: scheme.outlineVariant),
          ],
          _directoryEntries(context, tree),
          if (ctrl.openedFileUri != null) ...[
            Divider(
              height: 1,
              color: scheme.outlineVariant.withValues(alpha: 0.65),
            ),
            _editorPane(context),
          ],
        ],
      ),
    );
  }

  Widget _searchBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      spacing: 4,
      children: [
        Expanded(
          child: AgySearchField(
            controller: state.searchCtrl,
            focusNode: state.searchFocusNode,
            hintText: state.workspaceGrepMode
                ? 'Grep text across workspace…'
                : 'Search files…',
            icon: state.workspaceGrepMode
                ? Icons.manage_search_rounded
                : Icons.search_rounded,
            onChanged: (_) => state.updatePanel(state.resetWorkspaceSearch),
            onSubmitted: (q) => state.runWorkspaceSearch(ctrl, q),
          ),
        ),
        IconButton(
          tooltip: state.workspaceGrepMode
              ? 'Full-text grep mode (click for filename search)'
              : 'Filename search (click for full-text grep)',
          isSelected: state.workspaceGrepMode,
          onPressed: () => state.updatePanel(() {
            state.workspaceGrepMode = !state.workspaceGrepMode;
            state.resetWorkspaceSearch();
          }),
          icon: const Icon(Icons.text_snippet_outlined, size: 16),
          selectedIcon: Icon(
            Icons.text_snippet_rounded,
            size: 16,
            color: scheme.primary,
          ),
        ),
      ],
    );
  }

  Widget _grepResults(
    BuildContext context,
    int searchRequest,
    (AgyController, int, String?, String?) searchScope,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 150),
      child: state.grepSearching
          ? const Center(
              heightFactor: 1,
              child: Padding(
                padding: EdgeInsets.all(12),
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          : ListView.builder(
              shrinkWrap: true,
              itemCount: state.grepHits.length,
              itemBuilder: (context, idx) {
                final hit = state.grepHits[idx];
                return ListTile(
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                  leading: hit.isDefinition
                      ? Icon(
                          Icons.data_object_rounded,
                          size: 15,
                          color: scheme.primary,
                        )
                      : AgyFileIcon(hit.filePath, size: 15),
                  title: Text(
                    '${hit.relativePath}:${hit.lineNumber}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: Text(
                    hit.lineText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  onTap: () {
                    if (state.isCurrentWorkspaceSearch(
                      searchRequest,
                      searchScope,
                    )) {
                      ctrl.openFile(
                        '${pathToFileUri(hit.filePath)}#L${hit.lineNumber}',
                      );
                    }
                  },
                );
              },
            ),
    );
  }

  Widget _directoryToolbar(BuildContext context, _WorkspaceFileTree? tree) {
    final theme = Theme.of(context);
    final rootPath = tree == null ? '' : fileUriToPath(tree.rootUri);
    final name = p.basename(rootPath);
    return Row(
      spacing: 2,
      children: [
        const SizedBox(width: 4),
        if (tree != null)
          AgyFileIcon(rootPath, isDirectory: true, expanded: true),
        const SizedBox(width: 4),
        Expanded(
          child: Tooltip(
            message: tree == null ? 'Workspace' : rootPath,
            excludeFromSemantics: true,
            child: Text(
              name.isEmpty ? 'Workspace' : name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        if (ctrl.canNavigateFileBack || ctrl.canNavigateFileForward) ...[
          IconButton(
            tooltip: 'Previous file',
            iconSize: 16,
            onPressed: ctrl.canNavigateFileBack ? ctrl.navigateFileBack : null,
            icon: const Icon(Icons.arrow_back_rounded),
          ),
          IconButton(
            tooltip: 'Next file',
            iconSize: 16,
            onPressed: ctrl.canNavigateFileForward
                ? ctrl.navigateFileForward
                : null,
            icon: const Icon(Icons.arrow_forward_rounded),
          ),
        ],
        IconButton(
          tooltip: 'Refresh workspace files',
          iconSize: 16,
          onPressed:
              tree != null && ctrl.serverStatus.isRunning && !tree.refreshing
              ? () => tree.refresh(ctrl)
              : null,
          icon: const Icon(Icons.refresh_rounded),
        ),
        IconButton(
          tooltip: 'Open folder',
          iconSize: 16,
          onPressed: state.pickFolder,
          icon: const Icon(Icons.folder_open_outlined),
        ),
      ],
    );
  }

  Widget _directoryEntries(BuildContext context, _WorkspaceFileTree? tree) {
    final searchWorkspaceUri = state.workspaceGrepMode
        ? null
        : state.filenameSearchWorkspaceUri;
    return Expanded(
      flex: ctrl.openedFileUri == null ? 1 : 4,
      child:
          searchWorkspaceUri != null &&
              searchWorkspaceUri == ctrl.settings.activeWorkspaceUri
          ? state.buildFilenameSearchResults(ctrl, searchWorkspaceUri)
          : tree == null
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  'Open a folder to browse files',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : _workspaceTree(context, tree),
    );
  }

  Widget _workspaceTree(BuildContext context, _WorkspaceFileTree tree) {
    if (tree.refreshing ||
        tree.isLoading(tree.rootUri) ||
        tree.needsRootLoad(ctrl)) {
      return const Center(
        child: SizedBox.square(
          dimension: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    final rows = tree.rows(ctrl);
    if (rows.isEmpty) {
      return Center(child: _directoryStatus(context, tree, tree.rootUri));
    }
    return ListView.builder(
      key: PageStorageKey((tree.rootUri, tree._generation)),
      padding: const EdgeInsets.symmetric(vertical: 2),
      itemCount: rows.length,
      itemBuilder: (context, index) {
        final row = rows[index];
        final depth = row.depth.clamp(0, 12);
        final indent = _treeIndent * depth;
        final entry = row.entry;
        final item = entry == null
            ? Padding(
                padding: EdgeInsetsDirectional.fromSTEB(indent + 24, 4, 6, 4),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: _directoryStatus(context, tree, row.directory),
                ),
              )
            : _treeEntry(context, tree, entry, indent);
        if (depth == 0) return item;
        final guide = Theme.of(context).colorScheme.outlineVariant;
        return Stack(
          children: [
            item,
            for (var level = 0; level < depth; level++)
              PositionedDirectional(
                start: 12 + _treeIndent * level,
                top: 0,
                bottom: 0,
                width: 1,
                child: IgnorePointer(
                  child: ColoredBox(color: guide.withValues(alpha: 0.62)),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _directoryStatus(
    BuildContext context,
    _WorkspaceFileTree tree,
    String directory,
  ) {
    final theme = Theme.of(context);
    if (tree.hasFailed(directory)) {
      return TextButton(
        onPressed: () => tree.load(ctrl, directory),
        child: const Text('Could not load folder · Retry'),
      );
    }
    return Text(
      tree.isLoading(directory)
          ? 'Loading…'
          : !ctrl.serverStatus.isRunning
          ? 'Start language server to browse files'
          : 'No files in this folder',
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }

  Widget _treeEntry(
    BuildContext context,
    _WorkspaceFileTree tree,
    WorkspaceEntry entry,
    double indent,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selected = entry.uri == ctrl.openedFileUri;
    final expanded = entry.isDirectory && tree.isExpanded(entry.uri);
    void openEntry() {
      if (identical(state.controller, ctrl) &&
          state.activeTab == InspectorTab.files) {
        tree.openEntry(ctrl, entry);
      }
    }

    return Semantics(
      key: ValueKey(entry.uri),
      expanded: entry.isDirectory ? expanded : null,
      selected: selected,
      child: Tooltip(
        message: fileUriToPath(entry.uri),
        excludeFromSemantics: true,
        child: Material(
          color: selected ? scheme.secondaryContainer : Colors.transparent,
          borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: openEntry,
            onSecondaryTapUp: (details) => state.showFileContextMenu(
              context,
              entry,
              details.globalPosition,
              expanded: expanded,
              onOpen: openEntry,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 27),
              child: Padding(
                padding: EdgeInsetsDirectional.fromSTEB(indent + 5, 3, 6, 3),
                child: Row(
                  spacing: 5,
                  children: [
                    SizedBox.square(
                      dimension: 15,
                      child: entry.isDirectory
                          ? Icon(
                              expanded
                                  ? Icons.keyboard_arrow_down_rounded
                                  : Icons.keyboard_arrow_right_rounded,
                              size: 15,
                              color: selected
                                  ? scheme.onSecondaryContainer
                                  : scheme.onSurfaceVariant,
                            )
                          : null,
                    ),
                    AgyFileIcon(
                      entry.uri,
                      isDirectory: entry.isDirectory,
                      expanded: expanded,
                      size: 15,
                    ),
                    Expanded(
                      child: Text(
                        entry.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: selected
                              ? scheme.onSecondaryContainer
                              : scheme.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _editorPane(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Expanded(
      flex: 6,
      child: Column(
        children: [
          if (state.openFileTabs.length > 1) _fileTabs(context),
          _editorToolbar(context),
          if (ctrl.openedFileConflict != null)
            TextButton.icon(
              onPressed: () => state.compareFileConflict(ctrl),
              icon: const Icon(Icons.warning_amber_rounded, size: 16),
              label: const Text('File changed on disk · Compare'),
            ),
          if (state.fileFindOpen) _findBar(context),
          Expanded(
            child: Row(
              children: [
                Expanded(child: _fileContent(context)),
                if (state.splitFileUri != null &&
                    state.splitFileUri != ctrl.openedFileUri) ...[
                  VerticalDivider(
                    width: 1,
                    color: scheme.outlineVariant.withValues(alpha: 0.35),
                  ),
                  Expanded(child: _splitFile(context)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _fileTabs(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ColoredBox(
      color: scheme.surfaceContainerLow,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Row(
          spacing: 4,
          children: [
            for (var i = 0; i < state.openFileTabs.length; i++)
              Builder(
                builder: (context) {
                  final tabUri = state.openFileTabs[i];
                  final fileName = p.basename(fileUriToPath(tabUri));
                  final active = tabUri == ctrl.openedFileUri;
                  final dirty = ctrl.isFileDirty(tabUri);
                  final foreground = active
                      ? scheme.onSecondaryContainer
                      : scheme.onSurfaceVariant;
                  return Semantics(
                    selected: active,
                    child: Material(
                      color: active
                          ? scheme.secondaryContainer
                          : Colors.transparent,
                      borderRadius: ExpressiveShape.radius(
                        ExpressiveShape.small,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Row(
                        children: [
                          Tooltip(
                            message: fileUriToPath(tabUri),
                            excludeFromSemantics: true,
                            child: InkWell(
                              onTap: () => ctrl.openFile(tabUri),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 180,
                                  minHeight: 30,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.only(left: 8),
                                  child: Align(
                                    widthFactor: 1,
                                    heightFactor: 1,
                                    alignment: AlignmentDirectional.centerStart,
                                    child: Text(
                                      dirty ? '$fileName •' : fileName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: textTheme.labelSmall?.copyWith(
                                        color: foreground,
                                        fontWeight: active
                                            ? FontWeight.w600
                                            : null,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Close $fileName',
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                              width: 30,
                              height: 30,
                            ),
                            iconSize: 14,
                            color: foreground,
                            onPressed: () {
                              if (ctrl.isFileDirty(tabUri)) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      'Save changes before closing this tab.',
                                    ),
                                  ),
                                );
                                return;
                              }
                              state.updatePanel(
                                () => state.openFileTabs.remove(tabUri),
                              );
                              if (active && state.openFileTabs.isNotEmpty) {
                                ctrl.openFile(state.openFileTabs.last);
                              }
                            },
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _editorToolbar(BuildContext context) {
    final theme = Theme.of(context);
    final filePath = fileUriToPath(ctrl.openedFileUri!);
    final fileName = Tooltip(
      message: filePath,
      excludeFromSemantics: true,
      child: Text(
        p.basename(filePath),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelMedium?.copyWith(
          color: theme.colorScheme.onSurface,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
    final actions = _editorActions(context);
    return Container(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.60),
          ),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 320 ||
              MediaQuery.textScalerOf(context).scale(14) >= 21) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [fileName, actions],
            );
          }
          return Row(
            spacing: 8,
            children: [
              Expanded(child: fileName),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: constraints.maxWidth - 84,
                ),
                child: actions,
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _editorActions(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Wrap(
      alignment: WrapAlignment.end,
      spacing: 2,
      runSpacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (ctrl.openedFileKind == FilePreviewKind.markdown ||
            ctrl.openedFileKind == FilePreviewKind.notebook) ...[
          TextButton(
            onPressed: () =>
                state.updatePanel(() => state.previewMode = !state.previewMode),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: Text(
              state.previewMode
                  ? (ctrl.openedFileKind == FilePreviewKind.notebook
                        ? 'Raw JSON'
                        : 'Raw')
                  : 'Preview',
            ),
          ),
        ] else if (ctrl.openedFileKind == FilePreviewKind.text) ...[
          TextButton(
            onPressed: () => state.updatePanel(() {
              state.editMode = !state.editMode;
              if (state.editMode) state.ensureEditorSynced(ctrl);
            }),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: Text(state.editMode ? 'View' : 'Edit'),
          ),
        ],
        Tooltip(
          message: 'Quote selection or file in chat',
          child: IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: () {
              final filePath = fileUriToPath(ctrl.openedFileUri!);
              final content = state.editMode
                  ? state.editorCtrl.text
                  : ctrl.openedFileContent;
              final sel = state.editMode
                  ? state.editorCtrl.selection
                  : const TextSelection.collapsed(offset: -1);
              final selectedText =
                  (sel.isValid &&
                      !sel.isCollapsed &&
                      sel.start >= 0 &&
                      sel.end <= content.length)
                  ? content.substring(sel.start, sel.end).trim()
                  : '';
              final snippet = selectedText.isNotEmpty
                  ? '@$filePath\n```\n$selectedText\n```\n'
                  : '@$filePath ';
              ctrl.appendToChatDraft(snippet);
            },
            icon: const Icon(Icons.add_comment_outlined),
          ),
        ),
        Tooltip(
          message: 'Find & Replace in file',
          child: IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: () {
              if (state.fileFindOpen) {
                state.updatePanel(() => state.fileFindOpen = false);
              } else {
                state.openFileFind();
              }
            },
            icon: Icon(
              Icons.find_replace_rounded,
              color: state.fileFindOpen ? scheme.primary : null,
            ),
          ),
        ),
        Tooltip(
          message: 'Go to Definition',
          child: IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: () =>
                state.runSymbolLookup(context, ctrl, definitionsOnly: true),
            icon: const Icon(Icons.travel_explore_rounded),
          ),
        ),
        Tooltip(
          message: state.splitFileUri == null
              ? 'Pin file in split view'
              : 'Close split file view',
          child: IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: () => state.updatePanel(() {
              if (state.splitFileUri == null) {
                state.splitFileUri = ctrl.openedFileUri;
                state.splitFileContent = state.editMode
                    ? state.editorCtrl.text
                    : ctrl.openedFileContent;
              } else {
                state.splitFileUri = null;
                state.splitFileContent = '';
              }
            }),
            icon: Icon(
              Icons.vertical_split_outlined,
              color: state.splitFileUri != null ? scheme.primary : null,
            ),
          ),
        ),
        if (ctrl.openedFileDirty)
          FilledButton.tonal(
            onPressed: ctrl.savingOpenedFile ? null : ctrl.saveOpenedFile,
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            child: const Text('Save'),
          ),
      ],
    );
  }

  Widget _findBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final searchPattern = state.editorCtrl.searchPattern;
    return Container(
      color: scheme.surfaceContainerLow,
      padding: const EdgeInsets.fromLTRB(10, 4, 8, 6),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: state.findCtrl,
                  focusNode: state.findFocusNode,
                  style: Theme.of(context).textTheme.bodySmall,
                  onChanged: (v) {
                    state.editorCtrl.searchQuery = v;
                    state.updatePanel(() {});
                  },
                  decoration: const InputDecoration(
                    hintText: 'Find in file…',
                    isDense: true,
                    border: InputBorder.none,
                  ),
                ),
              ),
              if (searchPattern != null)
                Text(
                  '${searchPattern.allMatches(state.editMode ? state.editorCtrl.text : ctrl.openedFileContent).length} hits',
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              IconButton(
                tooltip: 'Close find and replace',
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: () {
                  state.findCtrl.clear();
                  state.editorCtrl.searchQuery = '';
                  state.updatePanel(() => state.fileFindOpen = false);
                },
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          if (state.editMode) _replaceBar(context),
        ],
      ),
    );
  }

  Widget _replaceBar(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Row(
      children: [
        Expanded(
          child: TextField(
            controller: state.replaceCtrl,
            style: Theme.of(context).textTheme.bodySmall,
            decoration: const InputDecoration(
              hintText: 'Replace with…',
              isDense: true,
              border: InputBorder.none,
            ),
          ),
        ),
        ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: (constraints.maxWidth - 64).clamp(0, double.infinity),
          ),
          child: Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton(
                onPressed: () => state.replaceInFile(all: false),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                child: const Text('Replace'),
              ),
              TextButton(
                onPressed: () => state.replaceInFile(all: true),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                child: const Text('All'),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _fileContent(BuildContext context) {
    return switch (ctrl.openedFileKind) {
      FilePreviewKind.image => state.buildImagePreview(
        context,
        fileUriToPath(ctrl.openedFileUri!),
        ctrl.openedFileSizeBytes,
      ),
      FilePreviewKind.binary => state.buildBinaryFileCard(
        context,
        fileUriToPath(ctrl.openedFileUri!),
        ctrl.openedFileSizeBytes,
      ),
      FilePreviewKind.markdown || FilePreviewKind.notebook
          when state.previewMode =>
        state.buildRichFilePreview(
          context,
          ctrl.openedFileUri!,
          ctrl.openedFileContent,
          ctrl.settings.codeFontSize,
        ),
      _ =>
        !state.editMode
            ? HighlightedCodeViewer(
                key: ValueKey(ctrl.openedFileUri),
                content: ctrl.openedFileContent,
                filePath: fileUriToPath(ctrl.openedFileUri!),
                fontSize: ctrl.settings.codeFontSize - 0.5,
                highlightStartLine: ctrl.openedFileHighlightStart,
                highlightEndLine: ctrl.openedFileHighlightEnd,
                addedLineNumbers: state.addedLinesForUri(
                  ctrl,
                  ctrl.openedFileUri!,
                ),
                onStartLineComment: () {
                  state.fileCommentTarget = ctrl.captureChatDraft();
                },
                onAddLineComment: (lineNo, comment) {
                  final fsPath = fileUriToPath(ctrl.openedFileUri!);
                  final note = '@$fsPath#L$lineNo $comment';
                  final added = ctrl.appendToChatDraft(
                    note,
                    target: state.fileCommentTarget,
                  );
                  if (added && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          'Added comment on line $lineNo to chat draft',
                        ),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  }
                },
              )
            : Focus(
                onKeyEvent: (node, event) {
                  if (event is! KeyDownEvent ||
                      state.activeTab != InspectorTab.files) {
                    return KeyEventResult.ignored;
                  }
                  final keyboard = HardwareKeyboard.instance;
                  if ((keyboard.isControlPressed && !keyboard.isAltPressed) ||
                      keyboard.isMetaPressed) {
                    if (event.logicalKey == LogicalKeyboardKey.keyS) {
                      ctrl.saveOpenedFile();
                      return KeyEventResult.handled;
                    }
                    if (event.logicalKey == LogicalKeyboardKey.keyF) {
                      state.openFileFind();
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  }
                  if (isImeComposing(state.editorCtrl.value)) {
                    return KeyEventResult.ignored;
                  }
                  if (event.logicalKey == LogicalKeyboardKey.tab) {
                    final before = state.editorCtrl.text;
                    if (keyboard.isShiftPressed) {
                      state.editorCtrl.outdent();
                    } else {
                      state.editorCtrl.insertTab();
                    }
                    if (state.editorCtrl.text != before) {
                      ctrl.updateOpenedFileContent(state.editorCtrl.text);
                    }
                    return KeyEventResult.handled;
                  }
                  if (event.logicalKey == LogicalKeyboardKey.enter ||
                      event.logicalKey == LogicalKeyboardKey.numpadEnter) {
                    final before = state.editorCtrl.text;
                    state.editorCtrl.insertNewlineWithAutoIndent();
                    if (state.editorCtrl.text != before) {
                      ctrl.updateOpenedFileContent(state.editorCtrl.text);
                    }
                    return KeyEventResult.handled;
                  }
                  final ch = event.character;
                  if (ch != null && state.editorCtrl.tryAutoClosePair(ch)) {
                    ctrl.updateOpenedFileContent(state.editorCtrl.text);
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: TextField(
                    controller: state.editorCtrl,
                    focusNode: state.editorFocusNode,
                    onChanged: ctrl.updateOpenedFileContent,
                    expands: true,
                    maxLines: null,
                    minLines: null,
                    textAlignVertical: TextAlignVertical.top,
                    style: TextStyle(
                      fontFamily: kCodeFontFamily,
                      fontSize: ctrl.settings.codeFontSize - 0.5,
                      height: 1.45,
                    ),
                    decoration: const InputDecoration(border: InputBorder.none),
                  ),
                ),
              ),
    };
  }

  Widget _splitFile(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          color: scheme.surfaceContainerLow,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  p.basename(fileUriToPath(state.splitFileUri!)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(fontFamily: kCodeFontFamily),
                ),
              ),
              InkWell(
                onTap: () => state.updatePanel(() {
                  state.splitFileUri = null;
                  state.splitFileContent = '';
                }),
                child: const Icon(Icons.close_rounded, size: 14),
              ),
            ],
          ),
        ),
        Expanded(
          child: HighlightedCodeViewer(
            content: state.splitFileContent,
            filePath: fileUriToPath(state.splitFileUri!),
            fontSize: ctrl.settings.codeFontSize - 0.5,
          ),
        ),
      ],
    );
  }
}

class NotebookCell extends StatelessWidget {
  const NotebookCell({
    super.key,
    required this.cell,
    required this.codeFontSize,
    required this.onOpenFile,
  });

  final Map<String, dynamic> cell;
  final double codeFontSize;
  final ValueChanged<String> onOpenFile;

  static final RegExp _ansiRe = RegExp(
    r'\x1B\[[0-?]*[ -/]*[@-~]|\x1B\][^\x07]*\x07',
  );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final type = cell['cell_type']?.toString() ?? 'code';
    final rawSrc = cell['source'];
    final src = rawSrc is List
        ? rawSrc.map((e) => e.toString()).join()
        : (rawSrc?.toString() ?? '');
    if (type == 'markdown') {
      return AgyMarkdownView(
        data: src,
        codeFontSize: codeFontSize,
        onOpenFile: onOpenFile,
      );
    }
    final execCount = cell['execution_count'];
    final outputs = cell['outputs'] as List<dynamic>? ?? const [];
    final outText = StringBuffer();
    final errText = StringBuffer();
    final outImages = <Uint8List>[];
    for (final o in outputs.whereType<Map<String, dynamic>>()) {
      if (o['output_type'] == 'error') {
        final ename = o['ename']?.toString() ?? 'Error';
        final evalue = o['evalue']?.toString() ?? '';
        errText.writeln('$ename: $evalue');
        final tb = o['traceback'] as List<dynamic>? ?? const [];
        for (final line in tb) {
          errText.writeln(line.toString().replaceAll(_ansiRe, ''));
        }
        continue;
      }
      final t = o['text'];
      if (t is List) {
        outText.write(t.map((e) => e.toString()).join());
      } else if (t is String) {
        outText.write(t);
      }
      final data = o['data'];
      if (data is Map) {
        final tp = data['text/plain'];
        if (tp != null) {
          outText.write(tp is List ? tp.join() : tp.toString());
        }
        final rawImg = data['image/png'] ?? data['image/jpeg'];
        if (rawImg != null) {
          final b64 = (rawImg is List ? rawImg.join() : rawImg.toString())
              .replaceAll(RegExp(r'\s+'), '');
          try {
            outImages.add(base64Decode(b64));
          } catch (e) {
            reportCaughtError('NOTEBOOK_IMAGE', e, null, 'DEBUG');
          }
        }
      }
    }
    return ExpressiveCard(
      color: scheme.surfaceContainerLow,
      corner: ExpressiveShape.medium,
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'In [${execCount ?? ' '}]',
            style: textTheme.labelSmall?.copyWith(
              color: scheme.primary,
              fontFamily: kCodeFontFamily,
            ),
          ),
          const SizedBox(height: 4),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SelectableText.rich(
              highlightCodeBlock(
                src.trimRight(),
                brightness: Theme.of(context).brightness,
                language: 'python',
                baseStyle: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: codeFontSize - 0.5,
                  height: 1.4,
                ),
              ),
            ),
          ),
          if (outText.isNotEmpty ||
              errText.isNotEmpty ||
              outImages.isNotEmpty) ...[
            Divider(
              height: 16,
              color: scheme.outlineVariant.withValues(alpha: 0.35),
            ),
            if (outText.isNotEmpty)
              SelectableText(
                outText.toString().trimRight(),
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: codeFontSize - 1,
                  color: scheme.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            if (errText.isNotEmpty)
              SelectableText(
                errText.toString().trimRight(),
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: codeFontSize - 1,
                  color: scheme.error,
                  height: 1.35,
                ),
              ),
            for (final bytes in outImages)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    cacheWidth: boundedImageCachePxForDpr(
                      960,
                      MediaQuery.devicePixelRatioOf(context),
                    ),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
