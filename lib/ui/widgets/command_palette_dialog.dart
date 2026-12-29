import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import 'agy_search_field.dart';
import 'chat_composer_shortcuts.dart';

@visibleForTesting
({String path, String uri, String name})? resolvePaletteWorkspaceFile(
  String raw,
  String workspaceUri, {
  bool? windows,
}) {
  final useWindows = windows ?? (p.style == p.Style.windows);
  final usePosix = !useWindows || isPosixFileUri(workspaceUri);
  if (usePosix) {
    final workspacePath = fileUriToPath(workspaceUri, windows: false);
    final resultPath = fileUriToPath(raw, windows: false);
    if (resultPath.isEmpty) return null;
    final path = p.posix.isAbsolute(resultPath)
        ? resultPath
        : (workspacePath.isNotEmpty
              ? p.posix.join(workspacePath, resultPath)
              : resultPath);
    final uri = raw.startsWith('file://')
        ? raw
        : Uri.file(path, windows: false).toString();
    return (path: path, uri: uri, name: p.posix.basename(path));
  }
  final workspacePath = fileUriToPath(workspaceUri, windows: true);
  final resultPath = fileUriToPath(raw, windows: true);
  if (resultPath.isEmpty) return null;
  final path = p.windows.isAbsolute(resultPath)
      ? resultPath
      : (workspacePath.isNotEmpty
            ? p.windows.normalize(p.windows.join(workspacePath, resultPath))
            : resultPath);
  final uri = raw.startsWith('file://')
      ? raw
      : Uri.file(path, windows: true).toString();
  return (path: path, uri: uri, name: p.windows.basename(path));
}

class _PaletteAction {
  const _PaletteAction({
    required this.category,
    required this.title,
    this.subtitle = '',
    required this.icon,
    required this.onSelect,
  });

  final String category;
  final String title;
  final String subtitle;
  final IconData icon;
  final VoidCallback onSelect;
}

@visibleForTesting
int debugCommandPaletteFilterCount(BuildContext context) =>
    context.findAncestorStateOfType<_CommandPaletteDialogState>()!._filterCount;

/// Antigravity 2.0 Command Palette (`Ctrl+K`) in borderless Material 3
/// Expressive: instant search across conversations, projects,
/// workspace files, and application commands.
Future<void> showAgyCommandPalette({
  required BuildContext context,
  required AgyController controller,
  required VoidCallback onNewConversation,
  required VoidCallback onOpenSettings,
  required VoidCallback onOpenPlugins,
  required VoidCallback onOpenOverview,
  required VoidCallback onToggleSidebar,
  required ValueChanged<String> onSelectConversation,
  required ValueChanged<String> onOpenFile,
  required ValueChanged<ProjectItem> onSelectProject,
}) {
  return showDialog<void>(
    context: context,
    barrierColor: Theme.of(context).colorScheme.scrim.withValues(alpha: 0.45),
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : AnimationStyle(
            duration: ExpressiveMotion.durationFast,
            curve: ExpressiveMotion.emphasizedDecelerate,
            reverseCurve: ExpressiveMotion.emphasizedAccelerate.flipped,
          ),
    builder: (ctx) => _CommandPaletteDialog(
      controller: controller,
      onNewConversation: onNewConversation,
      onOpenSettings: onOpenSettings,
      onOpenPlugins: onOpenPlugins,
      onOpenOverview: onOpenOverview,
      onToggleSidebar: onToggleSidebar,
      onSelectConversation: onSelectConversation,
      onOpenFile: onOpenFile,
      onSelectProject: onSelectProject,
    ),
  );
}

class _CommandPaletteDialog extends StatefulWidget {
  const _CommandPaletteDialog({
    required this.controller,
    required this.onNewConversation,
    required this.onOpenSettings,
    required this.onOpenPlugins,
    required this.onOpenOverview,
    required this.onToggleSidebar,
    required this.onSelectConversation,
    required this.onOpenFile,
    required this.onSelectProject,
  });

  final AgyController controller;
  final VoidCallback onNewConversation;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenPlugins;
  final VoidCallback onOpenOverview;
  final VoidCallback onToggleSidebar;
  final ValueChanged<String> onSelectConversation;
  final ValueChanged<String> onOpenFile;
  final ValueChanged<ProjectItem> onSelectProject;

  @override
  State<_CommandPaletteDialog> createState() => _CommandPaletteDialogState();
}

class _CommandPaletteDialogState extends State<_CommandPaletteDialog> {
  static const _maxEmptyResults = 18;
  static const _maxFilteredResults = 24;

  final TextEditingController _queryCtrl = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  final List<GlobalKey> _rowKeys = List.generate(
    _maxFilteredResults,
    (_) => GlobalKey(),
  );
  final _rowSelection = List.generate(
    _maxFilteredResults,
    (index) => ValueNotifier(index == 0),
  );
  int _selected = 0;
  int _filterCount = 0;
  bool _executing = false;
  Timer? _fileSearchTimer;
  int _fileSearchRequestId = 0;
  String _lastSearchedFileQuery = '';
  String? _workspaceSearchUri;
  List<String> _workspaceSearchFiles = const [];
  late (
    List<ConversationSummary>,
    List<ProjectItem>,
    List<WorkspaceEntry>,
  )
  _dataRevision;
  String? _filteredQuery;
  List<_PaletteAction>? _filteredItems;

  (List<ConversationSummary>, List<ProjectItem>, List<WorkspaceEntry>)
  get _catalogData {
    final ctrl = widget.controller;
    return (ctrl.conversations, ctrl.projects, ctrl.dirEntries);
  }

  void _catalogChanged() {
    final revision = _catalogData;
    if (_dataRevision == revision) return;
    _select(0, forward: false);
    setState(() {
      _dataRevision = revision;
      _filteredItems = null;
    });
  }

  void _scheduleWorkspaceFileSearch(String rawQuery) {
    _fileSearchTimer?.cancel();
    final requestId = ++_fileSearchRequestId;
    final q = rawQuery.trim();
    final ctrl = widget.controller;
    final wsUri = ctrl.settings.activeWorkspaceUri;
    if (q.isEmpty || !ctrl.serverStatus.isRunning || wsUri == null) {
      _lastSearchedFileQuery = '';
      _workspaceSearchUri = null;
      _workspaceSearchFiles = const [];
      _filteredItems = null;
      return;
    }
    _fileSearchTimer = Timer(const Duration(milliseconds: 180), () {
      if (!mounted ||
          requestId != _fileSearchRequestId ||
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }
      final currentWsUri = ctrl.settings.activeWorkspaceUri;
      if (currentWsUri != wsUri || !ctrl.serverStatus.isRunning) return;
      final lowerQ = q.toLowerCase();
      unawaited(
        ctrl.queryWorkspaceFiles(q).then((results) {
          if (!mounted ||
              requestId != _fileSearchRequestId ||
              currentWsUri != ctrl.settings.activeWorkspaceUri) {
            return;
          }
          if (_lastSearchedFileQuery == lowerQ &&
              _workspaceSearchUri == currentWsUri &&
              listEquals(_workspaceSearchFiles, results)) {
            return;
          }
          _lastSearchedFileQuery = lowerQ;
          _workspaceSearchUri = currentWsUri;
          _workspaceSearchFiles = results;
          final nextItems = _buildItems(lowerQ);
          _filterCount++;
          final clamped = nextItems.isEmpty
              ? 0
              : _selected.clamp(0, nextItems.length - 1);
          if (clamped != _selected) {
            _select(clamped, forward: false);
          }
          setState(() {
            _filteredQuery = lowerQ;
            _filteredItems = nextItems;
          });
        }).catchError((Object e, StackTrace st) {
          reportCaughtError('COMMAND_PALETTE', e, st, 'DEBUG');
        }),
      );
    });
  }

  @override
  void initState() {
    super.initState();
    _dataRevision = _catalogData;
    widget.controller.sidebarChanges.addListener(_catalogChanged);
    widget.controller.workspaceChanges.addListener(_catalogChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _fileSearchTimer?.cancel();
    _fileSearchRequestId++;
    widget.controller.sidebarChanges.removeListener(_catalogChanged);
    widget.controller.workspaceChanges.removeListener(_catalogChanged);
    for (final selected in _rowSelection) {
      selected.dispose();
    }
    _queryCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  List<_PaletteAction> _filteredCatalog() {
    final query = _queryCtrl.text.trim().toLowerCase();
    if (_filteredQuery != query || _filteredItems == null) {
      _filteredQuery = query;
      _filteredItems = _buildItems(query);
      _filterCount++;
    }
    return _filteredItems!;
  }

  List<_PaletteAction> _selectWithQuotas({
    required List<_PaletteAction> commands,
    required List<_PaletteAction> chats,
    required List<_PaletteAction> projects,
    required List<_PaletteAction> files,
    required bool isEmptyQuery,
  }) {
    final limit = isEmptyQuery ? _maxEmptyResults : _maxFilteredResults;
    final commandQuota = isEmptyQuery ? 6 : 4;
    final chatQuota = isEmptyQuery ? 5 : 10;
    final projectQuota = isEmptyQuery ? 3 : 4;
    final fileQuota = isEmptyQuery ? 4 : 6;

    final pickedCommands = commands.take(commandQuota).toList();
    final pickedChats = chats.take(chatQuota).toList();
    final pickedProjects = projects.take(projectQuota).toList();
    final pickedFiles = files.take(fileQuota).toList();

    var remaining =
        limit -
        pickedCommands.length -
        pickedChats.length -
        pickedProjects.length -
        pickedFiles.length;

    void fill(List<_PaletteAction> target, List<_PaletteAction> source) {
      if (remaining <= 0 || target.length >= source.length) return;
      final available = source.length - target.length;
      final take = available < remaining ? available : remaining;
      target.addAll(source.sublist(target.length, target.length + take));
      remaining -= take;
    }

    fill(pickedChats, chats);
    fill(pickedProjects, projects);
    fill(pickedFiles, files);
    fill(pickedCommands, commands);

    return [...pickedCommands, ...pickedChats, ...pickedProjects, ...pickedFiles];
  }

  List<_PaletteAction> _buildItems(String q) {
    final ctrl = widget.controller;
    bool matches(_PaletteAction it) =>
        q.isEmpty ||
        it.title.toLowerCase().contains(q) ||
        it.subtitle.toLowerCase().contains(q) ||
        it.category.toLowerCase().contains(q);

    final commands = <_PaletteAction>[
      _PaletteAction(
        category: context.tr('Command'),
        title: context.tr('New Conversation'),
        subtitle: context.tr('Start a fresh chat'),
        icon: Symbols.add_rounded,
        onSelect: widget.onNewConversation,
      ),
      _PaletteAction(
        category: context.tr('Command'),
        title: context.tr('Open Overview'),
        subtitle: context.tr('Files changed, artifacts, tools & context summary'),
        icon: Symbols.dashboard_rounded,
        onSelect: widget.onOpenOverview,
      ),
      _PaletteAction(
        category: context.tr('Command'),
        title: context.tr('Toggle Sidebar'),
        subtitle: 'Ctrl+B',
        icon: Symbols.view_sidebar_rounded,
        onSelect: widget.onToggleSidebar,
      ),
      _PaletteAction(
        category: context.tr('Command'),
        title: context.tr('Plugins & Tools'),
        subtitle: context.tr('Manage MCP servers, skills, rules & automations'),
        icon: Symbols.extension_rounded,
        onSelect: widget.onOpenPlugins,
      ),
      _PaletteAction(
        category: context.tr('Command'),
        title: context.tr('Settings'),
        subtitle: context.tr('Models, updates, appearance & accounts'),
        icon: Symbols.settings_rounded,
        onSelect: widget.onOpenSettings,
      ),
      _PaletteAction(
        category: context.tr('Command'),
        title: context.tr('Check Backend Updates'),
        subtitle: context.tr('Check antigravity.google releases & changelog'),
        icon: Symbols.system_update_alt_rounded,
        onSelect: () => ctrl.checkBackendUpdates(),
      ),
    ].where(matches).toList();

    final internalProjectConvIds = <String>{};
    for (final p in _dataRevision.$2) {
      if (p.isInternalProject &&
          p.id != 'outside-of-project' &&
          p.name.toLowerCase() != 'outside of project') {
        internalProjectConvIds.addAll(p.conversationIds);
      }
    }

    final chats = <_PaletteAction>[];
    for (final conv in _dataRevision.$1) {
      if (conv.archived ||
          conv.isHiddenFromSidebar ||
          internalProjectConvIds.contains(conv.cascadeId)) {
        continue;
      }
      final action = _PaletteAction(
        category: conv.isCloud ? context.tr('Cloud') : context.tr('Chat'),
        title: conv.title,
        subtitle: [
          if (conv.workspaceName.isNotEmpty) conv.workspaceName,
          if (conv.shortAgeLabel.isNotEmpty) conv.shortAgeLabel,
        ].join(' · '),
        icon: conv.isCloud
            ? Symbols.cloud_rounded
            : Symbols.chat_bubble_rounded,
        onSelect: () => widget.onSelectConversation(conv.cascadeId),
      );
      if (matches(action)) chats.add(action);
    }

    final convById = {for (final c in _dataRevision.$1) c.cascadeId: c};

    final projects = <_PaletteAction>[];
    for (final proj in _dataRevision.$2) {
      if (proj.archived || proj.isInternalProject) continue;
      final visibleCount = <String>{...proj.conversationIds}.where((id) {
        final c = convById[id];
        return c != null &&
            !c.archived &&
            !c.isHiddenFromSidebar &&
            !internalProjectConvIds.contains(id);
      }).length;
      final action = _PaletteAction(
        category: context.tr('Project'),
        title: proj.name,
        subtitle: visibleCount == 1
            ? context.tr('1 conversation')
            : context.tr('{0} conversations', [visibleCount]),
        icon: proj.isCloud
            ? Symbols.cloud_queue_rounded
            : Symbols.folder_rounded,
        onSelect: () => widget.onSelectProject(proj),
      );
      if (matches(action)) projects.add(action);
    }

    final files = <_PaletteAction>[];
    final seenFileKeys = <String>{};
    for (final entry in _dataRevision.$3) {
      if (entry.isDirectory) continue;
      final path = fileUriToPath(entry.uri);
      seenFileKeys.add(path.toLowerCase());
      final action = _PaletteAction(
        category: context.tr('File'),
        title: entry.name,
        subtitle: path,
        icon: Symbols.description_rounded,
        onSelect: () => widget.onOpenFile(entry.uri),
      );
      if (matches(action)) files.add(action);
    }
    final activeWsUri = widget.controller.settings.activeWorkspaceUri;
    if (q.isNotEmpty &&
        _lastSearchedFileQuery == q &&
        activeWsUri != null &&
        _workspaceSearchUri == activeWsUri) {
      for (final raw in _workspaceSearchFiles) {
        final resolved = resolvePaletteWorkspaceFile(raw, activeWsUri);
        if (resolved == null) continue;
        final path = resolved.path;
        final uri = resolved.uri;
        final name = resolved.name;
        if (!seenFileKeys.add(path.toLowerCase())) continue;
        final action = _PaletteAction(
          category: context.tr('File'),
          title: name.isNotEmpty ? name : path,
          subtitle: path,
          icon: Symbols.description_rounded,
          onSelect: () => widget.onOpenFile(uri),
        );
        if (matches(action)) files.add(action);
      }
    }

    return _selectWithQuotas(
      commands: commands,
      chats: chats,
      projects: projects,
      files: files,
      isEmptyQuery: q.isEmpty,
    );
  }

  void _highlight(int index) {
    if (_selected == index) return;
    _rowSelection[_selected].value = false;
    _selected = index;
    _rowSelection[index].value = true;
  }

  void _select(int index, {required bool forward}) {
    _highlight(index);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _selected != index) return;
      final row = _rowKeys[index].currentContext;
      if (row == null) return;
      Scrollable.ensureVisible(
        row,
        alignmentPolicy: forward
            ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
            : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  void _execute(_PaletteAction item) {
    if (_executing || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    _executing = true;
    Navigator.of(context).pop();
    item.onSelect();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final items = _filteredCatalog();
    final size = MediaQuery.sizeOf(context);

    return Dialog(
      insetPadding: EdgeInsets.symmetric(
        horizontal: size.width < 400 ? 12 : 24,
        vertical: size.height < 500 ? 12 : 48,
      ),
      alignment: Alignment.topCenter,
      constraints: const BoxConstraints(maxWidth: 620, maxHeight: 520),
      backgroundColor: scheme.surfaceContainerHigh,
      elevation: 6,
      shadowColor: scheme.shadow,
      surfaceTintColor: Colors.transparent,
      shape: ExpressiveShape.border(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: Focus(
        onKeyEvent: (_, event) {
          if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
            return KeyEventResult.ignored;
          }
          if (event.logicalKey == LogicalKeyboardKey.tab) {
            return KeyEventResult.handled;
          }
          if (isImeComposing(_queryCtrl.value)) {
            return KeyEventResult.ignored;
          }
          if (items.isNotEmpty) {
            final safeIdx = _selected.clamp(0, items.length - 1);
            if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
              final next = (safeIdx + 1) % items.length;
              _select(next, forward: next > safeIdx);
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
              final next = (safeIdx - 1 + items.length) % items.length;
              _select(next, forward: next > safeIdx);
              return KeyEventResult.handled;
            }
            if (event is KeyDownEvent &&
                (event.logicalKey == LogicalKeyboardKey.enter ||
                    event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
              _execute(items[safeIdx]);
              return KeyEventResult.handled;
            }
          }
          return KeyEventResult.ignored;
        },
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: AgySearchField(
                      controller: _queryCtrl,
                      focusNode: _focusNode,
                      hintText: context.tr('Search chats, projects, files, or commands…'),
                      onChanged: (value) {
                        _scheduleWorkspaceFileSearch(value);
                        _select(0, forward: false);
                        setState(() {});
                      },
                    ),
                  ),
                  if (size.width >= 360) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: ExpressiveShape.radius(
                          ExpressiveShape.extraSmall,
                        ),
                      ),
                      child: Text(
                        'ESC',
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Divider(
              height: 1,
              color: scheme.outlineVariant.withValues(alpha: 0.45),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.all(items.isEmpty ? 16 : 6),
                child: items.isEmpty
                    ? Text(
                        context.tr('No matching items.'),
                        style: textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      )
                    : Column(
                        children: [
                          for (final (index, item) in items.indexed)
                            MouseRegion(
                              key: _rowKeys[index],
                              onHover: (_) => _highlight(index),
                              child: ValueListenableBuilder<bool>(
                                valueListenable: _rowSelection[index],
                                builder: (context, active, _) =>
                                    _buildResult(context, item, active: active),
                              ),
                            ),
                        ],
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildResult(
    BuildContext context,
    _PaletteAction item, {
    required bool active,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final foreground = active ? scheme.onSecondaryContainer : scheme.onSurface;
    return Material(
      color: active ? scheme.secondaryContainer : Colors.transparent,
      animationDuration: Duration.zero,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
      clipBehavior: Clip.antiAlias,
      child: Semantics(
        selected: active,
        child: InkWell(
          canRequestFocus: false,
          onTap: () => _execute(item),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              children: [
                Icon(
                  item.icon,
                  size: 16,
                  color: active ? foreground : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final scale =
                          MediaQuery.textScalerOf(context).scale(12) / 12;
                      final showTrailingCategory =
                          constraints.maxWidth >= 225 * scale;
                      final subtitle = [
                        if (!showTrailingCategory) item.category,
                        if (item.subtitle.isNotEmpty) item.subtitle,
                      ].join(' · ');
                      final category = Text(
                        item.category,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelSmall?.copyWith(
                          color: active ? foreground : scheme.onSurfaceVariant,
                        ),
                      );
                      final label = Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: foreground,
                            ),
                          ),
                          if (subtitle.isNotEmpty)
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodySmall?.copyWith(
                                color: active
                                    ? foreground
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                        ],
                      );
                      if (!showTrailingCategory) return label;
                      return Row(
                        children: [
                          Expanded(child: label),
                          const SizedBox(width: 12),
                          category,
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
