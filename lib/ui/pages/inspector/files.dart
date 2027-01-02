import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/agy_search_field.dart';
import '../../widgets/chat_composer_shortcuts.dart';
import '../../widgets/code_syntax.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../../widgets/file_icon.dart';

import 'navigation.dart';

/// Test hook allowing per-directory non-recursive file watching (the Linux
/// behavior where `Directory.watch(recursive: true)` is unavailable) to be
/// exercised on any host platform.
@visibleForTesting
bool? debugForcePerDirectoryFileWatch;

/// Test hook to inspect the number of active filesystem watch subscriptions
/// held by the current workspace tree.
@visibleForTesting
int debugWorkspaceTreeWatchCount(AgyController ctrl) =>
    _WorkspaceFileTree.activeWatchCount(ctrl);

/// Test hook to inject a synthetic directory change into the active workspace
/// tree watcher without relying on OS event latency.
@visibleForTesting
void debugDispatchWorkspaceDirChanged(
  AgyController ctrl,
  String dirPath, {
  bool flushImmediately = false,
}) => _WorkspaceFileTree.dispatchTestDirChange(
  ctrl,
  dirPath,
  flushImmediately: flushImmediately,
);

typedef _FileTreeRow = ({WorkspaceEntry? entry, String directory, int depth});

class _WorkspaceFileTree extends ChangeNotifier {
  _WorkspaceFileTree(
    this.rootUri,
    this._generation, {
    this.cloudConversationId,
  });

  // The pane can be removed while the same workspace remains open.
  static final _trees = Expando<_WorkspaceFileTree>();
  static final _listeningControllers = Expando<bool>();
  static const _maxCollapsedDirectories = 32;
  static const _maxCollapsedEntries = 4096;

  static String? _cloudConversationId(AgyController ctrl) {
    if (!ctrl.activeIsCloud) return null;
    final id = ctrl.activeCascadeId?.trim();
    return (id != null && id.isNotEmpty) ? id : null;
  }

  static String? _workspaceRoot(AgyController ctrl) {
    if (ctrl.activeIsCloud) {
      final cloudId = _cloudConversationId(ctrl);
      if (cloudId == null) return null;
      final summaryUris = ctrl.activeConversationSummary?.workspaceUris;
      if (summaryUris != null) {
        for (final uri in summaryUris) {
          final trimmed = uri.trim();
          if (trimmed.isNotEmpty) {
            return trimmed.startsWith('file://')
                ? trimmed
                : pathToFileUri(trimmed);
          }
        }
      }
      return 'file:///home/antigravity';
    }
    final workspace = ctrl.settings.activeWorkspaceUri;
    return workspace != null && workspace.isNotEmpty
        ? workspace
        : ctrl.currentDirUri;
  }

  static void _evict(AgyController ctrl) {
    final previous = _trees[ctrl];
    if (previous == null) return;
    _trees[ctrl] = null;
    previous._evictAndDispose();
  }

  static _WorkspaceFileTree? forController(AgyController ctrl) {
    final root = _workspaceRoot(ctrl);
    if (root == null) {
      _evict(ctrl);
      return null;
    }
    final cached = _trees[ctrl];
    if (cached != null && cached.isCurrent(ctrl)) return cached;
    _evict(ctrl);
    if (_listeningControllers[ctrl] != true) {
      _listeningControllers[ctrl] = true;
      ctrl.cacheEvictionSignal.addListener(() => _evict(ctrl));
    }
    return _trees[ctrl] = _WorkspaceFileTree(
      root,
      ctrl.workspaceGeneration,
      cloudConversationId: _cloudConversationId(ctrl),
    );
  }

  static int activeWatchCount(AgyController ctrl) =>
      _trees[ctrl]?._watches.length ?? 0;

  static void dispatchTestDirChange(
    AgyController ctrl,
    String dirPath, {
    bool flushImmediately = false,
  }) {
    final tree = _trees[ctrl];
    if (tree == null || tree._disposed) return;
    tree._pendingChangedDirs.add(_normalizePath(dirPath));
    if (flushImmediately) {
      tree._watchDebounce?.cancel();
      tree._watchDebounce = null;
      tree._applyFsChanges(ctrl);
    } else {
      tree._schedulePendingFsChanges(
        ctrl,
        delay: const Duration(milliseconds: 400),
      );
    }
  }

  final String rootUri;
  final int _generation;
  final String? cloudConversationId;
  final _children = <String, List<WorkspaceEntry>>{};
  final _expanded = <String>{};
  final _requests = <String, Object>{};
  final _failed = <String>{};
  List<WorkspaceEntry>? _rowsRoot;
  List<_FileTreeRow>? _rows;
  bool refreshing = false;
  bool _rootLoadInFlight = false;
  bool _disposed = false;
  bool _watching = false;
  int _watchEpoch = 0;
  final Map<String, StreamSubscription<FileSystemEvent>> _watches = {};
  final Set<String> _startingWatchKeys = {};
  Timer? _watchDebounce;
  final _pendingChangedDirs = <String>{};

  static bool get _usePerDirectoryWatch =>
      debugForcePerDirectoryFileWatch ?? Platform.isLinux;

  static String _normalizePath(String path) {
    final normalized = p.normalize(path);
    return Platform.isWindows || Platform.isMacOS
        ? normalized.toLowerCase()
        : normalized;
  }

  /// Watches a local workspace root (and each expanded directory on Linux,
  /// where recursive watching is unsupported) so created, deleted and renamed
  /// entries appear without the manual Refresh button. Remote (SSH/Cloud)
  /// roots keep the manual refresh because the client has no local FS view.
  void ensureWatching(AgyController ctrl) {
    if (_disposed || !isCurrent(ctrl)) return;
    if (ctrl.activeRemote != null ||
        ctrl.isCloudMode ||
        !rootUri.startsWith('file:')) {
      stopWatching();
      return;
    }
    _watching = true;
    _syncWatches(ctrl);
  }

  void _syncWatches(AgyController ctrl) {
    if (!_watching || _disposed || !isCurrent(ctrl)) return;
    if (ctrl.activeRemote != null ||
        ctrl.isCloudMode ||
        !rootUri.startsWith('file:')) {
      stopWatching();
      return;
    }
    final desired = <String, String>{};
    void addUri(String uri) {
      if (!uri.startsWith('file:')) return;
      final String dirPath;
      try {
        dirPath = fileUriToPath(uri);
      } catch (_) {
        return;
      }
      if (dirPath.isEmpty) return;
      desired[_normalizePath(dirPath)] = dirPath;
    }

    addUri(rootUri);
    if (_usePerDirectoryWatch) {
      for (final uri in _expanded) {
        addUri(uri);
      }
    }

    for (final key in _watches.keys.toList()) {
      if (!desired.containsKey(key)) {
        unawaited(_watches.remove(key)?.cancel());
      }
    }
    _startingWatchKeys.removeWhere((key) => !desired.containsKey(key));

    final epoch = _watchEpoch;
    final recursive = !_usePerDirectoryWatch;
    for (final entry in desired.entries) {
      if (_watches.containsKey(entry.key) ||
          _startingWatchKeys.contains(entry.key)) {
        continue;
      }
      _startingWatchKeys.add(entry.key);
      unawaited(
        _startWatchForPath(
          ctrl,
          key: entry.key,
          dirPath: entry.value,
          recursive: recursive,
          epoch: epoch,
        ),
      );
    }
  }

  Future<void> _startWatchForPath(
    AgyController ctrl, {
    required String key,
    required String dirPath,
    required bool recursive,
    required int epoch,
  }) async {
    try {
      final dir = Directory(dirPath);
      final exists = await dir.exists();
      if (!exists ||
          _disposed ||
          !_watching ||
          epoch != _watchEpoch ||
          !_startingWatchKeys.contains(key) ||
          _watches.containsKey(key) ||
          !isCurrent(ctrl)) {
        return;
      }
      _watches[key] = dir
          .watch(recursive: recursive)
          .listen(
            (event) => _onFsEvent(ctrl, event),
            onError: (Object error, StackTrace stack) {
              reportCaughtError('WORKSPACE_TREE_WATCH', error, stack, 'DEBUG');
              unawaited(_watches.remove(key)?.cancel());
            },
            cancelOnError: true,
          );
    } on FileSystemException catch (error, stack) {
      reportCaughtError('WORKSPACE_TREE_WATCH', error, stack, 'DEBUG');
    } finally {
      _startingWatchKeys.remove(key);
    }
  }

  void stopWatching() {
    _stopWatching();
  }

  void _stopWatching() {
    _watching = false;
    _watchEpoch++;
    _watchDebounce?.cancel();
    _watchDebounce = null;
    _pendingChangedDirs.clear();
    _startingWatchKeys.clear();
    for (final sub in _watches.values) {
      unawaited(sub.cancel());
    }
    _watches.clear();
  }

  void _onFsEvent(AgyController ctrl, FileSystemEvent event) {
    if (_disposed) return;
    // Content edits do not change the tree; only structure changes matter.
    if (event is FileSystemModifyEvent) return;
    final segments = p.split(event.path);
    if (segments.contains('.git')) return;
    _pendingChangedDirs.add(_normalizePath(p.dirname(event.path)));
    if (event is FileSystemMoveEvent && event.destination != null) {
      _pendingChangedDirs.add(
        _normalizePath(p.dirname(event.destination!)),
      );
    }
    _schedulePendingFsChanges(ctrl, delay: const Duration(milliseconds: 400));
  }

  void _schedulePendingFsChanges(
    AgyController ctrl, {
    Duration delay = Duration.zero,
  }) {
    if (_disposed || _pendingChangedDirs.isEmpty) return;
    _watchDebounce?.cancel();
    _watchDebounce = Timer(delay, () {
      _watchDebounce = null;
      _applyFsChanges(ctrl);
    });
  }

  void _applyFsChanges(AgyController ctrl) {
    if (_disposed || !isCurrent(ctrl)) {
      _pendingChangedDirs.clear();
      return;
    }
    if (refreshing) {
      // Preserve pending changes until refresh() completes.
      return;
    }
    final changed = Set<String>.of(_pendingChangedDirs);
    _pendingChangedDirs.clear();
    final trackedUris = <String>{
      rootUri,
      ..._children.keys,
      ..._expanded,
      ..._requests.keys,
    };
    for (final uri in trackedUris) {
      final String path;
      try {
        path = _normalizePath(fileUriToPath(uri));
      } catch (_) {
        continue;
      }
      if (!changed.contains(path)) continue;
      if (uri == rootUri && ctrl.currentDirUri == rootUri) {
        if (isLoading(rootUri) || _rootLoadInFlight) {
          _pendingChangedDirs.add(path);
        } else {
          unawaited(_reloadRoot(ctrl));
        }
      } else if (_children.containsKey(uri) ||
          _expanded.contains(uri) ||
          isLoading(uri)) {
        if (isLoading(uri)) {
          _pendingChangedDirs.add(path);
        } else {
          unawaited(load(ctrl, uri, force: true));
        }
      }
    }
  }

  Future<void> _reloadRoot(AgyController ctrl) async {
    if (_rootLoadInFlight || _disposed || !isCurrent(ctrl)) return;
    _rootLoadInFlight = true;
    try {
      if (cloudConversationId != null) {
        await load(ctrl, rootUri, force: true);
      } else {
        await ctrl.loadDirectory(rootUri);
      }
    } finally {
      _rootLoadInFlight = false;
      if (!_disposed && isCurrent(ctrl) && _pendingChangedDirs.isNotEmpty) {
        _schedulePendingFsChanges(ctrl);
      }
    }
  }

  void _clear() {
    _children.clear();
    _expanded.clear();
    _requests.clear();
    _failed.clear();
    _rows = null;
    _rowsRoot = null;
  }

  void _evictAndDispose() {
    _stopWatching();
    _clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed) dispose();
    });
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _stopWatching();
    _clear();
    super.dispose();
  }

  bool isCurrent(AgyController ctrl) =>
      identical(_trees[ctrl], this) &&
      ctrl.workspaceGeneration == _generation &&
      cloudConversationId == _cloudConversationId(ctrl) &&
      _workspaceRoot(ctrl) == rootUri;

  bool isExpanded(String uri) => _expanded.contains(uri);
  bool isLoading(String uri) => _requests.containsKey(uri);
  bool hasFailed(String uri) => _failed.contains(uri);

  bool needsRootLoad(AgyController ctrl) =>
      isCurrent(ctrl) &&
      !ctrl.isInTray &&
      (cloudConversationId != null || ctrl.currentDirUri != rootUri) &&
      ctrl.serverStatus.isRunning &&
      !_children.containsKey(rootUri) &&
      !hasFailed(rootUri) &&
      !isLoading(rootUri) &&
      !refreshing;

  List<_FileTreeRow> rows(AgyController ctrl) {
    final root = cloudConversationId == null && ctrl.currentDirUri == rootUri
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
      // Linux watches expanded directories individually. Once a directory
      // was collapsed its cached children may be stale, so keep them visible
      // while refreshing instead of trusting a cache from an unwatched period.
      final refreshUnwatched =
          _usePerDirectoryWatch &&
          ctrl.activeRemote == null &&
          !ctrl.isCloudMode &&
          cloudConversationId == null &&
          entry.uri.startsWith('file:');
      if (refreshUnwatched && isLoading(entry.uri)) {
        // A previous expansion may still have a ReadDir in flight. Its
        // response could predate changes during collapse; queue a new read.
        _pendingChangedDirs.add(_normalizePath(fileUriToPath(entry.uri)));
      }
      unawaited(load(ctrl, entry.uri, force: refreshUnwatched));
    }
    _syncWatches(ctrl);
    rows(ctrl);
    notifyListeners();
  }

  Future<void> load(
    AgyController ctrl,
    String directory, {
    bool force = false,
  }) async {
    if (!isCurrent(ctrl) ||
        ctrl.isInTray ||
        !ctrl.serverStatus.isRunning ||
        (!force && _children.containsKey(directory)) ||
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
        'conversationId': ?cloudConversationId,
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
        if (isCurrent(ctrl)) {
          notifyListeners();
          if (_pendingChangedDirs.isNotEmpty) {
            _schedulePendingFsChanges(ctrl);
          }
        }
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
    _syncWatches(ctrl);
    notifyListeners();
    try {
      if (cloudConversationId != null) {
        await load(ctrl, rootUri, force: true);
      } else {
        await ctrl.loadDirectory(rootUri);
      }
    } finally {
      refreshing = false;
      if (isCurrent(ctrl)) {
        notifyListeners();
        if (_pendingChangedDirs.isNotEmpty) {
          _schedulePendingFsChanges(ctrl);
        }
      }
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
        builder: (context, _) => _TreeWatchScope(
          tree: tree,
          ctrl: ctrl,
          child: _buildContent(context, tree),
        ),
      );
    },
  );

  Widget _buildContent(BuildContext context, _WorkspaceFileTree? tree) {
    final scheme = Theme.of(context).colorScheme;
    final searchScope = state.currentFileSearchScope(ctrl);
    final searchRequest = state.workspaceSearchRequest;
    final artifacts = _collectArtifacts();

    void focusQuickOpen() {
      if (!state.showFilesSidebar ||
          !state.showFilesSidebarNarrow ||
          !state.filesWorkspaceExpanded) {
        state.updatePanel(() {
          state.showFilesSidebar = true;
          state.showFilesSidebarNarrow = true;
          state.filesWorkspaceExpanded = true;
        });
      }
      if (state.workspaceGrepMode) {
        state.updatePanel(() {
          state.workspaceGrepMode = false;
          state.resetWorkspaceSearch();
        });
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (state.mounted) state.searchFocusNode.requestFocus();
      });
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyP, control: true):
            focusQuickOpen,
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 480;
          final hasOpenedFile = ctrl.openedFileUri != null;
          final showNarrowSidebar =
              state.showFilesSidebarNarrow || state.searchFocusNode.hasFocus;

          final sidebar = KeyedSubtree(
            key: state.filesSidebarKey,
            child: _buildFilesSidebar(
              context,
              tree: tree,
              artifacts: artifacts,
              searchRequest: searchRequest,
              searchScope: searchScope,
            ),
          );

          final mainArea = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (state.openFileTabs.length > 1) _fileTabs(context),
              Expanded(
                child: hasOpenedFile
                    ? _editorPaneBody(
                        context,
                        showSidebarToggle: true,
                        isWideLayout: wide,
                      )
                    : _emptyEditorCenter(
                        context,
                        tree: tree,
                        onOpenFileShortcut: focusQuickOpen,
                      ),
              ),
            ],
          );

          if (wide) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: mainArea),
                if (state.showFilesSidebar) ...[
                  VerticalDivider(
                    width: 1,
                    thickness: 1,
                    color: scheme.outlineVariant.withValues(alpha: 0.45),
                  ),
                  SizedBox(width: 224, child: sidebar),
                ],
              ],
            );
          }

          if (!hasOpenedFile) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (state.openFileTabs.length > 1) _fileTabs(context),
                Expanded(child: sidebar),
              ],
            );
          }

          if (!showNarrowSidebar) {
            return mainArea;
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(flex: 4, child: sidebar),
              Divider(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.55),
              ),
              Expanded(flex: 6, child: mainArea),
            ],
          );
        },
      ),
    );
  }

  List<ChatStep> _collectArtifacts() {
    final seen = <String>{};
    final out = <ChatStep>[];
    for (final s in ctrl.activeSteps.reversed) {
      final uri = s.fileUri;
      if (!s.isArtifact || uri == null || uri.isEmpty) continue;
      final key = reviewPathKey(fileUriToPath(uri));
      if (seen.add(key)) out.add(s);
    }
    return out;
  }

  Widget _emptyEditorCenter(
    BuildContext context, {
    required _WorkspaceFileTree? tree,
    required VoidCallback onOpenFileShortcut,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Symbols.description_rounded,
              size: 28,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
            ),
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              onPressed: tree != null ? onOpenFileShortcut : state.pickFolder,
              icon: Icon(
                tree != null ? Symbols.search_rounded : Symbols.folder_open_rounded,
                size: 16,
              ),
              label: Text(
                tree != null
                    ? context.tr('Open File (Ctrl+P)')
                    : context.tr('Open folder'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFilesSidebar(
    BuildContext context, {
    required _WorkspaceFileTree? tree,
    required List<ChatStep> artifacts,
    required int searchRequest,
    required (AgyController, int, String?, String?) searchScope,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 4, 6, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (artifacts.isNotEmpty) ...[
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => state.updatePanel(
                () => state.filesArtifactsExpanded =
                    !state.filesArtifactsExpanded,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                child: Row(
                  children: [
                    Icon(
                      state.filesArtifactsExpanded
                          ? Symbols.keyboard_arrow_down_rounded
                          : Symbols.keyboard_arrow_right_rounded,
                      size: 15,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        context.tr('Artifacts'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      '${artifacts.length}',
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (state.filesArtifactsExpanded)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 130),
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: artifacts.length,
                  itemBuilder: (context, idx) {
                    final art = artifacts[idx];
                    final uri = art.fileUri!;
                    final selected = uri == ctrl.openedFileUri;
                    return Material(
                      color: selected
                          ? scheme.secondaryContainer
                          : Colors.transparent,
                      borderRadius: ExpressiveShape.radius(
                        ExpressiveShape.small,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () => ctrl.openFile(uri),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          child: Row(
                            spacing: 6,
                            children: [
                              AgyFileIcon(uri, size: 14),
                              Expanded(
                                child: Text(
                                  art.text.isNotEmpty
                                      ? art.text
                                      : p.basename(fileUriToPath(uri)),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.bodySmall?.copyWith(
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
                    );
                  },
                ),
              ),
            Divider(
              height: 10,
              color: scheme.outlineVariant.withValues(alpha: 0.45),
            ),
          ],
          _directoryToolbar(context, tree),
          if (state.filesWorkspaceExpanded) ...[
            const SizedBox(height: 4),
            _searchBar(context),
            const SizedBox(height: 4),
            if (state.workspaceGrepMode &&
                (state.grepSearching || state.grepHits.isNotEmpty)) ...[
              _grepResults(context, searchRequest, searchScope),
              Divider(height: 1, color: scheme.outlineVariant),
            ],
            _directoryEntries(context, tree),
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
                ? context.tr('Grep text across workspace…')
                : context.tr('Filter files…'),
            icon: state.workspaceGrepMode
                ? Symbols.manage_search_rounded
                : Symbols.search_rounded,
            onChanged: (_) => state.updatePanel(state.resetWorkspaceSearch),
            onSubmitted: (q) => state.runWorkspaceSearch(ctrl, q),
          ),
        ),
        IconButton(
          tooltip: state.workspaceGrepMode
              ? context.tr('Full-text grep mode (click for filename search)')
              : context.tr('Filename search (click for full-text grep)'),
          isSelected: state.workspaceGrepMode,
          onPressed: () => state.updatePanel(() {
            state.workspaceGrepMode = !state.workspaceGrepMode;
            state.resetWorkspaceSearch();
          }),
          icon: const Icon(Symbols.text_snippet_rounded, size: 16),
          selectedIcon: Icon(
            Symbols.text_snippet_rounded,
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
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    padding: EdgeInsets.zero,
                  ),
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
                          Symbols.data_object_rounded,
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
    final compactIconStyle = IconButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      minimumSize: const Size(24, 24),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    return Row(
      spacing: 2,
      children: [
        Expanded(
          child: InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: () => state.updatePanel(
              () => state.filesWorkspaceExpanded =
                  !state.filesWorkspaceExpanded,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Row(
                children: [
                  Icon(
                    state.filesWorkspaceExpanded
                        ? Symbols.keyboard_arrow_down_rounded
                        : Symbols.keyboard_arrow_right_rounded,
                    size: 15,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 2),
                  Expanded(
                    child: Tooltip(
                      message: tree == null ? context.tr('Workspace') : rootPath,
                      excludeFromSemantics: true,
                      child: Text(
                        name.isEmpty ? context.tr('Workspace') : name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: theme.colorScheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (ctrl.canNavigateFileBack || ctrl.canNavigateFileForward) ...[
          IconButton(
            tooltip: context.tr('Previous file'),
            iconSize: 15,
            style: compactIconStyle,
            onPressed: ctrl.canNavigateFileBack ? ctrl.navigateFileBack : null,
            icon: const Icon(Symbols.arrow_back_rounded),
          ),
          IconButton(
            tooltip: context.tr('Next file'),
            iconSize: 15,
            style: compactIconStyle,
            onPressed: ctrl.canNavigateFileForward
                ? ctrl.navigateFileForward
                : null,
            icon: const Icon(Symbols.arrow_forward_rounded),
          ),
        ],
        IconButton(
          tooltip: context.tr('Refresh workspace files'),
          iconSize: 15,
          style: compactIconStyle,
          onPressed:
              tree != null && ctrl.serverStatus.isRunning && !tree.refreshing
              ? () => tree.refresh(ctrl)
              : null,
          icon: const Icon(Symbols.refresh_rounded),
        ),
        if (!ctrl.activeIsCloud)
          IconButton(
            tooltip: context.tr('Open folder'),
            iconSize: 15,
            style: compactIconStyle,
            onPressed: state.pickFolder,
            icon: const Icon(Symbols.folder_open_rounded),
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
              searchWorkspaceUri == ctrl.activeVcsWorkspaceUri
          ? state.buildFilenameSearchResults(ctrl, searchWorkspaceUri)
          : tree == null
          ? Center(
              child: Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  context.tr('Open a folder to browse files'),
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
          child: CircularProgressIndicator(
            strokeWidth: 2,
            padding: EdgeInsets.zero,
          ),
        ),
      );
    }
    final allRows = tree.rows(ctrl);
    final localFilter = state.workspaceGrepMode
        ? ''
        : state.searchCtrl.text.trim().toLowerCase();
    final rows = localFilter.isEmpty
        ? allRows
        : allRows
              .where(
                (r) =>
                    r.entry != null &&
                    r.entry!.name.toLowerCase().contains(localFilter),
              )
              .toList();
    if (rows.isEmpty) {
      if (localFilter.isNotEmpty) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              context.tr('No matching files'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        );
      }
      return Center(child: _directoryStatus(context, tree, tree.rootUri));
    }
    return SmoothScroll(
      builder: (context, treeScrollCtrl) => ListView.builder(
        key: PageStorageKey((tree.rootUri, tree._generation)),
        controller: treeScrollCtrl,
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
      ),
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
        child: Text(context.tr('Could not load folder · Retry')),
      );
    }
    return Text(
      tree.isLoading(directory)
          ? context.tr('Loading…')
          : !ctrl.serverStatus.isRunning
          ? context.tr('Start language server to browse files')
          : context.tr('No files in this folder'),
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
                                  ? Symbols.keyboard_arrow_down_rounded
                                  : Symbols.keyboard_arrow_right_rounded,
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

  Widget _editorPaneBody(
    BuildContext context, {
    required bool showSidebarToggle,
    required bool isWideLayout,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        _editorToolbar(
          context,
          showSidebarToggle: showSidebarToggle,
          isWideLayout: isWideLayout,
        ),
        if (ctrl.openedFileReadOnlyEncoding)
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text(context.tr('Not UTF-8, editing disabled')),
          ),
        if (ctrl.openedFileConflict != null)
          TextButton.icon(
            onPressed: () => state.compareFileConflict(ctrl),
            icon: const Icon(Symbols.warning_rounded, size: 16),
            label: Text(context.tr('File changed on disk · Compare')),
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
    );
  }

  Future<bool> _confirmDiscardEditorChanges(
    BuildContext context,
    String uri,
  ) async {
    final generation = ctrl.workspaceGeneration;
    final request = ctrl.fileOpenRequest;
    final revision = ctrl.fileEditRevision(uri);
    final fileName = p.basename(fileUriToPath(uri));
    final confirmed = await showManagedDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(dialog.tr('Discard editor changes in {0}?', [fileName])),
        content: Text(dialog.tr('Your unsaved edits will be lost.')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(dialog.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(dialog.tr('Discard')),
          ),
        ],
      ),
    );
    if (confirmed != true ||
        !context.mounted ||
        state.activeTab != InspectorTab.files ||
        !identical(state.controller, ctrl) ||
        ctrl.workspaceGeneration != generation ||
        ctrl.fileOpenRequest != request ||
        ctrl.fileEditRevision(uri) != revision) {
      return false;
    }
    return ctrl.discardFileEdits(uri);
  }

  Future<void> _closeFileTab(BuildContext context, String uri) async {
    final dirty = ctrl.isFileDirty(uri);
    if (dirty && !await _confirmDiscardEditorChanges(context, uri)) return;
    if (!context.mounted ||
        state.activeTab != InspectorTab.files ||
        !identical(state.controller, ctrl) ||
        ctrl.isFileDirty(uri)) {
      return;
    }
    state.updatePanel(() {
      state.openFileTabs.remove(uri);
      if (state.splitFileUri == uri) {
        state.splitFileUri = null;
        state.splitFileContent = '';
      }
    });
    if (ctrl.openedFileUri == uri) {
      if (state.openFileTabs.isNotEmpty) {
        await ctrl.openFile(state.openFileTabs.last);
      } else {
        state.updatePanel(() {
          state.editMode = false;
          state.fileFindOpen = false;
        });
        ctrl.closeOpenedFile();
      }
    }
  }

  bool get _editing => state.editMode && !ctrl.openedFileReadOnly;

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
                            tooltip: context.tr('Close {0}', [fileName]),
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                              width: 30,
                              height: 30,
                            ),
                            iconSize: 14,
                            color: foreground,
                            onPressed: () => _closeFileTab(context, tabUri),
                            icon: const Icon(Symbols.close_rounded),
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

  Widget _editorToolbar(
    BuildContext context, {
    bool showSidebarToggle = false,
    bool isWideLayout = true,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final openedUri = ctrl.openedFileUri!;
    final filePath = fileUriToPath(openedUri);
    final baseName = p.basename(filePath);
    final hasTabStrip = state.openFileTabs.length > 1;
    final parentDir = state.relativeDirFor(openedUri, ctrl);

    final Widget titleLabel;
    if (hasTabStrip) {
      // Active filename + close button already live in _fileTabs above; avoid
      // repeating the basename in the toolbar.
      titleLabel = parentDir.isEmpty
          ? const SizedBox.shrink()
          : Tooltip(
              message: filePath,
              excludeFromSemantics: true,
              child: Text(
                parentDir,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            );
    } else {
      titleLabel = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AgyFileIcon(filePath, size: 15),
          const SizedBox(width: 5),
          Flexible(
            child: Tooltip(
              message: filePath,
              excludeFromSemantics: true,
              child: Text(
                ctrl.openedFileDirty ? '$baseName •' : baseName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: scheme.onSurface,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: context.tr('Close {0}', [baseName]),
            style: IconButton.styleFrom(
              minimumSize: const Size.square(26),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
            iconSize: 15,
            color: scheme.onSurfaceVariant,
            onPressed: () => _closeFileTab(context, openedUri),
            icon: const Icon(Symbols.close_rounded),
          ),
        ],
      );
    }
    final title = ctrl.openedFileDirty
        ? Row(
            children: [
              Expanded(child: titleLabel),
              IconButton(
                tooltip: context.tr('Revert file'),
                constraints: const BoxConstraints.tightFor(
                  width: 34,
                  height: 30,
                ),
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: ctrl.savingOpenedFile
                    ? null
                    : () => _confirmDiscardEditorChanges(context, openedUri),
                icon: const Icon(Symbols.undo_rounded),
              ),
            ],
          )
        : titleLabel;
    final actions = _editorActions(
      context,
      showSidebarToggle: showSidebarToggle,
      isWideLayout: isWideLayout,
    );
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
          if (constraints.maxWidth < 360 ||
              MediaQuery.textScalerOf(context).scale(14) >= 21) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [title, actions],
            );
          }
          return Row(
            spacing: 8,
            children: [
              Expanded(child: title),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: constraints.maxWidth - 116,
                ),
                child: actions,
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _editorActions(
    BuildContext context, {
    bool showSidebarToggle = false,
    bool isWideLayout = true,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final sidebarActive = isWideLayout
        ? state.showFilesSidebar
        : (state.showFilesSidebarNarrow || state.searchFocusNode.hasFocus);
    return Wrap(
      alignment: WrapAlignment.end,
      spacing: 2,
      runSpacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (showSidebarToggle)
          IconButton(
            tooltip: sidebarActive
                ? context.tr('Hide file sidebar')
                : context.tr('Show file sidebar'),
            visualDensity: VisualDensity.compact,
            iconSize: 17,
            style: sidebarActive
                ? IconButton.styleFrom(
                    backgroundColor: scheme.surfaceContainerHigh,
                  )
                : null,
            onPressed: () => state.updatePanel(() {
              if (isWideLayout) {
                state.showFilesSidebar = !state.showFilesSidebar;
              } else {
                state.showFilesSidebarNarrow = !state.showFilesSidebarNarrow;
              }
            }),
            icon: Icon(
              Symbols.format_list_bulleted_rounded,
              color: sidebarActive
                  ? scheme.onSurface
                  : scheme.onSurfaceVariant,
            ),
          ),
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
                        ? context.tr('Raw JSON')
                        : context.tr('Raw'))
                  : context.tr('Preview'),
            ),
          ),
        ] else if (ctrl.openedFileKind == FilePreviewKind.text &&
            !ctrl.openedFileReadOnly) ...[
          TextButton(
            onPressed: () => state.updatePanel(() {
              state.editMode = !state.editMode;
              if (state.editMode) state.ensureEditorSynced(ctrl);
            }),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: Text(state.editMode ? context.tr('View') : context.tr('Edit')),
          ),
        ],
        if ((ctrl.openedFileRemote ||
                ctrl.activeIsCloud ||
                ctrl.activeRemote != null) &&
            ctrl.openedFileUri != null)
          IconButton(
            tooltip: context.tr('Download'),
            visualDensity: VisualDensity.compact,
            iconSize: 17,
            onPressed: () => state.previews.downloadRemoteFile(
              context,
              ctrl.openedFileUri!,
            ),
            icon: const Icon(Symbols.download_rounded),
          ),
        Tooltip(
          message: context.tr('Quote selection or file in chat'),
          child: IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: () {
              final filePath = fileUriToPath(ctrl.openedFileUri!);
              final content = _editing
                  ? state.editorCtrl.text
                  : ctrl.openedFileContent;
              final sel = _editing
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
            icon: const Icon(Symbols.add_comment_rounded),
          ),
        ),
        Tooltip(
          message: context.tr('Find & Replace in file'),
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
              Symbols.find_replace_rounded,
              color: state.fileFindOpen ? scheme.primary : null,
            ),
          ),
        ),
        Tooltip(
          message: context.tr('Go to Definition'),
          child: IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: () =>
                state.runSymbolLookup(context, ctrl, definitionsOnly: true),
            icon: const Icon(Symbols.travel_explore_rounded),
          ),
        ),
        Tooltip(
          message: context.tr('Find References'),
          child: IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: () =>
                state.runSymbolLookup(context, ctrl, definitionsOnly: false),
            icon: const Icon(Symbols.hub_rounded),
          ),
        ),
        Tooltip(
          message: context.tr('Hover info'),
          child: IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: () => state.runSymbolHover(context, ctrl),
            icon: const Icon(Symbols.info_rounded),
          ),
        ),
        Tooltip(
          message: state.splitFileUri == null
              ? context.tr('Pin file in split view')
              : context.tr('Close split file view'),
          child: IconButton(
            visualDensity: VisualDensity.compact,
            iconSize: 16,
            onPressed: () => state.updatePanel(() {
              if (state.splitFileUri == null) {
                state.splitFileUri = ctrl.openedFileUri;
                state.splitFileContent = _editing
                    ? state.editorCtrl.text
                    : ctrl.openedFileContent;
              } else {
                state.splitFileUri = null;
                state.splitFileContent = '';
              }
            }),
            icon: Icon(
              Symbols.vertical_split_rounded,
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
            child: Text(context.tr('Save')),
          ),
      ],
    );
  }

  Widget _findBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final searchPattern = state.editorCtrl.searchPattern;
    final caseSensitive = state.editorCtrl.searchCaseSensitive;
    final wholeWord = state.editorCtrl.searchWholeWord;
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
                  decoration: InputDecoration(
                    hintText: context.tr('Find in file…'),
                    isDense: true,
                    border: InputBorder.none,
                  ),
                ),
              ),
              IconButton(
                tooltip: context.tr('Match case'),
                isSelected: caseSensitive,
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 28,
                  height: 28,
                ),
                padding: EdgeInsets.zero,
                onPressed: () {
                  state.editorCtrl.searchCaseSensitive = !caseSensitive;
                  state.updatePanel(() {});
                },
                icon: Text(
                  'Aa',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: caseSensitive
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                    fontWeight: caseSensitive ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
              IconButton(
                tooltip: context.tr('Match whole word'),
                isSelected: wholeWord,
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 28,
                  height: 28,
                ),
                padding: EdgeInsets.zero,
                onPressed: () {
                  state.editorCtrl.searchWholeWord = !wholeWord;
                  state.updatePanel(() {});
                },
                icon: Text(
                  r'\b',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: wholeWord
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                    fontWeight: wholeWord ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
              if (searchPattern != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    context.tr('{0} hits', [searchPattern.allMatches(_editing ? state.editorCtrl.text : ctrl.openedFileContent).length]),
                    style: Theme.of(context).textTheme.labelSmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              IconButton(
                tooltip: context.tr('Close find and replace'),
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: () {
                  state.findCtrl.clear();
                  state.editorCtrl.searchQuery = '';
                  state.updatePanel(() => state.fileFindOpen = false);
                },
                icon: const Icon(Symbols.close_rounded),
              ),
            ],
          ),
          if (_editing) _replaceBar(context),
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
            decoration: InputDecoration(
              hintText: context.tr('Replace with…'),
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
                child: Text(context.tr('Replace')),
              ),
              TextButton(
                onPressed: () => state.replaceInFile(all: true),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                child: Text(context.tr('All')),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _fileContent(BuildContext context) {
    final isRemoteFile =
        ctrl.openedFileRemote || ctrl.activeIsCloud || ctrl.activeRemote != null;
    return switch (ctrl.openedFileKind) {
      FilePreviewKind.image => state.previews.buildImagePreview(
        context,
        fileUriToPath(ctrl.openedFileUri!),
        ctrl.openedFileSizeBytes,
        bytes: ctrl.openedFileBase,
        isRemote: isRemoteFile,
        fileUri: ctrl.openedFileUri,
      ),
      FilePreviewKind.binary => state.previews.buildBinaryFileCard(
        context,
        fileUriToPath(ctrl.openedFileUri!),
        ctrl.openedFileSizeBytes,
        isRemote: isRemoteFile,
        fileUri: ctrl.openedFileUri,
      ),
      FilePreviewKind.markdown || FilePreviewKind.notebook
          when state.previewMode =>
        state.previews.buildRichFilePreview(
          context,
          ctrl.openedFileUri!,
          ctrl.openedFileContent,
          ctrl.settings.codeFontSize,
        ),
      _ =>
        !_editing
            ? HighlightedCodeViewer(
                key: ValueKey(ctrl.openedFileUri),
                content: ctrl.openedFileContent,
                filePath: fileUriToPath(ctrl.openedFileUri!),
                fontSize: ctrl.settings.codeFontSize - 0.5,
                highlightStartLine: ctrl.openedFileHighlightStart,
                highlightEndLine: ctrl.openedFileHighlightEnd,
                searchPattern: state.fileFindOpen
                    ? state.editorCtrl.searchPattern
                    : null,
                addedLineNumbers: state.diffs.addedLinesForUri(
                  ctrl,
                  ctrl.openedFileUri!,
                  content: ctrl.openedFileContent,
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
                          context.tr('Added comment on line {0} to chat draft', [lineNo]),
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
                child: const Icon(Symbols.close_rounded, size: 14),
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

/// Keeps the workspace file watcher alive only while the Files tab is shown.
class _TreeWatchScope extends StatefulWidget {
  const _TreeWatchScope({
    required this.tree,
    required this.ctrl,
    required this.child,
  });

  final _WorkspaceFileTree tree;
  final AgyController ctrl;
  final Widget child;

  @override
  State<_TreeWatchScope> createState() => _TreeWatchScopeState();
}

class _TreeWatchScopeState extends State<_TreeWatchScope> {
  @override
  void initState() {
    super.initState();
    widget.tree.ensureWatching(widget.ctrl);
  }

  @override
  void didUpdateWidget(covariant _TreeWatchScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.tree, widget.tree)) {
      oldWidget.tree.stopWatching();
    }
    widget.tree.ensureWatching(widget.ctrl);
  }

  @override
  void dispose() {
    widget.tree.stopWatching();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
