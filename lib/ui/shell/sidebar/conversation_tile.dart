import 'dart:async';

import 'package:flutter/services.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';

class _RenameConversationIntent extends Intent {
  const _RenameConversationIntent();
}

class _OpenConversationMenuIntent extends Intent {
  const _OpenConversationMenuIntent();
}

class SidebarConversationTile extends StatefulWidget {
  const SidebarConversationTile({
    super.key,
    required this.controller,
    required this.item,
    required this.selected,
    required this.onTap,
    this.onOpenInSplit,
    this.onPinExtraPane,
    required this.onTogglePin,
    required this.onRename,
    this.onFork,
    required this.onCopyMarkdown,
    required this.onDelete,
    this.projectLabel,
  });

  final AgyController controller;
  final ConversationSummary item;
  final bool selected;
  final String? projectLabel;
  final VoidCallback onTap;
  final VoidCallback? onOpenInSplit;
  final VoidCallback? onPinExtraPane;
  final VoidCallback onTogglePin;
  final VoidCallback onRename;
  final VoidCallback? onFork;
  final VoidCallback onCopyMarkdown;
  final void Function(bool Function() isCurrent) onDelete;

  @override
  State<SidebarConversationTile> createState() =>
      _SidebarConversationTileState();
}

class _SidebarConversationTileState extends State<SidebarConversationTile> {
  static const Duration _prefetchDelay = Duration(milliseconds: 180);

  bool hovered = false;
  bool focused = false;
  Timer? _prefetchTimer;

  void _cancelPrefetch() {
    _prefetchTimer?.cancel();
    _prefetchTimer = null;
  }

  void _schedulePrefetch() {
    _cancelPrefetch();
    if (widget.selected || !widget.controller.serverStatus.isRunning) return;
    final cascadeId = widget.item.cascadeId;
    if (cascadeId.isEmpty) return;
    _prefetchTimer = Timer(_prefetchDelay, () {
      _prefetchTimer = null;
      if (!mounted || widget.selected || widget.item.cascadeId != cascadeId) {
        return;
      }
      unawaited(widget.controller.prefetchConversation(cascadeId));
    });
  }

  @override
  void didUpdateWidget(covariant SidebarConversationTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected ||
        widget.item.cascadeId != oldWidget.item.cascadeId ||
        !identical(widget.controller, oldWidget.controller)) {
      _cancelPrefetch();
    }
  }

  @override
  void dispose() {
    _cancelPrefetch();
    super.dispose();
  }

  void _openMenuFromKeyboard() {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return;
    openContextMenu(box.localToGlobal(Offset(box.size.width - 26, box.size.height)));
  }

  Future<void> openContextMenu(Offset globalPos) async {
    final target = widget;
    final isCurrentContext = target.controller.captureConversationContext();
    bool isCurrent() =>
        mounted &&
        identical(widget.controller, target.controller) &&
        isCurrentContext();
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final position = RelativeRect.fromRect(
      Rect.fromLTWH(globalPos.dx, globalPos.dy, 1, 1),
      Offset.zero & overlay.size,
    );
    final selected = await showMenu<String>(
      context: context,
      position: position,
      items: [
        PopupMenuItem(
          value: 'open',
          child: Row(
            children: [
              Icon(Symbols.chat_bubble_rounded, size: 15),
              SizedBox(width: 8),
              Flexible(child: Text(context.tr('Open'))),
            ],
          ),
        ),
        if (target.onOpenInSplit != null)
          PopupMenuItem(
            value: 'split',
            child: Row(
              children: [
                Icon(Symbols.vertical_split_rounded, size: 15),
                SizedBox(width: 8),
                Flexible(child: Text(context.tr('Open in Split View'))),
              ],
            ),
          ),
        if (target.onPinExtraPane != null)
          PopupMenuItem(
            value: 'extra_pane',
            child: Row(
              children: [
                Icon(Symbols.view_column_rounded, size: 15),
                SizedBox(width: 8),
                Flexible(child: Text(context.tr('Open in extra pane'))),
              ],
            ),
          ),
        PopupMenuItem(
          value: 'pin',
          child: Row(
            children: [
              Icon(
                Symbols.push_pin_rounded,
                size: 15,
                fill: target.item.pinned ? 0 : 1,
              ),
              const SizedBox(width: 8),
              Flexible(child: Text(target.item.pinned ? context.tr('Unpin') : context.tr('Pin'))),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'rename',
          child: Row(
            children: [
              Icon(Symbols.edit_rounded, size: 15),
              SizedBox(width: 8),
              Flexible(child: Text(context.tr('Rename'))),
            ],
          ),
        ),
        if (target.onFork != null)
          PopupMenuItem(
            value: 'fork',
            child: Row(
              children: [
                Icon(Symbols.fork_right_rounded, size: 15),
                SizedBox(width: 8),
                Flexible(child: Text(context.tr('Fork'))),
              ],
            ),
          ),
        PopupMenuItem(
          value: 'markdown',
          child: Row(
            children: [
              Icon(Symbols.content_copy_rounded, size: 15),
              SizedBox(width: 8),
              Flexible(child: Text(context.tr('Copy as Markdown'))),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'delete',
          child: Row(
            children: [
              Icon(Symbols.delete_rounded, size: 15),
              SizedBox(width: 8),
              Flexible(child: Text(context.tr('Delete'))),
            ],
          ),
        ),
      ],
    );
    if (!isCurrent()) return;
    if (selected == 'open') target.onTap();
    if (selected == 'split') target.onOpenInSplit?.call();
    if (selected == 'extra_pane') target.onPinExtraPane?.call();
    if (selected == 'pin') target.onTogglePin();
    if (selected == 'rename') target.onRename();
    if (selected == 'fork') target.onFork?.call();
    if (selected == 'markdown') target.onCopyMarkdown();
    if (selected == 'delete') target.onDelete(isCurrent);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final secondary = widget.selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    final showActions = hovered || focused;
    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.f2): _RenameConversationIntent(),
        SingleActivator(LogicalKeyboardKey.contextMenu):
            _OpenConversationMenuIntent(),
        SingleActivator(LogicalKeyboardKey.f10, shift: true):
            _OpenConversationMenuIntent(),
      },
      child: Actions(
        actions: {
          _RenameConversationIntent: CallbackAction<_RenameConversationIntent>(
            onInvoke: (_) {
              widget.onRename();
              return null;
            },
          ),
          _OpenConversationMenuIntent:
              CallbackAction<_OpenConversationMenuIntent>(
                onInvoke: (_) {
                  _openMenuFromKeyboard();
                  return null;
                },
              ),
        },
        child: Focus(
          canRequestFocus: false,
          onFocusChange: (v) {
            if (focused != v) setState(() => focused = v);
          },
          child: MouseRegion(
            onEnter: (_) {
              if (!hovered) setState(() => hovered = true);
              _schedulePrefetch();
            },
            onExit: (_) {
              _cancelPrefetch();
              if (hovered) setState(() => hovered = false);
            },
            child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapDown: (d) => openContextMenu(d.globalPosition),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: Material(
            color: widget.selected
                ? scheme.secondaryContainer
                : (hovered ? scheme.surfaceContainer : Colors.transparent),
            borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
            animationDuration: Duration.zero,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: widget.onTap,
              child: Container(
                constraints: const BoxConstraints(minHeight: 34),
                padding: EdgeInsets.fromLTRB(
                  widget.selected ? 6 : 10,
                  5,
                  10,
                  5,
                ),
                child: Row(
                  children: [
                    if (widget.selected) ...[
                      Container(
                        width: 3,
                        height: 16,
                        decoration: BoxDecoration(
                          color: scheme.primary,
                          borderRadius: ExpressiveShape.radius(
                            ExpressiveShape.full,
                          ),
                        ),
                      ),
                      const SizedBox(width: 7),
                    ],
                    if (widget.item.pinned) ...[
                      Icon(
                        Symbols.push_pin_rounded,
                        size: 12,
                        fill: 1,
                        color: widget.selected ? secondary : scheme.primary,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  widget.item.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.bodyMedium
                                      ?.copyWith(
                                        fontSize: 13,
                                        height: 1.28,
                                        fontWeight:
                                            widget.selected ||
                                                widget.controller.indicatorFor(
                                                      widget.item,
                                                    ) ==
                                                    ConversationIndicator
                                                        .waitingForUser
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                        color: widget.selected
                                            ? scheme.onSecondaryContainer
                                            : scheme.onSurface,
                                      ),
                                ),
                              ),
                              if (widget.item.isCloud) ...[
                                const SizedBox(width: 5),
                                Icon(
                                  Symbols.cloud_rounded,
                                  size: 13,
                                  color: secondary,
                                ),
                              ],
                            ],
                          ),
                          if (widget.projectLabel != null &&
                              widget.projectLabel!.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Row(
                              children: [
                                Icon(
                                  Symbols.folder_rounded,
                                  size: 11,
                                  color: secondary.withValues(alpha: 0.8),
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    widget.projectLabel!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(
                                          fontSize: 11,
                                          height: 1.2,
                                          color: secondary.withValues(
                                            alpha: 0.82,
                                          ),
                                        ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    if (showActions)
                      Builder(
                        builder: (btnCtx) => Tooltip(
                          message: context.tr('Conversation actions'),
                          child: InkWell(
                            borderRadius: ExpressiveShape.radius(
                              ExpressiveShape.full,
                            ),
                            onTap: () {
                              final box =
                                  btnCtx.findRenderObject() as RenderBox?;
                              if (box != null) {
                                final pos = box.localToGlobal(
                                  Offset(0, box.size.height),
                                );
                                openContextMenu(pos);
                              }
                            },
                            child: SizedBox(
                              width: 26,
                              height: 26,
                              child: Icon(
                                Symbols.more_vert_rounded,
                                size: 15,
                                color: secondary,
                              ),
                            ),
                          ),
                        ),
                      )
                    else
                      ListenableBuilder(
                        listenable: widget.controller.draftPresenceChanges,
                        builder: (context, _) =>
                            _buildTrailingIndicator(context, secondary),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
        ),
        ),
      ),
    );
  }

  Widget _buildTrailingIndicator(BuildContext context, Color secondary) {
    final indicator = widget.controller.indicatorFor(widget.item);
    switch (indicator) {
      case ConversationIndicator.waitingForUser:
        final label = context.tr('Waiting for input');
        final warn = AgyStatusColors.warning(context);
        return Tooltip(
          message: label,
          child: Semantics(
            label: label,
            child: Container(
              width: 14,
              height: 14,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: warn.withValues(alpha: 0.22),
              ),
              child: Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: warn,
                ),
              ),
            ),
          ),
        );
      case ConversationIndicator.generating:
        final label = context.tr('Generating response');
        return Tooltip(
          message: label,
          child: AgyFourDotSpinner(
            size: 16,
            color: secondary,
            semanticsLabel: label,
          ),
        );
      case ConversationIndicator.backgroundTask:
        final label = context.tr('Background task running');
        return Tooltip(
          message: label,
          child: Semantics(
            label: label,
            child: Icon(
              Symbols.terminal_rounded,
              size: 15,
              color: secondary,
            ),
          ),
        );
      case ConversationIndicator.draft:
        final label = context.tr('Has unsent draft');
        return Tooltip(
          message: label,
          child: Semantics(
            label: label,
            child: Icon(
              Symbols.drive_file_rename_outline_rounded,
              size: 15,
              color: secondary,
            ),
          ),
        );
      case ConversationIndicator.none:
        if (widget.item.shortAgeLabel.isEmpty) {
          return const SizedBox.shrink();
        }
        return Text(
          widget.item.shortAgeLabel,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: secondary,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        );
    }
  }
}
