import 'package:flutter/services.dart';
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import 'agy_search_field.dart';
import 'chat_composer_shortcuts.dart';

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
/// Expressive (`kequi`): instant search across conversations, projects,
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
  late (List<ConversationSummary>, List<ProjectItem>, List<WorkspaceEntry>)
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

  List<_PaletteAction> _buildItems(String q) {
    final ctrl = widget.controller;
    final items = <_PaletteAction>[
      _PaletteAction(
        category: 'Command',
        title: 'New Conversation',
        subtitle: 'Start a fresh chat',
        icon: Icons.add_rounded,
        onSelect: widget.onNewConversation,
      ),
      _PaletteAction(
        category: 'Command',
        title: 'Open Overview',
        subtitle: 'Files changed, artifacts, tools & context summary',
        icon: Icons.dashboard_outlined,
        onSelect: widget.onOpenOverview,
      ),
      _PaletteAction(
        category: 'Command',
        title: 'Toggle Sidebar',
        subtitle: 'Ctrl+B',
        icon: Icons.view_sidebar_outlined,
        onSelect: widget.onToggleSidebar,
      ),
      _PaletteAction(
        category: 'Command',
        title: 'Plugins & Tools',
        subtitle: 'Manage MCP servers, skills, rules & automations',
        icon: Icons.extension_outlined,
        onSelect: widget.onOpenPlugins,
      ),
      _PaletteAction(
        category: 'Command',
        title: 'Settings',
        subtitle: 'Models, updates, appearance & accounts',
        icon: Icons.settings_outlined,
        onSelect: widget.onOpenSettings,
      ),
      _PaletteAction(
        category: 'Command',
        title: 'Check Backend Updates',
        subtitle: 'Check antigravity.google releases & changelog',
        icon: Icons.system_update_alt_rounded,
        onSelect: () => ctrl.checkBackendUpdates(),
      ),
    ];

    for (final conv in _dataRevision.$1) {
      items.add(
        _PaletteAction(
          category: conv.isCloud ? 'Cloud' : 'Chat',
          title: conv.title,
          subtitle: [
            if (conv.workspaceName.isNotEmpty) conv.workspaceName,
            if (conv.shortAgeLabel.isNotEmpty) conv.shortAgeLabel,
          ].join(' · '),
          icon: conv.isCloud
              ? Icons.cloud_outlined
              : Icons.chat_bubble_outline_rounded,
          onSelect: () => widget.onSelectConversation(conv.cascadeId),
        ),
      );
    }

    for (final proj in _dataRevision.$2) {
      items.add(
        _PaletteAction(
          category: 'Project',
          title: proj.name,
          subtitle: '${proj.conversationIds.length} conversations',
          icon: proj.isCloud
              ? Icons.cloud_queue_rounded
              : Icons.folder_outlined,
          onSelect: () => widget.onSelectProject(proj),
        ),
      );
    }

    for (final entry in _dataRevision.$3) {
      if (entry.isDirectory) continue;
      items.add(
        _PaletteAction(
          category: 'File',
          title: entry.name,
          subtitle: fileUriToPath(entry.uri),
          icon: Icons.description_outlined,
          onSelect: () => widget.onOpenFile(entry.uri),
        ),
      );
    }

    if (q.isEmpty) return items.take(18).toList();
    return items
        .where(
          (it) =>
              it.title.toLowerCase().contains(q) ||
              it.subtitle.toLowerCase().contains(q) ||
              it.category.toLowerCase().contains(q),
        )
        .take(_maxFilteredResults)
        .toList();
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
                      hintText: 'Search chats, projects, files, or commands…',
                      onChanged: (_) {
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
                        'No matching items.',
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
