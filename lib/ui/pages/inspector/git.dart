import 'dart:async';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../theme.dart' show agyFieldDecoration, kCodeFontFamily;
import '../../widgets/code_syntax.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../git_action_feedback.dart';

import 'git_actions.dart';
import 'git_scope.dart';

class InspectorGitTab extends StatelessWidget {
  const InspectorGitTab(this.ctrl, this.state, {super.key});

  final AgyController ctrl;
  final InspectorGitActions state;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      ctrl.workspaceChanges,
      ctrl.conversationChanges,
      ctrl.serverChanges,
      ctrl.settingsChanges,
    ]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final vcs = ctrl.vcsState;
    final scope = state.gitScope!;
    if (!scope.matches(ctrl)) return const SizedBox.shrink();
    final isCloud = ctrl.activeIsCloud;
    if (state.needsGitMeta(vcs) && !state.gitBusy) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (state.isGitScopeCurrent(scope) &&
            state.needsGitMeta(ctrl.vcsState) &&
            !state.gitBusy) {
          unawaited(state.refreshGitMeta(scope));
        }
      });
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      children: [
        if (vcs.isEnvironmentStopped) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHigh,
              borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
            ),
            child: Row(
              spacing: 8,
              children: [
                Icon(
                  Symbols.cloud_off_rounded,
                  size: 16,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                Expanded(
                  child: Text(
                    context.tr('Remote environment is stopped.'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        _branchSelector(context, vcs, scope),
        if (vcs.currentRef.isNotEmpty) ...[
          const SizedBox(height: 4),
          _remoteActions(context, scope),
        ],
        const SizedBox(height: 8),
        ..._commitControls(context, scope),
        if (state.gitInlineDiffPath != null) ...[
          const SizedBox(height: 10),
          _inlineDiff(context),
        ],
        ..._changedFiles(context, vcs, scope),
        if (!isCloud && state.gitCommits.isNotEmpty) ..._recentCommits(context),
        if (!isCloud && vcs.repoPath.isNotEmpty)
          ..._worktreeSection(context, vcs, scope),
      ],
    );
  }

  Widget _branchSelector(BuildContext context, VcsState vcs, GitScope scope) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      spacing: 8,
      children: [
        Icon(
          Symbols.account_tree_rounded,
          size: 16,
          color: scheme.onSurfaceVariant,
        ),
        Expanded(
          child: MenuAnchor(
            onOpen: () =>
                unawaited(state.refreshGitMeta(scope, clearBranches: true)),
            menuChildren: [
              MenuItemButton(
                leadingIcon: const Icon(Symbols.add_rounded, size: 16),
                onPressed: () => state.showCreateBranchDialog(context, scope),
                child: Text(context.tr('New branch…')),
              ),
              if (state.gitBranches.isNotEmpty) const Divider(height: 1),
              for (final branch in state.gitBranches)
                MenuItemButton(
                  leadingIcon: Icon(
                    branch.isCurrent
                        ? Symbols.check_rounded
                        : Symbols.account_tree_rounded,
                    size: 15,
                  ),
                  onPressed: () => state.runGitAction(
                    context,
                    scope,
                    context.tr('Checkout {0}', [branch.name]),
                    (_) => ctrl.gitCheckoutBranch(branch.name),
                  ),
                  child: Text(
                    branch.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            style: const MenuStyle(
              maximumSize: WidgetStatePropertyAll(Size(280, double.infinity)),
            ),
            builder: (context, menu, child) => Tooltip(
              message: ctrl.activeIsCloud
                  ? vcs.currentRef
                  : context.tr('Switch or manage branches'),
              child: InkWell(
                onTap: ctrl.activeIsCloud || vcs.currentRef.isEmpty || state.gitBusy
                    ? null
                    : () => menu.isOpen ? menu.close() : menu.open(),
                child: child,
              ),
            ),
            child: Container(
              constraints: const BoxConstraints(minHeight: 32),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      vcs.currentRef.isNotEmpty
                          ? vcs.currentRef
                          : context.tr('No Git repo detected'),
                      maxLines: vcs.currentRef.isEmpty ? 2 : 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                  if (!ctrl.activeIsCloud && vcs.currentRef.isNotEmpty) ...[
                    const SizedBox(width: 4),
                    Icon(
                      Symbols.keyboard_arrow_down_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        if (vcs.currentRef.isNotEmpty)
          Tooltip(
            message: context.tr('{0} ahead, {1} behind', [vcs.commitsAhead, vcs.commitsBehind]),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: scheme.surfaceContainer,
                borderRadius: ExpressiveShape.radius(
                  ExpressiveShape.extraSmall,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Text(
                  '↑${vcs.commitsAhead} ↓${vcs.commitsBehind}',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _remoteActions(BuildContext context, GitScope scope) {
    Widget action(
      IconData icon,
      String label,
      Future<({bool ok, String output})> Function() run, {
      String? resultLabel,
    }) => ActionChip(
      visualDensity: VisualDensity.compact,
      avatar: Icon(icon, size: 14),
      label: Text(label),
      onPressed: state.gitBusy
          ? null
          : () => state.runGitAction(
              context,
              scope,
              resultLabel ?? label,
              (_) => run(),
            ),
    );

    return ChipTheme(
      data: ChipTheme.of(context).copyWith(
        labelStyle: Theme.of(context).textTheme.labelMedium,
        labelPadding: const EdgeInsets.symmetric(horizontal: 4),
      ),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          if (!ctrl.activeIsCloud) ...[
            action(Symbols.sync_rounded, context.tr('Fetch'), ctrl.gitFetch),
            action(Symbols.download_rounded, context.tr('Pull'), ctrl.gitPull),
          ],
          action(Symbols.upload_rounded, context.tr('Push'), ctrl.gitPush),
          if (!ctrl.activeIsCloud) ...[
            action(Symbols.inventory_2_rounded, context.tr('Stash'), ctrl.gitStashPush),
            action(
              Symbols.unarchive_rounded,
              context.tr('Pop'),
              ctrl.gitStashPop,
              resultLabel: context.tr('Stash pop'),
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _commitControls(BuildContext context, GitScope scope) {
    final canSubmit = ctrl.serverStatus.isRunning && !state.gitBusy;
    return [
      TextField(
        controller: state.commitCtrl,
        minLines: 1,
        maxLines: 2,
        textAlignVertical: TextAlignVertical.center,
        style: Theme.of(context).textTheme.bodySmall,
        decoration: agyFieldDecoration(context, hintText: context.tr('Commit message…')),
      ),
      const SizedBox(height: 6),
      Row(
        children: [
          Expanded(
            child: ValueListenableBuilder<TextEditingValue>(
              valueListenable: state.commitCtrl,
              builder: (context, value, _) => FilledButton(
                onPressed: canSubmit && value.text.trim().isNotEmpty
                    ? () => _commit(context, scope)
                    : null,
                child: Text(context.tr('Commit')),
              ),
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: context.tr('Generate commit message'),
            onPressed: canSubmit ? () => _generateCommitMessage(scope) : null,
            icon: const Icon(Symbols.auto_awesome_rounded, size: 18),
          ),
        ],
      ),
    ];
  }

  Future<void> _commit(BuildContext context, GitScope scope) async {
    final draft = state.commitCtrl.text;
    final message = draft.trim();
    if (message.isEmpty || !ctrl.serverStatus.isRunning) return;
    await state.withGitAction(scope, (isCurrent) async {
      final error = await runGitActionForFeedback(
        ctrl,
        context.tr('Commit'),
        () => ctrl.gitCommit(message),
      );
      if (!isCurrent()) return;
      if (error == null) {
        if (state.commitCtrl.text == draft) state.commitCtrl.clear();
        await state.refreshGitMeta(scope);
      } else if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(error), duration: const Duration(seconds: 3)),
        );
      }
    });
  }

  Future<void> _generateCommitMessage(GitScope scope) async {
    if (!ctrl.serverStatus.isRunning) return;
    await state.withGitAction(scope, (isCurrent) async {
      final draft = state.commitCtrl.text;
      try {
        final message = await ctrl.generateCommitMessage();
        if (isCurrent() &&
            state.commitCtrl.text == draft &&
            message != null &&
            message.isNotEmpty) {
          state.commitCtrl.text = message;
        }
      } catch (error) {
        reportCaughtError('GEN_COMMIT_MSG', error);
      }
    });
  }

  Widget _inlineDiff(BuildContext context) => SizedBox(
    height: 240,
    child: Column(
      children: [
        _gitDivider(context),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  context.tr('Diff: {0}', [state.gitInlineDiffPath]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(fontFamily: kCodeFontFamily),
                ),
              ),
              IconButton(
                tooltip: context.tr('Close inline diff'),
                iconSize: 16,
                onPressed: () => state.updatePanel(state.invalidateGitInlineDiff),
                icon: const Icon(Symbols.close_rounded),
              ),
            ],
          ),
        ),
        Expanded(
          child: state.gitInlineDiffMessage != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      context.tr(state.gitInlineDiffMessage!),
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                )
              : UnifiedDiffViewer(
                  filePath: state.gitInlineDiffPath!,
                  original: state.gitInlineDiffOrig,
                  modified: state.gitInlineDiffMod,
                  precomputedDiff: state.gitInlineDiff!,
                  fontSize: ctrl.settings.codeFontSize - 0.5,
                ),
        ),
      ],
    ),
  );

  List<Widget> _changedFiles(
    BuildContext context,
    VcsState vcs,
    GitScope scope,
  ) {
    return [
      if (vcs.stagedChanges.isNotEmpty) ..._stagedFiles(context, vcs, scope),
      if (vcs.workingChanges.isNotEmpty) ...[
        ExpressiveSectionHeader(context.tr('Changes ({0})', [vcs.workingChanges.length])),
        _gitRows(context, [
          for (final change in vcs.workingChanges)
            _gitRow(
              onTap: () => state.openGitInlineDiff(scope, vcs, change),
              child: Row(
                children: [
                  Expanded(child: _changePath(context, change.path)),
                  IconButton(
                    iconSize: 15,
                    tooltip: context.tr('Discard changes'),
                    onPressed: state.gitBusy
                        ? null
                        : () => _discardFile(context, vcs, change, scope),
                    style: IconButton.styleFrom(
                      foregroundColor: Theme.of(context).colorScheme.error,
                    ),
                    icon: const Icon(Symbols.undo_rounded),
                  ),
                  IconButton(
                    iconSize: 16,
                    tooltip: context.tr('Stage'),
                    onPressed: state.gitBusy || !ctrl.serverStatus.isRunning
                        ? null
                        : () => _changeStaging(
                            context,
                            vcs,
                            change,
                            scope,
                            stage: true,
                          ),
                    icon: const Icon(Symbols.add_rounded),
                  ),
                ],
              ),
            ),
        ]),
      ],
    ];
  }

  Future<void> _discardFile(
    BuildContext context,
    VcsState vcs,
    VcsChangeItem change,
    GitScope scope,
  ) async {
    if (!context.mounted) return;
    await state.runGitAction(
      context,
      scope,
      context.tr('Discard {0}', [p.basename(change.path)]),
      (isCurrent) {
        bool isCurrentContext() => context.mounted && isCurrent();

        Future<bool> confirm({required bool delete}) async {
          if (!isCurrentContext()) return false;
          final title = delete
              ? context.tr('Delete untracked file?')
              : context.tr('Discard changes in {0}?', [p.basename(change.path)]);
          final message = delete
              ? context.tr('Git cannot restore {0}.', [change.path])
              : context.tr('This cannot be undone.');
          final confirmed = await showManagedDialog<bool>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: Text(title),
              content: Text(message),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog, false),
                  child: Text(dialog.tr('Cancel')),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialog, true),
                  child: Text(delete ? dialog.tr('Delete') : dialog.tr('Discard')),
                ),
              ],
            ),
          );
          if (confirmed != true || !isCurrentContext()) return false;
          state.updatePanel(state.invalidateGitInlineDiff);
          return true;
        }

        return ctrl.gitDiscardFile(
          (ctrl.activeIsCloud || ctrl.activeRemote != null)
              ? change.targetPathOrUri
              : change.path,
          snapshot: vcs,
          confirmDelete: () => confirm(delete: true),
          confirmDiscard: () => confirm(delete: false),
          isCurrent: isCurrentContext,
        );
      },
    );
  }

  List<Widget> _stagedFiles(
    BuildContext context,
    VcsState vcs,
    GitScope scope,
  ) => [
    ExpressiveSectionHeader(context.tr('Staged ({0})', [vcs.stagedChanges.length])),
    _gitRows(context, [
      for (final change in vcs.stagedChanges)
        _gitRow(
          onTap: () => state.openGitInlineDiff(scope, vcs, change),
          child: Row(
            children: [
              Expanded(child: _changePath(context, change.path)),
              IconButton(
                iconSize: 16,
                tooltip: context.tr('Unstage'),
                onPressed: state.gitBusy || !ctrl.serverStatus.isRunning
                    ? null
                    : () => _changeStaging(
                        context,
                        vcs,
                        change,
                        scope,
                        stage: false,
                      ),
                icon: const Icon(Symbols.remove_rounded),
              ),
            ],
          ),
        ),
    ]),
  ];

  Future<void> _changeStaging(
    BuildContext context,
    VcsState vcs,
    VcsChangeItem change,
    GitScope scope, {
    required bool stage,
  }) async {
    if (!ctrl.serverStatus.isRunning) return;
    await state.withGitAction(scope, (isCurrent) async {
      state.updatePanel(state.invalidateGitInlineDiff);
      final error = await runGitActionForFeedback(
        ctrl,
        stage ? context.tr('Stage') : context.tr('Unstage'),
        () => stage
            ? ctrl.gitStage(change.targetPathOrUri, snapshot: vcs)
            : ctrl.gitUnstage(change.targetPathOrUri, snapshot: vcs),
      );
      if (error != null && isCurrent() && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(error), duration: const Duration(seconds: 3)),
        );
      }
    });
  }

  Widget _gitDivider(BuildContext context) => Divider(
    height: 1,
    thickness: 1,
    color: Theme.of(context).colorScheme.outlineVariant.withValues(alpha: 0.5),
  );

  Widget _gitRows(BuildContext context, List<Widget> rows) {
    final divider = _gitDivider(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var index = 0; index < rows.length; index++) ...[
          if (index > 0) divider,
          rows[index],
        ],
      ],
    );
  }

  Widget _gitRow({VoidCallback? onTap, required Widget child}) {
    return Material(
      type: MaterialType.transparency,
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          child: child,
        ),
      ),
    );
  }

  Widget _changePath(BuildContext context, String path) {
    final theme = Theme.of(context);
    final directory = p.dirname(path);
    return Tooltip(
      message: path,
      excludeFromSemantics: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            p.basename(path),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall,
          ),
          if (directory != '.')
            Text(
              directory,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _recentCommits(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final textTheme = theme.textTheme;
    return [
      ExpressiveSectionHeader(context.tr('Recent Commits ({0})', [state.gitCommits.length])),
      _gitRows(context, [
        for (final cm in state.gitCommits)
          _gitRow(
            onTap: () => unawaited(_showCommitDetailsDialog(context, cm)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Tooltip(
                  message: cm.subject,
                  excludeFromSemantics: true,
                  child: Text(
                    cm.subject,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall,
                  ),
                ),
                const SizedBox(height: 2),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    Text(
                      cm.hash,
                      style: textTheme.labelSmall?.copyWith(
                        fontFamily: kCodeFontFamily,
                        color: scheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      cm.when,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
      ]),
    ];
  }

  Future<void> _showCommitDetailsDialog(
    BuildContext context,
    ({String hash, String subject, String author, String when}) cm,
  ) async {
    final future = ctrl.getCommitDetails(cm.hash);
    await showManagedDialog<void>(
      context: context,
      builder: (dCtx) {
        final scheme = Theme.of(dCtx).colorScheme;
        final textTheme = Theme.of(dCtx).textTheme;
        return AlertDialog(
          title: Text(
            '${cm.hash} · ${cm.subject}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          content: SizedBox(
            width: 480,
            child: FutureBuilder<CommitDetails?>(
              future: future,
              builder: (dCtx, snap) {
                if (snap.connectionState == ConnectionState.waiting) {
                  return const Padding(
                    padding: EdgeInsets.symmetric(vertical: 20),
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                final details = snap.data;
                if (details == null || details.changedFiles.isEmpty) {
                  return Text(
                    dCtx.tr('No changed files reported for this commit.'),
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  );
                }
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      dCtx.tr('{0} files (+{1} / -{2})', [
                        details.changedFiles.length,
                        details.additions,
                        details.deletions,
                      ]),
                      style: textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 280),
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: details.changedFiles.length,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (_, i) {
                          final f = details.changedFiles[i];
                          return ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            onTap: f.uri.isEmpty
                                ? null
                                : () {
                                    popRouteOnce(dCtx);
                                    unawaited(ctrl.openFile(f.uri));
                                  },
                            title: Text(
                              f.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodySmall?.copyWith(
                                fontFamily: kCodeFontFamily,
                              ),
                            ),
                            trailing: Text(
                              '+${f.additions} -${f.deletions}',
                              style: textTheme.labelSmall?.copyWith(
                                fontFamily: kCodeFontFamily,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                popRouteOnce(dCtx);
                final res = await ctrl.checkoutCommit(cm.hash);
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      res.ok
                          ? context.tr('Checked out commit {0}', [cm.hash])
                          : (res.error ?? context.tr('Checkout failed')),
                    ),
                  ),
                );
              },
              child: Text(dCtx.tr('Checkout commit')),
            ),
            TextButton(
              onPressed: () => popRouteOnce(dCtx),
              child: Text(dCtx.tr('Close')),
            ),
          ],
        );
      },
    );
  }

  List<Widget> _worktreeSection(
    BuildContext context,
    VcsState vcs,
    GitScope scope,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return [
      Builder(
        builder: (context) {
          if (state.worktreesRepoPath != vcs.repoPath &&
              !state.loadingWorktrees) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              state.loadGitWorktrees(scope, vcs.repoPath);
            });
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExpressiveSectionHeader(
                context.tr('Worktrees ({0})', [state.worktrees.length]),
                trailing: TextButton.icon(
                  onPressed: state.gitBusy
                      ? null
                      : () {
                          if (state.isGitScopeCurrent(scope) &&
                              !state.gitBusy) {
                            state.createWorktreeDialog(
                              context,
                              scope,
                              vcs.repoPath,
                            );
                          }
                        },
                  icon: const Icon(Symbols.add_rounded, size: 15),
                  label: Text(context.tr('New')),
                ),
              ),
              if (state.worktrees.isNotEmpty)
                _gitRows(context, [
                  for (final wt in state.worktrees)
                    _gitRow(
                      onTap: () {
                        if (state.isGitScopeCurrent(scope)) {
                          ctrl.openWorkspace(wt.path);
                        }
                      },
                      child: Row(
                        children: [
                          Icon(
                            Symbols.account_tree_rounded,
                            size: 15,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  wt.branch.isNotEmpty
                                      ? wt.branch
                                      : p.basename(wt.path),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(fontWeight: FontWeight.w600),
                                ),
                                Text(
                                  wt.path,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.labelSmall
                                      ?.copyWith(
                                        color: scheme.onSurfaceVariant,
                                        fontFamily: kCodeFontFamily,
                                      ),
                                ),
                              ],
                            ),
                          ),
                          if (wt.path != vcs.repoPath)
                            IconButton(
                              tooltip: context.tr('Delete worktree'),
                              visualDensity: VisualDensity.compact,
                              iconSize: 16,
                              onPressed: state.gitBusy
                                  ? null
                                  : () async {
                                      final ok = await showDestructiveActionDialog(
                                        context: context,
                                        title: context.tr('Delete worktree?'),
                                        target: wt.path,
                                        actionLabel: context.tr('Delete'),
                                        onConfirm: () async {
                                          final res = await ctrl.deleteWorktree(
                                            worktreeDirUri:
                                                pathToFileUri(wt.path),
                                            repoUri:
                                                pathToFileUri(vcs.repoPath),
                                          );
                                          return res.ok;
                                        },
                                      );
                                      if (ok == true &&
                                          state.isGitScopeCurrent(scope)) {
                                        state.loadGitWorktrees(
                                          scope,
                                          vcs.repoPath,
                                        );
                                      }
                                    },
                              icon: Icon(
                                Symbols.delete_rounded,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                ]),
            ],
          );
        },
      ),
    ];
  }
}
