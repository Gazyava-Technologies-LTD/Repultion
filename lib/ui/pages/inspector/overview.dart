import 'dart:async';

import 'package:clock/clock.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/agy_animated_size.dart';
import '../../widgets/chat_step_card.dart' show ElapsedDurationLabel;
import '../../widgets/code_syntax.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../../widgets/file_icon.dart';

import 'diff_store.dart';
import 'navigation.dart';

const List<({String id, String label})> kOverviewCustomizableSections = [
  (id: 'context', label: 'Context Window'),
  (id: 'pullRequests', label: 'Pull Requests'),
  (id: 'subagents', label: 'Subagents'),
  (id: 'sideQuestions', label: 'Side Questions'),
  (id: 'bgTasks', label: 'Background Tasks'),
  (id: 'goals', label: 'Goals'),
  (id: 'artifacts', label: 'Artifacts'),
];

/// Compact Antigravity 2.0 Overview card header (`Overview` + `⋮ Customize Sections`).
class OverviewCardHeader extends StatelessWidget {
  const OverviewCardHeader({
    super.key,
    required this.hiddenSections,
    required this.onToggleSection,
  });

  final Set<String> hiddenSections;
  final ValueChanged<String> onToggleSection;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 6, 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              context.tr('Overview'),
              style: textTheme.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          PopupMenuButton<String>(
            tooltip: context.tr('Customize Sections'),
            padding: EdgeInsets.zero,
            iconSize: 16,
            constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
            style: IconButton.styleFrom(
              padding: const EdgeInsets.all(4),
              minimumSize: const Size(24, 24),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            icon: Icon(
              Icons.more_vert_rounded,
              size: 16,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
            ),
            onSelected: onToggleSection,
            itemBuilder: (context) => [
              for (final sec in kOverviewCustomizableSections)
                CheckedPopupMenuItem<String>(
                  value: sec.id,
                  checked: !hiddenSections.contains(sec.id),
                  child: Text(context.tr(sec.label)),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Floating top-right Overview card overlaid directly over the chat canvas
/// (matching Antigravity 2.0's `overview-panel-host-gutter` / `overlay`).
class OverviewFloatingOverlay extends StatefulWidget {
  const OverviewFloatingOverlay({
    super.key,
    required this.controller,
    required this.onOpenTab,
    required this.onClose,
    this.onOpenPlugins,
    this.onOpenSideQuestion,
    this.onNewSideQuestion,
  });

  final AgyController controller;
  final ValueChanged<InspectorTab> onOpenTab;
  final VoidCallback onClose;
  final VoidCallback? onOpenPlugins;
  final ValueChanged<String>? onOpenSideQuestion;
  final VoidCallback? onNewSideQuestion;

  @override
  State<OverviewFloatingOverlay> createState() =>
      _OverviewFloatingOverlayState();
}

class _OverviewFloatingOverlayState extends State<OverviewFloatingOverlay>
    implements OverviewHost {
  @override
  late final ReviewDiffStore diffs = ReviewDiffStore(
    readController: () => widget.controller,
    isMounted: () => mounted,
    showsDiffs: () => true,
    showsOverview: () => true,
    readDiffComputer: () => null,
    onChanged: () {
      if (mounted) setState(() {});
    },
  );

  @override
  bool subagentsExpanded = false;
  @override
  bool pullRequestsExpanded = true;
  @override
  bool sideQuestionsExpanded = true;
  @override
  bool sideQuestionsShowAll = false;
  @override
  bool bgTasksExpanded = false;
  @override
  bool bgTasksShowAll = false;
  @override
  bool goalsExpanded = false;
  @override
  bool artifactsExpanded = false;
  @override
  bool artifactsShowAll = false;
  @override
  final Set<String> hiddenOverviewSections = {};

  @override
  void Function(InspectorTab) get onTabChanged => widget.onOpenTab;
  @override
  void Function()? get onOpenPlugins => widget.onOpenPlugins;
  @override
  void Function(String)? get onOpenSideQuestion => widget.onOpenSideQuestion;
  @override
  void Function()? get onNewSideQuestion => widget.onNewSideQuestion;

  @override
  void updatePanel(VoidCallback update) {
    if (mounted) setState(update);
  }

  @override
  void initState() {
    super.initState();
    widget.controller.conversationChanges.addListener(diffs.syncScope);
    widget.controller.cacheEvictionSignal.addListener(diffs.clear);
    diffs.syncScope();
  }

  @override
  void didUpdateWidget(covariant OverviewFloatingOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.conversationChanges.removeListener(diffs.syncScope);
      oldWidget.controller.cacheEvictionSignal.removeListener(diffs.clear);
      widget.controller.conversationChanges.addListener(diffs.syncScope);
      widget.controller.cacheEvictionSignal.addListener(diffs.clear);
      diffs.syncScope();
    }
  }

  @override
  void dispose() {
    widget.controller.conversationChanges.removeListener(diffs.syncScope);
    widget.controller.cacheEvictionSignal.removeListener(diffs.clear);
    diffs.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      key: const ValueKey('overview-floating-card'),
      color: scheme.surfaceContainerLow,
      elevation: 6,
      shadowColor: scheme.shadow.withValues(alpha: 0.32),
      shape: RoundedRectangleBorder(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        side: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.55),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OverviewCardHeader(
            hiddenSections: hiddenOverviewSections,
            onToggleSection: (id) => setState(() {
              if (!hiddenOverviewSections.remove(id)) {
                hiddenOverviewSections.add(id);
              }
            }),
          ),
          Flexible(
            fit: FlexFit.loose,
            child: InspectorOverviewTab(widget.controller, this),
          ),
        ],
      ),
    );
  }
}

class InspectorOverviewTab extends StatelessWidget {
  const InspectorOverviewTab(this.ctrl, this.state, {super.key});

  final AgyController ctrl;
  final OverviewHost state;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      ctrl.conversationChanges,
      ctrl.workspaceChanges,
    ]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final steps = ctrl.activeSteps;
    final activeId = ctrl.activeCascadeId;

    // Deduplicate artifacts by normalized file path (keeping the latest edit
    // per artifact file so repeated edits don't flood the list).
    final artifactByKey = <String, ChatStep>{};
    for (final s in steps) {
      if (s.isArtifact && s.fileUri != null && s.fileUri!.isNotEmpty) {
        final key = reviewPathKey(fileUriToPath(s.fileUri!));
        artifactByKey[key] = s;
      }
    }
    final artifacts = artifactByKey.values.toList().reversed.toList();

    final ctx = ctrl.activeContextUsage;
    final activeSummary = ctrl.activeConversationSummary;
    final taskTiming = TaskElapsedTiming.fromSteps(
      steps,
      fallbackCreatedAt: activeSummary?.createdTime,
      fallbackLastModifiedAt: activeSummary?.lastModifiedTime,
    );
    final conversationUsage = ctrl.conversationTokenUsage;

    // Compute stable total +added / -removed via the lightweight stats cache so
    // Overview numbers never oscillate or trigger Review cache eviction loops.
    var totalAdded = 0;
    var totalRemoved = 0;
    var allStatsReady = true;
    var hasOversizedDiff = false;
    var hasTextDiff = false;
    for (final d in ctrl.activeDiffs) {
      if (AgyController.classifyFilePreviewKind(fileUriToPath(d.uri)) ==
          FilePreviewKind.image) {
        continue;
      }
      hasTextDiff = true;
      final counts = state.diffs.diffStatsOrScheduleAsync(d);
      if (counts != null) {
        totalAdded += counts.added;
        totalRemoved += counts.removed;
      } else {
        allStatsReady = false;
        if (state.diffs.isStatsOversized(d.uri)) {
          hasOversizedDiff = true;
        }
      }
    }
    final usedStableFallback =
        !allStatsReady &&
        !hasOversizedDiff &&
        state.diffs.lastStableOverviewTotals?.cascadeId == activeId;
    if (allStatsReady) {
      state.diffs.lastStableOverviewTotals = (
        cascadeId: activeId,
        added: totalAdded,
        removed: totalRemoved,
      );
    } else if (usedStableFallback) {
      totalAdded = state.diffs.lastStableOverviewTotals!.added;
      totalRemoved = state.diffs.lastStableOverviewTotals!.removed;
    }
    final totalsPartial =
        hasOversizedDiff || (!allStatsReady && hasTextDiff && !usedStableFallback);

    // Collect Subagents for this conversation.
    final subagents = ctrl.conversations
        .where(
          (c) =>
              c.isSubagent &&
              !c.trajectoryType.toUpperCase().contains('SIDE_QUESTION') &&
              (activeId == null ||
                  c.parentConversationId.isEmpty ||
                  c.parentConversationId == activeId),
        )
        .toList();

    // Collect Side Questions from session + any matching SIDE_QUESTION trajectories.
    final sideQuestions = <({String cascadeId, String title})>[];
    final seenSq = <String>{};
    for (final sq in ctrl.sideQuestions) {
      if (seenSq.add(sq.cascadeId)) sideQuestions.add(sq);
    }
    for (final c in ctrl.conversations) {
      if (c.trajectoryType.toUpperCase().contains('SIDE_QUESTION') &&
          (activeId == null ||
              c.parentConversationId.isEmpty ||
              c.parentConversationId == activeId) &&
          seenSq.add(c.cascadeId)) {
        sideQuestions.add((cascadeId: c.cascadeId, title: c.title));
      }
    }

    // Collect Background Tasks (all runCommand steps with a toolSummary or running).
    final bgTasks = steps
        .where(
          (s) =>
              s.kind == ChatStepKind.runCommand &&
              (s.isRunning || (s.title.isNotEmpty && s.title != 'Run Command')),
        )
        .toList()
        .reversed
        .toList();

    // Collect /goal turns in this conversation.
    final goals = <({int stepIndex, String title, bool active})>[];
    for (var i = 0; i < steps.length; i++) {
      final s = steps[i];
      if (s.kind == ChatStepKind.userInput) {
        final raw = s.text.trim();
        if (RegExp(r'(?:^|\s)/goal(?:\s|$)', caseSensitive: false).hasMatch(raw)) {
          final body = raw
              .replaceFirst(RegExp(r'^.*?/goal\s*', caseSensitive: false), '')
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim();
          final hasLaterUser = steps
              .skip(i + 1)
              .any((later) => later.kind == ChatStepKind.userInput);
          final isActiveGoal = !hasLaterUser && ctrl.activeIsRunning;
          goals.add((
            stepIndex: s.index,
            title: body.isNotEmpty ? body : context.tr('Goal'),
            active: isActiveGoal,
          ));
        }
      }
    }

    // Collect GitHub Pull Requests referenced in steps / tool outputs.
    final pullRequests = _extractPullRequests(steps);

    final hidden = state.hiddenOverviewSections;
    final hasContext = ctx != null && ctx.maxContextTokens > 0;
    final hasTaskStats =
        (taskTiming != null &&
            taskTiming.elapsed(clock.now(), isRunning: ctrl.activeIsRunning) !=
                null) ||
        (conversationUsage != null && conversationUsage.hasData);
    final showContext =
        !hidden.contains('context') && (hasContext || hasTaskStats);
    final showPrs =
        !hidden.contains('pullRequests') && pullRequests.isNotEmpty;
    final showSubagents =
        !hidden.contains('subagents') && subagents.isNotEmpty;
    final showSideQuestions = !hidden.contains('sideQuestions');
    final showTasksOrGoals =
        !hidden.contains('bgTasks') ||
        !hidden.contains('goals') ||
        (!hidden.contains('artifacts') && artifacts.isNotEmpty);

    final divider = Divider(
      height: 10,
      thickness: 1,
      color: Theme.of(context).colorScheme.outlineVariant
          .withValues(alpha: 0.45),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(6, 2, 6, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showContext) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: _contextWindow(
                context,
                hasContext ? ctx : null,
                taskTiming: taskTiming,
                conversationUsage: conversationUsage,
              ),
            ),
            divider,
          ],
          _navigation(context, totalAdded, totalRemoved, totalsPartial),
          if (showPrs) ...[
            divider,
            ..._pullRequests(context, pullRequests),
          ],
          if (showSubagents) ...[
            divider,
            ..._subagents(context, subagents),
          ],
          if (showSideQuestions) ...[
            divider,
            _sideQuestions(context, sideQuestions),
          ],
          if (showTasksOrGoals) ...[
            divider,
            _tasksAndGoals(context, bgTasks, goals, artifacts),
          ],
        ],
      ),
    );
  }

  static final RegExp _githubPrUrlRe = RegExp(
    r'https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/(\d+)',
  );

  List<({int number, String repo, String url, String title})>
  _extractPullRequests(List<ChatStep> steps) {
    final byKey = <String, ({int number, String repo, String url, String title})>{};
    for (final s in steps) {
      final haystacks = [s.text, s.subtitle, s.codeOrOutput];
      for (final h in haystacks) {
        if (h.isEmpty || !h.contains('github.com/')) continue;
        for (final m in _githubPrUrlRe.allMatches(h)) {
          final repo = m.group(1)!;
          final numStr = m.group(2)!;
          final number = int.tryParse(numStr);
          if (number == null) continue;
          final url = m.group(0)!;
          final key = '$repo#$number'.toLowerCase();
          if (byKey.containsKey(key)) continue;
          final title = _extractPrTitleNearMatch(h, m.start, m.end, repo, number);
          byKey[key] = (number: number, repo: repo, url: url, title: title);
        }
      }
    }
    return byKey.values.toList().reversed.toList();
  }

  String _extractPrTitleNearMatch(
    String text,
    int start,
    int end,
    String repo,
    int number,
  ) {
    // Prefer markdown link label `[Title](https://github.com/.../pull/N)`.
    if (start >= 2 && text.substring(start - 2, start) == '](') {
      final open = text.lastIndexOf('[', start - 2);
      if (open >= 0 && start - open < 140) {
        final label = text.substring(open + 1, start - 2).trim();
        if (label.isNotEmpty && !label.startsWith('http')) {
          return label;
        }
      }
    }
    return repo;
  }

  List<Widget> _pullRequests(
    BuildContext context,
    List<({int number, String repo, String url, String title})> prs,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return [
      _collapsibleSectionHeader(
        context,
        title: context.tr('Pull Requests'),
        count: prs.length,
        expanded: state.pullRequestsExpanded,
        onTap: () => state.updatePanel(
          () => state.pullRequestsExpanded = !state.pullRequestsExpanded,
        ),
      ),
      AgyAnimatedSize(
        duration: ExpressiveMotion.durationFast,
        curve: ExpressiveMotion.emphasizedDecelerate,
        alignment: Alignment.topCenter,
        child: !state.pullRequestsExpanded
            ? const SizedBox.shrink()
            : Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final pr in prs.take(6))
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () {
                          final uri = Uri.tryParse(pr.url);
                          if (uri != null) unawaited(launchSafeExternalUri(uri));
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 5,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.merge_type_rounded,
                                size: 15,
                                color: scheme.tertiary,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '#${pr.number}',
                                style: textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurface,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  pr.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
      ),
    ];
  }

  Widget _contextWindow(
    BuildContext context,
    ContextUsage? ctx, {
    TaskElapsedTiming? taskTiming,
    StepTokenUsage? conversationUsage,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isRunning = ctrl.activeIsRunning;
    final hasStopwatch =
        taskTiming != null &&
        taskTiming.elapsed(clock.now(), isRunning: isRunning) != null;
    final hasTokens = conversationUsage != null && conversationUsage.hasData;

    return ExpressiveCard(
      color: scheme.surfaceContainer,
      corner: 10,
      padding: const EdgeInsets.all(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (ctx != null) ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    context.tr('Context Window'),
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  '${(ctx.fraction * 100).round()}%',
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(
              value: ctx.fraction,
              minHeight: 6,
              borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
              backgroundColor: scheme.surfaceContainerHighest,
              color: ctx.fraction > 0.85 ? scheme.error : scheme.primary,
            ),
            const SizedBox(height: 5),
            Text(
              context.tr('{0} / {1} ({2} left)', [
                formatTokenCount(ctx.estimatedTokensUsed),
                formatTokenCount(ctx.maxContextTokens),
                formatTokenCount(ctx.remainingTokens),
              ]),
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          if (ctx != null && (hasStopwatch || hasTokens))
            Divider(
              height: 12,
              thickness: 1,
              color: scheme.outlineVariant.withValues(alpha: 0.35),
            ),
          if (hasStopwatch)
            Tooltip(
              message: taskTiming.tooltipText(
                clock.now(),
                isRunning: isRunning,
                conversationUsage: conversationUsage,
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.timer_outlined,
                    size: 13,
                    color: isRunning ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      context.tr('Worked time'),
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  ElapsedDurationLabel(
                    active: isRunning,
                    label: () {
                      final d = taskTiming.elapsed(
                        clock.now(),
                        isRunning: isRunning,
                      );
                      return d != null ? formatStopwatchDuration(d) : '';
                    },
                    style: textTheme.labelSmall?.copyWith(
                      color: isRunning ? scheme.primary : scheme.onSurface,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          if (hasStopwatch && hasTokens) const SizedBox(height: 4),
          if (hasTokens)
            Tooltip(
              message: conversationUsage.tooltipText,
              child: Row(
                children: [
                  Icon(
                    Icons.token_outlined,
                    size: 13,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    context.tr('Tokens'),
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      conversationUsage.compactLabel,
                      textAlign: TextAlign.end,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _navigation(
    BuildContext context,
    int totalAdded,
    int totalRemoved,
    bool totalsPartial,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _navRow(
          context,
          icon: Icons.difference_outlined,
          label: context.tr('Review'),
          inlineDetail: (totalAdded > 0 || totalRemoved > 0 || totalsPartial)
              ? InspectorDiffTotals(
                  added: totalAdded,
                  removed: totalRemoved,
                  partial: totalsPartial,
                )
              : (ctrl.activeDiffs.isNotEmpty
                    ? _countPill(context, ctrl.activeDiffs.length)
                    : null),
          onTap: () {
            ctrl.refreshActiveDiffs();
            state.onTabChanged(InspectorTab.diffs);
          },
        ),
        _navRow(
          context,
          icon: Icons.description_outlined,
          label: context.tr('Files'),
          onTap: () => state.onTabChanged(InspectorTab.files),
        ),
        ListenableBuilder(
          listenable: ctrl.terminalChanges,
          builder: (context, _) => _navRow(
            context,
            icon: Icons.terminal_rounded,
            label: context.tr('Terminal'),
            trailing: ctrl.terminals.isNotEmpty
                ? _countPill(context, ctrl.terminals.length)
                : null,
            onTap: () => state.onTabChanged(InspectorTab.terminal),
          ),
        ),
        if (state.onOpenPlugins != null)
          _navRow(
            context,
            icon: Icons.extension_outlined,
            label: context.tr('Plugins'),
            trailing: Icon(
              Icons.chevron_right_rounded,
              size: 16,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
            ),
            onTap: () => state.onOpenPlugins!(),
          ),
      ],
    );
  }

  List<Widget> _subagents(
    BuildContext context,
    List<ConversationSummary> subagents,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return [
      _collapsibleSectionHeader(
        context,
        title: context.tr('Subagents'),
        count: subagents.length,
        expanded: state.subagentsExpanded,
        onTap: () => state.updatePanel(
          () => state.subagentsExpanded = !state.subagentsExpanded,
        ),
      ),
      AgyAnimatedSize(
        duration: ExpressiveMotion.durationFast,
        curve: ExpressiveMotion.emphasizedDecelerate,
        alignment: Alignment.topCenter,
        child: !state.subagentsExpanded
            ? const SizedBox.shrink()
            : Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final sub in subagents.take(15))
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => ctrl.openSplitConversation(sub.cascadeId),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 5,
                          ),
                          child: Row(
                            children: [
                              if (sub.isRunning)
                                SizedBox(
                                  width: 13,
                                  height: 13,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.8,
                                    color: scheme.primary,
                                  ),
                                )
                              else
                                Icon(
                                  Icons.smart_toy_outlined,
                                  size: 14,
                                  color: ctrl.splitCascadeId == sub.cascadeId
                                      ? scheme.primary
                                      : scheme.onSurfaceVariant,
                                ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  sub.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurface,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
      ),
    ];
  }

  Widget _sideQuestions(
    BuildContext context,
    List<({String cascadeId, String title})> sideQuestions,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final visibleCount = state.sideQuestionsShowAll ? sideQuestions.length : 4;
    final displayed = sideQuestions.take(visibleCount).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _collapsibleSectionHeader(
          context,
          title: context.tr('Side Questions'),
          count: sideQuestions.length,
          expanded: state.sideQuestionsExpanded && sideQuestions.isNotEmpty,
          showChevron: sideQuestions.isNotEmpty,
          onTap: sideQuestions.isEmpty
              ? null
              : () => state.updatePanel(
                    () => state.sideQuestionsExpanded =
                        !state.sideQuestionsExpanded,
                  ),
          trailing: IconButton(
            tooltip: context.tr('New side question (/btw)'),
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
            onPressed:
                state.onNewSideQuestion ??
                () => ctrl.askSideQuestion(''),
            icon: Icon(
              Icons.add_rounded,
              size: 16,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        AgyAnimatedSize(
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.topCenter,
          child: (sideQuestions.isEmpty || !state.sideQuestionsExpanded)
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 2),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final sq in displayed)
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            if (state.onOpenSideQuestion != null) {
                              state.onOpenSideQuestion!(sq.cascadeId);
                            } else {
                              ctrl.openSplitConversation(
                                sq.cascadeId,
                                isSideQuestion: true,
                              );
                            }
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 5,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.add_comment_outlined,
                                  size: 14,
                                  color: ctrl.splitCascadeId == sq.cascadeId
                                      ? scheme.primary
                                      : scheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    sq.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.bodySmall?.copyWith(
                                      color: scheme.onSurface,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Tooltip(
                                  message: context.tr('Insert to main conversation'),
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(6),
                                    onTap: () {
                                      ctrl.appendToChatDraft(
                                        '@[Side question (conversation ${sq.cascadeId}): ${sq.title}] ',
                                      );
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              context.tr('Inserted into main conversation'),
                                            ),
                                            duration: Duration(seconds: 2),
                                          ),
                                        );
                                      }
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.all(3),
                                      child: Icon(
                                        Icons.reply_rounded,
                                        size: 13.5,
                                        color: scheme.onSurfaceVariant
                                            .withValues(alpha: 0.75),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (sideQuestions.length > 4)
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () => state.updatePanel(
                              () => state.sideQuestionsShowAll =
                                  !state.sideQuestionsShowAll,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 4,
                              ),
                              child: Text(
                                state.sideQuestionsShowAll
                                    ? context.tr('Show less')
                                    : context.tr('See all'),
                                style: textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  Widget _tasksAndGoals(
    BuildContext context,
    List<ChatStep> bgTasks,
    List<({int stepIndex, String title, bool active})> goals,
    List<ChatStep> artifacts,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final hidden = state.hiddenOverviewSections;
    final sectionDivider = Divider(
      height: 1,
      color: scheme.outlineVariant.withValues(alpha: 0.45),
    );
    final groups = <List<Widget>>[
      if (!hidden.contains('bgTasks')) _backgroundTasks(context, bgTasks),
      if (!hidden.contains('goals')) _goals(context, goals),
      if (!hidden.contains('artifacts') && artifacts.isNotEmpty)
        _artifacts(context, artifacts),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < groups.length; i++) ...[
          if (i > 0) sectionDivider,
          ...groups[i],
        ],
      ],
    );
  }

  List<Widget> _backgroundTasks(BuildContext context, List<ChatStep> bgTasks) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final limit = state.bgTasksShowAll ? bgTasks.length : 15;
    return [
      _collapsibleSectionHeader(
        context,
        title: context.tr('Background Tasks'),
        count: bgTasks.length,
        expanded: state.bgTasksExpanded,
        onTap: () => state.updatePanel(
          () => state.bgTasksExpanded = !state.bgTasksExpanded,
        ),
      ),
      AgyAnimatedSize(
        duration: ExpressiveMotion.durationFast,
        curve: ExpressiveMotion.emphasizedDecelerate,
        alignment: Alignment.topCenter,
        child: !state.bgTasksExpanded
            ? const SizedBox.shrink()
            : (bgTasks.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                      child: Text(
                        context.tr('No background tasks recorded yet.'),
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final task in bgTasks.take(limit))
                            InkWell(
                              borderRadius: BorderRadius.circular(8),
                              onTap: () {
                                showManagedDialog<void>(
                                  context: context,
                                  builder: (dCtx) => AlertDialog(
                                    title: Text(task.title),
                                    content: SizedBox(
                                      width: 520,
                                      height: 320,
                                      child: SingleChildScrollView(
                                        child: SelectableText(
                                          task.codeOrOutput.isNotEmpty
                                              ? task.codeOrOutput
                                              : task.text,
                                          style: const TextStyle(
                                            fontFamily: kCodeFontFamily,
                                            fontSize: 12,
                                          ),
                                        ),
                                      ),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.of(dCtx).pop(),
                                        child: Text(dCtx.tr('Close')),
                                      ),
                                    ],
                                  ),
                                );
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 5,
                                ),
                                child: Row(
                                  children: [
                                    if (task.isRunning)
                                      SizedBox(
                                        width: 13,
                                        height: 13,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 1.8,
                                          color: scheme.primary,
                                        ),
                                      )
                                    else
                                      Icon(
                                        Icons.terminal_rounded,
                                        size: 14,
                                        color:
                                            task.exitCode != null &&
                                                task.exitCode != 0
                                            ? scheme.error
                                            : scheme.onSurfaceVariant,
                                      ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        task.title != 'Run Command'
                                            ? task.title
                                            : task.text,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: textTheme.bodySmall?.copyWith(
                                          color: scheme.onSurface,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          if (bgTasks.length > 15)
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: InkWell(
                                borderRadius: BorderRadius.circular(6),
                                onTap: () => state.updatePanel(
                                  () => state.bgTasksShowAll =
                                      !state.bgTasksShowAll,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 4,
                                  ),
                                  child: Text(
                                    state.bgTasksShowAll
                                        ? context.tr('Show less')
                                        : context.tr('See all'),
                                    style: textTheme.labelSmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    )),
      ),
    ];
  }

  List<Widget> _goals(
    BuildContext context,
    List<({int stepIndex, String title, bool active})> goals,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return [
      _collapsibleSectionHeader(
        context,
        title: context.tr('Goals'),
        count: goals.length,
        expanded: state.goalsExpanded,
        onTap: () =>
            state.updatePanel(() => state.goalsExpanded = !state.goalsExpanded),
      ),
      AgyAnimatedSize(
        duration: ExpressiveMotion.durationFast,
        curve: ExpressiveMotion.emphasizedDecelerate,
        alignment: Alignment.topCenter,
        child: !state.goalsExpanded
            ? const SizedBox.shrink()
            : (goals.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                      child: Text(
                        context.tr('Start a goal with /goal to track it here.'),
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                      child: Column(
                        children: [
                          for (final g in goals.reversed)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 5,
                              ),
                              child: Row(
                                children: [
                                  if (g.active)
                                    SizedBox(
                                      width: 13,
                                      height: 13,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 1.8,
                                        color: scheme.primary,
                                      ),
                                    )
                                  else
                                    Icon(
                                      Icons.check_circle_outline_rounded,
                                      size: 15,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      g.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: textTheme.bodySmall?.copyWith(
                                        color: g.active
                                            ? scheme.onSurface
                                            : scheme.onSurfaceVariant,
                                        fontWeight: g.active
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    )),
      ),
    ];
  }

  List<Widget> _artifacts(BuildContext context, List<ChatStep> artifacts) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final limit = state.artifactsShowAll ? artifacts.length : 8;
    return [
      _collapsibleSectionHeader(
        context,
        title: context.tr('Artifacts'),
        count: artifacts.length,
        expanded: state.artifactsExpanded,
        onTap: () => state.updatePanel(
          () => state.artifactsExpanded = !state.artifactsExpanded,
        ),
      ),
      AgyAnimatedSize(
        duration: ExpressiveMotion.durationFast,
        curve: ExpressiveMotion.emphasizedDecelerate,
        alignment: Alignment.topCenter,
        child: !state.artifactsExpanded
            ? const SizedBox.shrink()
            : Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final art in artifacts.take(limit))
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () {
                          ctrl.openFile(art.fileUri!);
                          state.onTabChanged(InspectorTab.files);
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 5,
                          ),
                          child: Row(
                            children: [
                              AgyFileIcon(art.fileUri!, size: 14),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  art.text.isNotEmpty ? art.text : art.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurface,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    if (artifacts.length > 8)
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () => state.updatePanel(
                            () => state.artifactsShowAll =
                                !state.artifactsShowAll,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 4,
                            ),
                            child: Text(
                              state.artifactsShowAll ? context.tr('Show less') : context.tr('See all'),
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
      ),
    ];
  }

  Widget _collapsibleSectionHeader(
    BuildContext context, {
    required String title,
    required int count,
    required bool expanded,
    bool showChevron = true,
    VoidCallback? onTap,
    Widget? trailing,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationFast;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        child: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  _countPill(context, count),
                  if (showChevron) ...[
                    const SizedBox(width: 4),
                    AnimatedRotation(
                      turns: expanded ? 0.25 : 0.0,
                      duration: duration,
                      curve: ExpressiveMotion.emphasizedDecelerate,
                      child: Icon(
                        Icons.keyboard_arrow_right_rounded,
                        size: 15,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 4),
              trailing,
            ],
          ],
        ),
      ),
    );
  }

  Widget _navRow(
    BuildContext context, {
    required IconData icon,
    required String label,
    Widget? inlineDetail,
    Widget? trailing,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 32),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            children: [
              Icon(icon, size: 16, color: scheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Flexible(
                fit: inlineDetail != null ? FlexFit.loose : FlexFit.tight,
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (inlineDetail != null) ...[
                const SizedBox(width: 8),
                Flexible(child: inlineDetail),
              ],
              if (trailing != null) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth * 0.45,
                  ),
                  child: trailing,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _countPill(BuildContext context, int count) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        '$count',
        style: textTheme.labelSmall?.copyWith(
          color: scheme.onSurfaceVariant,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class InspectorDiffTotals extends StatelessWidget {
  const InspectorDiffTotals({
    super.key,
    required this.added,
    required this.removed,
    this.partial = false,
  });

  final int added;
  final int removed;
  final bool partial;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final prefix = partial ? '≥' : '';
    final style = theme.textTheme.labelSmall?.copyWith(
      fontWeight: FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: [
        Text(
          '$prefix+$added',
          style: style?.copyWith(color: diffAddedForeground(scheme.brightness)),
        ),
        Text(
          '$prefix-$removed',
          style: style?.copyWith(
            color: diffRemovedForeground(scheme.brightness),
          ),
        ),
      ],
    );
  }
}
