import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart' show AgyController, launchSafeExternalUri;
import '../../core/diag_reporter.dart';
import '../../core/models.dart'
    show
        SidecarStatusItem,
        boundedImageCachePxForDpr,
        fileUriToPath,
        pathToFileUri,
        safeDecodeUri;
import '../theme.dart' show kCodeFontFamily;
import 'code_syntax.dart';
import 'file_icon.dart';
import 'plugin_chat_widgets.dart';
import 'remote_image_gate.dart';
import 'rich_renderers.dart';

part 'markdown/cache.dart';
part 'markdown/inline_parser.dart';
part 'markdown/block_parser.dart';
part 'markdown/media_and_diagrams.dart';
part 'markdown/code_and_table.dart';

/// Borderless Material 3 Expressive Markdown renderer matching Antigravity 2.0:
/// - Clickable file chips with language-colored icons for `[name](file:///...)`
/// - Clickable web links for `[text](https://...)`
/// - Recursive inline parser (nested `` `code` `` and links inside `**bold**` / `*italic*`)
/// - Selectable inline code with a tonal background
/// - Nested bullet & numbered lists with real indentation, tables, dividers, and code cards
class AgyMarkdownView extends StatefulWidget {
  const AgyMarkdownView({
    super.key,
    required this.data,
    this.isStreaming = false,
    this.codeFontSize = 12.5,
    this.controller,
    this.onOpenFile,
    this.onAddToChat,
    this.onOpenCustomization,
    this.onOpenSidecar,
    this.onOpenConversation,
    this.baseDirectory,
    this.workspaceRoot,
    this.untrustedReadme = false,
    this.allowedImageBaseDir,
    this.markdownPreviewDepth = 0,
  });

  final String data;
  final bool isStreaming;
  final double codeFontSize;
  final AgyController? controller;
  final ValueChanged<String>? onOpenFile;
  final ValueChanged<String>? onAddToChat;
  final ValueChanged<String>? onOpenCustomization;
  final void Function(String sidecarId, String viewPath)? onOpenSidecar;
  final ValueChanged<String>? onOpenConversation;
  final String? baseDirectory;
  final String? workspaceRoot;
  final bool untrustedReadme;
  final String? allowedImageBaseDir;
  final int markdownPreviewDepth;

  @override
  State<AgyMarkdownView> createState() => _AgyMarkdownViewState();
}

class _AgyMarkdownViewState extends State<AgyMarkdownView> {
  String _selectedPlainText = '';

  @override
  void didUpdateWidget(covariant AgyMarkdownView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.data != oldWidget.data && _selectedPlainText.isNotEmpty) {
      _selectedPlainText = '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = _parseBlocksCached(
      widget.data,
      isStreaming: widget.isStreaming,
    );
    final blocks = entry.blocks;
    if (blocks.isEmpty) {
      return const SizedBox.shrink();
    }
    final body = _MarkdownLinkScope(
      view: widget,
      state: this,
      sidecarItems: widget.controller?.sidecarItems ?? const [],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < blocks.length; i++) ...[
            if (i > 0)
              SizedBox(height: _spacingBefore(blocks[i - 1], blocks[i])),
            _buildBlock(
              context,
              blocks[i],
              entry,
              cacheInline: !entry.isStreaming || i < entry.committedBlockCount,
            ),
          ],
        ],
      ),
    );
    if (widget.markdownPreviewDepth > 0) {
      return body;
    }
    return SelectionArea(
      onSelectionChanged: (content) {
        _selectedPlainText = content?.plainText.trim() ?? '';
      },
      contextMenuBuilder: (ctx, selectableRegionState) {
        final items = List<ContextMenuButtonItem>.from(
          selectableRegionState.contextMenuButtonItems,
        );
        if (widget.onAddToChat != null && _selectedPlainText.isNotEmpty) {
          final quote = _selectedPlainText;
          items.insert(
            0,
            ContextMenuButtonItem(
              label: context.tr('Add to Chat'),
              onPressed: () {
                ContextMenuController.removeAny();
                widget.onAddToChat!(quote);
              },
            ),
          );
        }
        return AdaptiveTextSelectionToolbar.buttonItems(
          anchors: selectableRegionState.contextMenuAnchors,
          buttonItems: items,
        );
      },
      child: body,
    );
  }

  double _spacingBefore(_MdBlock prev, _MdBlock next) {
    if (next.kind == _MdKind.heading) return 16;
    if (prev.kind == _MdKind.listItem && next.kind == _MdKind.listItem) {
      return 6;
    }
    return 10;
  }

  Widget _buildBlock(
    BuildContext context,
    _MdBlock block,
    _MdCacheEntry entry, {
    bool cacheInline = true,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    switch (block.kind) {
      case _MdKind.code:
        final card = _MarkdownCodeBlock(
          block: block,
          codeFontSize: widget.codeFontSize,
          previewDepth: widget.markdownPreviewDepth,
        );
        if (block.indentLevel <= 0) return card;
        return Padding(
          padding: EdgeInsets.only(left: block.indentLevel * 20.0),
          child: card,
        );

      case _MdKind.heading:
        final style = switch (block.level) {
          1 => textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w700,
              letterSpacing: -0.25,
            ),
          2 => textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
              letterSpacing: -0.15,
            ),
          3 || 4 => textTheme.titleSmall?.copyWith(
              fontSize: 15,
              fontWeight: FontWeight.w700,
            ),
          5 => textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          _ => textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: scheme.onSurfaceVariant,
            ),
        };
        return Text.rich(
          _inlineSpans(
            context,
            entry,
            block.text,
            style,
            cacheInline: cacheInline,
          ),
        );

      case _MdKind.divider:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Divider(
            height: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        );

      case _MdKind.quote:
        return Container(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
            border: Border(
              left: BorderSide(
                color: scheme.primary.withValues(alpha: 0.55),
                width: 3,
              ),
            ),
          ),
          child: block.text.isEmpty
              ? const SizedBox(height: 12)
              : Text.rich(
                  _inlineSpans(
                    context,
                    entry,
                    block.text,
                    textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      height: 1.5,
                    ),
                    cacheInline: cacheInline,
                  ),
                ),
        );

      case _MdKind.listItem:
        final indentPx = block.indentLevel * 20.0;
        final isTask = block.taskChecked != null;
        final isBullet = block.prefix == '•';
        final marker = isBullet
            ? (block.indentLevel == 0
                ? '•'
                : (block.indentLevel == 1 ? '◦' : '▪'))
            : block.prefix;
        final markerStyle = textTheme.bodyMedium?.copyWith(
          color: isBullet ? scheme.onSurfaceVariant : scheme.onSurface,
          fontWeight: isBullet ? FontWeight.w700 : FontWeight.w500,
          height: 1.55,
        );
        final markerWidth = isTask
            ? 22.0
            : TextPainter.computeWidth(
                text: TextSpan(text: marker, style: markerStyle),
                textDirection: Directionality.of(context),
                textScaler: MediaQuery.textScalerOf(context),
              ).ceilToDouble();
        return Padding(
          padding: EdgeInsets.only(left: indentPx),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: isTask
                    ? 22.0
                    : (markerWidth + 4).clamp(
                        isBullet ? 18.0 : 24.0,
                        double.infinity,
                      ),
                child: isTask
                    ? Semantics(
                        checked: block.taskChecked!,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: Icon(
                            block.taskChecked!
                                ? Symbols.check_box_rounded
                                : Symbols.check_box_outline_blank_rounded,
                            size: 16,
                            color: block.taskChecked!
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    : Text(marker, style: markerStyle),
              ),
              Expanded(
                child: Text.rich(
                  _inlineSpans(
                    context,
                    entry,
                    block.text,
                    textTheme.bodyMedium?.copyWith(
                      height: 1.55,
                      color: scheme.onSurface,
                    ),
                    cacheInline: cacheInline,
                  ),
                ),
              ),
            ],
          ),
        );

      case _MdKind.math:
        return NativeLatexMathView(
          source: block.text,
          fontSize: (textTheme.bodyMedium?.fontSize ?? 14) + 1.5,
        );

      case _MdKind.image:
        return _MarkdownImageCard(
          source: block.text,
          alt: block.language,
          onOpenFile: widget.untrustedReadme ? null : widget.onOpenFile,
          baseDirectory: widget.baseDirectory,
          workspaceRoot: widget.workspaceRoot,
          untrustedReadme: widget.untrustedReadme,
          allowedImageBaseDir: widget.allowedImageBaseDir,
        );

      case _MdKind.pluginCard:
        if (widget.untrustedReadme) {
          return const SizedBox.shrink();
        }
        return InlinePluginMarketplaceCard(
          catalogId: block.text,
          controller: widget.controller,
          onOpenPlugin: widget.onOpenCustomization,
        );

      case _MdKind.table:
        return _buildTable(
          context,
          block.tableRows,
          block.tableAlignments,
          entry,
          cacheInline: cacheInline,
        );

      case _MdKind.paragraph:
        return Text.rich(
          _inlineSpans(
            context,
            entry,
            block.text,
            textTheme.bodyMedium?.copyWith(
              height: 1.55,
              color: scheme.onSurface,
            ),
            cacheInline: cacheInline,
          ),
        );
    }
  }

  Widget _buildTable(
    BuildContext context,
    List<List<String>> rows,
    List<TextAlign> alignments,
    _MdCacheEntry entry, {
    bool cacheInline = true,
  }) {
    if (rows.isEmpty) return const SizedBox.shrink();
    final colCount = rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
    if (colCount == 0) return const SizedBox.shrink();

    return _MarkdownTableCard(
      rows: rows,
      alignments: alignments,
      colCount: colCount,
      buildCell: (ctx, text, isHeader, align) => Text.rich(
        _inlineSpans(
          ctx,
          entry,
          text,
          Theme.of(ctx).textTheme.bodySmall?.copyWith(
            fontWeight: isHeader ? FontWeight.w700 : FontWeight.w400,
            height: 1.45,
          ),
          cacheInline: cacheInline,
        ),
        textAlign: align,
      ),
    );
  }

  TextSpan _inlineSpans(
    BuildContext context,
    _MdCacheEntry entry,
    String text,
    TextStyle? base, {
    bool cacheInline = true,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final code = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: (widget.codeFontSize - 0.5).clamp(11.0, 16.0),
      height: 1.3,
      color: scheme.primary,
      // Translucent tint so RenderParagraph's selection highlight (painted
      // underneath TextStyle.backgroundColor) remains clearly visible.
      backgroundColor: scheme.onSurface.withValues(
        alpha: scheme.brightness == Brightness.dark ? 0.10 : 0.07,
      ),
    );
    return TextSpan(
      style: base,
      children: _parseInlineCached(
        entry,
        text,
        base,
        code,
        cacheInline: cacheInline,
      ),
    );
  }

  Widget _buildLink(
    BuildContext context,
    String label,
    String target,
    TextStyle? base,
  ) {
    final lowerTarget = target.trimLeft().toLowerCase();
    if (widget.untrustedReadme &&
        (lowerTarget.startsWith('customization://') ||
            lowerTarget.startsWith('sidecar://') ||
            lowerTarget.startsWith('conversation://') ||
            lowerTarget.startsWith('file://'))) {
      return Text(label, textScaler: TextScaler.noScaling, style: base);
    }
    if (target.startsWith('customization://')) {
      final dir = parseCustomizationDir(target);
      if (dir != null) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
          child: InlineCustomizationPill(
            label: label,
            dirName: dir,
            controller: widget.controller,
            onTap: widget.onOpenCustomization == null
                ? null
                : () => widget.onOpenCustomization!(dir),
          ),
        );
      }
    }
    if (target.startsWith('sidecar://')) {
      final parsed = parseSidecarUri(
        target,
        knownSidecarIds:
            widget.controller?.sidecarItems.map((s) => s.sidecarId) ?? const [],
      );
      if (parsed != null) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
          child: InlineSidecarPill(
            label: label,
            sidecarId: parsed.sidecarId,
            viewPath: parsed.viewPath,
            controller: widget.controller,
            onTap: widget.onOpenSidecar == null
                ? null
                : () => widget.onOpenSidecar!(parsed.sidecarId, parsed.viewPath),
          ),
        );
      }
    }
    if (target.startsWith('conversation://')) {
      final convId = parseConversationId(target);
      if (convId != null) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
          child: InlineConversationPill(
            label: label,
            conversationId: convId,
            onTap: widget.onOpenConversation == null
                ? null
                : () => widget.onOpenConversation!(convId),
          ),
        );
      }
    }

    final scheme = Theme.of(context).colorScheme;
    final isFile =
        target.startsWith('file://') || _looksLikeRelativeFileTarget(target);

    return Tooltip(
      message: target.startsWith('file://')
          ? safeDecodeUri(target.replaceFirst('file:///', ''))
          : target,
      waitDuration: const Duration(milliseconds: 450),
      child: Semantics(
        link: true,
        child: InkWell(
          mouseCursor: SystemMouseCursors.click,
          onTap: () => _handleLinkTap(target),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (isFile) ...[
                AgyFileIcon(target, size: 13.5),
                const SizedBox(width: 3.5),
              ],
              Flexible(
                child: Text(
                  label,
                  textScaler: TextScaler.noScaling,
                  style: (base ?? const TextStyle()).copyWith(
                    height: 1.15,
                    color: scheme.primary,
                    fontWeight: isFile
                        ? FontWeight.w500
                        : (base?.fontWeight ?? FontWeight.w500),
                    decoration: isFile
                        ? TextDecoration.none
                        : TextDecoration.underline,
                    decorationColor: scheme.primary.withValues(alpha: 0.5),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _handleLinkTap(String target) {
    final lowerTarget = target.trimLeft().toLowerCase();
    if (widget.untrustedReadme &&
        (lowerTarget.startsWith('customization://') ||
            lowerTarget.startsWith('sidecar://') ||
            lowerTarget.startsWith('conversation://') ||
            lowerTarget.startsWith('file://'))) {
      return Future.value();
    }
    if (target.startsWith('customization://')) {
      final dir = parseCustomizationDir(target);
      if (dir != null && widget.onOpenCustomization != null) {
        widget.onOpenCustomization!(dir);
        return Future.value();
      }
    }
    if (target.startsWith('sidecar://')) {
      final parsed = parseSidecarUri(
        target,
        knownSidecarIds:
            widget.controller?.sidecarItems.map((s) => s.sidecarId) ?? const [],
      );
      if (parsed != null && widget.onOpenSidecar != null) {
        widget.onOpenSidecar!(parsed.sidecarId, parsed.viewPath);
        return Future.value();
      }
    }
    if (target.startsWith('conversation://')) {
      final convId = parseConversationId(target);
      if (convId != null && widget.onOpenConversation != null) {
        widget.onOpenConversation!(convId);
        return Future.value();
      }
    }
    return launchSafeMarkdownLink(
      target,
      onOpenFile: widget.untrustedReadme ? null : widget.onOpenFile,
      baseDirectory: widget.baseDirectory,
      workspaceRoot: widget.workspaceRoot,
    );
  }
}

class _MarkdownLinkScope extends InheritedWidget {
  const _MarkdownLinkScope({
    required this.view,
    required this.state,
    required this.sidecarItems,
    required super.child,
  });

  final AgyMarkdownView view;
  final _AgyMarkdownViewState state;
  final List<SidecarStatusItem> sidecarItems;

  @override
  bool updateShouldNotify(_MarkdownLinkScope oldWidget) =>
      sidecarItems != oldWidget.sidecarItems ||
      view.controller != oldWidget.view.controller ||
      view.onOpenFile != oldWidget.view.onOpenFile ||
      view.onOpenCustomization != oldWidget.view.onOpenCustomization ||
      view.onOpenSidecar != oldWidget.view.onOpenSidecar ||
      view.onOpenConversation != oldWidget.view.onOpenConversation ||
      view.baseDirectory != oldWidget.view.baseDirectory ||
      view.workspaceRoot != oldWidget.view.workspaceRoot ||
      view.untrustedReadme != oldWidget.view.untrustedReadme ||
      view.allowedImageBaseDir != oldWidget.view.allowedImageBaseDir;
}

// Cached spans carry only the link data. Each mounted link uses its own view.
class _MarkdownLink extends StatelessWidget {
  const _MarkdownLink(this.label, this.target, this.style, {super.key});

  final String label;
  final String target;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<_MarkdownLinkScope>();
    if (scope == null) {
      return Text(label, textScaler: TextScaler.noScaling, style: style);
    }
    return scope.state._buildLink(context, label, target, style);
  }
}

