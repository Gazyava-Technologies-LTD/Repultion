import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import '../theme.dart' show kCodeFontFamily;
import 'agy_animated_size.dart';
import 'file_icon.dart';
import 'markdown_view.dart';
import 'plugin_chat_widgets.dart';

/// Borderless Material 3 Expressive (`kequi`) step renderer implementing 1:1
/// Antigravity 2.0 features: live `Thinking for Ns…` / `Thought for Ns` timer,
/// message action bar (Copy, Feedback, Revert), inline media previews,
/// tool execution durations, and interactive `AskQuestion` / approval cards.
class ChatStepCard extends StatefulWidget {
  const ChatStepCard({
    super.key,
    required this.step,
    required this.showThinking,
    required this.codeFontSize,
    this.showActionBar = true,
    this.controller,
    this.cascadeId,
    this.tokenUsage,
    this.turnFooter,
    this.onOpenFile,
    this.onAddToChat,
    this.onOpenCustomization,
    this.onOpenSidecar,
    this.onOpenConversation,
    this.onOpenMcpAppInSidePane,
    this.onApproveInteraction,
    this.onRejectInteraction,
    this.onSubmitAskQuestion,
    this.onFeedback,
    this.onRevertHere,
    this.onEditMessage,
  });

  final ChatStep step;
  final bool showThinking;
  final double codeFontSize;
  final bool showActionBar;
  final AgyController? controller;
  final String? cascadeId;
  final StepTokenUsage? tokenUsage;
  final Widget? turnFooter;
  final ValueChanged<String>? onOpenFile;
  final ValueChanged<String>? onAddToChat;
  final ValueChanged<String>? onOpenCustomization;
  final void Function(String sidecarId, String viewPath)? onOpenSidecar;
  final ValueChanged<String>? onOpenConversation;
  final OpenMcpAppCallback? onOpenMcpAppInSidePane;
  final VoidCallback? onApproveInteraction;
  final VoidCallback? onRejectInteraction;
  final void Function(List<Map<String, dynamic>> responses, {bool cancelled})?
      onSubmitAskQuestion;
  final ValueChanged<bool>? onFeedback;
  final VoidCallback? onRevertHere;
  final VoidCallback? onEditMessage;

  @override
  State<ChatStepCard> createState() => _ChatStepCardState();
}

class _ChatStepCardState extends State<ChatStepCard> {
  bool _thinkingExpanded = false;
  bool _detailsExpanded = false;
  bool _hovered = false;
  bool _actionsFocused = false;
  bool _copied = false;
  bool? _feedbackGiven; // true = up, false = down
  Timer? _copyReset;
  DateTime? _localStart;
  Duration? _localCapturedDuration;

  @override
  void initState() {
    super.initState();
    _syncThinkingDuration();
  }

  @override
  void didUpdateWidget(covariant ChatStepCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncThinkingDuration();
  }

  void _syncThinkingDuration() {
    final step = widget.step;
    final activelyThinking =
        step.kind == ChatStepKind.plannerResponse &&
        step.isRunning &&
        step.thinking.isNotEmpty &&
        step.text.isEmpty;

    if (activelyThinking) {
      _localStart ??= step.startedAt ?? DateTime.now();
    } else if (_localStart != null && _localCapturedDuration == null) {
      final diff = DateTime.now().difference(_localStart!);
      if (!diff.isNegative) _localCapturedDuration = diff;
    }
  }

  @override
  void dispose() {
    _copyReset?.cancel();
    super.dispose();
  }

  String _thinkingLabel(ChatStep step) {
    final activelyThinking =
        step.isRunning && step.thinking.isNotEmpty && step.text.isEmpty;
    if (activelyThinking) {
      final start = step.startedAt ?? _localStart;
      if (start != null) {
        final elapsedMs = DateTime.now().difference(start).inMilliseconds;
        final secs = elapsedMs < 500 ? 1 : (elapsedMs + 500) ~/ 1000;
        return 'Thinking for ${formatThoughtDuration(Duration(seconds: secs))}…';
      }
      return 'Thinking…';
    }
    final dur = step.effectiveThinkingDuration ?? _localCapturedDuration;
    if (dur != null) {
      return 'Thought for ${formatThoughtDuration(dur)}';
    }
    return 'Thought process';
  }

  Future<void> _copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copied = true);
    _copyReset?.cancel();
    _copyReset = Timer(const Duration(seconds: 2), () {
      setState(() => _copied = false);
    });
  }

  String _relativeAgeLabel(DateTime dt) {
    final diff = DateTime.now().toUtc().difference(dt.toUtc());
    if (diff.isNegative || diff.inMinutes < 1) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    return '${diff.inDays}d ago';
  }

  @override
  Widget build(BuildContext context) {
    final step = widget.step;
    return switch (step.kind) {
      ChatStepKind.userInput => _buildUserBubble(context, step),
      ChatStepKind.plannerResponse => _buildAssistantBlock(context, step),
      ChatStepKind.notifyUser => _buildNotifyCard(context, step),
      ChatStepKind.taskBoundary => _buildTaskBoundary(context, step),
      ChatStepKind.updateSteps => _buildChecklistCard(context, step),
      ChatStepKind.error => _buildErrorCard(context, step),
      _ => _buildToolPill(context, step),
    };
  }

  Widget _buildUserBubble(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    final actionsVisible = _hovered || _actionsFocused;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (step.mediaBase64.isNotEmpty) ...[
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.end,
              children: [
                for (final att in step.mediaBase64)
                  if (att.isImage)
                    _buildImageThumb(context, att)
                  else
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHigh,
                        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          AgyFileIcon(att.name, size: 14),
                          const SizedBox(width: 6),
                          Text(
                            att.name,
                            style: Theme.of(context).textTheme.labelSmall,
                          ),
                        ],
                      ),
                    ),
              ],
            ),
            const SizedBox(height: 6),
          ],
          if (step.text.isNotEmpty)
            Align(
              alignment: Alignment.centerRight,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Material(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(24),
                    topRight: Radius.circular(8),
                    bottomLeft: Radius.circular(24),
                    bottomRight: Radius.circular(24),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
                    child: SelectionArea(
                      contextMenuBuilder: (ctx, selectableRegionState) {
                        final items = List<ContextMenuButtonItem>.from(
                          selectableRegionState.contextMenuButtonItems,
                        );
                        if (widget.onAddToChat != null) {
                          items.insert(
                            0,
                            ContextMenuButtonItem(
                              label: 'Add to Chat',
                              onPressed: () {
                                ContextMenuController.removeAny();
                                widget.onAddToChat!(step.text);
                              },
                            ),
                          );
                        }
                        return AdaptiveTextSelectionToolbar.buttonItems(
                          anchors: selectableRegionState.contextMenuAnchors,
                          buttonItems: items,
                        );
                      },
                      child: Text(
                        step.text,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurface,
                              height: 1.5,
                            ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          Focus(
            canRequestFocus: false,
            onFocusChange: (focused) =>
                setState(() => _actionsFocused = focused),
            child: IgnorePointer(
              ignoring: !actionsVisible,
              child: AnimatedOpacity(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 140),
                opacity: actionsVisible ? 1.0 : 0.0,
                child: Padding(
                  padding: const EdgeInsets.only(top: 4, right: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _miniAction(
                        context,
                        icon: _copied
                            ? Icons.check_rounded
                            : Icons.copy_rounded,
                        tooltip: 'Copy message',
                        onTap: () => _copyText(step.text),
                      ),
                      if (widget.onEditMessage != null) ...[
                        const SizedBox(width: 2),
                        _miniAction(
                          context,
                          icon: Icons.edit_outlined,
                          tooltip: 'Edit & resend message',
                          onTap: widget.onEditMessage!,
                        ),
                      ],
                      if (widget.onRevertHere != null) ...[
                        const SizedBox(width: 2),
                        _miniAction(
                          context,
                          icon: Icons.history_rounded,
                          tooltip: 'Revert to here',
                          onTap: widget.onRevertHere!,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAssistantBlock(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    final hasThinking = widget.showThinking && step.thinking.trim().isNotEmpty;
    final hasText = step.text.trim().isNotEmpty;
    final activelyThinking =
        step.isRunning && step.thinking.isNotEmpty && step.text.isEmpty;

    if (!hasThinking &&
        !hasText &&
        step.mediaBase64.isEmpty &&
        !step.waitingForInteraction) {
      return const SizedBox.shrink();
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (hasThinking) ...[
          Align(
            alignment: Alignment.centerLeft,
            child: Material(
              color: scheme.surfaceContainerLow,
              borderRadius: ExpressiveShape.radius(
                _thinkingExpanded ? 10 : 7,
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => setState(() => _thinkingExpanded = !_thinkingExpanded),
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: _thinkingExpanded ? 12 : 7,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisSize:
                            _thinkingExpanded ? MainAxisSize.max : MainAxisSize.min,
                        children: [
                          if (activelyThinking)
                            ChatRunningIndicator(
                              size: 14,
                              strokeWidth: 2,
                              color: scheme.primary,
                            )
                          else
                            Icon(
                              Icons.psychology_alt_rounded,
                              size: 16,
                              color: scheme.primary,
                            ),
                          const SizedBox(width: 8),
                          Flexible(
                            fit: _thinkingExpanded ? FlexFit.tight : FlexFit.loose,
                            child: ElapsedDurationLabel(
                              active: activelyThinking,
                              anchor: step.startedAt ?? _localStart,
                              label: () => _thinkingLabel(step),
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          AnimatedRotation(
                            turns: _thinkingExpanded ? 0.5 : 0.0,
                            duration: MediaQuery.disableAnimationsOf(context)
                                ? Duration.zero
                                : ExpressiveMotion.durationFast,
                            curve: ExpressiveMotion.emphasizedDecelerate,
                            child: Icon(
                              Icons.expand_more_rounded,
                              size: 16,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                      AgyAnimatedSize(
                        duration: ExpressiveMotion.durationFast,
                        curve: ExpressiveMotion.emphasizedDecelerate,
                        alignment: Alignment.topLeft,
                        child: _thinkingExpanded
                            ? Padding(
                                padding: const EdgeInsets.only(top: 10),
                                child: SelectableText(
                                  step.thinking,
                                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                        color: scheme.onSurfaceVariant,
                                        height: 1.5,
                                      ),
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (hasText || step.mediaBase64.isNotEmpty) const SizedBox(height: 12),
        ],
        if (step.mediaBase64.isNotEmpty) ...[
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final att in step.mediaBase64)
                if (att.isImage) _buildImageThumb(context, att, size: 180),
            ],
          ),
          if (hasText) const SizedBox(height: 10),
        ],
        if (hasText) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: AgyMarkdownView(
              data: step.text,
              isStreaming: step.isRunning,
              codeFontSize: widget.codeFontSize,
              controller: widget.controller,
              onOpenFile: widget.onOpenFile,
              onAddToChat: widget.onAddToChat,
              onOpenCustomization: widget.onOpenCustomization,
              onOpenSidecar: widget.onOpenSidecar,
              onOpenConversation: widget.onOpenConversation,
            ),
          ),
          if (widget.turnFooter != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: widget.turnFooter!,
            ),
          if (widget.showActionBar && !step.isRunning)
            _buildAssistantActionBar(context, step),
        ],
        if (step.waitingForInteraction) _buildInteractionSection(context, step),
      ],
    );
  }

  Widget _buildAssistantActionBar(BuildContext context, ChatStep step) {
    final theme = Theme.of(context);
    final captionStyle = theme.textTheme.labelSmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.75),
    );
    final timestamp = step.completedAt ?? step.startedAt;
    final usage = widget.tokenUsage;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Wrap(
            spacing: 2,
            children: [
              _miniAction(
                context,
                icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
                tooltip: 'Copy response',
                onTap: () => _copyText(step.text),
              ),
              if (widget.onFeedback != null && step.messageId.isNotEmpty) ...[
                _miniAction(
                  context,
                  icon: _feedbackGiven == true
                      ? Icons.thumb_up_rounded
                      : Icons.thumb_up_outlined,
                  tooltip: 'Good response',
                  active: _feedbackGiven == true,
                  onTap: () {
                    setState(() => _feedbackGiven = true);
                    widget.onFeedback!(true);
                  },
                ),
                _miniAction(
                  context,
                  icon: _feedbackGiven == false
                      ? Icons.thumb_down_rounded
                      : Icons.thumb_down_outlined,
                  tooltip: 'Bad response',
                  active: _feedbackGiven == false,
                  onTap: () {
                    setState(() => _feedbackGiven = false);
                    widget.onFeedback!(false);
                  },
                ),
              ],
              if (widget.onRevertHere != null)
                _miniAction(
                  context,
                  icon: Icons.history_rounded,
                  tooltip: 'Revert to this step',
                  onTap: widget.onRevertHere!,
                ),
            ],
          ),
          if (timestamp != null)
            Text(_relativeAgeLabel(timestamp), style: captionStyle),
          if (step.modelLabel.isNotEmpty)
            Text(step.modelLabel, style: captionStyle),
          if (usage != null && usage.hasData)
            Tooltip(
              message: usage.tooltipText,
              child: Text(
                usage.compactLabel,
                style: captionStyle?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _miniAction(
    BuildContext context, {
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    bool active = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(
            icon,
            size: 15,
            color: active ? scheme.primary : scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  Future<void> _openImageLightbox(
    BuildContext context,
    PendingAttachment att,
    Uint8List? bytes,
  ) async {
    final path = att.filePath;
    final file = path == null ? null : File(path);
    if (bytes == null && (file == null || !await file.exists())) return;
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      barrierColor: Colors.black.withValues(alpha: 0.82),
      builder: (dialogCtx) {
        final scheme = Theme.of(dialogCtx).colorScheme;
        final cacheWidth = boundedImageCachePxForDpr(
          1920,
          MediaQuery.devicePixelRatioOf(dialogCtx),
          maxPx: 2560,
        );
        return Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.all(24),
          child: Material(
            color: scheme.surfaceContainerLow,
            borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1080, maxHeight: 780),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 10, 8),
                    child: Row(
                      children: [
                        Icon(Icons.image_outlined, size: 16, color: scheme.primary),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            att.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(dialogCtx).textTheme.labelLarge?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Close',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => Navigator.of(dialogCtx).pop(),
                          icon: const Icon(Icons.close_rounded, size: 18),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: Container(
                      color: scheme.surfaceContainerLowest,
                      padding: const EdgeInsets.all(12),
                      child: InteractiveViewer(
                        minScale: 0.5,
                        maxScale: 6.0,
                        child: Center(
                          child: bytes != null
                              ? Image.memory(
                                  bytes,
                                  fit: BoxFit.contain,
                                  cacheWidth: cacheWidth,
                                )
                              : Image.file(
                                  file!,
                                  fit: BoxFit.contain,
                                  cacheWidth: cacheWidth,
                                  errorBuilder: (_, _, _) =>
                                      const Text('Image unavailable.'),
                                ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildImageThumb(
    BuildContext context,
    PendingAttachment att, {
    double size = 120,
  }) {
    final bytes = att.base64Data.isNotEmpty
        ? decodeBase64Cached(att.base64Data)
        : null;
    final path = att.filePath;
    final cacheHeight = boundedImageCachePxForDpr(
      size,
      MediaQuery.devicePixelRatioOf(context),
    );
    Widget? img;
    if (bytes != null) {
      img = Image.memory(
        bytes,
        width: size,
        height: size,
        fit: BoxFit.cover,
        cacheHeight: cacheHeight,
        gaplessPlayback: true,
      );
    } else if (path != null) {
      img = Image.file(
        File(path),
        width: size,
        height: size,
        fit: BoxFit.cover,
        cacheHeight: cacheHeight,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
      );
    }
    if (img == null) return const SizedBox.shrink();
    return Tooltip(
      message: '${att.name} (click to preview)',
      child: ClipRRect(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        child: ChatImagePreview(
          label: 'Preview ${att.name}',
          onTap: () => _openImageLightbox(context, att, bytes),
          image: img,
        ),
      ),
    );
  }

  Widget _buildChecklistCard(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final items = step.checklistItems;
    if (items.isEmpty) return const SizedBox.shrink();

    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: ExpressiveShape.radius(10),
        side: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < items.length; i++)
              Padding(
                padding: EdgeInsets.only(top: i == 0 ? 0 : 7),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    _checklistStatusIcon(items[i].status, scheme),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        items[i].title,
                        style: textTheme.bodySmall?.copyWith(
                          color: items[i].status == 'in_progress'
                              ? scheme.onSurface
                              : (items[i].status == 'failed'
                                  ? scheme.error
                                  : scheme.onSurfaceVariant),
                          fontWeight: items[i].status == 'in_progress'
                              ? FontWeight.w600
                              : FontWeight.w400,
                          decoration: items[i].status == 'skipped'
                              ? TextDecoration.lineThrough
                              : null,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _checklistStatusIcon(String status, ColorScheme scheme) {
    switch (status) {
      case 'done':
        return Icon(
          Icons.check_circle_outline_rounded,
          size: 15,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
        );
      case 'in_progress':
        return ChatRunningIndicator(
          size: 14,
          strokeWidth: 1.8,
          color: scheme.primary,
        );
      case 'failed':
        return Icon(
          Icons.error_outline_rounded,
          size: 15,
          color: scheme.error,
        );
      case 'skipped':
        return Icon(
          Icons.remove_circle_outline_rounded,
          size: 15,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
        );
      default:
        return Icon(
          Icons.radio_button_unchecked_rounded,
          size: 15,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.5),
        );
    }
  }

  Widget _buildNotifyCard(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    return ExpressiveCard(
      color: scheme.surfaceContainerLow,
      corner: 10,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const ExpressiveIconBadge(
                icon: Icons.campaign_rounded,
                size: 28,
                iconSize: 16,
                accent: ExpressiveAccent.primary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  step.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          if (step.text.isNotEmpty) ...[
            const SizedBox(height: 10),
            AgyMarkdownView(
              data: step.text,
              isStreaming: step.isRunning,
              codeFontSize: widget.codeFontSize,
              controller: widget.controller,
              onOpenFile: widget.onOpenFile,
              onOpenCustomization: widget.onOpenCustomization,
              onOpenSidecar: widget.onOpenSidecar,
              onOpenConversation: widget.onOpenConversation,
            ),
          ],
          if (step.fileUri != null && widget.onOpenFile != null) ...[
            const SizedBox(height: 10),
            ActionChip(
              avatar: const Icon(Icons.description_outlined, size: 16),
              label: Text(
                step.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onPressed: () => widget.onOpenFile!(step.fileUri!),
            ),
          ],
          if (step.waitingForInteraction) _buildInteractionSection(context, step),
        ],
      ),
    );
  }

  Widget _buildTaskBoundary(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    return ExpressiveCard(
      color: scheme.surfaceContainerLow,
      corner: 10,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        children: [
          const ExpressiveIconBadge(
            icon: Icons.checklist_rounded,
            size: 32,
            iconSize: 18,
            accent: ExpressiveAccent.secondary,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  step.title,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
                if (step.subtitle.isNotEmpty)
                  Text(
                    step.subtitle,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorCard(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    final hasDetails = step.codeOrOutput.trim().isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExpressiveNotice(
          color: scheme.error,
          icon: Icons.error_outline_rounded,
          text: step.text,
          action: hasDetails
              ? TextButton(
                  onPressed: () =>
                      setState(() => _detailsExpanded = !_detailsExpanded),
                  child: Text(_detailsExpanded ? 'Hide details' : 'Details'),
                )
              : null,
        ),
        if (hasDetails && _detailsExpanded)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Material(
              color: scheme.surfaceContainerLow,
              borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: SelectableText(
                  step.codeOrOutput,
                  style: TextStyle(
                    fontFamily: kCodeFontFamily,
                    fontSize: widget.codeFontSize - 0.5,
                    height: 1.45,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildToolPill(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    final hasBody = step.codeOrOutput.trim().isNotEmpty ||
        (step.kind == ChatStepKind.runCommand && step.text.isNotEmpty);
    final owningPlugin = step.kind == ChatStepKind.mcpTool &&
            widget.controller != null &&
            step.mcpServerName.isNotEmpty
        ? widget.controller!.findPluginForMcpServer(step.mcpServerName)
        : null;
    final hasProgress = step.kind == ChatStepKind.mcpTool &&
        step.mcpProgressTotal != null &&
        step.mcpProgressTotal! > 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Material(
          color: step.waitingForInteraction
              ? scheme.primaryContainer.withValues(alpha: 0.45)
              : scheme.surfaceContainerLow,
          borderRadius: ExpressiveShape.radius(10),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                onTap: hasBody
                    ? () => setState(() => _detailsExpanded = !_detailsExpanded)
                    : (step.fileUri != null && widget.onOpenFile != null
                        ? () => widget.onOpenFile!(step.fileUri!)
                        : null),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _ToolPillHeader(
                      step: step,
                      expanded: _detailsExpanded,
                      hasBody: hasBody,
                    ),
                    if (owningPlugin != null ||
                        step.mcpProgressMessage.isNotEmpty ||
                        hasProgress)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                if (owningPlugin != null)
                                  InlineCustomizationPill(
                                    label: owningPlugin.effectiveDisplayName,
                                    dirName: owningPlugin.effectiveDirName,
                                    controller: widget.controller,
                                    onTap: widget.onOpenCustomization == null
                                        ? null
                                        : () => widget.onOpenCustomization!(
                                              owningPlugin.effectiveDirName,
                                            ),
                                  ),
                                if (step.mcpProgressMessage.isNotEmpty)
                                  Text(
                                    step.mcpProgressMessage,
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(
                                          color: scheme.onSurfaceVariant,
                                        ),
                                  ),
                              ],
                            ),
                            if (hasProgress) ...[
                              const SizedBox(height: 6),
                              LinearProgressIndicator(
                                value: ((step.mcpProgress ?? 0) /
                                        step.mcpProgressTotal!)
                                    .clamp(0.0, 1.0),
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ],
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              if (step.kind == ChatStepKind.mcpTool &&
                  step.mediaBase64.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final att in step.mediaBase64)
                        if (att.isImage)
                          _buildImageThumb(context, att, size: 160),
                    ],
                  ),
                ),
              if (_detailsExpanded && hasBody)
                Container(
                  color: scheme.surfaceContainer,
                  constraints: const BoxConstraints(maxHeight: 240),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(12),
                    child: SelectableText(
                      step.codeOrOutput.isNotEmpty ? step.codeOrOutput : step.text,
                      style: TextStyle(
                        fontFamily: kCodeFontFamily,
                        fontSize: widget.codeFontSize - 0.5,
                        height: 1.45,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                ),
              if (step.waitingForInteraction)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                  child: _buildInteractionSection(context, step),
                ),
            ],
          ),
        ),
        if (step.mcpAppView != null)
          McpAppInlineCard(
            appView: step.mcpAppView!,
            serverName: step.mcpServerName,
            toolName: step.mcpToolName,
            toolArgsJson: step.mcpToolArgsJson,
            cascadeId: widget.cascadeId,
            pluginName: owningPlugin?.effectiveDisplayName,
            controller: widget.controller,
            onOpenInSidePane: widget.onOpenMcpAppInSidePane == null
                ? null
                : () => widget.onOpenMcpAppInSidePane!(
                      step.mcpAppView!,
                      step.mcpServerName,
                      step.mcpToolName,
                      toolArgsJson: step.mcpToolArgsJson,
                      cascadeId: widget.cascadeId,
                    ),
          ),
      ],
    );
  }

  Widget _buildInteractionSection(BuildContext context, ChatStep step) {
    final askSpec = step.requestedInteraction?['askQuestion'] as Map<String, dynamic>?;
    if (askSpec != null && widget.onSubmitAskQuestion != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: _AskQuestionCard(
          spec: askSpec,
          onSubmit: widget.onSubmitAskQuestion!,
        ),
      );
    }

    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: OverflowBar(
        alignment: MainAxisAlignment.spaceBetween,
        spacing: 6,
        overflowSpacing: 6,
        overflowAlignment: OverflowBarAlignment.end,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.verified_user_outlined,
                size: 16,
                color: scheme.primary,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  'Action requires approval',
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              TextButton(
                onPressed: widget.onRejectInteraction,
                child: const Text('Deny'),
              ),
              FilledButton(
                onPressed: widget.onApproveInteraction,
                child: const Text('Allow'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AskQuestionCard extends StatefulWidget {
  const _AskQuestionCard({
    required this.spec,
    required this.onSubmit,
  });

  final Map<String, dynamic> spec;
  final void Function(List<Map<String, dynamic>> responses, {bool cancelled}) onSubmit;

  @override
  State<_AskQuestionCard> createState() => _AskQuestionCardState();
}

class _AskQuestionCardState extends State<_AskQuestionCard> {
  final Map<int, Set<String>> _selected = {};
  final Map<int, TextEditingController> _writeIns = {};

  List<Map<String, dynamic>> get _questions =>
      (widget.spec['questions'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();

  @override
  void dispose() {
    for (final c in _writeIns.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit({bool cancelled = false}) {
    final qs = _questions;
    final responses = <Map<String, dynamic>>[];
    for (var i = 0; i < qs.length; i++) {
      final q = qs[i];
      final sel = (_selected[i] ?? const <String>{}).toList();
      final custom = _writeIns[i]?.text.trim() ?? '';
      responses.add({
        'question': q['question']?.toString() ?? '',
        'selectedOptionIds': sel,
        if (custom.isNotEmpty) 'writeInResponse': custom,
        'skipped': cancelled || (sel.isEmpty && custom.isEmpty),
      });
    }
    widget.onSubmit(responses, cancelled: cancelled);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final qs = _questions;
    return ExpressiveCard(
      color: scheme.surfaceContainer,
      corner: 10,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var qi = 0; qi < qs.length; qi++) ...[
            if (qi > 0) const SizedBox(height: 14),
            Text(
              qs[qi]['question']?.toString() ?? '',
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final rawOpt in (qs[qi]['options'] as List<dynamic>? ?? const []))
                  if (rawOpt is Map<String, dynamic>)
                    () {
                      final oid = rawOpt['id']?.toString() ??
                          rawOpt['label']?.toString() ??
                          rawOpt['text']?.toString() ??
                          '';
                      final label = rawOpt['label']?.toString() ??
                          rawOpt['text']?.toString() ??
                          oid;
                      final multi = qs[qi]['isMultiSelect'] == true;
                      final isSel = (_selected[qi] ?? const <String>{}).contains(oid);
                      return FilterChip(
                        selected: isSel,
                        label: Text(label),
                        onSelected: (v) {
                          setState(() {
                            final set = _selected.putIfAbsent(qi, () => <String>{});
                            if (!multi) set.clear();
                            if (v) {
                              set.add(oid);
                            } else {
                              set.remove(oid);
                            }
                          });
                        },
                      );
                    }(),
              ],
            ),
            const SizedBox(height: 8),
            Material(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12),
              child: TextField(
                controller: _writeIns.putIfAbsent(qi, () => TextEditingController()),
                style: Theme.of(context).textTheme.bodySmall,
                decoration: const InputDecoration(
                  hintText: 'Other (optional)…',
                  isDense: true,
                  contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
              ),
            ),
          ],
          const SizedBox(height: 12),
          OverflowBar(
            alignment: MainAxisAlignment.end,
            spacing: 8,
            overflowSpacing: 8,
            overflowAlignment: OverflowBarAlignment.end,
            children: [
              TextButton(
                onPressed: () => _submit(cancelled: true),
                child: const Text('Skip'),
              ),
              FilledButton(
                onPressed: () => _submit(),
                child: const Text('Submit'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class ChatRunningIndicator extends StatelessWidget {
  const ChatRunningIndicator({
    super.key,
    required this.size,
    required this.strokeWidth,
    required this.color,
  });

  final double size;
  final double strokeWidth;
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: MediaQuery.disableAnimationsOf(context)
        ? Icon(
            Icons.hourglass_top_rounded,
            size: size,
            color: color,
            semanticLabel: 'In progress',
          )
        : CircularProgressIndicator(strokeWidth: strokeWidth, color: color),
  );
}

class ElapsedDurationLabel extends StatefulWidget {
  const ElapsedDurationLabel({
    super.key,
    required this.active,
    required this.label,
    this.anchor,
    this.style,
  });

  final bool active;
  final String Function() label;
  final DateTime? anchor;
  final TextStyle? style;

  @override
  State<ElapsedDurationLabel> createState() => _ElapsedDurationLabelState();
}

class _ElapsedDurationLabelState extends State<ElapsedDurationLabel> {
  Timer? _timer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant ElapsedDurationLabel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimer();
  }

  void _syncTimer() {
    final visible = TickerMode.valuesOf(context).enabled;
    if (widget.active && visible) {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final base = widget.style;
    final effectiveStyle = (base ?? const TextStyle()).copyWith(
      fontFeatures: base?.fontFeatures ?? const [FontFeature.tabularFigures()],
    );
    return Text(
      widget.label(),
      style: effectiveStyle,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

class _ToolPillHeader extends StatelessWidget {
  const _ToolPillHeader({
    required this.step,
    required this.expanded,
    required this.hasBody,
  });

  final ChatStep step;
  final bool expanded;
  final bool hasBody;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final icon = switch (step.kind) {
      ChatStepKind.runCommand => Icons.terminal_rounded,
      ChatStepKind.viewFile => Icons.visibility_outlined,
      ChatStepKind.codeAction => Icons.edit_note_rounded,
      ChatStepKind.mcpTool => Icons.extension_rounded,
      ChatStepKind.search => Icons.search_rounded,
      _ => Icons.handyman_outlined,
    };

    final stepDur = step.effectiveThinkingDuration;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // The icon, gaps, and disclosure arrow take at most 79 logical pixels.
          final labelWidth = (constraints.maxWidth - 80).clamp(
            0.0,
            double.infinity,
          );
          return Row(
            children: [
              if (step.isRunning)
                ChatRunningIndicator(
                  size: 15,
                  strokeWidth: 2,
                  color: scheme.primary,
                )
              else
                Icon(icon, size: 17, color: scheme.primary),
              const SizedBox(width: 10),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: labelWidth * (step.subtitle.isEmpty ? 0.60 : 0.38),
                ),
                child: Text(
                  step.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelLarge
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              if (step.text.isNotEmpty) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    step.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ] else
                const Spacer(),
              if (stepDur != null && !step.isRunning) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: labelWidth * 0.15),
                  child: Text(
                    formatThoughtDuration(stepDur),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
              if (step.subtitle.isNotEmpty) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: labelWidth * 0.25),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      step.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ],
              if (step.exitCode != null) ...[
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: labelWidth * 0.20),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: step.exitCode == 0
                          ? scheme.tertiaryContainer
                          : scheme.errorContainer,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      'exit ${step.exitCode}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: step.exitCode == 0
                            ? scheme.onTertiaryContainer
                            : scheme.onErrorContainer,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ],
              if (hasBody) ...[
                const SizedBox(width: 4),
                Icon(
                  expanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 18,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}
