import 'dart:async';

import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/account_harness.dart';
import '../../core/agy_controller.dart';
import '../../core/chat/interaction_decision.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration, kCodeFontFamily;
import 'chat_step_card.dart' show AskQuestionCard, resolveAskQuestionSpec;
import 'dialog_lifecycle.dart';
import 'markdown_view.dart';

/// Multi-account parallel compute harness panel ("Repultion Cluster").
/// Links multiple signed-in account profiles (each running its own isolated
/// `language_server` process) into a single orchestrated compute block with
/// file-edit isolation (Read-Only / Git Worktrees), pre-flight auth & quota
/// checks, inline WAITING approval, tool activity, auto-failover, auto-sleep,
/// and persistent run history.
class AccountHarnessPanel extends StatefulWidget {
  const AccountHarnessPanel({
    super.key,
    required this.controller,
  });

  final AgyController controller;

  @override
  State<AccountHarnessPanel> createState() => _AccountHarnessPanelState();
}

class _AccountHarnessPanelState extends State<AccountHarnessPanel> {
  final TextEditingController _promptCtrl = TextEditingController();
  final Map<String, TextEditingController> _customCtrls = {};
  final Set<String> _expandedOutputs = {};
  bool _historyExpanded = false;

  AccountHarnessOrchestrator get _harness => widget.controller.harness;

  @override
  void dispose() {
    _promptCtrl.dispose();
    for (final c in _customCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  TextEditingController _customControllerFor(String profileId) {
    return _customCtrls.putIfAbsent(
      profileId,
      () => TextEditingController(text: _harness.customPromptFor(profileId)),
    );
  }

  String _formatDuration(Duration? d) {
    if (d == null) return '';
    final secs = d.inSeconds;
    if (secs < 60) return '${secs}s';
    final mins = secs ~/ 60;
    final rem = secs % 60;
    return context.tr('{0}m {1}s', [mins, rem]);
  }

  String _formatTimestamp(DateTime dt) {
    final local = dt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '${local.month}/${local.day} $hh:$mm';
  }

  String _autoSleepLabel(int minutes) => switch (minutes) {
        0 => context.tr('Sleep: Off'),
        -1 => context.tr('Sleep: After run'),
        _ => context.tr('Sleep: {0}m', [minutes]),
      };

  Color _workerStatusColor(ServerStatus st, ColorScheme scheme) {
    if (st.isRunning) return scheme.primary;
    if (st.isStarting) return scheme.tertiary;
    if (st.isError) return scheme.error;
    return scheme.onSurfaceVariant.withValues(alpha: 0.45);
  }

  String _workerStatusText(ServerStatus st, bool isPrimary) {
    if (st.isRunning) {
      final port = st.port > 0 ? ':${st.port}' : 'online';
      return isPrimary ? context.tr('Primary · {0}', [port]) : context.tr('Worker · {0}', [port]);
    }
    if (st.isStarting) return context.tr('Booting…');
    if (st.isError) return context.tr('Error');
    return isPrimary ? context.tr('Primary · offline') : context.tr('Offline');
  }

  IconData _toolIcon(ChatStepKind kind) => switch (kind) {
        ChatStepKind.runCommand => Icons.terminal_rounded,
        ChatStepKind.viewFile => Icons.visibility_outlined,
        ChatStepKind.codeAction => Icons.edit_note_rounded,
        ChatStepKind.mcpTool => Icons.extension_rounded,
        ChatStepKind.search => Icons.search_rounded,
        _ => Icons.handyman_outlined,
      };

  Future<void> _copyText(BuildContext context, String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.tr('{0} copied to clipboard', [label])),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _addResultToChatContext(BuildContext context) {
    final output = _harness.synthesizedOutput.trim();
    if (output.isEmpty) return;
    final snippet =
        'Cluster result (${_harness.currentPrompt.isNotEmpty ? _harness.currentPrompt : "Repultion Cluster"}):\n\n$output\n\n';
    widget.controller.appendToChatDraft(snippet);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.tr('Added cluster result to chat input')),
        duration: Duration(seconds: 2),
      ),
    );
  }

  void _continueInChat(BuildContext context) {
    final output = _harness.synthesizedOutput.trim();
    if (output.isEmpty) return;
    final ctrl = widget.controller;
    final prompt =
        'Continue from this Repultion Cluster synthesis:\n\n$output\n\nNext steps: ';
    ctrl.setDraftText(ctrl.activeCascadeId, prompt);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.tr('Prepared follow-up prompt in main chat')),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _mergeWorktree(
    BuildContext context,
    String profileId, {
    int? runId,
  }) async {
    final res = await _harness.mergeWorktreeSlice(profileId, runId: runId);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(res.message),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Future<void> _cleanupWorktrees(
    BuildContext context, {
    required bool force,
  }) async {
    if (force) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(ctx.tr('Force clean worktrees?')),
          content: Text(
            ctx.tr('This will permanently remove tracked cluster worktrees and branches, including uncommitted or unmerged changes.'),
          ),
          actions: [
            TextButton(
              onPressed: () => popRouteOnce(ctx, false),
              child: Text(ctx.tr('Cancel')),
            ),
            FilledButton(
              onPressed: () => popRouteOnce(ctx, true),
              child: Text(ctx.tr('Force clean')),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
    }
    final result = await _harness.cleanupWorktrees(force: force);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(result.summary),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Future<void> _discardWorktree(
    BuildContext context,
    TrackedWorktree entry,
  ) async {
    final label = entry.worktree.branch.isNotEmpty
        ? entry.worktree.branch
        : entry.worktree.path;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('Discard worktree?')),
        content: Text(
          ctx.tr('This will permanently remove "{0}" and any uncommitted or unmerged changes inside it.', [label]),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(ctx, false),
            child: Text(ctx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => popRouteOnce(ctx, true),
            child: Text(ctx.tr('Discard')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final result = await _harness.discardWorktree(
      entry.profileId,
      runId: entry.runId,
      force: true,
    );
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(result.summary),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Future<void> _confirmStartRun(BuildContext context) async {
    final unmergedCount = _harness.unmergedWorktrees.length;
    if (unmergedCount > 0) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(ctx.tr('Unmerged worktrees exist')),
          content: Text(
            ctx.tr('There {0} from a previous run. They will remain in Tracked Worktrees where you can merge or discard them.', [unmergedCount == 1 ? ctx.tr('is 1 unmerged worktree') : ctx.tr('are {0} unmerged worktrees', [unmergedCount])]),
          ),
          actions: [
            TextButton(
              onPressed: () => popRouteOnce(ctx, false),
              child: Text(ctx.tr('Cancel')),
            ),
            FilledButton(
              onPressed: () => popRouteOnce(ctx, true),
              child: Text(ctx.tr('Start run')),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
    }
    await _harness.startRun(_promptCtrl.text);
  }

  Future<void> _confirmResetRun(BuildContext context) async {
    if (_harness.currentRunHasUnmergedWorktrees) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(ctx.tr('Unmerged worktrees in current run')),
          content: Text(
            ctx.tr('Dirty or unmerged worktrees will stay on disk in Tracked Worktrees until you merge or force clean them.'),
          ),
          actions: [
            TextButton(
              onPressed: () => popRouteOnce(ctx, false),
              child: Text(ctx.tr('Cancel')),
            ),
            FilledButton(
              onPressed: () => popRouteOnce(ctx, true),
              child: Text(ctx.tr('Clear run')),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
    }
    _harness.resetRun();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: Listenable.merge([
        ctrl.harness,
        ctrl.settingsChanges,
        ctrl.serverChanges,
      ]),
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final textTheme = Theme.of(context).textTheme;
        final accounts = _harness.availableAccounts;
        final selectedIds = _harness.selectedProfileIds;
        final selectedCount = selectedIds.length;
        final onlineCount = _harness.onlineSelectedCount;
        final slices = _harness.slices;
        final controlsLocked =
            _harness.isRunning ||
            _harness.phase == HarnessPhase.awaitingPlanApproval;
        final runnableCount = _harness.runnableSliceCount;
        final hasPoolWorkers = ctrl.poolWorkerStatuses.values
            .any((s) => s.isRunning || s.isStarting);

        return CustomScrollView(
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
              // 1. Cluster status header + auto-sleep control
              Text(
                'Repultion Cluster',
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                context.tr('{0} / {1} selected nodes online', [onlineCount, selectedCount]),
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: selectedCount == 0 || controlsLocked
                        ? null
                        : _harness.powerOnSelectedNodes,
                    icon: const Icon(
                      Icons.power_settings_new_rounded,
                      size: 15,
                    ),
                    label: Text(context.tr('Power On All')),
                  ),
                  if (hasPoolWorkers)
                    OutlinedButton.icon(
                      onPressed: controlsLocked
                          ? null
                          : _harness.powerOffAllPoolNodes,
                      icon: const Icon(Icons.stop_circle_outlined, size: 15),
                      label: Text(context.tr('Stop Workers')),
                    ),
                  if (selectedCount < accounts.length)
                    TextButton(
                      onPressed: controlsLocked
                          ? null
                          : _harness.selectAllProfiles,
                      child: Text(context.tr('Select all ({0})', [accounts.length])),
                    ),
                  PopupMenuButton<int>(
                    popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
                        ? AnimationStyle.noAnimation
                        : null,
                    tooltip: context.tr('Auto-sleep idle pool workers'),
                    initialValue: _harness.autoSleepMinutes,
                    onSelected: _harness.setAutoSleepMinutes,
                    itemBuilder: (_) => [
                      PopupMenuItem(value: 0, child: Text(context.tr('Auto-sleep: Off'))),
                      PopupMenuItem(
                        value: -1,
                        child: Text(context.tr('Auto-sleep: Immediately after run')),
                      ),
                      PopupMenuItem(
                        value: 5,
                        child: Text(context.tr('Auto-sleep: 5 min idle')),
                      ),
                      PopupMenuItem(
                        value: 15,
                        child: Text(context.tr('Auto-sleep: 15 min idle')),
                      ),
                    ],
                    borderRadius: BorderRadius.circular(7),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 34),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.bedtime_outlined,
                              size: 15,
                              color: scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                _autoSleepLabel(_harness.autoSleepMinutes),
                                style: textTheme.labelMedium?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const Divider(height: 17),

              // 2. Account Compute Nodes
              Row(
                children: [
                  Expanded(
                    child: Text(
                      context.tr('Compute Nodes'),
                      style: textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    context.tr('{0} accounts', [accounts.length]),
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              for (final (index, account) in accounts.indexed) ...[
                if (index > 0) const Divider(height: 5),
                _buildAccountNodeCard(
                  context,
                  account,
                  selectedIds.contains(account.id),
                  controlsLocked: controlsLocked,
                ),
              ],
              const Divider(height: 17),

              // 3. Mode + Workspace Isolation + Unified Prompt Composer
              _buildSelector<HarnessMode>(
                context,
                label: context.tr('Execution mode'),
                options: [
                  (
                    HarnessMode.autoSplit,
                    Icons.call_split_rounded,
                    context.tr('Auto-Split'),
                  ),
                  (HarnessMode.customSlices, Icons.tune_rounded, context.tr('Custom')),
                  (
                    HarnessMode.broadcast,
                    Icons.dynamic_feed_rounded,
                    context.tr('Broadcast'),
                  ),
                ],
                selected: _harness.mode,
                onSelected: _harness.setMode,
                accent: ExpressiveAccent.secondary,
                enabled: !controlsLocked,
              ),
              const SizedBox(height: 8),
              _buildSelector<HarnessWorkspaceMode>(
                context,
                label: context.tr('Workspace isolation'),
                options: [
                  (
                    HarnessWorkspaceMode.readOnly,
                    Icons.visibility_outlined,
                    context.tr('Read-Only'),
                  ),
                  (
                    HarnessWorkspaceMode.gitWorktree,
                    Icons.fork_right_rounded,
                    context.tr('Worktrees'),
                  ),
                  (
                    HarnessWorkspaceMode.sharedWorkspace,
                    Icons.folder_shared_outlined,
                    context.tr('Shared'),
                  ),
                ],
                selected: _harness.workspaceMode,
                onSelected: _harness.setWorkspaceMode,
                accent: ExpressiveAccent.primary,
                enabled: !controlsLocked,
              ),
              const SizedBox(height: 10),
              if (_harness.mode != HarnessMode.customSlices) ...[
                TextField(
                  controller: _promptCtrl,
                  enabled: !controlsLocked,
                  minLines: 2,
                  maxLines: 5,
                  style: textTheme.bodyMedium,
                  decoration: agyFieldDecoration(
                    context,
                    hintText: _harness.mode == HarnessMode.autoSplit
                        ? context.tr('Enter one request — Repultion splits it across {0} accounts and merges the result…', [selectedCount])
                        : context.tr('Enter one prompt to run in parallel across all {0} selected accounts…', [selectedCount]),
                  ).copyWith(hintMaxLines: 4),
                ),
                const SizedBox(height: 8),
              ],
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (_harness.mode == HarnessMode.autoSplit)
                    FilterChip(
                      label: Text(context.tr('Review plan')),
                      selected: _harness.reviewPlanBeforeRun,
                      onSelected: controlsLocked
                          ? null
                          : _harness.setReviewPlanBeforeRun,
                      visualDensity: VisualDensity.compact,
                    ),
                  FilterChip(
                    label: Text(context.tr('Workspace context')),
                    selected: _harness.includeWorkspaceContext,
                    onSelected: controlsLocked
                        ? null
                        : _harness.setIncludeWorkspaceContext,
                    visualDensity: VisualDensity.compact,
                  ),
                  if (_harness.workspaceMode != HarnessWorkspaceMode.gitWorktree)
                    Tooltip(
                      message:
                          _harness.workspaceMode ==
                              HarnessWorkspaceMode.sharedWorkspace
                          ? context.tr('Shared mode always attaches the workspace')
                          : context.tr('Attach a detached read-only worktree copy to workers'),
                      child: FilterChip(
                        label: Text(context.tr('Attach workspace')),
                        selected:
                            _harness.workspaceMode ==
                                HarnessWorkspaceMode.sharedWorkspace ||
                            _harness.attachWorkspaceToWorkers,
                        onSelected:
                            controlsLocked ||
                                _harness.workspaceMode ==
                                    HarnessWorkspaceMode.sharedWorkspace
                            ? null
                            : _harness.setAttachWorkspaceToWorkers,
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  FilterChip(
                    label: Text(context.tr('Auto-failover')),
                    selected: _harness.autoFailover,
                    onSelected: controlsLocked
                        ? null
                        : _harness.setAutoFailover,
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  if (_harness.isRunning)
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _harness.cancelRun,
                        style: FilledButton.styleFrom(
                          backgroundColor: scheme.errorContainer,
                          foregroundColor: scheme.onErrorContainer,
                        ),
                        icon: const Icon(Icons.stop_rounded, size: 16),
                        label: Text(context.tr('Stop Cluster')),
                      ),
                    )
                  else if (_harness.phase ==
                      HarnessPhase.awaitingPlanApproval) ...[
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: runnableCount == 0
                            ? null
                            : _harness.approvePlanAndExecute,
                        icon: const Icon(Icons.play_arrow_rounded, size: 16),
                        label: Text(
                          runnableCount == 1
                              ? context.tr('Launch 1 Node')
                              : context.tr('Launch {0} Nodes', [runnableCount]),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: _harness.resetRun,
                      child: Text(context.tr('Cancel')),
                    ),
                  ] else ...[
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: selectedCount == 0
                            ? null
                            : () => _confirmStartRun(context),
                        icon: const Icon(Icons.bolt_rounded, size: 16),
                        label: Text(
                          selectedCount > 1
                              ? context.tr('Run Cluster ({0}x)', [selectedCount])
                              : context.tr('Run on 1 Account'),
                        ),
                      ),
                    ),
                    if (_harness.slices.isNotEmpty ||
                        _harness.synthesizedOutput.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      IconButton(
                        onPressed: () => _confirmResetRun(context),
                        tooltip: context.tr('Clear run'),
                        icon: Icon(
                          Icons.delete_sweep_outlined,
                          size: 18,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ],
              ),

              // 4. Phase progress, pre-flight notes & errors
              if (_harness.phase != HarnessPhase.idle) ...[
                const SizedBox(height: 8),
                _buildPhaseBanner(context, scheme, textTheme),
              ],

              if (_harness.preflightNotes.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.secondaryContainer.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final note in _harness.preflightNotes)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.info_outline_rounded,
                                size: 14,
                                color: scheme.onSecondaryContainer,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  note,
                                  style: textTheme.labelSmall?.copyWith(
                                    color: scheme.onSecondaryContainer,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],

              if (_harness.dirtyWorktreeWarning != null) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.tertiaryContainer.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.warning_amber_rounded,
                            size: 16,
                            color: scheme.onTertiaryContainer,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _harness.dirtyWorktreeWarning!,
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onTertiaryContainer,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      OverflowBar(
                        alignment: MainAxisAlignment.end,
                        spacing: 6,
                        children: [
                          TextButton(
                            onPressed: _harness.clearDirtyWorktreeWarning,
                            child: Text(context.tr('Cancel')),
                          ),
                          FilledButton.tonal(
                            onPressed: () => _harness.startRun(
                              _promptCtrl.text,
                              allowDirtyWorktree: true,
                            ),
                            child: Text(context.tr('Run anyway')),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],

              if (_harness.runError != null) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.error_outline_rounded,
                        size: 16,
                        color: scheme.onErrorContainer,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _harness.runError!,
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onErrorContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],

              // 5. Slices (plan review OR live parallel execution)
              if (_harness.slices.isNotEmpty) ...[
                const SizedBox(height: 12),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      _harness.phase == HarnessPhase.awaitingPlanApproval
                          ? context.tr('Review Assigned Slices')
                          : context.tr('Account Workers ({0})', [_harness.slices.length]),
                      style: textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (_harness.hasActiveWorktrees && !controlsLocked) ...[
                      TextButton.icon(
                        onPressed: () =>
                            _cleanupWorktrees(context, force: false),
                        icon: const Icon(
                          Icons.cleaning_services_outlined,
                          size: 14,
                        ),
                        label: Text(context.tr('Clean worktrees')),
                      ),
                      TextButton.icon(
                        onPressed: () =>
                            _cleanupWorktrees(context, force: true),
                        icon: Icon(
                          Icons.delete_forever_outlined,
                          size: 14,
                          color: scheme.error,
                        ),
                        label: Text(
                          context.tr('Force clean'),
                          style: TextStyle(color: scheme.error),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 6),
              ],
                  ],
                ),
              ),
            ),
            if (slices.isNotEmpty)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                sliver: SliverList.builder(
                  itemCount: slices.length,
                  findChildIndexCallback: (key) {
                    if (key is ValueKey<String> &&
                        key.value.startsWith('cluster_slice_')) {
                      final profileId =
                          key.value.substring('cluster_slice_'.length);
                      final idx = slices.indexWhere(
                        (s) => s.profileId == profileId,
                      );
                      return idx >= 0 ? idx : null;
                    }
                    return null;
                  },
                  itemBuilder: (context, i) {
                    final slice = slices[i];
                    return _KeepAliveSlice(
                      key: ValueKey('cluster_slice_${slice.profileId}'),
                      keepAlive: slice.status == HarnessNodeRunStatus.waiting,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (i > 0) const Divider(height: 5),
                          _buildSliceCard(context, i, slice),
                        ],
                      ),
                    );
                  },
                ),
              ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
              // 5b. Tracked worktrees not shown on current slice cards (previous runs, restored, or history view)
              ..._buildTrackedWorktreesSection(
                context,
                scheme,
                textTheme,
                controlsLocked: controlsLocked,
              ),

              // 6. Synthesized Result + Chat Integration
              if (_harness.synthesizedOutput.isNotEmpty) ...[
                const SizedBox(height: 8),
                _buildSynthesizedResultCard(context, scheme, textTheme),
              ],

              // 7. Persistent Run History
              if (_harness.runHistory.isNotEmpty) ...[
                const SizedBox(height: 14),
                _buildHistorySection(
                  context,
                  scheme,
                  textTheme,
                  controlsLocked: controlsLocked,
                ),
              ],
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  List<Widget> _buildTrackedWorktreesSection(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme, {
    required bool controlsLocked,
  }) {
    final currentRunId = _harness.currentWorktreeRunId;
    final otherWorktrees = _harness.knownWorktrees.where((entry) {
      if (!_harness.isViewingHistory && entry.runId == currentRunId) {
        final matchingSlice = _harness.slices
            .where(
              (s) =>
                  s.profileId == entry.profileId &&
                  s.worktreeBranch == entry.worktree.branch,
            )
            .firstOrNull;
        if (matchingSlice != null && !entry.worktree.detached) {
          return false;
        }
      }
      return true;
    }).toList();
    if (otherWorktrees.isEmpty) return const [];

    return [
      const SizedBox(height: 12),
      Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            context.tr('Tracked Worktrees ({0})', [otherWorktrees.length]),
            style: textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (_harness.slices.isEmpty && !controlsLocked) ...[
            TextButton.icon(
              onPressed: () => _cleanupWorktrees(context, force: false),
              icon: const Icon(Icons.cleaning_services_outlined, size: 14),
              label: Text(context.tr('Clean worktrees')),
            ),
            TextButton.icon(
              onPressed: () => _cleanupWorktrees(context, force: true),
              icon: Icon(
                Icons.delete_forever_outlined,
                size: 14,
                color: scheme.error,
              ),
              label: Text(
                context.tr('Force clean'),
                style: TextStyle(color: scheme.error),
              ),
            ),
          ],
        ],
      ),
      const SizedBox(height: 6),
      for (final entry in otherWorktrees)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
          child: Row(
            children: [
              Icon(
                entry.worktree.detached
                    ? Icons.visibility_outlined
                    : Icons.fork_right_rounded,
                size: 14,
                color: scheme.primary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  entry.worktree.branch.isNotEmpty
                      ? entry.worktree.branch
                      : entry.worktree.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelSmall?.copyWith(
                    fontFamily: kCodeFontFamily,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (entry.worktree.merged)
                Text(
                  context.tr('Merged'),
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.tertiary,
                    fontWeight: FontWeight.w600,
                  ),
                )
              else if (!entry.worktree.detached &&
                  !entry.worktree.removed &&
                  !controlsLocked)
                FilledButton.tonal(
                  onPressed: () => _mergeWorktree(
                    context,
                    entry.profileId,
                    runId: entry.runId,
                  ),
                  child: Text(context.tr('Merge')),
                ),
              if (!controlsLocked) ...[
                const SizedBox(width: 4),
                TextButton(
                  onPressed: () => _discardWorktree(context, entry),
                  child: Text(context.tr('Discard')),
                ),
              ],
            ],
          ),
        ),
    ];
  }

  Widget _buildAccountNodeCard(
    BuildContext context,
    AccountProfile acc,
    bool selected, {
    required bool controlsLocked,
  }) {
    final ctrl = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isPrimary = acc.id == ctrl.activeAccount.id;
    final status = ctrl.poolWorkerStatusFor(acc.id);
    final statusColor = _workerStatusColor(status, scheme);
    final planBadge = acc.planBadge;
    final models = ctrl.models;
    final selectedModel = _harness.modelOverrideFor(acc.id);

    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(
        end: selected ? scheme.surfaceContainerHigh : Colors.transparent,
      ),
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : ExpressiveMotion.durationFast,
      curve: ExpressiveMotion.emphasizedDecelerate,
      builder: (context, color, child) => Material(
        color: color,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: child,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              SizedBox(
                width: 32,
                height: 32,
                child: Checkbox(
                  value: selected,
                  onChanged: controlsLocked
                      ? null
                      : (_) => _harness.toggleProfileSelected(acc.id),
                  visualDensity: VisualDensity.compact,
                ),
              ),
              const SizedBox(width: 6),
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          acc.displayTitleFor(context.uiLanguage),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (planBadge.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.secondaryContainer,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              planBadge,
                              style: textTheme.labelSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: scheme.onSecondaryContainer,
                              ),
                            ),
                          ),
                      ],
                    ),
                    Text(
                      _workerStatusText(status, isPrimary),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: status.isError
                            ? scheme.error
                            : scheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              if (!isPrimary)
                IconButton(
                  onPressed: controlsLocked
                      ? null
                      : () {
                          if (status.isRunning || status.isStarting) {
                            _harness.powerOffNode(acc.id);
                          } else {
                            _harness.powerOnNode(acc.id);
                          }
                        },
                  tooltip: status.isRunning ? context.tr('Stop worker') : context.tr('Start worker'),
                  iconSize: 16,
                  icon: status.isStarting
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: scheme.primary,
                          ),
                        )
                      : Icon(
                          status.isRunning
                              ? Icons.power_off_outlined
                              : Icons.play_arrow_rounded,
                          color: status.isRunning
                              ? scheme.onSurfaceVariant
                              : scheme.primary,
                        ),
                ),
            ],
          ),
          if (selected && models.isNotEmpty) ...[
            const SizedBox(height: 6),
            DropdownButtonHideUnderline(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: DropdownButton<String>(
                  isExpanded: true,
                  isDense: true,
                  value: models.any((m) => m.id == selectedModel)
                      ? selectedModel
                      : '',
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurface,
                  ),
                  items: [
                    DropdownMenuItem(
                      value: '',
                      child: Text(
                        context.tr('Model: Default'),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    for (final m in models)
                      DropdownMenuItem(
                        value: m.id,
                        child: Text(
                          m.label,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: controlsLocked
                      ? null
                      : (v) => _harness.setNodeModelOverride(
                            acc.id,
                            (v == null || v.isEmpty) ? null : v,
                          ),
                ),
              ),
            ),
          ],
          if (selected && _harness.mode == HarnessMode.customSlices) ...[
            const SizedBox(height: 6),
            TextField(
              controller: _customControllerFor(acc.id),
              enabled: !controlsLocked,
              minLines: 1,
              maxLines: 3,
              onChanged: (v) => _harness.setCustomPrompt(acc.id, v),
              style: textTheme.bodySmall,
              decoration: agyFieldDecoration(
                context,
                hintText: context.tr('Assigned sub-task for {0}…', [acc.displayTitleFor(context.uiLanguage)]),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSelector<T>(
    BuildContext context, {
    required String label,
    required List<(T, IconData, String)> options,
    required T selected,
    required ValueChanged<T> onSelected,
    required ExpressiveAccent accent,
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    const shape = BorderRadius.all(Radius.circular(7));
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationFast;

    return Semantics(
      container: true,
      label: label,
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        children: [
          for (final (value, icon, title) in options)
            Semantics(
              selected: selected == value,
              child: AnimatedContainer(
                duration: duration,
                curve: ExpressiveMotion.emphasizedDecelerate,
                decoration: BoxDecoration(
                  color: selected == value
                      ? accent.container(scheme)
                      : Colors.transparent,
                  borderRadius: shape,
                ),
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    borderRadius: shape,
                    onTap: !enabled ? null : () => onSelected(value),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 32),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              icon,
                              size: 16,
                              color: selected == value
                                  ? accent.onContainer(scheme)
                                  : scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                title,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: selected == value
                                      ? accent.onContainer(scheme)
                                      : scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPhaseBanner(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    final completedDuration = _formatDuration(
      _harness.runStartedAt != null && _harness.runFinishedAt != null
          ? _harness.runFinishedAt!.difference(_harness.runStartedAt!)
          : null,
    );
    final completedOutputCount = _harness.slices
        .where(
          (s) =>
              s.status == HarnessNodeRunStatus.completed &&
              s.outputText.trim().isNotEmpty,
        )
        .length;
    final (label, icon, showProgress) = switch (_harness.phase) {
      HarnessPhase.booting => (
        context.tr('Booting account workers in parallel…'),
        Icons.power_settings_new_rounded,
        true,
      ),
      HarnessPhase.preflight => (
        context.tr('Pre-flight checking auth & quota across nodes…'),
        Icons.verified_user_outlined,
        true,
      ),
      HarnessPhase.decomposing => (
        context.tr('Lead account splitting task with workspace context…'),
        Icons.call_split_rounded,
        true,
      ),
      HarnessPhase.awaitingPlanApproval => (
        context.tr('Plan ready — edit slices if needed, then launch.'),
        Icons.fact_check_outlined,
        false,
      ),
      HarnessPhase.running => (
        context.tr('Running {0} / {1} accounts in parallel…', [_harness.slices.where((s) => s.status == HarnessNodeRunStatus.running || s.status == HarnessNodeRunStatus.waiting).length, _harness.slices.where((s) => s.status != HarnessNodeRunStatus.skipped).length]),
        Icons.bolt_rounded,
        true,
      ),
      HarnessPhase.failover => (
        context.tr('Auto-failover: reassigning rate-limited slices to healthy nodes…'),
        Icons.swap_horiz_rounded,
        true,
      ),
      HarnessPhase.synthesizing => (
        context.tr('Synthesizing combined result on lead account…'),
        Icons.merge_type_rounded,
        true,
      ),
      HarnessPhase.completed => (
        completedDuration.isNotEmpty
            ? context.tr('Cluster run complete ({0})', [completedDuration])
            : context.tr('Cluster run complete'),
        Icons.check_circle_outline_rounded,
        false,
      ),
      HarnessPhase.cancelled => (
        context.tr('Cluster run cancelled'),
        Icons.cancel_outlined,
        false,
      ),
      HarnessPhase.error => (
        context.tr('Cluster run finished with errors'),
        Icons.error_outline_rounded,
        false,
      ),
      HarnessPhase.idle => ('', Icons.circle, false),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  style: textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if ((_harness.phase == HarnessPhase.completed ||
                      _harness.phase == HarnessPhase.error) &&
                  completedOutputCount > 1)
                TextButton(
                  onPressed: () => _harness.synthesizeNow(),
                  child: Text(context.tr('Re-merge')),
                ),
            ],
          ),
          if (showProgress) ...[
            const SizedBox(height: 8),
            LinearProgressIndicator(
              minHeight: 3,
              borderRadius: BorderRadius.circular(6),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSliceCard(BuildContext context, int index, HarnessSlice slice) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isPlanEdit = _harness.phase == HarnessPhase.awaitingPlanApproval;
    final controlsLocked = _harness.isRunning || isPlanEdit;
    final isWaiting = slice.status == HarnessNodeRunStatus.waiting;
    final expanded = _expandedOutputs.contains(slice.profileId) ||
        slice.status == HarnessNodeRunStatus.running ||
        isWaiting;

    final (statusColor, statusIcon) = switch (slice.status) {
      HarnessNodeRunStatus.completed => (
        scheme.tertiary,
        Icons.check_circle_rounded,
      ),
      HarnessNodeRunStatus.failed => (scheme.error, Icons.error_rounded),
      HarnessNodeRunStatus.timedOut => (
        scheme.error,
        Icons.hourglass_disabled,
      ),
      HarnessNodeRunStatus.cancelled => (
        scheme.onSurfaceVariant,
        Icons.cancel_outlined,
      ),
      HarnessNodeRunStatus.waiting => (
        scheme.secondary,
        Icons.pan_tool_alt_outlined,
      ),
      HarnessNodeRunStatus.running => (scheme.primary, Icons.bolt_rounded),
      HarnessNodeRunStatus.skipped => (
        scheme.onSurfaceVariant,
        Icons.skip_next_rounded,
      ),
      _ => (scheme.onSurfaceVariant, Icons.schedule_rounded),
    };

    final isPrimaryWorker =
        slice.effectiveProfileId == widget.controller.activeAccount.id;
    final hasCascade = slice.cascadeId != null && slice.cascadeId!.isNotEmpty;
    final interactionStep = slice.pendingInteractionStep;
    final askSpec = isWaiting && interactionStep != null
        ? resolveAskQuestionSpec(interactionStep)
        : null;
    final readOnlyBlocked =
        isWaiting &&
        interactionStep != null &&
        askSpec == null &&
        _harness.runWorkspaceMode == HarnessWorkspaceMode.readOnly &&
        isReadOnlyBlockedInteraction(interactionStep);
    final canDenyBlocked =
        readOnlyBlocked && canBinaryApproveInteraction(interactionStep);
    final canBinaryApprove =
        isWaiting &&
        interactionStep != null &&
        askSpec == null &&
        !readOnlyBlocked &&
        canBinaryApproveInteraction(interactionStep);

    final content = Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: isPlanEdit
                ? null
                : () => setState(() {
                      if (_expandedOutputs.contains(slice.profileId)) {
                        _expandedOutputs.remove(slice.profileId);
                      } else {
                        _expandedOutputs.add(slice.profileId);
                      }
                    }),
            child: Row(
              children: [
                if (slice.status == HarnessNodeRunStatus.running ||
                    slice.status == HarnessNodeRunStatus.booting)
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: statusColor,
                    ),
                  )
                else
                  Icon(statusIcon, size: 15, color: statusColor),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        slice.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '${slice.accountLabel}${slice.reassignedFrom != null ? context.tr(' (failover)') : ''}${slice.stepCount > 0 ? context.tr(' · {0} steps', [slice.stepCount]) : ''}${slice.elapsed != null ? ' · ${_formatDuration(slice.elapsed)}' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (isPrimaryWorker && hasCascade)
                  IconButton(
                    onPressed: () =>
                        widget.controller.openSplitConversation(slice.cascadeId!),
                    tooltip: context.tr('Open worker in Split View'),
                    iconSize: 15,
                    icon: Icon(
                      Icons.vertical_split_outlined,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                if ((slice.status == HarnessNodeRunStatus.failed ||
                        slice.status == HarnessNodeRunStatus.timedOut ||
                        slice.status == HarnessNodeRunStatus.cancelled) &&
                    !controlsLocked)
                  IconButton(
                    onPressed: () => _harness.retryNode(slice.profileId),
                    tooltip: context.tr('Retry node'),
                    iconSize: 16,
                    icon: Icon(Icons.refresh_rounded, color: scheme.primary),
                  ),
                if (slice.outputText.isNotEmpty)
                  IconButton(
                    onPressed: () => _copyText(
                      context,
                      slice.outputText,
                      slice.accountLabel,
                    ),
                    tooltip: context.tr('Copy output'),
                    iconSize: 15,
                    icon: Icon(
                      Icons.copy_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),

          // Inline WAITING interaction banner (AskQuestion / Approve / Unsupported)
          if (isWaiting && interactionStep != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        askSpec != null
                            ? Icons.help_outline_rounded
                            : readOnlyBlocked
                            ? Icons.lock_outline_rounded
                            : canBinaryApprove
                            ? Icons.verified_user_outlined
                            : Icons.info_outline_rounded,
                        size: 15,
                        color: canBinaryApprove || askSpec != null
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          askSpec != null
                              ? context.tr('Waiting for answer: {0}', [interactionStep.title.isNotEmpty ? interactionStep.title : interactionStep.kind.name])
                              : readOnlyBlocked
                              ? context.tr('Blocked in Read-Only mode: {0}', [interactionStep.title.isNotEmpty ? interactionStep.title : interactionStep.kind.name])
                              : canBinaryApprove
                              ? context.tr('Waiting for approval: {0}', [interactionStep.title.isNotEmpty ? interactionStep.title : interactionStep.kind.name])
                              : () {
                                  final rawKey = interactionStep
                                      .requestedInteraction
                                      ?.keys
                                      .firstOrNull;
                                  return rawKey != null && rawKey.isNotEmpty
                                      ? context.tr('Unsupported interaction request ({0})', [rawKey])
                                      : context.tr('Unsupported interaction request');
                                }(),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: canBinaryApprove || askSpec != null
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (askSpec != null) ...[
                    const SizedBox(height: 8),
                    AskQuestionCard(
                      key: ValueKey(
                        'cluster_ask_${slice.profileId}_${interactionStep.index}',
                      ),
                      spec: askSpec,
                      busy: _harness.isNodeInteractionPending(slice.profileId),
                      onSubmit: (responses, {bool cancelled = false}) =>
                          unawaited(
                            _harness.submitNodeAskQuestion(
                              slice.profileId,
                              responses,
                              cancelled: cancelled,
                              expectedStepIndex: interactionStep.index,
                            ),
                          ),
                    ),
                    if (isPrimaryWorker && hasCascade) ...[
                      const SizedBox(height: 4),
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: TextButton(
                          onPressed: () => widget.controller
                              .openSplitConversation(slice.cascadeId!),
                          child: Text(context.tr('Open in chat')),
                        ),
                      ),
                    ],
                  ] else if (readOnlyBlocked && canDenyBlocked) ...[
                    const SizedBox(height: 8),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: TextButton(
                        onPressed:
                            _harness.isNodeInteractionPending(slice.profileId)
                            ? null
                            : () => unawaited(
                                _harness.respondToNodeInteraction(
                                  slice.profileId,
                                  allow: false,
                                ),
                              ),
                        child: Text(context.tr('Deny')),
                      ),
                    ),
                  ] else if (canBinaryApprove) ...[
                    if (interactionStep.text.trim().isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        interactionStep.text.trim(),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelSmall?.copyWith(
                          fontFamily: kCodeFontFamily,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    OverflowBar(
                      alignment: MainAxisAlignment.end,
                      overflowAlignment: OverflowBarAlignment.end,
                      spacing: 6,
                      children: [
                        TextButton(
                          onPressed:
                              _harness.isNodeInteractionPending(slice.profileId)
                              ? null
                              : () => unawaited(
                                  _harness.respondToNodeInteraction(
                                    slice.profileId,
                                    allow: false,
                                  ),
                                ),
                          child: Text(context.tr('Deny')),
                        ),
                        FilledButton(
                          onPressed:
                              _harness.isNodeInteractionPending(slice.profileId)
                              ? null
                              : () => unawaited(
                                  _harness.respondToNodeInteraction(
                                    slice.profileId,
                                    allow: true,
                                  ),
                                ),
                          child: Text(context.tr('Allow')),
                        ),
                      ],
                    ),
                  ],
                  if (slice.interactionError != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      slice.interactionError!,
                      style: textTheme.labelSmall?.copyWith(color: scheme.error),
                    ),
                  ],
                ],
              ),
            ),
          ],

          // Git worktree branch & merge bar
          if (slice.worktreeBranch != null)
            Builder(
              builder: (context) {
                final activeRunId = _harness.currentWorktreeRunId;
                final activeWorktree =
                    !_harness.isViewingHistory && activeRunId != null
                    ? _harness.worktreeFor(slice.profileId, runId: activeRunId)
                    : null;
                final isMerged =
                    slice.worktreeMerged || (activeWorktree?.merged ?? false);
                final canMergeSlice =
                    activeWorktree != null &&
                    !activeWorktree.detached &&
                    !activeWorktree.removed &&
                    !isMerged &&
                    activeWorktree.branch == slice.worktreeBranch &&
                    slice.status == HarnessNodeRunStatus.completed &&
                    slice.worktreeDiffStat != null &&
                    slice.worktreeDiffStat!.trim().isNotEmpty;
                final canDiscardSlice =
                    activeWorktree != null &&
                    !activeWorktree.detached &&
                    activeWorktree.branch == slice.worktreeBranch &&
                    !_harness.isRunning &&
                    _harness.phase != HarnessPhase.awaitingPlanApproval;
                return Padding(
                  padding: const EdgeInsets.fromLTRB(4, 8, 4, 2),
                  child: Row(
                    children: [
                      Icon(
                        Icons.fork_right_rounded,
                        size: 14,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          slice.worktreeBranch!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            fontFamily: kCodeFontFamily,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (isMerged)
                        Text(
                          context.tr('Merged'),
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.tertiary,
                            fontWeight: FontWeight.w600,
                          ),
                        )
                      else if (canMergeSlice)
                        FilledButton.tonal(
                          onPressed: () => _mergeWorktree(
                            context,
                            slice.profileId,
                            runId: activeRunId,
                          ),
                          child: Text(context.tr('Merge')),
                        ),
                      if (canDiscardSlice && !isMerged) ...[
                        const SizedBox(width: 4),
                        TextButton(
                          onPressed: () => _discardWorktree(
                            context,
                            TrackedWorktree(
                              runId: activeRunId!,
                              profileId: slice.profileId,
                              worktree: activeWorktree,
                            ),
                          ),
                          child: Text(context.tr('Discard')),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),

          // Recent tool calls / commands executed by this worker
          if (expanded && slice.recentTools.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                for (final tool in slice.recentTools)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(alpha: 0.7),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _toolIcon(tool.kind),
                          size: 12,
                          color: tool.isRunning
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 160),
                            child: Text(
                              tool.subtitle.isNotEmpty
                                  ? '${tool.title}: ${tool.subtitle}'
                                  : tool.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],

          if (isPlanEdit && slice.status == HarnessNodeRunStatus.queued) ...[
            const SizedBox(height: 8),
            TextFormField(
              key: ValueKey('plan_${slice.profileId}_${slice.title}'),
              initialValue: slice.prompt,
              minLines: 2,
              maxLines: 4,
              onChanged: (v) => _harness.updatePlannedSlice(index, prompt: v),
              style: textTheme.bodySmall,
              decoration: agyFieldDecoration(context),
            ),
          ] else ...[
            if (slice.error != null) ...[
              const SizedBox(height: 6),
              Text(
                slice.error!,
                style: textTheme.labelSmall?.copyWith(color: scheme.error),
              ),
            ],
            if (!isWaiting && slice.interactionError != null) ...[
              const SizedBox(height: 6),
              Text(
                slice.interactionError!,
                style: textTheme.labelSmall?.copyWith(color: scheme.error),
              ),
            ],
            if (expanded && slice.outputText.isNotEmpty) ...[
              const Divider(height: 13),
              AgyMarkdownView(data: slice.outputText),
            ] else if (expanded && slice.thinkingText.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                slice.thinkingText,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ],
          ],
        ],
      ),
    );
    return Material(
      color: isWaiting ? scheme.surfaceContainerLow : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: content,
    );
  }

  String _historyStatusLabel(HarnessRunRecord rec) => switch (rec.outcome) {
    HarnessRunOutcome.success => context.tr('Completed'),
    HarnessRunOutcome.partial => context.tr('Partial'),
    HarnessRunOutcome.failed => context.tr('Failed'),
    HarnessRunOutcome.timedOut => context.tr('Timed out'),
    HarnessRunOutcome.cancelled => context.tr('Cancelled'),
    null => switch (rec.phase) {
      HarnessPhase.completed => context.tr('Completed'),
      HarnessPhase.cancelled => context.tr('Cancelled'),
      HarnessPhase.error => context.tr('Failed'),
      HarnessPhase.awaitingPlanApproval => context.tr('Plan review'),
      _ => context.tr('Idle'),
    },
  };

  Widget _buildSynthesizedResultCard(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 9),
        Row(
          children: [
            Icon(Icons.auto_awesome_rounded, size: 16, color: scheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                context.tr('Synthesized Result'),
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            IconButton(
              onPressed: () => _copyText(
                context,
                _harness.synthesizedOutput,
                context.tr('Synthesized result'),
              ),
              tooltip: context.tr('Copy result'),
              iconSize: 16,
              icon: Icon(Icons.copy_rounded, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            FilledButton.tonalIcon(
              onPressed: () => _continueInChat(context),
              icon: const Icon(Icons.chat_bubble_outline_rounded, size: 14),
              label: Text(context.tr('Continue in Chat')),
            ),
            OutlinedButton.icon(
              onPressed: () => _addResultToChatContext(context),
              icon: const Icon(Icons.add_comment_outlined, size: 14),
              label: Text(context.tr('Add to Context')),
            ),
          ],
        ),
        const SizedBox(height: 10),
        AgyMarkdownView(data: _harness.synthesizedOutput),
      ],
    );
  }

  Widget _buildHistorySection(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme, {
    required bool controlsLocked,
  }) {
    final history = _harness.runHistory;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 9),
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => setState(() => _historyExpanded = !_historyExpanded),
          child: Row(
            children: [
              Icon(
                Icons.history_rounded,
                size: 15,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  context.tr('Recent Runs ({0})', [history.length]),
                  style: textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (_historyExpanded)
                TextButton(
                  onPressed: controlsLocked
                      ? null
                      : _harness.clearRunHistory,
                  child: Text(context.tr('Clear')),
                ),
              Icon(
                _historyExpanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
        if (_historyExpanded) ...[
          const SizedBox(height: 6),
          for (final rec in history)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Material(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(7),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: controlsLocked
                      ? null
                      : () => _harness.loadHistoryRun(rec),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                rec.prompt.isNotEmpty
                                    ? rec.prompt
                                    : context.tr('(Custom slices)'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: textTheme.bodySmall?.copyWith(
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              Text(
                                '${_formatTimestamp(rec.timestamp)} · ${rec.slices.length == 1 ? context.tr('1 node') : context.tr('{0} nodes', [rec.slices.length])} · ${_historyStatusLabel(rec)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 16,
                          color: scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ],
    );
  }
}

class _KeepAliveSlice extends StatefulWidget {
  const _KeepAliveSlice({
    super.key,
    required this.keepAlive,
    required this.child,
  });

  final bool keepAlive;
  final Widget child;

  @override
  State<_KeepAliveSlice> createState() => _KeepAliveSliceState();
}

class _KeepAliveSliceState extends State<_KeepAliveSlice>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => widget.keepAlive;

  @override
  void didUpdateWidget(covariant _KeepAliveSlice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.keepAlive != widget.keepAlive) {
      updateKeepAlive();
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}
