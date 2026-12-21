import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/agy_animated_size.dart';
import '../../widgets/code_syntax.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../../widgets/file_icon.dart';

import 'navigation.dart';

class InspectorOverviewTab extends StatelessWidget {
  const InspectorOverviewTab(this.ctrl, this.state, {super.key});

  final AgyController ctrl;
  final InspectorSession state;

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

    // Compute stable total +added / -removed via the lightweight stats cache so
    // Overview numbers never oscillate or trigger Review cache eviction loops.
    var totalAdded = 0;
    var totalRemoved = 0;
    var allStatsReady = true;
    for (final d in ctrl.activeDiffs) {
      final counts = state.diffs.diffStatsOrScheduleAsync(d);
      if (counts != null) {
        totalAdded += counts.added;
        totalRemoved += counts.removed;
      } else {
        allStatsReady = false;
      }
    }
    if (allStatsReady) {
      state.diffs.lastStableOverviewTotals = (
        cascadeId: activeId,
        added: totalAdded,
        removed: totalRemoved,
      );
    } else if (state.diffs.lastStableOverviewTotals?.cascadeId == activeId) {
      totalAdded = state.diffs.lastStableOverviewTotals!.added;
      totalRemoved = state.diffs.lastStableOverviewTotals!.removed;
    }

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
            title: body.isNotEmpty ? body : 'Goal',
            active: isActiveGoal,
          ));
        }
      }
    }

    final divider = Divider(
      height: 10,
      thickness: 1,
      color: Theme.of(context).colorScheme.outlineVariant
          .withValues(alpha: 0.45),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(10, 2, 10, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (ctx != null && ctx.maxContextTokens > 0) ...[
            _contextWindow(context, ctx),
            divider,
          ],
          _navigation(context, totalAdded, totalRemoved),
          divider,
          if (subagents.isNotEmpty) ...[
            ..._subagents(context, subagents),
            divider,
          ],
          _sideQuestions(context, sideQuestions),
          divider,
          _tasksAndGoals(context, bgTasks, goals, artifacts),
        ],
      ),
    );
  }

  Widget _contextWindow(BuildContext context, ContextUsage ctx) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ExpressiveCard(
      color: scheme.surfaceContainer,
      corner: 10,
      padding: const EdgeInsets.all(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Context Window',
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
            '${formatTokenCount(ctx.estimatedTokensUsed)} / '
            '${formatTokenCount(ctx.maxContextTokens)} '
            '(${formatTokenCount(ctx.remainingTokens)} left)',
            style: textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _navigation(BuildContext context, int totalAdded, int totalRemoved) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _navRow(
          context,
          icon: Icons.difference_outlined,
          label: 'Review',
          trailing: (totalAdded > 0 || totalRemoved > 0)
              ? InspectorDiffTotals(added: totalAdded, removed: totalRemoved)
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
          label: 'Files',
          onTap: () => state.onTabChanged(InspectorTab.files),
        ),
        ListenableBuilder(
          listenable: ctrl.terminalChanges,
          builder: (context, _) => _navRow(
            context,
            icon: Icons.terminal_rounded,
            label: 'Terminal',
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
            label: 'Plugins',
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
        title: 'Subagents',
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
          title: 'Side Questions',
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
            tooltip: 'New side question (/btw)',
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
                                  message: 'Insert to main conversation',
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(6),
                                    onTap: () {
                                      ctrl.appendToChatDraft(
                                        '@[Side question (conversation ${sq.cascadeId}): ${sq.title}] ',
                                      );
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          const SnackBar(
                                            content: Text(
                                              'Inserted into main conversation',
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
                                    ? 'Show less'
                                    : 'See all',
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
    final sectionDivider = Divider(
      height: 1,
      color: scheme.outlineVariant.withValues(alpha: 0.45),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ..._backgroundTasks(context, bgTasks),
        sectionDivider,
        ..._goals(context, goals),
        if (artifacts.isNotEmpty) ...[
          sectionDivider,
          ..._artifacts(context, artifacts),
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
        title: 'Background Tasks',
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
                        'No background tasks recorded yet.',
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
                                        child: const Text('Close'),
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
                                        ? 'Show less'
                                        : 'See all',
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
        title: 'Goals',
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
                        'Start a goal with /goal to track it here.',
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
        title: 'Artifacts',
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
                              state.artifactsShowAll ? 'Show less' : 'See all',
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
    Widget? trailing,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 32),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            children: [
              Icon(icon, size: 16, color: scheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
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
  const InspectorDiffTotals({super.key, required this.added, required this.removed});

  final int added;
  final int removed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final style = theme.textTheme.labelSmall?.copyWith(
      fontWeight: FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: [
        Text(
          '+$added',
          style: style?.copyWith(color: diffAddedForeground(scheme.brightness)),
        ),
        Text(
          '-$removed',
          style: style?.copyWith(
            color: diffRemovedForeground(scheme.brightness),
          ),
        ),
      ],
    );
  }
}
