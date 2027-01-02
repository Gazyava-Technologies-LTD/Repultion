import 'dart:async';
import 'dart:convert';
import 'dart:io' show FileSystemException;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:path/path.dart' as p;

import '../../../l10n/strings.dart';
import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../../core/services/git_process.dart';
import '../../theme.dart' show agyFieldDecoration;
import '../../widgets/code_syntax.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../git_action_feedback.dart';
import 'git_scope.dart';
import 'review_cache.dart';

class InspectorGitActions {
  InspectorGitActions({
    required this.readController,
    required this.isMounted,
    required this.updatePanel,
  });

  final AgyController Function() readController;
  final bool Function() isMounted;
  final void Function(VoidCallback) updatePanel;
  final TextEditingController commitCtrl = TextEditingController();
  List<({String path, String branch})> worktrees = const [];
  String? worktreesRepoPath;
  bool loadingWorktrees = false;
  List<({String name, bool isCurrent})> gitBranches = const [];
  List<({String hash, String subject, String author, String when})> gitCommits =
      const [];
  ({String repo, String ref, int ahead})? _gitMetaSnapshot;
  String? gitInlineDiffPath;
  String gitInlineDiffOrig = '';
  String gitInlineDiffMod = '';
  ComputedDiff? gitInlineDiff;
  String? gitInlineDiffMessage;
  GitScope? gitScope;
  int _worktreesRequest = 0;

  int _gitMetaRequest = 0;

  int _gitInlineDiffRequest = 0;

  Object? _gitActionRequest;
  bool get gitBusy => _gitActionRequest != null;

  void syncScope(AgyController ctrl) {
    if (gitScope?.matches(ctrl) != true) {
      gitScope = GitScope(ctrl);
      _gitActionRequest = null;
      invalidateGitInlineDiff();
      gitCommits = const [];
      gitBranches = const [];
      _gitMetaSnapshot = null;
      _gitMetaRequest++;
      _worktreesRequest++;
      worktreesRepoPath = null;
      worktrees = const [];
      loadingWorktrees = false;
      commitCtrl.clear();
    }
  }

  void dispose() => commitCtrl.dispose();

  bool isGitScopeCurrent(GitScope scope) =>
      isMounted() &&
      identical(gitScope, scope) &&
      scope.matches(readController());

  Future<void> withGitAction(
    GitScope scope,
    Future<void> Function(bool Function() isCurrent) action,
  ) async {
    if (!isGitScopeCurrent(scope) || gitBusy) return;
    final request = Object();
    updatePanel(() => _gitActionRequest = request);
    bool isCurrent() =>
        identical(_gitActionRequest, request) && isGitScopeCurrent(scope);
    try {
      await action(isCurrent);
    } finally {
      if (isCurrent()) updatePanel(() => _gitActionRequest = null);
    }
  }

  Future<void> showQuickCommitDialog(
    BuildContext context,
    AgyController ctrl,
  ) async {
    final scope = gitScope!;
    if (!scope.matches(ctrl) || !isGitScopeCurrent(scope) || gitBusy) return;
    final initialDraft = commitCtrl.text;
    final msgCtrl = TextEditingController(text: initialDraft);
    var generating = false;
    var committing = false;
    String? commitError;

    Future<void> generate(BuildContext dialog, StateSetter update) async {
      if (!ctrl.serverStatus.isRunning) return;
      await withGitAction(scope, (isCurrent) async {
        final draft = msgCtrl.text;
        update(() {
          generating = true;
          commitError = null;
        });
        try {
          final generated = await ctrl.generateCommitMessage();
          if (isCurrent() &&
              dialog.mounted &&
              msgCtrl.text == draft &&
              generated != null &&
              generated.isNotEmpty) {
            msgCtrl.text = generated;
          }
        } catch (error) {
          reportCaughtError('GEN_COMMIT_MSG', error);
          if (isCurrent() && dialog.mounted) {
            commitError = context.tr('Could not generate commit message: {0}', [error]);
          }
        } finally {
          if (dialog.mounted) update(() => generating = false);
        }
      });
    }

    Future<void> commit(BuildContext dialog, StateSetter update) async {
      if (!isGitScopeCurrent(scope)) {
        popRouteOnce(dialog);
        return;
      }
      final message = msgCtrl.text.trim();
      if (message.isEmpty || !ctrl.serverStatus.isRunning) return;
      await withGitAction(scope, (isCurrent) async {
        update(() {
          committing = true;
          commitError = null;
        });
        try {
          final error = await runGitActionForFeedback(
            ctrl,
            context.tr('Commit'),
            () => ctrl.gitCommit(message),
          );
          if (!isCurrent() || !dialog.mounted) return;
          if (error != null) {
            commitError = error;
            return;
          }
          if (commitCtrl.text == initialDraft) commitCtrl.clear();
          popRouteOnce(dialog);
          try {
            await Future.wait([
              ctrl.refreshActiveDiffs(),
              refreshGitMeta(scope),
            ]);
          } catch (error) {
            reportCaughtError('DIFFS', error);
          }
        } finally {
          if (dialog.mounted) update(() => committing = false);
        }
      });
    }

    await showManagedDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) {
          final scheme = Theme.of(dialogCtx).colorScheme;
          return AlertDialog(
            title: Text(dialogCtx.tr('Commit Changes')),
            scrollable: true,
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: msgCtrl,
                    autofocus: true,
                    maxLines: 3,
                    minLines: 2,
                    decoration: agyFieldDecoration(
                      dialogCtx,
                      hintText: dialogCtx.tr('Enter commit message…'),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: generating || committing
                          ? null
                          : () => generate(dialogCtx, setDialogState),
                      icon: generating
                          ? const SizedBox.square(
                              dimension: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                padding: EdgeInsets.zero,
                              ),
                            )
                          : const Icon(Symbols.auto_awesome_rounded, size: 16),
                      label: Text(dialogCtx.tr('Generate message')),
                    ),
                  ),
                  if (commitError != null) ...[
                    const SizedBox(height: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 128),
                      child: SingleChildScrollView(
                        primary: false,
                        child: SelectableText(
                          commitError!,
                          style: Theme.of(dialogCtx).textTheme.bodySmall
                              ?.copyWith(color: scheme.error),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: committing ? null : () => popRouteOnce(dialogCtx),
                child: Text(dialogCtx.tr('Cancel')),
              ),
              FilledButton(
                onPressed: generating || committing
                    ? null
                    : () => commit(dialogCtx, setDialogState),
                child: committing
                    ? const SizedBox.square(
                        dimension: 15,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          padding: EdgeInsets.zero,
                        ),
                      )
                    : Text(dialogCtx.tr('Commit')),
              ),
            ],
          );
        },
      ),
    );
    msgCtrl.dispose();
  }

  Future<void> loadGitWorktrees(
    GitScope scope,
    String repoPath, {
    bool force = false,
  }) async {
    if (!isGitScopeCurrent(scope) ||
        repoPath.isEmpty ||
        repoPath != scope.controller.vcsState.repoPath ||
        (!force && (loadingWorktrees || worktreesRepoPath == repoPath))) {
      return;
    }
    final root = fileUriToPath(repoPath);
    if (root.isEmpty) return;
    final request = ++_worktreesRequest;
    worktreesRepoPath = repoPath;
    loadingWorktrees = true;
    try {
      final res = await runGitProcess([
        'worktree',
        'list',
        '--porcelain',
        '-z',
      ], workingDirectory: root);
      if (!res.ok ||
          !isGitScopeCurrent(scope) ||
          request != _worktreesRequest ||
          repoPath != scope.controller.vcsState.repoPath) {
        return;
      }
      final parsed = <({String path, String branch})>[];
      const pathPrefix = 'worktree ';
      const branchPrefix = 'branch refs/heads/';
      String? path;
      var branch = '';
      for (final field in res.stdout.split('\x00')) {
        if (field.startsWith(pathPrefix)) {
          path = field.substring(pathPrefix.length);
          branch = '';
        } else if (field.startsWith(branchPrefix)) {
          branch = field.substring(branchPrefix.length);
        } else if (field == 'detached') {
          branch = 'detached HEAD';
        } else if (field.isEmpty && path != null) {
          parsed.add((path: path, branch: branch));
          path = null;
        }
      }
      updatePanel(() => worktrees = parsed);
    } catch (e) {
      reportCaughtError('GIT_WORKTREES', e, null, 'DEBUG');
    } finally {
      if (request == _worktreesRequest) loadingWorktrees = false;
    }
  }

  Future<void> createWorktreeDialog(
    BuildContext context,
    GitScope scope,
    String repoPath,
  ) async {
    final ctrl = scope.controller;
    if (!isGitScopeCurrent(scope) ||
        gitBusy ||
        ctrl.vcsState.repoPath != repoPath) {
      return;
    }
    final branchCtrl = TextEditingController();
    final branch = await showManagedDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('New Git Worktree')),
        content: TextField(
          controller: branchCtrl,
          autofocus: true,
          decoration: agyFieldDecoration(
            ctx,
            labelText: ctx.tr('New branch name'),
            hintText: 'feat/my-task',
          ),
          onSubmitted: (v) => popRouteOnce(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(ctx),
            child: Text(ctx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => popRouteOnce(ctx, branchCtrl.text.trim()),
            child: Text(ctx.tr('Create')),
          ),
        ],
      ),
    );
    branchCtrl.dispose();
    if (!context.mounted ||
        !isGitScopeCurrent(scope) ||
        branch == null ||
        branch.isEmpty ||
        ctrl.vcsState.repoPath != repoPath) {
      return;
    }
    final root = fileUriToPath(repoPath);
    if (root.isEmpty) return;
    final safeDir = branch.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final targetDir = p.join(p.dirname(root), '${p.basename(root)}-$safeDir');
    await withGitAction(scope, (isCurrent) async {
      bool isCurrentRepo() => isCurrent() && ctrl.vcsState.repoPath == repoPath;
      String error;
      try {
        final result = await runGitProcess([
          'worktree',
          'add',
          '-b',
          branch,
          targetDir,
        ], workingDirectory: root);
        if (!isCurrentRepo()) return;
        if (result.ok) {
          await loadGitWorktrees(scope, repoPath, force: true);
          if (isCurrentRepo()) await ctrl.openWorkspace(targetDir);
          return;
        }
        error = result.stderr.trim();
      } catch (exception) {
        error = exception.toString();
      }
      if (isCurrentRepo() && context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(context.tr('git worktree failed: {0}', [error]))));
      }
    });
  }

  static ({String repo, String ref, int ahead}) _gitMetaKey(VcsState vcs) =>
      (repo: vcs.repoPath, ref: vcs.currentRef, ahead: vcs.commitsAhead);

  bool needsGitMeta(VcsState vcs) =>
      !readController().activeIsCloud &&
      vcs.repoPath.isNotEmpty &&
      _gitMetaSnapshot != _gitMetaKey(vcs);

  Future<void> refreshGitMeta(
    GitScope scope, {
    bool clearBranches = false,
  }) async {
    if (!isGitScopeCurrent(scope)) return;
    final ctrl = scope.controller;
    final snapshot = _gitMetaSnapshot = _gitMetaKey(ctrl.vcsState);
    final request = ++_gitMetaRequest;
    if (clearBranches) updatePanel(() => gitBranches = const []);

    bool isCurrent() =>
        isGitScopeCurrent(scope) &&
        request == _gitMetaRequest &&
        snapshot == _gitMetaKey(ctrl.vcsState);
    try {
      final branches = await ctrl.gitListBranches();
      if (!isCurrent()) return;
      updatePanel(() => gitBranches = branches);
      final commits = await ctrl.gitLog(limit: 12);
      if (!isCurrent()) return;
      updatePanel(() => gitCommits = commits);
    } catch (error) {
      reportCaughtError('GIT_META', error, null, 'DEBUG');
    }
  }

  Future<void> runGitAction(
    BuildContext context,
    GitScope scope,
    String label,
    Future<({bool ok, String output})> Function(bool Function() isCurrent) run,
  ) => withGitAction(scope, (isCurrent) async {
    ({bool ok, String output}) result;
    try {
      result = await run(isCurrent);
    } catch (error) {
      result = (ok: false, output: error.toString());
    }
    if (!isCurrent()) return;
    await refreshGitMeta(scope);
    if (isCurrent() && context.mounted) {
      final firstLine = const LineSplitter().convert(result.output).firstOrNull;
      final details = firstLine == null ? '' : ': $firstLine';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.ok
                ? context.tr('{0} succeeded{1}', [label, details])
                : context.tr('{0} failed: {1}', [label, result.output]),
          ),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  });

  void invalidateGitInlineDiff() {
    _gitInlineDiffRequest++;
    gitInlineDiffPath = null;
    gitInlineDiffOrig = '';
    gitInlineDiffMod = '';
    gitInlineDiff = null;
    gitInlineDiffMessage = null;
  }

  Future<void> openGitInlineDiff(
    GitScope scope,
    VcsState snapshot,
    VcsChangeItem change,
  ) async {
    if (!isGitScopeCurrent(scope) || gitBusy) return;
    final request = ++_gitInlineDiffRequest;
    final ctrl = scope.controller;
    ({List<int>? original, List<int>? modified})? contents;
    try {
      contents = await ctrl.gitChangeDiff(snapshot, change);
    } on FileSystemException catch (error) {
      reportCaughtError('GIT_INLINE_DIFF', error, null, 'DEBUG');
    }
    if (!isGitScopeCurrent(scope) || request != _gitInlineDiffRequest) {
      return;
    }
    final before = contents?.original;
    final after = contents?.modified;
    final binary =
        AgyController.classifyFilePreviewKind(change.path) ==
            FilePreviewKind.image ||
        AgyController.classifyFilePreviewKind(change.path) ==
            FilePreviewKind.binary ||
        (before != null && AgyController.isLikelyBinaryBytes(before)) ||
        (after != null && AgyController.isLikelyBinaryBytes(after));
    final original = before == null || binary
        ? ''
        : utf8.decode(before, allowMalformed: true);
    final modified = after == null || binary
        ? ''
        : utf8.decode(after, allowMalformed: true);
    ComputedDiff? computed;
    if (contents != null && !binary) {
      try {
        computed = await computeInspectorDiff(original, modified);
      } catch (error, stack) {
        reportCaughtError('GIT_INLINE_DIFF', error, stack);
      }
      if (!isGitScopeCurrent(scope) ||
          request != _gitInlineDiffRequest ||
          !ctrl.isCurrentVcsSnapshot(snapshot)) {
        return;
      }
    }
    updatePanel(() {
      gitInlineDiffPath = change.path;
      gitInlineDiffMessage = contents == null
          ? 'Could not load this Git diff.'
          : binary
          ? before == null
                ? 'Binary file added'
                : after == null
                ? 'Binary file removed'
                : listEquals(before, after)
                ? 'Binary content unchanged'
                : 'Binary file changed'
          : computed == null
          ? 'Could not compute this Git diff.'
          : null;
      gitInlineDiffOrig = original;
      gitInlineDiffMod = modified;
      gitInlineDiff = computed;
    });
  }

  Future<void> showCreateBranchDialog(
    BuildContext context,
    GitScope scope,
  ) async {
    if (!isGitScopeCurrent(scope) || gitBusy) return;
    final nameCtrl = TextEditingController();
    final name = await showManagedDialog<String>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: Text(dCtx.tr('Create Branch')),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: agyFieldDecoration(dCtx, hintText: 'feature/my-branch'),
          onSubmitted: (v) => popRouteOnce(dCtx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(dCtx),
            child: Text(dCtx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => popRouteOnce(dCtx, nameCtrl.text.trim()),
            child: Text(dCtx.tr('Create')),
          ),
        ],
      ),
    );
    nameCtrl.dispose();
    if (name != null && name.isNotEmpty && context.mounted) {
      await runGitAction(
        context,
        scope,
        context.tr('Create branch {0}', [name]),
        (_) => scope.controller.gitCreateBranch(name),
      );
    }
  }
}
