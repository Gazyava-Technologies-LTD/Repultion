import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/chat/interaction_decision.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../pages/chat/composer.dart'
    show InlineSideQuestionMentionChip, kConversationMentionPattern;
import '../pages/chat/voice_controls.dart' show VoiceModeIcon;
import '../theme.dart' show kCodeFontFamily;
import 'agy_animated_size.dart';
import 'file_icon.dart';
import 'image_lightbox.dart';
import 'markdown_view.dart';
import 'plugin_chat_widgets.dart';
import 'verification_required_card.dart';
import 'work_steps_group.dart' show VirtualizedStepCodeBox;

@visibleForTesting
DateTime Function()? debugRelativeAgeNow;

class _MinuteTicker {
  Timer? _timer;
  final Set<VoidCallback> _listeners = {};

  void addListener(VoidCallback listener) {
    if (_listeners.add(listener) && _timer == null) {
      _timer = Timer.periodic(const Duration(minutes: 1), (_) {
        for (final callback in List<VoidCallback>.of(_listeners)) {
          callback();
        }
      });
    }
  }

  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
    if (_listeners.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }
}

final _sharedMinuteTicker = _MinuteTicker();

class _RelativeAgeLabel extends StatefulWidget {
  const _RelativeAgeLabel({required this.timestamp, this.style});

  final DateTime timestamp;
  final TextStyle? style;

  @override
  State<_RelativeAgeLabel> createState() => _RelativeAgeLabelState();
}

class _RelativeAgeLabelState extends State<_RelativeAgeLabel> {
  bool _subscribed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (visible && !_subscribed) {
      _sharedMinuteTicker.addListener(_onTick);
      _subscribed = true;
    } else if (!visible && _subscribed) {
      _sharedMinuteTicker.removeListener(_onTick);
      _subscribed = false;
    }
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (_subscribed) {
      _sharedMinuteTicker.removeListener(_onTick);
      _subscribed = false;
    }
    super.dispose();
  }

  String _format() {
    final now = (debugRelativeAgeNow ?? DateTime.now)().toUtc();
    final diff = now.difference(widget.timestamp.toUtc());
    if (diff.isNegative || diff.inMinutes < 1) return context.tr('just now');
    if (diff.inMinutes < 60) return context.tr('{0}m ago', [diff.inMinutes]);
    if (diff.inHours < 24) return context.tr('{0}h ago', [diff.inHours]);
    return context.tr('{0}d ago', [diff.inDays]);
  }

  @override
  Widget build(BuildContext context) => Text(_format(), style: widget.style);
}

/// Borderless Material 3 Expressive step renderer implementing 1:1
/// Antigravity 2.0 features: live `Thinking for Ns…` / `Thought for Ns` timer,
/// message action bar (Copy, Feedback, Revert), inline media previews,
/// tool execution durations, and interactive `AskQuestion` / approval cards.
class ChatStepCard extends StatefulWidget {
  const ChatStepCard({
    super.key,
    required this.step,
    required this.showThinking,
    required this.codeFontSize,
    this.conversationRunning = false,
    this.showActionBar = true,
    this.controller,
    this.cascadeId,
    this.tokenUsage,
    this.turnTiming,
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
    this.onSubmitElicitation,
    this.showProceedArtifact = false,
    this.onProceedArtifact,
    this.interactionBusy = false,
    this.interactionAnswered = false,
    this.feedbackGiven,
    this.onFeedback,
    this.onRevertHere,
    this.onEditMessage,
    this.onInsertToMain,
    this.userBubbleHeader,
  });

  final ChatStep step;
  final bool showThinking;
  final double codeFontSize;
  final bool conversationRunning;
  final bool showActionBar;
  final AgyController? controller;
  final String? cascadeId;
  final StepTokenUsage? tokenUsage;
  final TurnElapsedTiming? turnTiming;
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
  final void Function({required String action, String? contentJson})?
      onSubmitElicitation;
  final bool showProceedArtifact;
  final Future<bool> Function()? onProceedArtifact;
  final bool interactionBusy;
  final bool interactionAnswered;
  final bool? feedbackGiven;
  final ValueChanged<bool>? onFeedback;
  final VoidCallback? onRevertHere;
  final VoidCallback? onEditMessage;
  final VoidCallback? onInsertToMain;
  final Widget? userBubbleHeader;

  @override
  State<ChatStepCard> createState() => _ChatStepCardState();
}

class _ChatStepCardState extends State<ChatStepCard> {
  static const int _maxMcpArgsPreviewBytes = 4096;
  static const JsonEncoder _prettyJsonEncoder = JsonEncoder.withIndent('  ');

  bool _thinkingExpanded = false;
  bool _detailsExpanded = false;
  bool _showFullMcpArgs = false;
  String? _cachedMcpArgsRaw;
  ({String full, String preview, bool truncated})? _cachedMcpArgs;
  bool _hovered = false;
  bool _actionsFocused = false;
  bool _copied = false;
  bool _proceeding = false;
  bool _proceeded = false;
  bool? _feedbackGiven; // fallback when no controller/feedbackGiven prop
  String _userSelectedText = '';
  Timer? _copyReset;
  DateTime? _localStart;
  Duration? _localCapturedDuration;

  static bool _defaultDetailsExpanded(ChatStep step) =>
      step.waitingForInteraction && step.kind != ChatStepKind.error;

  @override
  void initState() {
    super.initState();
    _detailsExpanded = _defaultDetailsExpanded(widget.step);
    _syncThinkingDuration();
  }

  @override
  void didUpdateWidget(covariant ChatStepCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.step.index != widget.step.index ||
        oldWidget.step.waitingForInteraction !=
            widget.step.waitingForInteraction) {
      _detailsExpanded = _defaultDetailsExpanded(widget.step);
    }
    if (oldWidget.step.index != widget.step.index ||
        oldWidget.step.mcpToolArgsJson != widget.step.mcpToolArgsJson) {
      _showFullMcpArgs = false;
      _cachedMcpArgsRaw = null;
      _cachedMcpArgs = null;
    }
    if (oldWidget.step.index != widget.step.index ||
        oldWidget.step.text != widget.step.text) {
      _userSelectedText = '';
    }
    if (oldWidget.step.index != widget.step.index ||
        oldWidget.cascadeId != widget.cascadeId) {
      _proceeding = false;
      _proceeded = false;
    }
    _syncThinkingDuration();
  }

  bool get _isStepLive => widget.conversationRunning && widget.step.isRunning;

  void _syncThinkingDuration() {
    final step = widget.step;
    final activelyThinking =
        step.kind == ChatStepKind.plannerResponse &&
        _isStepLive &&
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
        _isStepLive && step.thinking.isNotEmpty && step.text.isEmpty;
    if (activelyThinking) {
      final start = step.startedAt ?? _localStart;
      if (start != null) {
        final elapsedMs = DateTime.now().difference(start).inMilliseconds;
        final secs = elapsedMs < 500 ? 1 : (elapsedMs + 500) ~/ 1000;
        return context.tr('Thinking for {0}…', [formatThoughtDuration(Duration(seconds: secs))]);
      }
      return context.tr('Thinking…');
    }
    final dur = step.effectiveThinkingDuration ?? _localCapturedDuration;
    if (dur != null) {
      return context.tr('Thought for {0}', [formatThoughtDuration(dur)]);
    }
    return context.tr('Thought process');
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
    final voiceMsg = step.voiceUserMessage;
    final visibleMedia = step.visibleUserMedia;
    final displayText = step.displayUserText;
    final talkerLines = voiceMsg?.talkerLines ?? const <VoiceContextLine>[];
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (visibleMedia.isNotEmpty) ...[
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.end,
              children: [
                for (final att in visibleMedia)
                  if (att.isImage)
                    _buildImageThumb(context, att)
                  else
                    Tooltip(
                      message: att.name,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 280),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerHigh,
                            borderRadius: ExpressiveShape.radius(
                              ExpressiveShape.medium,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              AgyFileIcon(att.name, size: 14),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  att.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.labelSmall,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
              ],
            ),
            const SizedBox(height: 6),
          ],
          if (displayText.isNotEmpty || widget.userBubbleHeader != null)
            Align(
              alignment: Alignment.centerRight,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Material(
                  color: scheme.surfaceContainerHigh,
                  shape: RoundedRectangleBorder(
                    borderRadius: widget.userBubbleHeader != null
                        ? ExpressiveShape.radius(ExpressiveShape.large)
                        : const BorderRadius.only(
                            topLeft: Radius.circular(24),
                            topRight: Radius.circular(8),
                            bottomLeft: Radius.circular(24),
                            bottomRight: Radius.circular(24),
                          ),
                    side: widget.userBubbleHeader != null
                        ? BorderSide(
                            color: scheme.outlineVariant.withValues(alpha: 0.45),
                          )
                        : BorderSide.none,
                  ),
                  child: Padding(
                    padding: widget.userBubbleHeader != null
                        ? const EdgeInsets.fromLTRB(12, 10, 12, 13)
                        : const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 13,
                          ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (widget.userBubbleHeader != null) ...[
                          widget.userBubbleHeader!,
                          if (displayText.isNotEmpty) const SizedBox(height: 10),
                        ],
                        if (displayText.isNotEmpty)
                          Padding(
                            padding: widget.userBubbleHeader != null
                                ? const EdgeInsets.symmetric(horizontal: 4)
                                : EdgeInsets.zero,
                            child: SelectionArea(
                              onSelectionChanged: (content) {
                                _userSelectedText =
                                    content?.plainText.trim() ?? '';
                              },
                              contextMenuBuilder: (ctx, selectableRegionState) {
                                final items = List<ContextMenuButtonItem>.from(
                                  selectableRegionState.contextMenuButtonItems,
                                );
                                if (widget.onAddToChat != null &&
                                    _userSelectedText.isNotEmpty) {
                                  final quote = _userSelectedText;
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
                                  anchors: selectableRegionState
                                      .contextMenuAnchors,
                                  buttonItems: items,
                                );
                              },
                              child: voiceMsg != null
                                  ? Row(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 3,
                                          ),
                                          child: Tooltip(
                                            message: context.tr('Voice mode'),
                                            child: VoiceModeIcon(
                                              color: scheme.onSurfaceVariant,
                                              size: 16,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Flexible(
                                          child: _buildUserMessageText(
                                            context,
                                            displayText,
                                          ),
                                        ),
                                      ],
                                    )
                                  : _buildUserMessageText(context, displayText),
                            ),
                          ),
                      ],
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
                            ? Symbols.check_rounded
                            : Symbols.content_copy_rounded,
                        tooltip: context.tr('Copy message'),
                        onTap: () => _copyText(displayText),
                      ),
                      if (widget.onEditMessage != null) ...[
                        const SizedBox(width: 2),
                        _miniAction(
                          context,
                          icon: Symbols.edit_rounded,
                          tooltip: context.tr('Edit & resend message'),
                          onTap: widget.onEditMessage!,
                        ),
                      ],
                      if (widget.onRevertHere != null) ...[
                        const SizedBox(width: 2),
                        _miniAction(
                          context,
                          icon: Symbols.history_rounded,
                          tooltip: context.tr('Revert to here'),
                          onTap: widget.onRevertHere!,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (talkerLines.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Icon(
                        Symbols.graphic_eq_rounded,
                        size: 14,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        talkerLines.map((l) => l.text).join('\n'),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          height: 1.4,
                        ),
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

  Widget _buildAssistantBlock(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    final hasThinking = widget.showThinking && step.thinking.trim().isNotEmpty;
    final hasText = step.text.trim().isNotEmpty;
    final activelyThinking =
        _isStepLive && step.thinking.isNotEmpty && step.text.isEmpty;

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
                _thinkingExpanded
                    ? ExpressiveShape.large
                    : ExpressiveShape.full,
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
                              size: 16,
                              strokeWidth: 2.2,
                              color: scheme.primary,
                            )
                          else
                            Icon(
                              Symbols.psychology_alt_rounded,
                              size: 16,
                              color: scheme.primary,
                            ),
                          const SizedBox(width: 8),
                          Flexible(
                            fit: _thinkingExpanded ? FlexFit.tight : FlexFit.loose,
                            child: ElapsedDurationLabel(
                              active: activelyThinking,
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
                              Symbols.expand_more_rounded,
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
        if (hasText)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: AgyMarkdownView(
              data: step.text,
              isStreaming: _isStepLive,
              codeFontSize: widget.codeFontSize,
              controller: widget.controller,
              onOpenFile: widget.onOpenFile,
              onAddToChat: widget.onAddToChat,
              onOpenCustomization: widget.onOpenCustomization,
              onOpenSidecar: widget.onOpenSidecar,
              onOpenConversation: widget.onOpenConversation,
            ),
          ),
        if (hasText || step.mediaBase64.isNotEmpty) ...[
          if (widget.turnFooter != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: widget.turnFooter!,
            ),
          if (widget.showActionBar && !_isStepLive)
            _buildAssistantActionBar(context, step),
        ],
        if (step.waitingForInteraction) _buildInteractionSection(context, step),
      ],
    );
  }

  Widget _buildUserMessageText(BuildContext context, String text) {
    final scheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.bodyMedium?.copyWith(
      color: scheme.onSurface,
      height: 1.5,
    );
    if (!text.contains('](conversation://')) {
      return Text(text, style: style);
    }
    final matches = kConversationMentionPattern.allMatches(text).toList();
    if (matches.isEmpty) return Text(text, style: style);
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final m in matches) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start), style: style));
      }
      final fallbackTitle = m.group(1)!.trim();
      final cid = m.group(2)!.trim();
      final resolved = widget.controller?.conversationChipInfo(
        cid,
        fallbackTitle: fallbackTitle,
      );
      final title = (resolved?.title.isNotEmpty == true)
          ? resolved!.title
          : fallbackTitle;
      final snippet = resolved?.snippet ?? '';
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: InlineSideQuestionMentionChip(
            title: title,
            snippet: snippet,
            onTap: widget.onOpenConversation != null
                ? () => widget.onOpenConversation!(cid)
                : null,
          ),
        ),
      );
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor), style: style));
    }
    return Text.rich(TextSpan(style: style, children: spans));
  }

  Widget _buildAssistantActionBar(BuildContext context, ChatStep step) {
    final theme = Theme.of(context);
    final captionStyle = theme.textTheme.labelSmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.75),
    );
    final timestamp = step.completedAt ?? step.startedAt;
    final usage = widget.tokenUsage;
    final turnTiming = widget.turnTiming;
    final feedback =
        widget.feedbackGiven ??
        (step.messageId.isNotEmpty && widget.controller != null
            ? widget.controller!.feedbackForMessage(step.messageId)
            : _feedbackGiven);

    void submitFeedback(bool positive) {
      if (feedback == positive) return;
      widget.onFeedback!(positive);
      if (widget.feedbackGiven == null) {
        if (widget.controller == null) {
          setState(() => _feedbackGiven = positive);
        } else {
          setState(() {});
        }
      }
    }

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
              if (step.text.trim().isNotEmpty)
                _miniAction(
                  context,
                  icon: _copied ? Symbols.check_rounded : Symbols.content_copy_rounded,
                  tooltip: context.tr('Copy response'),
                  onTap: () => _copyText(step.text),
                ),
              if (widget.onInsertToMain != null)
                _miniAction(
                  context,
                  key: const ValueKey('step_insert_to_main'),
                  icon: Symbols.subdirectory_arrow_left_rounded,
                  tooltip: context.tr('Insert to main conversation'),
                  onTap: widget.onInsertToMain!,
                ),
              if (widget.onFeedback != null && step.messageId.isNotEmpty) ...[
                _miniAction(
                  context,
                  icon: Symbols.thumb_up_rounded,
                  tooltip: context.tr('Good response'),
                  active: feedback == true,
                  onTap: () => submitFeedback(true),
                ),
                _miniAction(
                  context,
                  icon: Symbols.thumb_down_rounded,
                  tooltip: context.tr('Bad response'),
                  active: feedback == false,
                  onTap: () => submitFeedback(false),
                ),
              ],
              if (widget.onRevertHere != null)
                _miniAction(
                  context,
                  icon: Symbols.history_rounded,
                  tooltip: context.tr('Revert to this step'),
                  onTap: widget.onRevertHere!,
                ),
            ],
          ),
          if (timestamp != null)
            _RelativeAgeLabel(timestamp: timestamp, style: captionStyle),
          if (turnTiming != null)
            Tooltip(
              message: turnTiming.tooltipTextFor(
                Localizations.localeOf(context).languageCode,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Symbols.timer_rounded,
                    size: 12,
                    color: captionStyle?.color,
                  ),
                  const SizedBox(width: 3),
                  Text(
                    turnTiming.labelFor(
                      Localizations.localeOf(context).languageCode,
                    ),
                    style: captionStyle?.copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          if (step.modelLabel.isNotEmpty)
            Text(step.modelLabel, style: captionStyle),
          if (usage != null && usage.hasData)
            Tooltip(
              message: usage.tooltipTextFor(
                Localizations.localeOf(context).languageCode,
              ),
              child: Text(
                usage.compactLabelFor(
                  Localizations.localeOf(context).languageCode,
                ),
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
    Key? key,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    bool active = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      key: key,
      message: tooltip,
      child: InkWell(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(
            icon,
            size: 15,
            fill: active ? 1 : 0,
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
    final file = bytes == null && path != null
        ? await checkLocalImageFile(path)
        : null;
    if (bytes == null && file == null) return;
    if (!context.mounted) return;
    await showImageLightboxDialog(
      context,
      title: att.name,
      bytes: bytes,
      file: file,
    );
  }

  Widget _buildImageThumb(
    BuildContext context,
    PendingAttachment att, {
    double size = 120,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final bytes = att.base64Data.isNotEmpty
        ? decodeAttachmentBase64Cached(att)
        : null;
    final path = att.filePath;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final fileCachePx = boundedImageCachePxForDpr(
      size * 2,
      dpr,
      maxPx: 512,
    );
    final cache = bytes != null ? thumbnailCacheExtent(bytes, size, dpr) : null;
    const placeholder = Icon(Symbols.broken_image_rounded);
    Widget? img;
    if (bytes != null) {
      img = Image.memory(
        bytes,
        width: size,
        height: size,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        cacheWidth: cache?.cacheWidth,
        cacheHeight: cache?.cacheHeight,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) =>
            SizedBox.square(dimension: size, child: placeholder),
      );
    } else if (path != null) {
      img = CheckedLocalImage(
        path: fileUriToPath(path),
        placeholder: SizedBox.square(dimension: size, child: placeholder),
        buildImage: (file) => Image.file(
          file,
          width: size,
          height: size,
          fit: BoxFit.contain,
          filterQuality: FilterQuality.medium,
          cacheWidth: fileCachePx != null && fileCachePx < 256
              ? 256
              : fileCachePx,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => placeholder,
        ),
      );
    }
    if (img == null) return const SizedBox.shrink();
    return Tooltip(
      message: context.tr('{0} (click to preview)', [att.name]),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLowest,
          borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
        child: ClipRRect(
          borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
          child: Stack(
            children: [
              ChatImagePreview(
                label: context.tr('Preview {0}', [att.name]),
                onTap: () => _openImageLightbox(context, att, bytes),
                image: img,
              ),
              if (widget.controller != null &&
                  widget.controller!.serverStatus.isRunning &&
                  (att.base64Data.isNotEmpty ||
                      (att.effectiveUri?.isNotEmpty ?? false)))
                Positioned(
                  right: 4,
                  bottom: 4,
                  child: Material(
                    color: scheme.surface.withValues(alpha: 0.82),
                    shape: const CircleBorder(),
                    child: IconButton(
                      tooltip: context.tr('Save as artifact'),
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints.tightFor(
                        width: 26,
                        height: 26,
                      ),
                      padding: EdgeInsets.zero,
                      iconSize: 15,
                      onPressed: () async {
                        final savedUri = await widget.controller!
                            .saveMediaAsArtifact(
                              mimeType: att.mimeType,
                              inlineDataBase64: att.base64Data,
                              uri: att.effectiveUri ?? '',
                              description: att.name,
                            );
                        if (!context.mounted) return;
                        final savedName = savedUri != null
                            ? (fileUriToPath(savedUri)
                                      .split(RegExp(r'[/\\]'))
                                      .where((s) => s.isNotEmpty)
                                      .lastOrNull ??
                                  savedUri)
                            : '';
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              savedUri != null
                                  ? context.tr('Media saved as artifact: {0}', [
                                      savedName,
                                    ])
                                  : context.tr(
                                      'Failed to save media artifact.',
                                    ),
                            ),
                          ),
                        );
                      },
                      icon: Icon(
                        Symbols.bookmark_add_rounded,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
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
        borderRadius: ExpressiveShape.radius(12),
        side: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.30),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            for (final item in items)
              Semantics(
                label: '${_checklistStatusLabel(item.status)}: ${item.title}',
                excludeSemantics: true,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: SizedBox.square(
                        dimension: 16,
                        child: Center(
                          child: _checklistStatusIcon(item.status, scheme),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        item.title,
                        style: textTheme.bodyMedium?.copyWith(
                          color: switch (item.status) {
                            'done' => scheme.onSurfaceVariant.withValues(
                              alpha: 0.72,
                            ),
                            'in_progress' => scheme.onSurface,
                            'failed' => scheme.error,
                            'skipped' => scheme.onSurfaceVariant.withValues(
                              alpha: 0.55,
                            ),
                            _ => scheme.onSurface.withValues(alpha: 0.88),
                          },
                          fontWeight:
                              item.status == 'in_progress' ||
                                  item.status == 'failed'
                              ? FontWeight.w500
                              : FontWeight.w400,
                          decoration: item.status == 'skipped'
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

  String _checklistStatusLabel(String status) => switch (status) {
    'done' => context.tr('Done'),
    'in_progress' => context.tr('In progress'),
    'failed' => context.tr('Failed'),
    'skipped' => context.tr('Skipped'),
    _ => context.tr('Pending'),
  };

  Widget _checklistStatusIcon(String status, ColorScheme scheme) {
    switch (status) {
      case 'done':
        return Icon(
          Symbols.check_circle_rounded,
          size: 16,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
        );
      case 'in_progress':
        return _ChecklistActiveDots(
          color: scheme.onSurface.withValues(alpha: 0.88),
        );
      case 'failed':
        return Icon(
          Symbols.error_rounded,
          size: 16,
          color: scheme.error,
        );
      case 'skipped':
        return Icon(
          Symbols.remove_circle_outline_rounded,
          size: 16,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
        );
      default:
        return Icon(
          Symbols.radio_button_unchecked_rounded,
          size: 16,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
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
                icon: Symbols.campaign_rounded,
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
              isStreaming: _isStepLive,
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
              avatar: const Icon(Symbols.description_rounded, size: 16),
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
            icon: Symbols.checklist_rounded,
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
    final verification =
        step.verificationRequired ??
        parseAccountVerificationRequired(
          rawMap: step.raw,
          fallbackText: '${step.text}\n${step.codeOrOutput}',
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (verification != null)
          VerificationRequiredCard(
            info: verification,
            detailsExpanded: _detailsExpanded,
            onToggleDetails: hasDetails
                ? () => setState(() => _detailsExpanded = !_detailsExpanded)
                : null,
          )
        else
          ExpressiveNotice(
            color: scheme.error,
            icon: Symbols.error_rounded,
            text: step.text,
            action: hasDetails
                ? TextButton(
                    onPressed: () =>
                        setState(() => _detailsExpanded = !_detailsExpanded),
                    child: Text(
                      _detailsExpanded
                          ? context.tr('Hide details')
                          : context.tr('Details'),
                    ),
                  )
                : null,
          ),
        if (hasDetails && _detailsExpanded)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: VirtualizedStepCodeBox(
              text: step.codeOrOutput,
              fontSize: widget.codeFontSize - 0.5,
              diffMode: false,
              maxHeight: 240,
            ),
          ),
      ],
    );
  }

  Widget _buildToolPill(BuildContext context, ChatStep step) {
    if (step.isUrlArtifact) {
      return _UrlArtifactCard(
        step: step,
        controller: widget.controller,
        onOpenFile: widget.onOpenFile,
      );
    }
    final scheme = Theme.of(context).colorScheme;
    final hasMcpArgs =
        step.kind == ChatStepKind.mcpTool &&
        step.mcpToolArgsJson.trim().isNotEmpty;
    final hasCommandDetails =
        step.kind == ChatStepKind.runCommand &&
        (step.text.isNotEmpty ||
            (step.waitingForInteraction && step.subtitle.isNotEmpty));
    final hasBody =
        step.codeOrOutput.trim().isNotEmpty || hasCommandDetails || hasMcpArgs;
    final isHeaderInteractive =
        hasBody || (step.fileUri != null && widget.onOpenFile != null);
    final owningPlugin = step.kind == ChatStepKind.mcpTool &&
            widget.controller != null &&
            step.mcpServerName.isNotEmpty
        ? widget.controller!.findPluginForMcpServer(
            widget.controller!.mcpServers
                .where((m) => m.name == step.mcpServerName)
                .firstOrNull ??
            McpServerItem(name: step.mcpServerName, status: ''),
          )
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
              Semantics(
                button: isHeaderInteractive,
                expanded: hasBody ? _detailsExpanded : null,
                child: InkWell(
                  onTap: hasBody
                      ? () =>
                            setState(() => _detailsExpanded = !_detailsExpanded)
                      : (step.fileUri != null && widget.onOpenFile != null
                          ? () => widget.onOpenFile!(step.fileUri!)
                          : null),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _ToolPillHeader(
                        step: step,
                        isLive: _isStepLive,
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
                _buildToolDetailsBody(context, step),
              if (step.isArtifact &&
                  (step.artifactSummary.isNotEmpty ||
                      (step.requestFeedback &&
                          widget.showProceedArtifact &&
                          widget.onProceedArtifact != null)))
                _buildArtifactFeedbackSection(context, step),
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

  ({String full, String preview, bool truncated}) _formattedMcpArgs(
    String raw,
  ) {
    if (_cachedMcpArgsRaw == raw && _cachedMcpArgs != null) {
      return _cachedMcpArgs!;
    }
    String formatted;
    try {
      final decoded = jsonDecode(raw.trim());
      formatted = _prettyJsonEncoder.convert(decoded);
    } on FormatException catch (e, st) {
      reportCaughtError('MCP_TOOL_ARGS', e, st, 'DEBUG');
      formatted = raw;
    }
    final (:preview, :truncated) = _truncateUtf8(
      formatted,
      _maxMcpArgsPreviewBytes,
    );
    final result = (full: formatted, preview: preview, truncated: truncated);
    _cachedMcpArgsRaw = raw;
    _cachedMcpArgs = result;
    return result;
  }

  static ({String preview, bool truncated}) _truncateUtf8(
    String text,
    int maxBytes,
  ) {
    var bytes = 0;
    final buf = StringBuffer();
    for (final rune in text.runes) {
      final runeBytes = rune <= 0x7F
          ? 1
          : rune <= 0x7FF
          ? 2
          : rune <= 0xFFFF
          ? 3
          : 4;
      if (bytes + runeBytes > maxBytes) {
        return (preview: '${buf.toString()}\n…', truncated: true);
      }
      buf.writeCharCode(rune);
      bytes += runeBytes;
    }
    return (preview: text, truncated: false);
  }

  Widget _buildToolDetailsBody(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    final labelStyle = Theme.of(
      context,
    ).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    final monoStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: widget.codeFontSize - 0.5,
      height: 1.45,
      color: scheme.onSurface,
    );

    final hasOutput = step.codeOrOutput.trim().isNotEmpty;
    var showAllMcpArgsButton = false;
    final Widget content;

    if (step.kind == ChatStepKind.runCommand) {
      final hasCwd = step.subtitle.isNotEmpty;
      final hasCommand = step.text.isNotEmpty;
      content = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (hasCwd)
            Wrap(
              spacing: 6,
              runSpacing: 2,
              children: [
                Text(
                  'cwd:',
                  style: monoStyle.copyWith(color: scheme.onSurfaceVariant),
                ),
                SelectableText(step.subtitle, style: monoStyle),
              ],
            ),
          if (hasCommand) ...[
            if (hasCwd) const SizedBox(height: 6),
            SelectableText(step.text, style: monoStyle),
          ],
          if (hasOutput) ...[
            if (hasCwd || hasCommand) ...[
              const SizedBox(height: 8),
              Text(context.tr('Output'), style: labelStyle),
              const SizedBox(height: 4),
            ],
            VirtualizedStepCodeBox(
              text: step.codeOrOutput,
              fontSize: widget.codeFontSize - 0.5,
              diffMode: false,
              maxHeight: 300,
              framed: false,
            ),
          ],
        ],
      );
    } else if (step.kind == ChatStepKind.mcpTool &&
        step.mcpToolArgsJson.trim().isNotEmpty) {
      final args = _formattedMcpArgs(step.mcpToolArgsJson);
      showAllMcpArgsButton = args.truncated && !_showFullMcpArgs;
      content = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectableText(
            _showFullMcpArgs ? args.full : args.preview,
            style: monoStyle,
          ),
          if (hasOutput) ...[
            const SizedBox(height: 8),
            Text(context.tr('Output'), style: labelStyle),
            const SizedBox(height: 4),
            VirtualizedStepCodeBox(
              text: step.codeOrOutput,
              fontSize: widget.codeFontSize - 0.5,
              diffMode: false,
              maxHeight: 300,
              framed: false,
            ),
          ],
        ],
      );
    } else {
      content = VirtualizedStepCodeBox(
        text: step.codeOrOutput.isNotEmpty ? step.codeOrOutput : step.text,
        fontSize: widget.codeFontSize - 0.5,
        diffMode: false,
        maxHeight: 180,
        framed: false,
      );
    }

    return Container(
      color: scheme.surfaceContainer,
      constraints: BoxConstraints(
        maxHeight: step.kind == ChatStepKind.runCommand ? 460 : 240,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: content,
            ),
          ),
          if (showAllMcpArgsButton)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(() => _showFullMcpArgs = true),
                  child: Text(context.tr('Show all')),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildArtifactFeedbackSection(BuildContext context, ChatStep step) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final showProceed =
        step.requestFeedback &&
        widget.showProceedArtifact &&
        widget.onProceedArtifact != null;
    final canOpen = step.fileUri != null && widget.onOpenFile != null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (step.artifactSummary.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(bottom: showProceed ? 10 : 0),
              child: Text(
                step.artifactSummary,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            ),
          if (showProceed)
            OverflowBar(
              alignment: MainAxisAlignment.spaceBetween,
              spacing: 8,
              overflowSpacing: 8,
              overflowAlignment: OverflowBarAlignment.end,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _proceeded
                          ? Symbols.check_circle_rounded
                          : Symbols.rate_review_rounded,
                      size: 16,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        _proceeding || _proceeded
                            ? context.tr('Proceeding…')
                            : context.tr('Review plan and proceed'),
                        style: textTheme.labelMedium?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.end,
                  children: [
                    if (canOpen)
                      OutlinedButton.icon(
                        onPressed: () => widget.onOpenFile!(step.fileUri!),
                        icon: const Icon(Symbols.open_in_new_rounded, size: 15),
                        label: Text(context.tr('Open')),
                      ),
                    FilledButton.icon(
                      key: ValueKey('artifact_proceed_${step.index}'),
                      onPressed: (_proceeding || _proceeded)
                          ? null
                          : () async {
                              setState(() => _proceeding = true);
                              var ok = false;
                              try {
                                ok = await widget.onProceedArtifact!();
                              } catch (_) {
                                ok = false;
                              }
                              if (!mounted) return;
                              setState(() {
                                _proceeding = false;
                                if (ok) _proceeded = true;
                              });
                            },
                      icon: const Icon(Symbols.play_arrow_rounded, size: 16),
                      label: Text(context.tr('Proceed')),
                    ),
                  ],
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildInteractionSection(BuildContext context, ChatStep step) {
    final askSpec = resolveAskQuestionSpec(step);
    if (askSpec != null) {
      if (widget.onSubmitAskQuestion != null) {
        return Padding(
          padding: const EdgeInsets.only(top: 10),
          child: AskQuestionCard(
            key: ValueKey('ask_question_${step.index}'),
            spec: askSpec,
            busy: widget.interactionBusy,
            answered: widget.interactionAnswered,
            onSubmit: widget.onSubmitAskQuestion!,
          ),
        );
      }
      final scheme = Theme.of(context).colorScheme;
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Row(
          children: [
            Icon(Symbols.help_outline_rounded, size: 16, color: scheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                context.tr('Question requires response'),
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (isElicitationInteraction(step) && widget.onSubmitElicitation != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: ElicitationCard(
          key: ValueKey('elicitation_${step.index}'),
          spec: _resolveElicitationSpec(step),
          busy: widget.interactionBusy,
          answered: widget.interactionAnswered,
          onSubmit: widget.onSubmitElicitation!,
        ),
      );
    }

    final scheme = Theme.of(context).colorScheme;
    if (!canBinaryApproveInteraction(step)) {
      final rawKey = step.requestedInteraction?.keys.firstOrNull;
      final label = rawKey != null && rawKey.isNotEmpty
          ? context.tr('Unsupported interaction request ({0})', [rawKey])
          : context.tr('Unsupported interaction request');
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Row(
          children: [
            Icon(
              Symbols.info_rounded,
              size: 16,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final detail = describeInteractionDetail(step);
    final locked = widget.interactionBusy || widget.interactionAnswered;
    final statusLabel = widget.interactionBusy
        ? context.tr('Sending response…')
        : widget.interactionAnswered
        ? context.tr('Response sent…')
        : context.tr('Action requires approval');
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (detail != null && detail.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                detail,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          OverflowBar(
            alignment: MainAxisAlignment.spaceBetween,
            spacing: 6,
            overflowSpacing: 6,
            overflowAlignment: OverflowBarAlignment.end,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    widget.interactionAnswered
                        ? Symbols.check_circle_rounded
                        : Symbols.verified_user_rounded,
                    size: 16,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      statusLabel,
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
                    onPressed: locked ? null : widget.onRejectInteraction,
                    child: Text(context.tr('Deny')),
                  ),
                  FilledButton(
                    onPressed: locked ? null : widget.onApproveInteraction,
                    child: Text(context.tr('Allow')),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class AskQuestionOptionItem {
  const AskQuestionOptionItem({
    required this.payloadId,
    required this.label,
  });

  final String payloadId;
  final String label;
}

class AskQuestionItem {
  const AskQuestionItem({
    required this.question,
    required this.options,
    required this.isMultiSelect,
  });

  final String question;
  final List<AskQuestionOptionItem> options;
  final bool isMultiSelect;
}

class AskQuestionSpec {
  const AskQuestionSpec({required this.questions});

  final List<AskQuestionItem> questions;
}

String? _nonEmptyText(Object? value) {
  if (value == null) return null;
  final trimmed = value.toString().trim();
  return trimmed.isEmpty ? null : trimmed;
}

List<AskQuestionItem> _parseAskQuestions(Map<dynamic, dynamic> raw) {
  final rawList = raw['questions'];
  final Iterable<dynamic> items;
  if (rawList is List) {
    items = rawList;
  } else if (raw.containsKey('question') ||
      raw.containsKey('prompt') ||
      raw.containsKey('title') ||
      raw.containsKey('options')) {
    items = [raw];
  } else {
    return const [];
  }
  final parsed = <AskQuestionItem>[];
  for (final q in items) {
    if (q is! Map) continue;
    final question =
        _nonEmptyText(q['question']) ??
        _nonEmptyText(q['prompt']) ??
        _nonEmptyText(q['title']) ??
        '';
    final isMultiSelect =
        q['isMultiSelect'] == true || q['is_multi_select'] == true;
    final rawOptions = q['options'];
    final options = <AskQuestionOptionItem>[];
    if (rawOptions is List) {
      for (final rawOpt in rawOptions) {
        if (rawOpt is String) {
          final text = rawOpt.trim();
          if (text.isNotEmpty) {
            options.add(AskQuestionOptionItem(payloadId: text, label: text));
          }
        } else if (rawOpt is Map) {
          final rawId = _nonEmptyText(rawOpt['id']);
          final rawLabel =
              _nonEmptyText(rawOpt['text']) ??
              _nonEmptyText(rawOpt['label']) ??
              _nonEmptyText(rawOpt['title']) ??
              _nonEmptyText(rawOpt['value']);
          final label = rawLabel ?? rawId;
          if (label == null) continue;
          options.add(
            AskQuestionOptionItem(
              payloadId: rawId ?? label,
              label: label,
            ),
          );
        }
      }
    }
    if (question.isNotEmpty || options.isNotEmpty) {
      parsed.add(
        AskQuestionItem(
          question: question,
          options: options,
          isMultiSelect: isMultiSelect,
        ),
      );
    }
  }
  return parsed;
}

final _askQuestionSpecCache = Expando<Object>('askQuestionSpec');
const _noAskQuestionSpec = Object();

AskQuestionSpec? resolveAskQuestionSpec(ChatStep step) {
  final cached = _askQuestionSpecCache[step];
  if (cached != null) {
    return identical(cached, _noAskQuestionSpec)
        ? null
        : cached as AskQuestionSpec;
  }
  final resolved = _resolveAskQuestionSpecUncached(step);
  _askQuestionSpecCache[step] = resolved ?? _noAskQuestionSpec;
  return resolved;
}

AskQuestionSpec? _resolveAskQuestionSpecUncached(ChatStep step) {
  var hasAskMarker = step.rawType.toUpperCase().contains('ASK_QUESTION');

  final req = step.requestedInteraction;
  if (req != null) {
    final reqAsk = req['askQuestion'] ?? req['ask_question'];
    if (reqAsk is Map) {
      hasAskMarker = true;
      final questions = _parseAskQuestions(reqAsk);
      if (questions.isNotEmpty) {
        return AskQuestionSpec(questions: questions);
      }
    } else if (req.containsKey('askQuestion') || req.containsKey('ask_question')) {
      hasAskMarker = true;
    }
  }

  final rawAsk = step.raw['askQuestion'] ?? step.raw['ask_question'];
  if (rawAsk is Map) {
    hasAskMarker = true;
    final questions = _parseAskQuestions(rawAsk);
    if (questions.isNotEmpty) {
      return AskQuestionSpec(questions: questions);
    }
  }

  final meta = step.raw['metadata'];
  if (meta is Map) {
    final toolCall = meta['toolCall'];
    if (toolCall is Map) {
      final name = toolCall['name']?.toString().toLowerCase() ?? '';
      final isAskTool =
          hasAskMarker || name == 'ask_question' || name == 'askquestion';
      if (isAskTool) {
        final rawArgs = toolCall['arguments'];
        if (rawArgs is Map) {
          final questions = _parseAskQuestions(rawArgs);
          if (questions.isNotEmpty) {
            return AskQuestionSpec(questions: questions);
          }
        }
        final argsJson = toolCall['argumentsJson']?.toString() ?? '';
        if (argsJson.isNotEmpty) {
          try {
            final decoded = jsonDecode(argsJson);
            if (decoded is Map) {
              final questions = _parseAskQuestions(decoded);
              if (questions.isNotEmpty) {
                return AskQuestionSpec(questions: questions);
              }
            }
          } catch (e, st) {
            reportCaughtError('ASK_QUESTION_ARGS', e, st, 'DEBUG');
          }
        }
      }
    }
  }

  if (hasAskMarker) {
    return const AskQuestionSpec(questions: []);
  }
  return null;
}

class AskQuestionCard extends StatefulWidget {
  const AskQuestionCard({
    super.key,
    required this.spec,
    this.busy = false,
    this.answered = false,
    required this.onSubmit,
  });

  final AskQuestionSpec spec;
  final bool busy;
  final bool answered;
  final void Function(List<Map<String, dynamic>> responses, {bool cancelled}) onSubmit;

  @override
  State<AskQuestionCard> createState() => _AskQuestionCardState();
}

class _AskQuestionCardState extends State<AskQuestionCard> {
  final Map<int, Set<String>> _selectedIds = {};
  final Map<int, TextEditingController> _writeIns = {};
  final Map<int, bool> _writeInHasText = {};

  bool get _hasAnyAnswer {
    final qs = widget.spec.questions;
    for (var i = 0; i < qs.length; i++) {
      final q = qs[i];
      final sel = _selectedIds[i];
      if (sel != null && q.options.any((opt) => sel.contains(opt.payloadId))) {
        return true;
      }
      if ((_writeIns[i]?.text.trim() ?? '').isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  @override
  void didUpdateWidget(covariant AskQuestionCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final qs = widget.spec.questions;
    _selectedIds.removeWhere((qi, _) => qi < 0 || qi >= qs.length);
    for (final entry in _selectedIds.entries) {
      final validIds = qs[entry.key].options.map((o) => o.payloadId).toSet();
      entry.value.removeWhere((id) => !validIds.contains(id));
    }
    final staleControllers = _writeIns.keys
        .where((qi) => qi < 0 || qi >= qs.length)
        .toList();
    for (final qi in staleControllers) {
      _writeIns.remove(qi)?.dispose();
      _writeInHasText.remove(qi);
    }
  }

  @override
  void dispose() {
    for (final c in _writeIns.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _toggleOption(int qi, String payloadId, {required bool isMultiSelect}) {
    setState(() {
      final set = _selectedIds.putIfAbsent(qi, () => <String>{});
      final alreadySelected = set.contains(payloadId);
      if (isMultiSelect) {
        if (alreadySelected) {
          set.remove(payloadId);
        } else {
          set.add(payloadId);
        }
      } else {
        set.clear();
        if (!alreadySelected) {
          set.add(payloadId);
          _writeIns[qi]?.clear();
          _writeInHasText[qi] = false;
        }
      }
    });
  }

  void _onWriteInChanged(int qi, String value, {required bool isMultiSelect}) {
    final hasText = value.trim().isNotEmpty;
    final prevHasText = _writeInHasText[qi] ?? false;
    final clearSelection =
        !isMultiSelect && hasText && (_selectedIds[qi]?.isNotEmpty ?? false);
    if (clearSelection) {
      _selectedIds[qi]!.clear();
    }
    if (hasText != prevHasText || clearSelection) {
      setState(() {
        _writeInHasText[qi] = hasText;
      });
    }
  }

  void _submit({bool cancelled = false}) {
    final qs = widget.spec.questions;
    final responses = <Map<String, dynamic>>[];
    for (var i = 0; i < qs.length; i++) {
      final q = qs[i];
      final selected = _selectedIds[i] ?? const <String>{};
      final selIds = [
        for (final opt in q.options)
          if (selected.contains(opt.payloadId)) opt.payloadId,
      ];
      final custom = _writeIns[i]?.text.trim() ?? '';
      final effectiveWriteIn =
          !q.isMultiSelect && selIds.isNotEmpty ? '' : custom;
      responses.add({
        'question': q.question,
        'options': [
          for (final opt in q.options)
            {'id': opt.payloadId, 'text': opt.label},
        ],
        'isMultiSelect': q.isMultiSelect,
        'selectedOptionIds': selIds,
        if (effectiveWriteIn.isNotEmpty) 'writeInResponse': effectiveWriteIn,
        'skipped': cancelled || (selIds.isEmpty && effectiveWriteIn.isEmpty),
      });
    }
    widget.onSubmit(responses, cancelled: cancelled);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final qs = widget.spec.questions;
    final locked = widget.busy || widget.answered;
    final canSubmit = !locked && _hasAnyAnswer;
    final statusLabel = widget.busy
        ? context.tr('Sending response…')
        : widget.answered
        ? context.tr('Response sent…')
        : null;
    return ExpressiveCard(
      color: scheme.surfaceContainer,
      corner: 10,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (qs.isEmpty)
            Text(
              context.tr('Waiting for question details…'),
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            )
          else
            for (var qi = 0; qi < qs.length; qi++) ...[
              if (qi > 0) const SizedBox(height: 14),
              Text(
                qs[qi].question,
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var oi = 0; oi < qs[qi].options.length; oi++) ...[
                    if (oi > 0) const SizedBox(height: 6),
                    () {
                      final opt = qs[qi].options[oi];
                      final multi = qs[qi].isMultiSelect;
                      final isSel =
                          (_selectedIds[qi] ?? const <String>{}).contains(
                            opt.payloadId,
                          );
                      final icon = multi
                          ? (isSel
                                ? Symbols.check_box_rounded
                                : Symbols.check_box_outline_blank_rounded)
                          : (isSel
                                ? Symbols.radio_button_checked_rounded
                                : Symbols.radio_button_unchecked_rounded);
                      return Semantics(
                        inMutuallyExclusiveGroup: !multi,
                        checked: isSel,
                        selected: isSel,
                        button: true,
                        hint: qs[qi].question.isNotEmpty
                            ? qs[qi].question
                            : null,
                        child: Material(
                          color: isSel
                              ? scheme.secondaryContainer
                              : scheme.surfaceContainerLow,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                            side: BorderSide(
                              color: isSel
                                  ? scheme.primary
                                  : scheme.outlineVariant,
                              width: isSel ? 1.5 : 1,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            mouseCursor: locked
                                ? SystemMouseCursors.basic
                                : SystemMouseCursors.click,
                            onTap: locked
                                ? null
                                : () => _toggleOption(
                                    qi,
                                    opt.payloadId,
                                    isMultiSelect: multi,
                                  ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.only(top: 1),
                                    child: Icon(
                                      icon,
                                      size: 18,
                                      color: isSel
                                          ? scheme.primary
                                          : scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  ExcludeSemantics(
                                    child: Container(
                                      width: 20,
                                      height: 20,
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                        color: isSel
                                            ? scheme.primary.withValues(
                                                alpha: 0.16,
                                              )
                                            : scheme.surfaceContainerHigh,
                                        borderRadius: ExpressiveShape.radius(
                                          ExpressiveShape.full,
                                        ),
                                      ),
                                      child: Text(
                                        '${oi + 1}',
                                        style: textTheme.labelSmall?.copyWith(
                                          color: isSel
                                              ? scheme.primary
                                              : scheme.onSurfaceVariant,
                                          fontWeight: FontWeight.w700,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      opt.label,
                                      style: textTheme.bodyMedium?.copyWith(
                                        color: isSel
                                            ? scheme.onSecondaryContainer
                                            : scheme.onSurface,
                                        fontWeight: isSel
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    }(),
                  ],
                ],
              ),
              const SizedBox(height: 8),
              Material(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
                child: TextField(
                  controller: _writeIns.putIfAbsent(
                    qi,
                    () => TextEditingController(),
                  ),
                  enabled: !locked,
                  textInputAction: TextInputAction.send,
                  onChanged: (value) => _onWriteInChanged(
                    qi,
                    value,
                    isMultiSelect: qs[qi].isMultiSelect,
                  ),
                  onSubmitted: (_) {
                    if (canSubmit) _submit();
                  },
                  style: textTheme.bodySmall,
                  decoration: InputDecoration(
                    hintText: context.tr('Other (optional)…'),
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
                ),
              ),
            ],
          const SizedBox(height: 12),
          OverflowBar(
            alignment: statusLabel == null
                ? MainAxisAlignment.end
                : MainAxisAlignment.spaceBetween,
            spacing: 8,
            overflowSpacing: 8,
            overflowAlignment: OverflowBarAlignment.end,
            children: [
              if (statusLabel != null)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      widget.answered
                          ? Symbols.check_circle_rounded
                          : Symbols.verified_user_rounded,
                      size: 16,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        statusLabel,
                        style: textTheme.labelMedium?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.end,
                children: [
                  TextButton(
                    onPressed: locked ? null : () => _submit(cancelled: true),
                    child: Text(context.tr('Skip')),
                  ),
                  if (qs.isNotEmpty)
                    FilledButton(
                      onPressed: canSubmit ? () => _submit() : null,
                      child: Text(context.tr('Submit')),
                    ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class ElicitationField {
  const ElicitationField({
    required this.name,
    required this.label,
    required this.description,
    required this.type,
    required this.requiredField,
    this.enumValues = const [],
    this.minimum,
    this.maximum,
    this.minLength,
    this.maxLength,
  });

  final String name;
  final String label;
  final String description;
  final String type;
  final bool requiredField;
  final List<String> enumValues;
  final num? minimum;
  final num? maximum;
  final int? minLength;
  final int? maxLength;
}

class ElicitationSpec {
  const ElicitationSpec({
    this.serverName = '',
    this.message = '',
    this.url = '',
    this.fields = const [],
  });

  final String serverName;
  final String message;
  final String url;
  final List<ElicitationField> fields;
}

final _elicitationSpecCache = Expando<ElicitationSpec>('elicitationSpec');

ElicitationSpec _resolveElicitationSpec(ChatStep step) {
  final cached = _elicitationSpecCache[step];
  if (cached != null) return cached;
  final raw = step.requestedInteraction?['elicitation'];
  if (raw is! Map) {
    _elicitationSpecCache[step] = const ElicitationSpec();
    return const ElicitationSpec();
  }
  final serverName =
      (raw['serverName'] ?? raw['server_name'] ?? '').toString().trim();
  final message = (raw['message'] ?? '').toString().trim();
  final url = (raw['url'] ?? '').toString().trim();
  final schemaRaw =
      (raw['requestedSchemaJson'] ?? raw['requested_schema_json'] ?? '')
          .toString()
          .trim();
  final fields = <ElicitationField>[];
  if (schemaRaw.isNotEmpty) {
    try {
      final decoded = jsonDecode(schemaRaw);
      if (decoded is Map) {
        final reqList = decoded['required'] is List
            ? (decoded['required'] as List).map((e) => e.toString()).toSet()
            : const <String>{};
        final props = decoded['properties'];
        if (props is Map) {
          for (final entry in props.entries) {
            final key = entry.key.toString();
            final val = entry.value;
            if (val is! Map) continue;
            final title = (val['title'] ?? key).toString().trim();
            final desc = (val['description'] ?? '').toString().trim();
            final type = (val['type'] ?? 'string').toString().trim();
            final rawEnum = val['enum'];
            final enumValues = rawEnum is List
                ? rawEnum.map((e) => e.toString()).toList()
                : const <String>[];
            final minimum = val['minimum'] is num ? val['minimum'] as num : null;
            final maximum = val['maximum'] is num ? val['maximum'] as num : null;
            final minLength =
                val['minLength'] is num ? (val['minLength'] as num).toInt() : null;
            final maxLength =
                val['maxLength'] is num ? (val['maxLength'] as num).toInt() : null;
            fields.add(
              ElicitationField(
                name: key,
                label: title.isEmpty ? key : title,
                description: desc,
                type: type,
                requiredField: reqList.contains(key),
                enumValues: enumValues,
                minimum: minimum,
                maximum: maximum,
                minLength: minLength,
                maxLength: maxLength,
              ),
            );
          }
        }
      }
    } catch (e, st) {
      reportCaughtError('ELICITATION_SCHEMA', e, st, 'DEBUG');
    }
  }
  final spec = ElicitationSpec(
    serverName: serverName,
    message: message,
    url: url,
    fields: fields,
  );
  _elicitationSpecCache[step] = spec;
  return spec;
}

class ElicitationCard extends StatefulWidget {
  const ElicitationCard({
    super.key,
    required this.spec,
    this.busy = false,
    this.answered = false,
    required this.onSubmit,
  });

  final ElicitationSpec spec;
  final bool busy;
  final bool answered;
  final void Function({required String action, String? contentJson}) onSubmit;

  @override
  State<ElicitationCard> createState() => _ElicitationCardState();
}

class _ElicitationCardState extends State<ElicitationCard> {
  final Map<String, TextEditingController> _textCtrls = {};
  final Map<String, bool?> _boolValues = {};
  final Map<String, String> _enumValues = {};
  final Map<String, String> _fieldErrors = {};

  @override
  void dispose() {
    for (final c in _textCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _accept() {
    if (widget.spec.fields.isEmpty) {
      widget.onSubmit(action: 'accept', contentJson: '{}');
      return;
    }
    final payload = <String, dynamic>{};
    final errors = <String, String>{};
    for (final f in widget.spec.fields) {
      if (f.type == 'boolean') {
        final v = _boolValues[f.name];
        if (v == null) {
          if (f.requiredField) {
            errors[f.name] = context.tr('This field is required');
          }
          continue;
        }
        payload[f.name] = v;
      } else if (f.enumValues.isNotEmpty) {
        final selected = _enumValues[f.name];
        if (selected == null || selected.isEmpty) {
          if (f.requiredField) {
            errors[f.name] = context.tr('Please select an option');
          }
          continue;
        }
        if (!f.enumValues.contains(selected)) {
          errors[f.name] = context.tr('Invalid option');
          continue;
        }
        payload[f.name] = selected;
      } else {
        final text = _textCtrls[f.name]?.text.trim() ?? '';
        if (text.isEmpty) {
          if (f.requiredField) {
            errors[f.name] = context.tr('This field is required');
          }
          continue;
        }
        if (f.type == 'integer') {
          final parsed = int.tryParse(text);
          if (parsed == null) {
            errors[f.name] = context.tr('Enter a valid integer');
            continue;
          }
          if (f.minimum != null && parsed < f.minimum!) {
            errors[f.name] = context.tr('Must be at least {0}', [f.minimum]);
            continue;
          }
          if (f.maximum != null && parsed > f.maximum!) {
            errors[f.name] = context.tr('Must be at most {0}', [f.maximum]);
            continue;
          }
          payload[f.name] = parsed;
        } else if (f.type == 'number') {
          final parsed = double.tryParse(text);
          if (parsed == null || !parsed.isFinite) {
            errors[f.name] = context.tr('Enter a valid number');
            continue;
          }
          if (f.minimum != null && parsed < f.minimum!) {
            errors[f.name] = context.tr('Must be at least {0}', [f.minimum]);
            continue;
          }
          if (f.maximum != null && parsed > f.maximum!) {
            errors[f.name] = context.tr('Must be at most {0}', [f.maximum]);
            continue;
          }
          payload[f.name] = parsed;
        } else {
          if (f.minLength != null && text.length < f.minLength!) {
            errors[f.name] = context.tr('Must be at least {0} characters', [
              f.minLength,
            ]);
            continue;
          }
          if (f.maxLength != null && text.length > f.maxLength!) {
            errors[f.name] = context.tr('Must be at most {0} characters', [
              f.maxLength,
            ]);
            continue;
          }
          payload[f.name] = text;
        }
      }
    }
    if (errors.isNotEmpty) {
      setState(() {
        _fieldErrors
          ..clear()
          ..addAll(errors);
      });
      return;
    }
    if (_fieldErrors.isNotEmpty) {
      setState(() => _fieldErrors.clear());
    }
    widget.onSubmit(action: 'accept', contentJson: jsonEncode(payload));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final locked = widget.busy || widget.answered;
    final statusLabel = widget.busy
        ? context.tr('Sending response…')
        : widget.answered
        ? context.tr('Response sent…')
        : null;

    return ExpressiveCard(
      color: scheme.surfaceContainer,
      corner: ExpressiveShape.large,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.spec.serverName.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                widget.spec.serverName,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          if (widget.spec.message.isNotEmpty)
            Text(
              widget.spec.message,
              style: textTheme.bodyMedium?.copyWith(color: scheme.onSurface),
            ),
          if (widget.spec.url.isNotEmpty) ...[
            const SizedBox(height: 6),
            SelectableText(
              widget.spec.url,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.primary,
                fontFamily: kCodeFontFamily,
              ),
            ),
          ],
          for (final field in widget.spec.fields) ...[
            const SizedBox(height: 10),
            if (field.type == 'boolean')
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Checkbox(
                        tristate: true,
                        value: _boolValues[field.name],
                        onChanged: locked
                            ? null
                            : (v) => setState(() {
                                _boolValues[field.name] = v;
                                _fieldErrors.remove(field.name);
                              }),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          field.description.isNotEmpty
                              ? '${field.label}${field.requiredField ? ' *' : ''} — ${field.description}'
                              : '${field.label}${field.requiredField ? ' *' : ''}',
                          style: textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ),
                  if (_fieldErrors[field.name] case final err?)
                    Padding(
                      padding: const EdgeInsets.only(left: 12, top: 2),
                      child: Text(
                        err,
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.error,
                        ),
                      ),
                    ),
                ],
              )
            else if (field.enumValues.isNotEmpty)
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    field.requiredField ? '${field.label} *' : field.label,
                    style: textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final opt in field.enumValues)
                        ChoiceChip(
                          label: Text(opt),
                          selected: _enumValues[field.name] == opt,
                          onSelected: locked
                              ? null
                              : (sel) => setState(() {
                                  if (sel) {
                                    _enumValues[field.name] = opt;
                                  } else {
                                    _enumValues.remove(field.name);
                                  }
                                  _fieldErrors.remove(field.name);
                                }),
                        ),
                    ],
                  ),
                  if (_fieldErrors[field.name] case final err?)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        err,
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.error,
                        ),
                      ),
                    ),
                ],
              )
            else
              TextField(
                controller: _textCtrls.putIfAbsent(
                  field.name,
                  () => TextEditingController(),
                ),
                enabled: !locked,
                onChanged: (_) {
                  if (_fieldErrors.containsKey(field.name)) {
                    setState(() => _fieldErrors.remove(field.name));
                  }
                },
                style: textTheme.bodySmall,
                decoration: InputDecoration(
                  labelText: field.requiredField
                      ? '${field.label} *'
                      : field.label,
                  hintText: field.description.isNotEmpty
                      ? field.description
                      : null,
                  errorText: _fieldErrors[field.name],
                  filled: true,
                  fillColor: scheme.surfaceContainerLow,
                  border: OutlineInputBorder(
                    borderRadius: ExpressiveShape.radius(
                      ExpressiveShape.medium,
                    ),
                    borderSide: BorderSide(color: scheme.outlineVariant),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: ExpressiveShape.radius(
                      ExpressiveShape.medium,
                    ),
                    borderSide: BorderSide(color: scheme.outlineVariant),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: ExpressiveShape.radius(
                      ExpressiveShape.medium,
                    ),
                    borderSide: BorderSide(color: scheme.primary, width: 1.5),
                  ),
                ),
              ),
          ],
          const SizedBox(height: 12),
          OverflowBar(
            alignment: statusLabel == null
                ? MainAxisAlignment.end
                : MainAxisAlignment.spaceBetween,
            spacing: 8,
            overflowSpacing: 8,
            overflowAlignment: OverflowBarAlignment.end,
            children: [
              if (statusLabel != null)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      widget.answered
                          ? Symbols.check_circle_rounded
                          : Symbols.verified_user_rounded,
                      size: 16,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        statusLabel,
                        style: textTheme.labelMedium?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.end,
                children: [
                  TextButton(
                    onPressed: locked
                        ? null
                        : () => widget.onSubmit(action: 'cancel'),
                    child: Text(context.tr('Cancel')),
                  ),
                  OutlinedButton(
                    onPressed: locked
                        ? null
                        : () => widget.onSubmit(action: 'decline'),
                    child: Text(context.tr('Decline')),
                  ),
                  FilledButton(
                    onPressed: locked ? null : _accept,
                    child: Text(context.tr('Accept')),
                  ),
                ],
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
  Widget build(BuildContext context) => RepaintBoundary(
    child: AgyLoadingIndicator(
      size: size,
      strokeWidth: strokeWidth,
      color: color,
      semanticsLabel: context.tr('In progress'),
    ),
  );
}

class ElapsedDurationLabel extends StatefulWidget {
  const ElapsedDurationLabel({
    super.key,
    required this.active,
    required this.label,
    this.style,
  });

  final bool active;
  final String Function() label;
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
    required this.isLive,
    required this.expanded,
    required this.hasBody,
  });

  final ChatStep step;
  final bool isLive;
  final bool expanded;
  final bool hasBody;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isAskQuestion =
        step.rawType.toUpperCase().contains('ASK_QUESTION') ||
        resolveAskQuestionSpec(step) != null;
    final icon = isAskQuestion
        ? Symbols.help_outline_rounded
        : (step.isUrlArtifact
              ? Symbols.link_rounded
              : switch (step.kind) {
                  ChatStepKind.runCommand => Symbols.terminal_rounded,
                  ChatStepKind.viewFile => Symbols.visibility_rounded,
                  ChatStepKind.codeAction => Symbols.edit_note_rounded,
                  ChatStepKind.mcpTool => Symbols.extension_rounded,
                  ChatStepKind.search => Symbols.search_rounded,
                  _ => Symbols.handyman_rounded,
                });

    final stepDur = step.effectiveThinkingDuration;
    final isMcp = step.kind == ChatStepKind.mcpTool;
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
              if (isMcp)
                McpStepIndicator(isLive: isLive, size: 18)
              else if (isLive)
                ChatRunningIndicator(
                  size: 18,
                  strokeWidth: 2.3,
                  color: scheme.primary,
                )
              else
                Icon(icon, size: 17, color: scheme.primary),
              const SizedBox(width: 10),
              if (isMcp && step.mcpServerName.isNotEmpty) ...[
                McpServerChip(
                  serverName: step.mcpServerName,
                  isLive: isLive,
                ),
                const SizedBox(width: 6),
              ],
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: labelWidth * (step.subtitle.isEmpty ? 0.60 : 0.38),
                ),
                child: Text(
                  switch (step.title) {
                    'Run Command' || 'Read File' || 'Write File' ||
                    'Create File' || 'List Directory' || 'MCP Tool' ||
                    'Created' || 'Edited' || 'Deleted' || 'Artifact' ||
                    'Steps' || 'Focus' => context.tr(step.title),
                    _ => step.title,
                  },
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
              if (isMcp && isLive && step.startedAt != null) ...[
                const SizedBox(width: 8),
                ElapsedDurationLabel(
                  active: true,
                  label: () {
                    final d = DateTime.now().difference(step.startedAt!);
                    return d.inSeconds >= 1 ? formatThoughtDuration(d) : '';
                  },
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: scheme.primary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ] else if (stepDur != null && !isLive) ...[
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
                      context.tr('exit {0}', [step.exitCode]),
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
                      ? Symbols.expand_less_rounded
                      : Symbols.expand_more_rounded,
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

class _ChecklistActiveDots extends StatelessWidget {
  const _ChecklistActiveDots({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => AgyFourDotSpinner(
    size: 12,
    color: color,
    semanticsLabel: context.tr('In progress'),
  );
}

/// Link card for Antigravity `.url.json` / `.url` artifacts (`VGb`/`FJ`/`NJ`
/// in `ref_ui/main.js`). Shows the clean artifact name (without `.url.json`),
/// link icon, resolved host/URL, optional summary, and Open / Copy actions.
class _UrlArtifactCard extends StatefulWidget {
  const _UrlArtifactCard({
    required this.step,
    required this.controller,
    required this.onOpenFile,
  });

  final ChatStep step;
  final AgyController? controller;
  final ValueChanged<String>? onOpenFile;

  @override
  State<_UrlArtifactCard> createState() => _UrlArtifactCardState();
}

class _UrlArtifactCardState extends State<_UrlArtifactCard> {
  String? _resolvedUrl;
  bool _copied = false;
  Timer? _copyTimer;
  int _resolveSeq = 0;

  @override
  void initState() {
    super.initState();
    _syncUrl();
  }

  @override
  void didUpdateWidget(covariant _UrlArtifactCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.step.fileUri != widget.step.fileUri ||
        oldWidget.step.artifactUrl != widget.step.artifactUrl ||
        !identical(oldWidget.controller, widget.controller)) {
      _syncUrl();
    }
  }

  @override
  void dispose() {
    _copyTimer?.cancel();
    super.dispose();
  }

  void _syncUrl() {
    final inline = widget.step.artifactUrl.trim();
    if (inline.isNotEmpty) {
      _resolvedUrl = inline;
      return;
    }
    _resolvedUrl = null;
    final uri = widget.step.fileUri;
    final ctrl = widget.controller;
    if (uri == null || uri.isEmpty || ctrl == null) return;
    final seq = ++_resolveSeq;
    unawaited(
      ctrl
          .resolveUrlArtifact(uri)
          .then((url) {
            if (!mounted || seq != _resolveSeq || url == null) return;
            setState(() => _resolvedUrl = url);
          })
          .catchError((Object e, StackTrace st) {
            reportCaughtError('URL_ARTIFACT_CARD', e, st, 'DEBUG');
          }),
    );
  }

  Future<void> _open() async {
    final uri = widget.step.fileUri;
    final ctrl = widget.controller;
    if (ctrl != null && uri != null && uri.isNotEmpty) {
      final opened = await ctrl.openUrlArtifact(uri, knownUrl: _resolvedUrl);
      if (opened) return;
    }
    if (uri != null && uri.isNotEmpty) {
      widget.onOpenFile?.call(uri);
    }
  }

  Future<void> _copyLink() async {
    var url = _resolvedUrl;
    final uri = widget.step.fileUri;
    final ctrl = widget.controller;
    if ((url == null || url.isEmpty) &&
        ctrl != null &&
        uri != null &&
        uri.isNotEmpty) {
      url = await ctrl.resolveUrlArtifact(uri);
      if (mounted && url != null) {
        setState(() => _resolvedUrl = url);
      }
    }
    if (url == null || url.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    setState(() => _copied = true);
    _copyTimer?.cancel();
    _copyTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final fallbackName = fileUriToPath(widget.step.fileUri ?? '')
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.isNotEmpty)
        .lastOrNull ?? '';
    final label = stripUrlArtifactExtension(
      widget.step.text.isNotEmpty ? widget.step.text : fallbackName,
    );
    final url = _resolvedUrl;
    final hostLabel = url != null ? (Uri.tryParse(url)?.host ?? url) : '';
    final summary = widget.step.artifactSummary.trim();

    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _open,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer,
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
                ),
                child: Icon(
                  Symbols.link_rounded,
                  size: 18,
                  color: scheme.onSecondaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label.isNotEmpty ? label : context.tr('Artifact'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (summary.isNotEmpty || hostLabel.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        summary.isNotEmpty ? summary : hostLabel,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                tooltip: _copied
                    ? context.tr('Copied')
                    : context.tr('Copy link'),
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: _copyLink,
                icon: Icon(
                  _copied ? Symbols.check_rounded : Symbols.content_copy_rounded,
                ),
              ),
              IconButton(
                tooltip: context.tr('Open'),
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: _open,
                icon: const Icon(Symbols.open_in_new_rounded),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Animated indicator for MCP tool steps (e.g. `rea`, `github`, `gdrive`):
/// renders a smooth pulsing ring + spinning indicator while executing and
/// morphs into a crisp MCP icon when done.
class McpStepIndicator extends StatefulWidget {
  const McpStepIndicator({
    super.key,
    required this.isLive,
    this.size = 16,
  });

  final bool isLive;
  final double size;

  @override
  State<McpStepIndicator> createState() => _McpStepIndicatorState();
}

class _McpStepIndicatorState extends State<McpStepIndicator>
    with SingleTickerProviderStateMixin {
  AnimationController? _pulseCtrl;

  void _syncController(bool animate) {
    if (animate) {
      _pulseCtrl ??= AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 1100),
      )..repeat(reverse: true);
      if (!_pulseCtrl!.isAnimating) {
        _pulseCtrl!.repeat(reverse: true);
      }
    } else {
      _pulseCtrl?.stop();
      _pulseCtrl?.dispose();
      _pulseCtrl = null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncController(widget.isLive && !MediaQuery.disableAnimationsOf(context));
  }

  @override
  void didUpdateWidget(covariant McpStepIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncController(widget.isLive && !MediaQuery.disableAnimationsOf(context));
  }

  @override
  void dispose() {
    _pulseCtrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduced = MediaQuery.disableAnimationsOf(context);
    final Widget content;
    if (widget.isLive) {
      final ctrl = _pulseCtrl;
      content = ctrl != null
          ? AnimatedBuilder(
              key: const ValueKey('mcp_live'),
              animation: ctrl,
              builder: (context, child) {
                final glowAlpha = 0.12 + 0.22 * Curves.easeInOut.transform(ctrl.value);
                final scale = 0.96 + 0.08 * Curves.easeInOut.transform(ctrl.value);
                return Transform.scale(
                  scale: scale,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: scheme.primary.withValues(alpha: glowAlpha),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: child,
                    ),
                  ),
                );
              },
              child: ChatRunningIndicator(
                size: widget.size,
                strokeWidth: 2.0,
                color: scheme.primary,
              ),
            )
          : ChatRunningIndicator(
              key: const ValueKey('mcp_live_static'),
              size: widget.size,
              strokeWidth: 2.0,
              color: scheme.primary,
            );
    } else {
      content = Icon(
        Symbols.extension_rounded,
        key: const ValueKey('mcp_done'),
        size: widget.size,
        color: scheme.primary.withValues(alpha: 0.88),
      );
    }
    return RepaintBoundary(
      child: AnimatedSwitcher(
        duration: reduced ? Duration.zero : ExpressiveMotion.durationFast,
        switchInCurve: ExpressiveMotion.emphasizedDecelerate,
        switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
        child: content,
      ),
    );
  }
}

/// Compact server badge (`rea`, `context7`, etc.) with live pulse highlight
/// while an MCP tool call is executing.
class McpServerChip extends StatelessWidget {
  const McpServerChip({
    super.key,
    required this.serverName,
    required this.isLive,
  });

  final String serverName;
  final bool isLive;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduced = MediaQuery.disableAnimationsOf(context);
    return AnimatedContainer(
      duration: reduced ? Duration.zero : ExpressiveMotion.durationFast,
      curve: ExpressiveMotion.emphasizedDecelerate,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: isLive
            ? scheme.primaryContainer
            : scheme.surfaceContainerHigh,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.extraSmall),
        border: Border.all(
          color: isLive
              ? scheme.primary.withValues(alpha: 0.45)
              : scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Text(
        serverName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: textTheme.labelSmall?.copyWith(
          fontFamily: kCodeFontFamily,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: isLive
              ? scheme.onPrimaryContainer
              : scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
