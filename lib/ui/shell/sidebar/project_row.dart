import 'package:flutter/services.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';

import '../layout.dart';

class _OpenProjectMenuIntent extends Intent {
  const _OpenProjectMenuIntent();
}

class SidebarProjectRow extends StatefulWidget {
  const SidebarProjectRow({
    super.key,
    required this.controller,
    required this.project,
    required this.expanded,
    required this.conversationCount,
    required this.onToggleExpand,
    required this.onNewConversation,
    required this.onOpenFiles,
    required this.onRevealInExplorer,
    required this.onRefresh,
  });

  final AgyController controller;
  final ProjectItem project;
  final bool expanded;
  final int conversationCount;
  final VoidCallback onToggleExpand;
  final VoidCallback onNewConversation;
  final VoidCallback? onOpenFiles;
  final VoidCallback? onRevealInExplorer;
  final VoidCallback onRefresh;

  @override
  State<SidebarProjectRow> createState() => _SidebarProjectRowState();
}

class _SidebarProjectRowState extends State<SidebarProjectRow> {
  bool hovered = false;
  bool focused = false;

  void _openMenuFromKeyboard() {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return;
    openContextMenu(box.localToGlobal(Offset(box.size.width - 26, box.size.height)));
  }

  Future<void> openContextMenu(Offset globalPos) async {
    final target = widget;
    final isCurrentContext = target.controller.captureConversationContext();
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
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
          value: 'new',
          child: Row(
            children: [
              Icon(Symbols.add_rounded, size: 16),
              SizedBox(width: 8),
              Flexible(
                child: Text(
                  context.tr('New Conversation in Project'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
        if (target.onOpenFiles != null)
          PopupMenuItem(
            value: 'files',
            child: Row(
              children: [
                Icon(Symbols.folder_copy_rounded, size: 16),
                SizedBox(width: 8),
                Flexible(
                  child: Text(
                    context.tr('Open in Files'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        if (target.onRevealInExplorer != null)
          PopupMenuItem(
            value: 'explorer',
            child: Row(
              children: [
                const Icon(Symbols.open_in_new_rounded, size: 16),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    context.tr(openFolderLabel()),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        PopupMenuItem(
          value: 'refresh',
          child: Row(
            children: [
              Icon(Symbols.refresh_rounded, size: 16),
              SizedBox(width: 8),
              Flexible(
                child: Text(
                  context.tr('Refresh'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ],
    );
    if (!mounted ||
        !identical(widget.controller, target.controller) ||
        !isCurrentContext()) {
      return;
    }
    if (selected == 'new') target.onNewConversation();
    if (selected == 'files') target.onOpenFiles?.call();
    if (selected == 'explorer') target.onRevealInExplorer?.call();
    if (selected == 'refresh') target.onRefresh();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final showActions = hovered || focused;
    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.contextMenu):
            _OpenProjectMenuIntent(),
        SingleActivator(LogicalKeyboardKey.f10, shift: true):
            _OpenProjectMenuIntent(),
      },
      child: Actions(
        actions: {
          _OpenProjectMenuIntent: CallbackAction<_OpenProjectMenuIntent>(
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
            },
            onExit: (_) {
              if (hovered) setState(() => hovered = false);
            },
            child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onSecondaryTapDown: (d) => openContextMenu(d.globalPosition),
        child: Material(
          color: hovered ? scheme.surfaceContainer : Colors.transparent,
          borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
          animationDuration: motionDuration(context),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: widget.onToggleExpand,
            child: Container(
              constraints: const BoxConstraints(minHeight: 32),
              padding: const EdgeInsets.fromLTRB(8, 3, 6, 3),
              child: Row(
                children: [
                  AnimatedRotation(
                    turns: widget.expanded ? 0.25 : 0.0,
                    duration: motionDuration(context),
                    curve: ExpressiveMotion.emphasizedDecelerate,
                    child: Icon(
                      Symbols.chevron_right_rounded,
                      size: ExpressiveIconSize.inline,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    widget.project.isCloud
                        ? Symbols.cloud_rounded
                        : (widget.expanded
                              ? Symbols.folder_open_rounded
                              : Symbols.folder_rounded),
                    size: ExpressiveIconSize.inline,
                    color: widget.expanded || widget.project.isCloud
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      widget.project.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                  ),
                  if (showActions) ...[
                    Builder(
                      builder: (btnCtx) => Tooltip(
                        message: context.tr('Project actions'),
                        child: InkWell(
                          borderRadius: ExpressiveShape.radius(
                            ExpressiveShape.full,
                          ),
                          onTap: () {
                            final box = btnCtx.findRenderObject() as RenderBox?;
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
                              size: ExpressiveIconSize.inline,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    Tooltip(
                      message: context.tr('New Conversation in Project'),
                      child: InkWell(
                        borderRadius: ExpressiveShape.radius(
                          ExpressiveShape.full,
                        ),
                        onTap: widget.onNewConversation,
                        child: SizedBox(
                          width: 26,
                          height: 26,
                          child: Icon(
                            Symbols.add_rounded,
                            size: ExpressiveIconSize.inline,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ] else if (widget.conversationCount > 0) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHigh,
                        borderRadius: ExpressiveShape.radius(
                          ExpressiveShape.full,
                        ),
                      ),
                      child: Text(
                        '${widget.conversationCount}',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ],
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
}
