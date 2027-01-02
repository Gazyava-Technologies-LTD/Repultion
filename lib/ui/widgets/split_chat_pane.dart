import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/chat/interaction_decision.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../pages/chat/attachments.dart';
import '../pages/chat/message_actions.dart';
import '../pages/chat/timeline_index.dart';
import '../pages/chat/voice_controls.dart';
import 'chat_composer_shortcuts.dart';
import 'chat_step_card.dart';
import 'chat_timeline_view.dart';
import 'composer_status_text.dart';
import 'image_lightbox.dart';
import 'model_picker_popover.dart';
import 'plugin_chat_widgets.dart';
import 'work_steps_group.dart';

/// Compact secondary chat pane for Split View and /btw side questions.
class SplitChatPane extends StatefulWidget {
  const SplitChatPane({
    super.key,
    required this.controller,
    required this.onOpenFile,
    this.onOpenCustomization,
    this.onOpenSidecar,
    this.onOpenConversation,
    this.onOpenMcpAppInSidePane,
  });

  final AgyController controller;
  final ValueChanged<String> onOpenFile;
  final ValueChanged<String>? onOpenCustomization;
  final void Function(String sidecarId, String viewPath)? onOpenSidecar;
  final ValueChanged<String>? onOpenConversation;
  final OpenMcpAppCallback? onOpenMcpAppInSidePane;

  @override
  State<SplitChatPane> createState() => _SplitChatPaneState();
}

class _SplitChatPaneState extends State<SplitChatPane> {
  // Keep the pane's content mounted across the shell's shared notifications.
  late Widget _content = Builder(builder: _buildPane);

  @override
  void didUpdateWidget(covariant SplitChatPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _content = Builder(builder: _buildPane);
    }
  }

  @override
  Widget build(BuildContext context) => _content;

  Widget _buildPane(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final controller = widget.controller;
    return Material(
      color: scheme.surface,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
      clipBehavior: Clip.hardEdge,
      child: Column(
        children: [
          _SplitHeader(controller),
          Divider(
            height: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.3),
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) => Column(
                children: [
                  Expanded(
                    child: _SplitHistory(
                      controller,
                      (uri) => widget.onOpenFile(uri),
                      onOpenCustomization: widget.onOpenCustomization,
                      onOpenSidecar: widget.onOpenSidecar,
                      onOpenConversation: widget.onOpenConversation,
                      onOpenMcpAppInSidePane: widget.onOpenMcpAppInSidePane,
                    ),
                  ),
                  _SplitQueue(
                    controller,
                    maxHeight: constraints.maxHeight * 0.24,
                  ),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: constraints.maxHeight * 0.6,
                    ),
                    child: SingleChildScrollView(
                      primary: false,
                      reverse: true,
                      child: _SplitComposer(controller),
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
}

/// Partitions visible steps of a `/btw` side question into inherited parent
/// history and steps belonging to the side question itself.
///
/// Optimistic steps (`index < 0`) are always classified as own steps.
/// Resolution order:
/// 1. Explicit server `side_question_boundary` ephemeral step (emitted once by
///    `CascadeManager.New` between the cloned parent history and the side
///    question; takes precedence so self-referencing provenance or a fork
///    length mismatch can never swallow own side-question steps),
/// 2. Parent `metadata.sourceTrajectoryStepInfo` (`isInheritedFromForkFor`),
/// 3. Recorded [forkStepCount] captured from the forked trajectory before
///    sending the side question,
/// 4. Heuristic ephemeral boundary marker.
@visibleForTesting
({List<ChatStep> inherited, List<ChatStep> own}) partitionSideQuestionSteps(
  List<ChatStep> allSteps,
  List<ChatStep> visibleSteps, {
  int? forkStepCount,
  String? currentCascadeId,
  String? currentTrajectoryId,
}) {
  bool isKnownInherited(ChatStep s) => s.isInheritedFromForkFor(
    cascadeId: currentCascadeId,
    trajectoryId: currentTrajectoryId,
  );

  ({List<ChatStep> inherited, List<ChatStep> own}) partitionAtBoundary(
    int boundaryIdx,
  ) {
    ChatStep? firstAfterBoundary;
    ChatStep? lastBeforeBoundary;
    var hasOptimisticStep = false;
    for (final s in visibleSteps) {
      if (s.index < 0) {
        hasOptimisticStep = true;
        continue;
      }
      if (s.index < boundaryIdx) {
        if (lastBeforeBoundary == null || s.index > lastBeforeBoundary.index) {
          lastBeforeBoundary = s;
        }
      } else if (s.index > boundaryIdx) {
        if (firstAfterBoundary == null || s.index < firstAfterBoundary.index) {
          firstAfterBoundary = s;
        }
      }
    }

    final lastBeforeIsKnownInherited =
        lastBeforeBoundary != null &&
        (isKnownInherited(lastBeforeBoundary) ||
            (forkStepCount != null &&
                forkStepCount > 0 &&
                lastBeforeBoundary.index < forkStepCount));

    // Boundary arrived AFTER the first side question when:
    // - the first visible step after the boundary is a non-user step (agent reply/tool), OR
    // - nothing visible arrived after the boundary yet, no optimistic step is pending,
    //   and the step immediately before the boundary is a non-inherited user question.
    final boundaryAfterFirstQuestion =
        (firstAfterBoundary != null &&
            firstAfterBoundary.kind != ChatStepKind.userInput) ||
        (firstAfterBoundary == null &&
            !hasOptimisticStep &&
            !lastBeforeIsKnownInherited &&
            lastBeforeBoundary != null &&
            lastBeforeBoundary.kind == ChatStepKind.userInput &&
            visibleSteps.any(
              (s) => s.index >= 0 && s.index < lastBeforeBoundary!.index,
            ));

    if (boundaryAfterFirstQuestion) {
      var questionIdx = -1;
      for (final s in visibleSteps) {
        if (s.index >= 0 &&
            s.index < boundaryIdx &&
            s.kind == ChatStepKind.userInput &&
            !isKnownInherited(s) &&
            s.index > questionIdx) {
          questionIdx = s.index;
        }
      }
      if (questionIdx >= 0) {
        final inherited = <ChatStep>[];
        final own = <ChatStep>[];
        for (final s in visibleSteps) {
          if (s.index >= 0 && s.index < questionIdx) {
            inherited.add(s);
          } else {
            own.add(s);
          }
        }
        return (inherited: inherited, own: own);
      }
    }

    final inherited = <ChatStep>[];
    final own = <ChatStep>[];
    for (final s in visibleSteps) {
      if (s.index >= 0 && s.index < boundaryIdx) {
        inherited.add(s);
      } else {
        own.add(s);
      }
    }
    return (inherited: inherited, own: own);
  }

  var lastForkIdx = -1;
  var firstExplicitBoundary = -1;
  var firstHeuristicBoundary = -1;
  for (final s in allSteps) {
    if (s.index < 0) continue;
    if (isKnownInherited(s) && s.index > lastForkIdx) {
      lastForkIdx = s.index;
    }
    if (s.isExplicitSideQuestionBoundary) {
      if (firstExplicitBoundary < 0 || s.index < firstExplicitBoundary) {
        firstExplicitBoundary = s.index;
      }
    } else if (s.isSideQuestionBoundary) {
      if (firstHeuristicBoundary < 0 || s.index < firstHeuristicBoundary) {
        firstHeuristicBoundary = s.index;
      }
    }
  }

  if (firstExplicitBoundary >= 0) {
    return partitionAtBoundary(firstExplicitBoundary);
  }

  if (lastForkIdx >= 0) {
    final inherited = <ChatStep>[];
    final own = <ChatStep>[];
    for (final s in visibleSteps) {
      if (s.index >= 0 && (isKnownInherited(s) || s.index <= lastForkIdx)) {
        inherited.add(s);
      } else {
        own.add(s);
      }
    }
    return (inherited: inherited, own: own);
  }

  if (forkStepCount != null && forkStepCount > 0) {
    final inherited = <ChatStep>[];
    final own = <ChatStep>[];
    for (final s in visibleSteps) {
      if (s.index >= 0 && s.index < forkStepCount) {
        inherited.add(s);
      } else {
        own.add(s);
      }
    }
    return (inherited: inherited, own: own);
  }

  if (firstHeuristicBoundary >= 0) {
    return partitionAtBoundary(firstHeuristicBoundary);
  }

  return (inherited: const <ChatStep>[], own: visibleSteps);
}

String _resolveSideQuestionHeaderTitle(
  BuildContext context,
  AgyController ctrl,
  String? cid,
) {
  final parentId = ctrl.parentConversationIdFor(cid);
  if (parentId != null && parentId.isNotEmpty && parentId != cid) {
    final parentConv = ctrl.conversations
        .where((c) => c.cascadeId == parentId)
        .firstOrNull;
    final parentTitle = parentConv?.title.trim() ?? '';
    if (parentTitle.isNotEmpty && parentTitle != 'New Conversation') {
      return context.tr('Side Question: {0}', [parentTitle]);
    }
  }
  return context.tr('Side Question');
}

String _resolveSideQuestionTitle(AgyController ctrl, String? cid) {
  if (cid == null || cid.isEmpty) return 'Side Question (/btw)';
  final conv = ctrl.conversations
      .where((c) => c.cascadeId == cid)
      .firstOrNull;
  final sideEntry = ctrl.sideQuestions
      .where((e) => e.cascadeId == cid)
      .firstOrNull;
  final convTitle = conv?.title.trim() ?? '';
  if (convTitle.isNotEmpty &&
      convTitle != 'New Conversation' &&
      convTitle != 'Side Question') {
    return convTitle;
  }
  if (sideEntry != null &&
      sideEntry.title.trim().isNotEmpty &&
      sideEntry.title != 'Side Question') {
    return sideEntry.title;
  }
  return 'Side Question';
}

String _latestSplitReplySnippet(List<ChatStep> steps) {
  for (var i = steps.length - 1; i >= 0; i--) {
    final s = steps[i];
    if (s.kind == ChatStepKind.plannerResponse && s.text.trim().isNotEmpty) {
      return s.text;
    }
  }
  return '';
}

void _insertSideQuestionToMain(
  BuildContext context,
  AgyController ctrl,
  String cid, {
  String? replyText,
}) {
  final String snippetSource;
  if (replyText != null && replyText.trim().isNotEmpty) {
    snippetSource = replyText;
  } else {
    final ownSteps = partitionSideQuestionSteps(
      ctrl.splitSteps,
      ctrl.splitVisibleSteps,
      forkStepCount: ctrl.sideQuestionForkStepCountFor(cid),
      currentCascadeId: cid,
      currentTrajectoryId: ctrl.knownTrajectoryIdFor(cid),
    ).own;
    snippetSource = _latestSplitReplySnippet(ownSteps);
  }
  if (snippetSource.trim().isNotEmpty) {
    ctrl.recordConversationSnippet(cid, snippetSource);
  }
  final title = _resolveSideQuestionTitle(ctrl, cid);
  final inserted = ctrl.appendToChatDraft('@[$title](conversation://$cid) ');
  if (inserted && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.tr('Inserted into main conversation')),
        width: 320,
        duration: const Duration(seconds: 2),
      ),
    );
  }
}

class _SplitHeader extends StatelessWidget {
  const _SplitHeader(this.ctrl);

  final AgyController ctrl;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      ctrl.splitConversationChanges,
      ctrl.sidebarChanges,
      ctrl.mainConversationChanges,
    ]),
    builder: (context, _) => _buildHeader(context),
  );

  Widget _buildHeader(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final cid = ctrl.splitCascadeId;
    final conv = ctrl.conversations
        .where((c) => c.cascadeId == cid)
        .firstOrNull;
    final title = ctrl.splitIsSideQuestion
        ? _resolveSideQuestionHeaderTitle(context, ctrl, cid)
        : (conv?.title ?? context.tr('Split View'));

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
      child: Row(
        children: [
          if (!ctrl.splitIsSideQuestion) ...[
            Icon(
              Symbols.vertical_split_rounded,
              color: scheme.onSurfaceVariant,
              size: 16,
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Tooltip(
              message: title,
              child: AnimatedSwitcher(
                duration: reduceMotion
                    ? Duration.zero
                    : ExpressiveMotion.durationFast,
                switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                layoutBuilder: (current, previous) => Stack(
                  alignment: AlignmentDirectional.centerStart,
                  children: [...previous, ?current],
                ),
                child: Text(
                  title,
                  key: ValueKey((cid, title)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.titleSmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
          if (cid != null && cid.isNotEmpty)
            IconButton(
              key: const ValueKey('split_header_insert_to_main'),
              tooltip: context.tr('Insert to main conversation'),
              visualDensity: VisualDensity.compact,
              onPressed: () => _insertSideQuestionToMain(context, ctrl, cid),
              icon: const Icon(Symbols.reply_rounded, size: 16),
            ),
          IconButton(
            tooltip: context.tr('Close Split View'),
            visualDensity: VisualDensity.compact,
            onPressed: ctrl.closeSplitConversation,
            icon: const Icon(Symbols.close_rounded, size: 16),
          ),
        ],
      ),
    );
  }
}

class _SplitHistory extends StatefulWidget {
  const _SplitHistory(
    this.ctrl,
    this.onOpenFile, {
    this.onOpenCustomization,
    this.onOpenSidecar,
    this.onOpenConversation,
    this.onOpenMcpAppInSidePane,
  });

  final AgyController ctrl;
  final ValueChanged<String> onOpenFile;
  final ValueChanged<String>? onOpenCustomization;
  final void Function(String sidecarId, String viewPath)? onOpenSidecar;
  final ValueChanged<String>? onOpenConversation;
  final OpenMcpAppCallback? onOpenMcpAppInSidePane;

  @override
  State<_SplitHistory> createState() => _SplitHistoryState();
}

class _SplitHistoryState extends State<_SplitHistory> {
  final _scrollController = SmoothScrollController(keepScrollOffset: false);
  List<ChatStep>? _cachedAllSteps;
  List<ChatStep>? _cachedSteps;
  bool _cachedShowInherited = false;
  int _cachedInheritedCount = 0;
  bool _cachedIsSideQuestion = false;
  String? _lastHistoryCascadeId;
  bool _showInheritedContext = false;
  List<ChatTimelineEntry> _entries = const [];
  List<String> _entryIds = const [];
  AgyController? _slicesController;
  Listenable? _mergedSlices;

  AgyController get ctrl => widget.ctrl;

  Listenable _historySlices() {
    if (!identical(_slicesController, ctrl) || _mergedSlices == null) {
      _slicesController = ctrl;
      _mergedSlices = Listenable.merge([
        ctrl.splitConversationChanges,
        ctrl.settingsChanges,
        ctrl.serverChanges,
      ]);
    }
    return _mergedSlices!;
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _historySlices(),
    builder: (context, _) => _buildHistory(context),
  );

  List<ChatTimelineEntry> _buildEntries(List<ChatStep> visible) =>
      buildChatTimelineEntries(visible);

  Widget _buildStartedFromChip(
    BuildContext context, {
    required String snippet,
    required int inheritedCount,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final duration = reduceMotion ? Duration.zero : ExpressiveMotion.durationFast;
    return AnimatedContainer(
      duration: duration,
      curve: ExpressiveMotion.emphasizedDecelerate,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: _showInheritedContext
            ? scheme.secondaryContainer.withValues(alpha: 0.55)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.7),
        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
        border: Border.all(
          color: _showInheritedContext
              ? scheme.primary.withValues(alpha: 0.35)
              : scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Symbols.subdirectory_arrow_left_rounded,
            size: 13,
            color: _showInheritedContext
                ? scheme.onSecondaryContainer
                : scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              snippet.isNotEmpty
                  ? context.tr('Started from "{0}"', [snippet])
                  : context.tr(
                      'Started from parent conversation ({0} steps)',
                      [inheritedCount],
                    ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelSmall?.copyWith(
                color: _showInheritedContext
                    ? scheme.onSecondaryContainer
                    : scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(width: 8),
          InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: () => setState(
              () => _showInheritedContext = !_showInheritedContext,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: AnimatedSwitcher(
                duration: duration,
                switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                child: Text(
                  _showInheritedContext
                      ? context.tr('Hide')
                      : context.tr('Show'),
                  key: ValueKey(_showInheritedContext),
                  style: textTheme.labelSmall?.copyWith(
                    color: _showInheritedContext
                        ? scheme.onSecondaryContainer
                        : scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHistory(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final cascadeId = ctrl.splitCascadeId;
    if (cascadeId != _lastHistoryCascadeId) {
      _lastHistoryCascadeId = cascadeId;
      _showInheritedContext = false;
    }
    final allSteps = ctrl.splitSteps;
    final visible = ctrl.splitVisibleSteps;
    final isSideQuestion = ctrl.splitIsSideQuestion;
    final partitioned = isSideQuestion
        ? partitionSideQuestionSteps(
            allSteps,
            visible,
            forkStepCount: ctrl.sideQuestionForkStepCountFor(cascadeId),
            currentCascadeId: cascadeId,
            currentTrajectoryId: ctrl.knownTrajectoryIdFor(cascadeId),
          )
        : (inherited: const <ChatStep>[], own: visible);
    final inheritedVisible = partitioned.inherited;
    final ownVisible = partitioned.own;
    final ownStepsIdentity = Set<ChatStep>.identity()..addAll(ownVisible);
    final effectiveVisible = (inheritedVisible.isNotEmpty &&
            !_showInheritedContext)
        ? ownVisible
        : (inheritedVisible.isNotEmpty
              ? [...inheritedVisible, ...ownVisible]
              : visible);
    final firstOwnUserStep = isSideQuestion
        ? ownVisible.where((s) => s.kind == ChatStepKind.userInput).firstOrNull
        : null;

    if (isSideQuestion && cascadeId != null && cascadeId.isNotEmpty) {
      final latestReply = _latestSplitReplySnippet(ownVisible);
      if (latestReply.isNotEmpty) {
        ctrl.recordConversationSnippet(cascadeId, latestReply);
      }
    }

    if (!identical(_cachedAllSteps, allSteps) ||
        !identical(_cachedSteps, visible) ||
        _cachedShowInherited != _showInheritedContext ||
        _cachedInheritedCount != inheritedVisible.length ||
        _cachedIsSideQuestion != isSideQuestion) {
      _cachedAllSteps = allSteps;
      _cachedSteps = visible;
      _cachedShowInherited = _showInheritedContext;
      _cachedInheritedCount = inheritedVisible.length;
      _cachedIsSideQuestion = isSideQuestion;
      _entries = _buildEntries(effectiveVisible).reversed.toList(growable: false);
      final ids = ChatTimelineEntry.idsFor(_entries.reversed);
      _entryIds = [for (final entry in _entries) ids[entry]!];
    }

    String startedFromSnippet = '';
    if (inheritedVisible.isNotEmpty) {
      for (var i = inheritedVisible.length - 1; i >= 0; i--) {
        final s = inheritedVisible[i];
        if (s.kind == ChatStepKind.userInput &&
            s.displayUserText.trim().isNotEmpty) {
          startedFromSnippet = s.displayUserText
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim();
          break;
        }
      }
    }

    final entries = _entries;
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    bool isActive(int index, ChatTimelineEntry entry) =>
        ctrl.splitIsRunning &&
        (index == 0 ||
            entry.workGroup?.any((step) => step.isRunning) == true);
    bool isReply(ChatTimelineEntry entry) =>
        entry.step?.kind == ChatStepKind.plannerResponse &&
        (entry.step!.text.trim().isNotEmpty ||
            entry.step!.mediaBase64.isNotEmpty);

    if (entries.isEmpty && inheritedVisible.isEmpty || cascadeId == null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 260),
            child: Text(
              isSideQuestion
                  ? context.tr('Ask a side question without interrupting the main chat.')
                  : context.tr('Waiting for response…'),
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      );
    }

    final showInlineChip =
        isSideQuestion &&
        inheritedVisible.isNotEmpty &&
        firstOwnUserStep != null;
    var lastOwnUserStepIndex = -1;
    for (final s in ownVisible) {
      if (s.kind == ChatStepKind.userInput && s.index > lastOwnUserStepIndex) {
        lastOwnUserStepIndex = s.index;
      }
    }
    var latestPendingFeedbackStepIndex = -1;
    for (final s in ownVisible) {
      if (s.isArtifact &&
          s.requestFeedback &&
          s.index > lastOwnUserStepIndex &&
          s.index > latestPendingFeedbackStepIndex) {
        latestPendingFeedbackStepIndex = s.index;
      }
    }

    final timeline = LayoutBuilder(
      builder: (context, constraints) => ChatTimelineView(
        scopeId: (ctrl, cascadeId, _showInheritedContext),
        scrollController: _scrollController,
        padding: const EdgeInsets.fromLTRB(12, 12, 18, 16),
        entryIds: _entryIds,
        estimateExtent: (index) {
          final entry = entries[index];
          return entry.estimateExtent(
            width: constraints.maxWidth - 30,
            textScale: textScale,
            isActiveTurn: isActive(index, entry),
            showActionBar: isReply(entry),
          );
        },
        itemBuilder: (context, index) {
          final entry = entries[index];
          final step = entry.step;
          if (step == null) {
            return WorkStepsGroupCard(
              steps: entry.workGroup!,
              showThinking: ctrl.settings.showThinking,
              codeFontSize: ctrl.settings.codeFontSize,
              isActiveTurn: isActive(index, entry),
              conversationRunning: ctrl.splitIsRunning,
              focusTitle: entry.focusTitle,
              phaseEndAt: entry.phaseEndAt,
              onOpenFile: widget.onOpenFile,
            );
          }

          void respond(bool allow) {
            final payload = interactionDecision(step, allow: allow);
            if (payload == null) return;
            unawaited(
              ctrl.respondToInteraction(
                cascadeId: cascadeId,
                stepIndex: step.index,
                interactionPayload: payload,
              ),
            );
          }

          final attachStartedFrom =
              showInlineChip && identical(step, firstOwnUserStep);

          return ChatStepCard(
            step: step,
            showThinking: ctrl.settings.showThinking,
            codeFontSize: ctrl.settings.codeFontSize,
            conversationRunning: ctrl.splitIsRunning,
            showActionBar: isReply(entry),
            turnTiming: isReply(entry)
                ? TurnElapsedTiming.forStep(ctrl.splitSteps, step.index)
                : null,
            userBubbleHeader: attachStartedFrom
                ? _buildStartedFromChip(
                    context,
                    snippet: startedFromSnippet,
                    inheritedCount: inheritedVisible.length,
                  )
                : null,
            onInsertToMain:
                (isSideQuestion &&
                    isReply(entry) &&
                    ownStepsIdentity.contains(step))
                ? () => _insertSideQuestionToMain(
                    context,
                    ctrl,
                    cascadeId,
                    replyText: step.text,
                  )
                : null,
            controller: ctrl,
            cascadeId: ctrl.splitCascadeId,
            onOpenFile: widget.onOpenFile,
            onOpenCustomization: widget.onOpenCustomization,
            onOpenSidecar: widget.onOpenSidecar,
            onOpenConversation: widget.onOpenConversation,
            onOpenMcpAppInSidePane: widget.onOpenMcpAppInSidePane,
            onAddToChat: (quote) {
              final quoted = quote
                  .split('\n')
                  .map((l) => '> $l')
                  .join('\n');
              final inserted = ctrl.appendToChatDraft('$quoted\n\n');
              if (inserted && context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(context.tr('Inserted into main conversation')),
                    duration: const Duration(seconds: 2),
                  ),
                );
              }
            },
            onApproveInteraction: () => respond(true),
            onRejectInteraction: () => respond(false),
            interactionBusy: ctrl.isInteractionPending(
              cascadeId,
              step.index,
            ),
            interactionAnswered: ctrl.isInteractionAnswered(
              cascadeId,
              step.index,
            ),
            onSubmitAskQuestion: (responses, {bool cancelled = false}) =>
                unawaited(
                  ctrl.submitAskQuestion(
                    step.index,
                    responses,
                    cancelled: cancelled,
                    cascadeId: cascadeId,
                  ),
                ),
            onSubmitElicitation:
                ({required String action, String? contentJson}) => unawaited(
                  ctrl.submitElicitation(
                    step.index,
                    action: action,
                    contentJson: contentJson,
                    cascadeId: cascadeId,
                  ),
                ),
            showProceedArtifact:
                !ctrl.splitIsRunning &&
                step.isArtifact &&
                step.requestFeedback &&
                step.index == latestPendingFeedbackStepIndex,
            onProceedArtifact: () => ctrl.approveArtifactFeedback(
              artifactUri: step.fileUri ?? '',
              artifactName: step.text,
              cascadeId: cascadeId,
            ),
          );
        },
      ),
    );

    final showFallbackBanner =
        isSideQuestion && inheritedVisible.isNotEmpty && !showInlineChip;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final Widget body = !showFallbackBanner
        ? timeline
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                child: _buildStartedFromChip(
                  context,
                  snippet: startedFromSnippet,
                  inheritedCount: inheritedVisible.length,
                ),
              ),
              Expanded(child: timeline),
            ],
          );

    // Smooth GPU fade + micro-slide whenever the user switches split
    // conversations or toggles inherited /btw context, without mounting two
    // simultaneous Scrollables on the same ScrollController.
    if (reduceMotion) return body;
    return RepaintBoundary(
      child: TweenAnimationBuilder<double>(
        key: ValueKey((cascadeId, _showInheritedContext)),
        tween: Tween<double>(begin: 0.0, end: 1.0),
        duration: ExpressiveMotion.durationFast,
        curve: ExpressiveMotion.emphasizedDecelerate,
        child: body,
        builder: (context, t, child) {
          if (t >= 0.999) return child!;
          return Opacity(
            opacity: t,
            child: Transform.translate(
              offset: Offset(0, (1.0 - t) * 6.0),
              child: child,
            ),
          );
        },
      ),
    );
  }
}

class _SplitQueue extends StatelessWidget {
  const _SplitQueue(this.ctrl, {required this.maxHeight});

  final AgyController ctrl;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return ListenableBuilder(
      listenable: ctrl.splitConversationChanges,
      builder: (context, _) {
        final hasQueue = ctrl.splitQueuedMessages.isNotEmpty;
        return AnimatedSize(
          duration: reduceMotion ? Duration.zero : ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.bottomCenter,
          clipBehavior: Clip.hardEdge,
          child: !hasQueue
              ? const SizedBox(width: double.infinity, height: 0)
              : TweenAnimationBuilder<double>(
                  key: const ValueKey('split_queue_visible'),
                  tween: Tween<double>(begin: 0.0, end: 1.0),
                  duration: reduceMotion
                      ? Duration.zero
                      : ExpressiveMotion.durationFast,
                  curve: ExpressiveMotion.emphasizedDecelerate,
                  builder: (context, t, child) =>
                      t >= 0.999 ? child! : Opacity(opacity: t, child: child),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: maxHeight.clamp(0, 120).toDouble(),
                    ),
                    child: ListView.separated(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                      primary: false,
                      shrinkWrap: true,
                      itemCount: ctrl.splitQueuedMessages.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 4),
                      itemBuilder: (context, i) => _buildQueuedMessage(
                        context,
                        ctrl,
                        ctrl.splitQueuedMessages[i],
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }

  Widget _buildQueuedMessage(
    BuildContext context,
    AgyController ctrl,
    QueuedChatMessage message,
  ) {
    final error = message.error;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final status = error == null
        ? (message.sending ? context.tr('Sending…') : context.tr('Queued'))
        : context.tr('Send failed');
    final titleColor = error == null
        ? scheme.onSurface
        : scheme.onErrorContainer;
    final detailColor = error == null
        ? scheme.onSurfaceVariant
        : scheme.onErrorContainer;
    return ListTile(
      key: ObjectKey(message),
      dense: true,
      tileColor: error == null
          ? scheme.surfaceContainer
          : scheme.errorContainer,
      iconColor: detailColor,
      contentPadding: const EdgeInsetsDirectional.only(start: 10, end: 4),
      minVerticalPadding: 4,
      horizontalTitleGap: 4,
      shape: ExpressiveShape.border(ExpressiveShape.small),
      title: Text(
        status,
        style: theme.textTheme.labelMedium?.copyWith(color: titleColor),
      ),
      subtitle: Tooltip(
        message: error ?? status,
        child: Text(
          message.text,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(color: detailColor),
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (error != null && !message.sending && !message.editing)
            IconButton(
              tooltip: context.tr('Retry sending'),
              visualDensity: VisualDensity.compact,
              color: detailColor,
              onPressed: () => ctrl.retryQueuedMessage(message),
              icon: const Icon(Symbols.refresh_rounded, size: 16),
            ),
          if (!message.sending && !message.editing) ...[
            if (error == null)
              IconButton(
                tooltip: context.tr('Send now'),
                visualDensity: VisualDensity.compact,
                color: scheme.primary,
                onPressed: () => ctrl.sendQueuedMessageNow(message),
                icon: const Icon(Symbols.send_rounded, size: 16),
              ),
            IconButton(
              tooltip: context.tr('Edit queued message'),
              visualDensity: VisualDensity.compact,
              color: detailColor,
              onPressed: () => editQueuedMessageDialog(context, ctrl, message),
              icon: const Icon(Symbols.edit_rounded, size: 16),
            ),
            IconButton(
              tooltip: context.tr('Dismiss message'),
              visualDensity: VisualDensity.compact,
              color: detailColor,
              onPressed: () => ctrl.dismissQueuedMessage(message),
              icon: const Icon(Symbols.close_rounded, size: 16),
            ),
          ],
        ],
      ),
    );
  }
}

class _SplitComposer extends StatefulWidget {
  const _SplitComposer(this.controller);

  final AgyController controller;

  @override
  State<_SplitComposer> createState() => _SplitComposerState();
}

class _SplitComposerState extends State<_SplitComposer> {
  static const MethodChannel _linuxFilePickerChannel = MethodChannel(
    'agy_client/file_picker',
  );

  final TextEditingController _inputCtrl = TextEditingController();
  late final FocusNode _inputFocusNode;
  final List<PendingAttachment> _attachments = [];
  bool _hasInput = false;
  String? _cascadeId;
  bool _syncingDraft = false;
  bool _pasteInFlight = false;
  DateTime? _lastKeyPasteAt;
  DateTime? _lastNativePasteAt;
  VoidCallback? _unregisterVoiceHandler;
  VoidCallback? _unregisterNativePaste;

  @override
  void initState() {
    super.initState();
    _inputFocusNode = FocusNode(onKeyEvent: _handleKeyEvent);
    _inputCtrl.addListener(_onInputChanged);
    _listenToDraft(widget.controller);
    _unregisterVoiceHandler = widget.controller.registerVoiceTranscriptHandler(
      'split',
      _insertVoiceTranscript,
    );
    _unregisterNativePaste = NativePasteBridge.register(_handleNativePaste);
    _syncDraft();
  }

  @override
  void didUpdateWidget(covariant _SplitComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    _unregisterVoiceHandler?.call();
    _stopListeningToDraft(oldWidget.controller);
    _listenToDraft(widget.controller);
    _unregisterVoiceHandler = widget.controller.registerVoiceTranscriptHandler(
      'split',
      _insertVoiceTranscript,
    );
    _syncDraft();
  }

  bool _insertVoiceTranscript(String transcript) {
    if (!mounted) return false;
    insertTranscriptAtSelection(_inputCtrl, transcript);
    focusComposerIfAppropriate(_inputFocusNode);
    return true;
  }

  void _listenToDraft(AgyController ctrl) {
    ctrl.splitConversationChanges.addListener(_syncDraft);
    ctrl.draftChanges.addListener(_syncDraft);
  }

  void _stopListeningToDraft(AgyController ctrl) {
    ctrl.splitConversationChanges.removeListener(_syncDraft);
    ctrl.draftChanges.removeListener(_syncDraft);
  }

  void _syncDraft() {
    final ctrl = widget.controller;
    final id = ctrl.splitCascadeId;
    final changedConversation = id != _cascadeId;
    _cascadeId = id;
    final text = id == null ? '' : ctrl.getDraftText(id, split: true);
    final attachments = id == null
        ? const <PendingAttachment>[]
        : ctrl.getDraftAttachments(id, split: true);
    final attachmentsChanged = !listEquals(_attachments, attachments);
    if (attachmentsChanged) {
      if (mounted) {
        setState(() {
          _attachments
            ..clear()
            ..addAll(attachments);
        });
      } else {
        _attachments
          ..clear()
          ..addAll(attachments);
      }
    }
    if (text == _inputCtrl.text) return;
    final selection = _inputCtrl.selection;
    final keepSelection =
        !changedConversation &&
        text.startsWith(_inputCtrl.text) &&
        selection.isValid &&
        selection.end <= text.length;
    _syncingDraft = true;
    try {
      _inputCtrl.value = TextEditingValue(
        text: text,
        selection: keepSelection
            ? selection
            : TextSelection.collapsed(offset: text.length),
      );
    } finally {
      _syncingDraft = false;
    }
  }

  void _removeAttachment(int index) {
    final id = _cascadeId;
    if (index < 0 || index >= _attachments.length) return;
    setState(() => _attachments.removeAt(index));
    if (id != null && id == widget.controller.splitCascadeId) {
      widget.controller.setDraftAttachments(id, _attachments, split: true);
    }
  }

  void _reportSkippedAttachments(
    AgyController ctrl, {
    int skippedTooLarge = 0,
    int skippedTotalLimit = 0,
    int skippedDuplicate = 0,
    int skippedUnreadable = 0,
  }) {
    if (skippedTooLarge > 0) {
      ctrl.setInAppNotice(
        context.tr('Skipped {0} file(s) over 15 MB limit', [skippedTooLarge]),
      );
    } else if (skippedTotalLimit > 0) {
      ctrl.setInAppNotice(context.tr('Total attachments exceed 20 MB limit'));
    } else if (skippedDuplicate > 0) {
      ctrl.setInAppNotice(context.tr('Skipped duplicate attachment'));
    } else if (skippedUnreadable > 0) {
      ctrl.setInAppNotice(context.tr('Could not read selected file'));
    }
  }

  Future<void> _attachFilePaths(
    List<String> paths, {
    ChatDraftTarget? target,
    AgyController? controller,
  }) async {
    final ctrl = controller ?? widget.controller;
    final id = target?.cascadeId ?? _cascadeId;
    if (id == null) return;
    final draft = target ?? ctrl.captureSplitDraft(id);
    if (draft == null) return;
    final result = await readPendingAttachmentsDetailed(
      paths,
      existing: ctrl.getDraftAttachments(id, split: true),
    );
    if (result.added.isNotEmpty) {
      ctrl.addChatDraftAttachments(draft, result.added);
    }
    if (mounted && identical(widget.controller, ctrl)) {
      _reportSkippedAttachments(
        ctrl,
        skippedTooLarge: result.skippedTooLarge,
        skippedTotalLimit: result.skippedTotalLimit,
        skippedDuplicate: result.skippedDuplicate,
        skippedUnreadable: result.skippedUnreadable,
      );
    }
  }

  Future<void> _pickAttachment() async {
    final ctrl = widget.controller;
    final id = _cascadeId;
    if (id == null) return;
    final target = ctrl.captureSplitDraft(id);
    if (target == null) return;
    final existing = ctrl.getDraftAttachments(id, split: true);
    final seenData = <String>{
      for (final item in existing)
        if (item.base64Data.isNotEmpty) item.base64Data,
    };
    var totalBytes = existing.fold<int>(
      0,
      (sum, att) => sum + estimateBase64DecodedBytes(att.base64Data),
    );
    final paths = <String>[];
    final virtualAttachments = <PendingAttachment>[];
    var skippedTooLarge = 0;
    var skippedTotalLimit = 0;
    var skippedDuplicate = 0;
    var skippedUnreadable = 0;
    try {
      final files = await FilePicker.pickFiles(
        dialogTitle: translate(
          ctrl.settings.uiLanguage,
          'Attach image or file',
        ),
      );
      for (final file in files) {
        final rawPath = file.path;
        final localPath = (rawPath != null && rawPath.isNotEmpty)
            ? rawPath
            : (file.uri.scheme == 'file'
                  ? fileUriToPath(file.uri.toString())
                  : null);
        if (localPath != null && localPath.isNotEmpty) {
          paths.add(localPath);
          continue;
        }
        try {
          final reportedLength = await file.length();
          if (reportedLength != null && reportedLength > kMaxAttachmentBytes) {
            skippedTooLarge++;
            continue;
          }
          if (reportedLength != null &&
              totalBytes + reportedLength > kMaxTotalAttachmentBytes) {
            skippedTotalLimit++;
            continue;
          }
          final bytes = await file.readAsBytes();
          if (bytes.length > kMaxAttachmentBytes) {
            skippedTooLarge++;
            continue;
          }
          if (totalBytes + bytes.length > kMaxTotalAttachmentBytes) {
            skippedTotalLimit++;
            continue;
          }
          final att = await pendingAttachmentFromBytesAsync(
            name: file.name,
            bytes: bytes,
          );
          if (att == null) {
            skippedTooLarge++;
          } else if (!seenData.add(att.base64Data)) {
            skippedDuplicate++;
          } else {
            totalBytes += bytes.length;
            virtualAttachments.add(att);
          }
        } catch (e, st) {
          skippedUnreadable++;
          reportCaughtError('ATTACH_SPLIT_FILE', e, st);
        }
      }
    } catch (e, st) {
      if (Platform.isLinux) {
        try {
          final fallbackPaths = await _linuxFilePickerChannel
              .invokeListMethod<String>('pickFiles', {
                'title': translate(
                  ctrl.settings.uiLanguage,
                  'Attach image or file',
                ),
                'allowMultiple': true,
              });
          if (fallbackPaths != null) {
            paths.addAll(fallbackPaths.where((p) => p.isNotEmpty));
          }
        } catch (fallbackError, fallbackSt) {
          reportCaughtError('PICK_SPLIT_ATTACHMENT', fallbackError, fallbackSt);
          if (mounted && identical(widget.controller, ctrl)) {
            ctrl.setInAppNotice(context.tr('Could not open file picker'));
          }
          return;
        }
      } else {
        reportCaughtError('PICK_SPLIT_ATTACHMENT', e, st);
        if (mounted && identical(widget.controller, ctrl)) {
          ctrl.setInAppNotice(context.tr('Could not open file picker'));
        }
        return;
      }
    }
    if (virtualAttachments.isNotEmpty) {
      ctrl.addChatDraftAttachments(target, virtualAttachments);
    }
    if (paths.isNotEmpty) {
      await _attachFilePaths(paths, target: target, controller: ctrl);
      return;
    }
    if (mounted && identical(widget.controller, ctrl)) {
      _reportSkippedAttachments(
        ctrl,
        skippedTooLarge: skippedTooLarge,
        skippedTotalLimit: skippedTotalLimit,
        skippedDuplicate: skippedDuplicate,
        skippedUnreadable: skippedUnreadable,
      );
    }
  }

  Future<void> _handlePasteShortcut() async {
    if (_pasteInFlight) return;
    _pasteInFlight = true;
    try {
      final ctrl = widget.controller;
      final id = _cascadeId;
      final target = id != null ? ctrl.captureSplitDraft(id) : null;
      final serverContext = ctrl.serverContext;
      final wasRunning = ctrl.serverStatus.isRunning;

      bool isSameContext() =>
          mounted &&
          identical(widget.controller, ctrl) &&
          _inputFocusNode.hasFocus &&
          (!wasRunning || ctrl.serverStatus.isRunning) &&
          ctrl.serverContext == serverContext &&
          ctrl.splitCascadeId == id;

      final Map<String, dynamic> clip;
      try {
        clip = await ctrl.readClipboardMedia();
      } catch (e, st) {
        reportCaughtError('SPLIT_CLIPBOARD_PASTE', e, st);
        return;
      }
      if (!mounted || !isSameContext()) return;

      final kind = clip['kind']?.toString() ?? 'none';
      if (kind == 'image' && id != null) {
        final b64 = clip['base64Data']?.toString() ?? '';
        final mime = clip['mimeType']?.toString() ?? 'image/png';
        if (b64.isNotEmpty) {
          final byteLen = estimateBase64DecodedBytes(b64);
          final existingBytes = _attachments.fold<int>(
            0,
            (sum, att) => sum + estimateBase64DecodedBytes(att.base64Data),
          );
          if (byteLen > kMaxAttachmentBytes) {
            ctrl.setInAppNotice(context.tr('Attachment exceeds 15 MB limit'));
            return;
          }
          if (_attachments.any((att) => att.base64Data == b64)) {
            ctrl.setInAppNotice(context.tr('Skipped duplicate attachment'));
            return;
          }
          if (existingBytes + byteLen > kMaxTotalAttachmentBytes) {
            ctrl.setInAppNotice(
              context.tr('Total attachments exceed 20 MB limit'),
            );
            return;
          }
          final ts = DateTime.now().millisecondsSinceEpoch;
          final ext = extensionForImageMime(mime);
          setState(() {
            _attachments.add(
              PendingAttachment(
                name: 'pasted_image_$ts$ext',
                mimeType: mime,
                base64Data: b64,
              ),
            );
          });
          ctrl.setDraftAttachments(id, _attachments, split: true);
          return;
        }
      } else if (kind == 'files' && target != null) {
        final rawPaths = clip['paths'] as List<dynamic>? ?? const [];
        final paths = rawPaths
            .map((e) => e.toString())
            .where((s) => s.trim().isNotEmpty)
            .toList();
        if (paths.isNotEmpty) {
          await _attachFilePaths(paths, target: target, controller: ctrl);
          return;
        }
      }
      await _pastePlainText(wasRunning: wasRunning);
    } finally {
      _pasteInFlight = false;
    }
  }

  Future<void> _pastePlainText({required bool wasRunning}) async {
    if (!mounted ||
        !_inputFocusNode.hasFocus ||
        (wasRunning && !widget.controller.serverStatus.isRunning)) {
      return;
    }
    EditableTextState? editableState;
    void visit(Element el) {
      if (editableState != null) return;
      if (el is StatefulElement && el.state is EditableTextState) {
        editableState = el.state as EditableTextState;
        return;
      }
      el.visitChildren(visit);
    }

    (context as Element).visitChildren(visit);
    if (editableState != null) {
      await editableState!.pasteText(SelectionChangedCause.keyboard);
    }
  }

  Future<void> _openAttachmentImagePreview(
    BuildContext context,
    PendingAttachment att,
  ) async {
    final bytes = decodeAttachmentBase64Cached(att);
    if (bytes == null || !context.mounted) return;
    await showImageLightboxDialog(context, title: att.name, bytes: bytes);
  }

  void _onInputChanged() {
    final ctrl = widget.controller;
    final id = _cascadeId;
    if (!_syncingDraft && id != null && id == ctrl.splitCascadeId) {
      ctrl.setDraftText(id, _inputCtrl.text, split: true);
    }
    final hasInput = _inputCtrl.text.trim().isNotEmpty;
    if (hasInput != _hasInput) setState(() => _hasInput = hasInput);
  }

  bool _handleNativePaste() {
    if (!mounted || !_inputFocusNode.hasFocus) return false;
    _triggerPaste(fromNativeBridge: true);
    return true;
  }

  void _triggerPaste({bool fromNativeBridge = false}) {
    final now = DateTime.now();
    const dedupeWindow = Duration(milliseconds: 120);
    if (fromNativeBridge) {
      if (_pasteInFlight) return;
      final lastKey = _lastKeyPasteAt;
      if (lastKey != null && now.difference(lastKey) < dedupeWindow) return;
      _lastNativePasteAt = now;
    } else {
      final lastNative = _lastNativePasteAt;
      if (lastNative != null && now.difference(lastNative) < dedupeWindow) {
        return;
      }
      _lastKeyPasteAt = now;
    }
    unawaited(_handlePasteShortcut());
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final isKeyDown = event is KeyDownEvent;
    if (isKeyDown && event.logicalKey == LogicalKeyboardKey.escape) {
      final voice = widget.controller.voiceState;
      if ((voice.isRecording || voice.isTranscribing) &&
          (voice.targetKey == null || voice.targetKey == 'split')) {
        widget.controller.cancelVoiceInput();
        return KeyEventResult.handled;
      }
    }
    final isCtrlV =
        isKeyDown &&
        (event.physicalKey == PhysicalKeyboardKey.keyV ||
            event.logicalKey == LogicalKeyboardKey.keyV) &&
        (HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed) &&
        !HardwareKeyboard.instance.isAltPressed;
    final isShiftInsert =
        isKeyDown &&
        event.logicalKey == LogicalKeyboardKey.insert &&
        HardwareKeyboard.instance.isShiftPressed &&
        !HardwareKeyboard.instance.isControlPressed &&
        !HardwareKeyboard.instance.isAltPressed;
    if (isCtrlV || isShiftInsert) {
      _triggerPaste();
      return KeyEventResult.handled;
    }
    if (isChatSendKeyRepeat(
      event,
      widget.controller.settings.sendKeyMode,
      value: _inputCtrl.value,
    )) {
      return KeyEventResult.handled;
    }
    if (!isChatSendKey(
      event,
      widget.controller.settings.sendKeyMode,
      value: _inputCtrl.value,
    )) {
      return KeyEventResult.ignored;
    }
    _send();
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    _unregisterNativePaste?.call();
    _unregisterNativePaste = null;
    _unregisterVoiceHandler?.call();
    _unregisterVoiceHandler = null;
    _stopListeningToDraft(widget.controller);
    _inputCtrl.dispose();
    _inputFocusNode.dispose();
    super.dispose();
  }

  void _send() {
    final ctrl = widget.controller;
    final id = _cascadeId;
    final text = _inputCtrl.text.trim();
    final staged = List<PendingAttachment>.from(_attachments);
    if (id == null ||
        id != ctrl.splitCascadeId ||
        (text.isEmpty && staged.isEmpty) ||
        !ctrl.serverStatus.isRunning ||
        isImeComposing(_inputCtrl.value)) {
      return;
    }
    if (!ctrl.canSendWithSplitModel) {
      unawaited(ctrl.sendSplitMessage(text, attachments: staged));
      return;
    }
    ctrl.clearDraft(id, split: true);
    unawaited(ctrl.sendSplitMessage(text, attachments: staged));
  }

  AgyController? _composerSlicesController;
  Listenable? _composerMergedSlices;

  Listenable _composerSlices(AgyController ctrl) {
    if (!identical(_composerSlicesController, ctrl) ||
        _composerMergedSlices == null) {
      _composerSlicesController = ctrl;
      _composerMergedSlices = Listenable.merge([
        ctrl.splitConversationChanges,
        ctrl.settingsChanges,
        ctrl.serverChanges,
      ]);
    }
    return _composerMergedSlices!;
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: _composerSlices(ctrl),
      builder: (context, _) => _buildComposer(context, ctrl),
    );
  }

  Widget _buildComposer(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(height: 1.45);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final hasPayload = _hasInput || _attachments.isNotEmpty;
    final stop = ctrl.splitIsRunning && !hasPayload;
    final showSplitStatusStrip =
        ctrl.splitIsRunning && !ctrl.splitWaitingForInteraction;
    final splitRunningModel = showSplitStatusStrip
        ? ctrl.splitRunningModelLabel?.trim()
        : null;
    final showSplitRunningModel =
        splitRunningModel != null && splitRunningModel.isNotEmpty;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedSize(
          duration: reduceMotion
              ? Duration.zero
              : ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.bottomCenter,
          clipBehavior: Clip.hardEdge,
          child: showSplitStatusStrip
              ? TweenAnimationBuilder<double>(
                  key: const ValueKey('split_running_status_enter'),
                  tween: Tween<double>(begin: 0.0, end: 1.0),
                  duration: reduceMotion
                      ? Duration.zero
                      : ExpressiveMotion.durationFast,
                  curve: ExpressiveMotion.emphasizedDecelerate,
                  builder: (context, t, child) =>
                      t >= 0.999 ? child! : Opacity(opacity: t, child: child),
                  child: Padding(
                    key: const ValueKey('split_running_status_strip'),
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        const RepaintBoundary(
                          child: AgyExpressiveLoadingIndicator(
                            size: 24,
                            contained: true,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: ComposerStatusText(
                            key: const ValueKey('split_composer_status_text'),
                            fallbackText: context.tr('Working…'),
                            isCanceling: ctrl.splitIsCanceling,
                            executionStatus: ctrl.splitExecutionStatus,
                            modelRequestStatus: ctrl.splitModelRequestStatus,
                            activeHook: ctrl.splitActiveHook,
                            isCheckpointCompacting:
                                ctrl.splitIsCheckpointCompacting,
                            maxLines: 1,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w500,
                                ),
                          ),
                        ),
                        if (showSplitRunningModel) ...[
                          const SizedBox(width: 8),
                          Flexible(
                            child: RunningModelBadge(
                              key: const ValueKey('split_running_model_pill'),
                              modelLabel: splitRunningModel,
                              tooltip: context.tr('Running on {0}', [
                                splitRunningModel,
                              ]),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                )
              : const SizedBox(width: double.infinity, height: 0),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: ComposerVoiceStrip(
            controller: ctrl,
            targetKey: 'split',
            bottomPadding: 6,
          ),
        ),
        ListenableBuilder(
          listenable: _inputFocusNode,
          builder: (context, _) => AnimatedContainer(
            duration: reduceMotion
                ? Duration.zero
                : ExpressiveMotion.durationFast,
            curve: ExpressiveMotion.emphasizedDecelerate,
            height: 1,
            color: _inputFocusNode.hasFocus
                ? scheme.primary
                : scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 10, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AnimatedSize(
                duration: reduceMotion
                    ? Duration.zero
                    : ExpressiveMotion.durationFast,
                curve: ExpressiveMotion.emphasizedDecelerate,
                alignment: Alignment.topCenter,
                clipBehavior: Clip.hardEdge,
                child: _attachments.isEmpty
                    ? const SizedBox(width: double.infinity, height: 0)
                    : TweenAnimationBuilder<double>(
                        key: const ValueKey('split_attachments_visible'),
                        tween: Tween<double>(begin: 0.0, end: 1.0),
                        duration: reduceMotion
                            ? Duration.zero
                            : ExpressiveMotion.durationFast,
                        curve: ExpressiveMotion.emphasizedDecelerate,
                        builder: (context, t, child) => t >= 0.999
                            ? child!
                            : Opacity(opacity: t, child: child),
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: ComposerAttachments(
                            attachments: _attachments,
                            onRemove: _removeAttachment,
                            onPreview: _openAttachmentImagePreview,
                          ),
                        ),
                      ),
              ),
              Actions(
                actions: <Type, Action<Intent>>{
                  PasteTextIntent: CallbackAction<PasteTextIntent>(
                    onInvoke: (intent) {
                      _triggerPaste();
                      return null;
                    },
                  ),
                },
                child: TextField(
                  controller: _inputCtrl,
                  focusNode: _inputFocusNode,
                  minLines: 1,
                  maxLines: 5,
                  enabled: true,
                  style: style,
                  decoration: InputDecoration(
                    hintText: ctrl.splitIsSideQuestion
                        ? context.tr('Ask a side question…')
                        : context.tr('Reply in split view…'),
                    hintStyle: style?.copyWith(color: scheme.onSurfaceVariant),
                    hintMaxLines: 2,
                    filled: false,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    disabledBorder: InputBorder.none,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 4),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  IconButton(
                    key: const ValueKey('split_attach_media_button'),
                    tooltip: context.tr('Attach image or file'),
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    onPressed: _pickAttachment,
                    icon: Icon(
                      Symbols.add_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) => Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: ModelPickerButton(
                          compact:
                              constraints.maxWidth <
                              64 +
                                  112 *
                                      MediaQuery.textScalerOf(context)
                                          .scale(12) /
                                      12,
                          models: ctrl.splitModels,
                          selected: ctrl.splitSelectedModel,
                          quotaGroups: ctrl.quotaGroups,
                          planName: ctrl.authStatus.planName,
                          refreshingQuota: ctrl.refreshingQuota,
                          modelModes: ctrl.modelModes,
                          activeModelModeId: ctrl.splitModelModeId,
                          onSelectModelMode: (mode) =>
                              ctrl.selectModelMode(mode, split: true),
                          lockReason: ctrl.splitModelSelectorLock?.reason,
                          lockedModelLabel:
                              ctrl.splitModelSelectorLock?.modelLabel,
                          orchestratorExecutor:
                              ctrl.splitCapabilities.orchestratorModels
                              ? ctrl.splitOrchestratorExecutor
                              : null,
                          onSelectOrchestratorExecutor:
                              ctrl.splitCapabilities.orchestratorModels
                              ? (exec) => ctrl.selectOrchestratorExecutor(
                                    exec,
                                    split: true,
                                  )
                              : null,
                          onSelected: ctrl.selectSplitModel,
                          onRefreshQuota: () {
                            ctrl.refreshQuota(forceRefresh: true);
                            ctrl.refreshModels();
                          },
                        ),
                      ),
                    ),
                  ),
                  if (ctrl.splitCapabilities.voice) ...[
                    const SizedBox(width: 8),
                    ComposerVoiceButton(
                      controller: ctrl,
                      targetKey: 'split',
                      isSplit: true,
                      enabled: ctrl.serverStatus.isRunning,
                    ),
                  ],
                  const SizedBox(width: 6),
                  AnimatedSwitcher(
                    duration: reduceMotion
                        ? Duration.zero
                        : ExpressiveMotion.durationFast,
                    switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                    switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                    transitionBuilder: (child, animation) => ScaleTransition(
                      scale: Tween<double>(
                        begin: 0.82,
                        end: 1,
                      ).animate(animation),
                      child: FadeTransition(opacity: animation, child: child),
                    ),
                    child: Tooltip(
                      key: ValueKey(stop),
                      message: stop
                          ? context.tr('Stop generation')
                          : ctrl.settings.sendKeyMode == 'ctrl_enter'
                          ? context.tr('Send (Ctrl+Enter)')
                          : context.tr('Send (Enter)'),
                      child: FilledButton(
                        onPressed: stop
                            ? ctrl.cancelSplitRun
                            : (hasPayload && ctrl.serverStatus.isRunning
                                  ? _send
                                  : null),
                        style: FilledButton.styleFrom(
                          backgroundColor: stop ? scheme.error : null,
                          foregroundColor: stop ? scheme.onError : null,
                          shape: ExpressiveShape.border(ExpressiveShape.small),
                          padding: EdgeInsets.zero,
                          minimumSize: Size.zero,
                          fixedSize: const Size.square(34),
                          visualDensity: VisualDensity.standard,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Icon(
                          stop
                              ? Symbols.stop_rounded
                              : Symbols.arrow_forward_rounded,
                          size: 18,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
