import 'dart:async';

import 'package:flutter/foundation.dart';

import '../diag_reporter.dart';

import 'models.dart';
import 'worktrees.dart';

class RunWorktrees {
  RunWorktrees(
    this._gitRunner, {
    required this.updateSlice,
    required this.isDisposed,
    required this.notify,
    required this.refreshActiveDiffs,
  });

  final GitCommandRunner _gitRunner;
  final void Function(String, HarnessSlice Function(HarnessSlice)) updateSlice;
  final bool Function() isDisposed;
  final VoidCallback notify;
  final Future<void> Function() refreshActiveDiffs;
  int? currentRunId;
  final _worktrees = <int, Map<String, HarnessWorktree>>{};
  final _worktreePreparations = <int, Future<void>>{};
  final _cleaningWorktreeRuns = <int>{};
  final _mergingWorktreeRuns = <int>{};
  late final _git = GitWorktrees(_gitRunner);
  bool get hasActiveWorktrees =>
      _worktrees.isNotEmpty || _worktreePreparations.isNotEmpty;

  bool get merging => _mergingWorktreeRuns.contains(currentRunId);
  bool get cleaning => _cleaningWorktreeRuns.contains(currentRunId);
  bool get preparing => _worktreePreparations.containsKey(currentRunId);

  HarnessWorktree? worktreeFor(String profileId, {int? runId}) =>
      _worktrees[runId ?? currentRunId]?[profileId];

  void adoptRun(int newRunId) {
    if (preparing || cleaning || merging) return;
    final oldRunId = currentRunId;
    if (oldRunId != null && oldRunId != newRunId) {
      final entries = _worktrees.remove(oldRunId);
      if (entries != null) {
        _worktrees[newRunId] = entries;
      }
    }
    currentRunId = newRunId;
  }

  Future<String?> dirtyMainRepoWarning(String? workspaceUri) =>
      _git.dirtyMainRepoWarning(workspaceUri);

  void reset() {
    final runId = currentRunId;
    if (runId != null && (_worktrees.containsKey(runId) || preparing)) {
      unawaited(_cleanupWorktreeRun(runId));
    }
    currentRunId = null;
  }

  Future<void> prepare(
    int runId,
    List<HarnessSlice> runnable,
    bool Function() stale, {
    required String? workspaceUri,
    required void Function(String) reportFailure,
    bool detached = false,
  }) async {
    final preparation = _prepareWorktrees(
      runId,
      runnable,
      stale,
      workspaceUri,
      reportFailure,
      detached: detached,
    );
    _worktreePreparations[runId] = preparation;
    try {
      await preparation;
    } finally {
      _worktreePreparations.remove(runId);
    }
  }

  Future<void> _prepareWorktrees(
    int runId,
    List<HarnessSlice> runnable,
    bool Function() stale,
    String? workspaceUri,
    void Function(String) reportFailure, {
    bool detached = false,
  }) async {
    void fail(HarnessSlice slice, String error) {
      reportFailure('${slice.accountLabel}: $error');
      if (detached) return;
      updateSlice(
        slice.profileId,
        (s) => s.copyWith(
          status: HarnessNodeRunStatus.failed,
          error: error,
          finishedAt: DateTime.now(),
        ),
      );
    }

    final String repo;
    try {
      repo = await _git.resolveGitTopLevel(workspaceUri);
    } catch (e) {
      for (final slice in runnable) {
        if (stale()) return;
        fail(slice, 'Worktree setup failed: $e');
        if (detached) return;
      }
      return;
    }
    for (var i = 0; i < runnable.length; i++) {
      if (stale()) return;
      final slice = runnable[i];
      final wt = await _git.createGitWorktree(
        repo,
        runId,
        i + 1,
        slice.profileId,
        detached: detached,
      );
      final path = wt.path;
      final branch = wt.branch;
      if (path != null && (detached || branch != null)) {
        (_worktrees[runId] ??= {})[slice.profileId] = HarnessWorktree(
          repo: repo,
          path: path,
          branch: branch ?? '',
          baseCommit: wt.baseCommit ?? '',
          baseBranch: wt.baseBranch,
          detached: detached,
        );
        if (stale()) {
          if (!isDisposed()) notify();
          return;
        }
        updateSlice(
          slice.profileId,
          (s) => detached
              ? s.copyWith(worktreePath: path)
              : s.copyWith(worktreePath: path, worktreeBranch: branch),
        );
      } else if (!stale()) {
        fail(slice, 'git worktree add failed: ${wt.error}');
      }
    }
  }

  Future<String?> collectDiffStat(
    String path, {
    int? runId,
    String? profileId,
  }) {
    final entries = _worktrees[runId ?? currentRunId];
    String? baseCommit;
    if (entries != null) {
      if (profileId != null) {
        baseCommit = entries[profileId]?.baseCommit;
      } else {
        for (final wt in entries.values) {
          if (wt.path == path) {
            baseCommit = wt.baseCommit;
            break;
          }
        }
      }
    }
    return _git.collectWorktreeDiffStat(path, baseCommit);
  }

  Future<({bool ok, String message})> mergeWorktreeSlice(
    String profileId,
    HarnessSlice? slice, {
    required bool isRunning,
  }) async {
    final runId = currentRunId;
    final wtPath = slice?.worktreePath;
    final branch = slice?.worktreeBranch;
    final worktree = _worktrees[runId]?[profileId];
    if (isDisposed() ||
        runId == null ||
        slice == null ||
        wtPath == null ||
        branch == null ||
        worktree == null ||
        worktree.detached ||
        worktree.removed ||
        isRunning ||
        _cleaningWorktreeRuns.contains(runId) ||
        !_mergingWorktreeRuns.add(runId)) {
      return (ok: false, message: 'No git worktree found for this node.');
    }
    final repoRoot = worktree.repo;
    try {
      final mergeHead = await _gitRunner([
        '-C',
        repoRoot,
        'rev-parse',
        '-q',
        '--verify',
        'MERGE_HEAD',
      ]);
      if (mergeHead.exitCode == 0) {
        return (
          ok: false,
          message:
              'Merge refused: repository already has an unfinished merge (MERGE_HEAD). Resolve or abort it first.',
        );
      }
      if (mergeHead.exitCode != 1) {
        final err = mergeHead.stderr.trim();
        return (
          ok: false,
          message:
              'Merge refused: failed to check MERGE_HEAD${err.isNotEmpty ? ': $err' : '.'}',
        );
      }
      final currentBranch = await _git.readCurrentBranch(repoRoot);
      if (currentBranch.exitCode != 0 && currentBranch.exitCode != 1) {
        return (
          ok: false,
          message:
              'Merge refused: could not determine current branch: ${currentBranch.stderr.trim()}',
        );
      }
      final trimmedCurrent = currentBranch.stdout.trim();
      final branchNow = currentBranch.exitCode == 0 && trimmedCurrent.isNotEmpty
          ? trimmedCurrent
          : null;
      if (branchNow != worktree.baseBranch) {
        final expected = worktree.baseBranch ?? 'detached HEAD';
        final actual = branchNow ?? 'detached HEAD';
        return (
          ok: false,
          message:
              'Merge refused: repository is on "$actual", expected original branch "$expected".',
        );
      }
      if (worktree.baseBranch == null) {
        final headNow = await _gitRunner(['-C', repoRoot, 'rev-parse', 'HEAD']);
        if (headNow.exitCode != 0 || headNow.stdout.trim().isEmpty) {
          return (
            ok: false,
            message:
                'Merge refused: could not determine current HEAD: ${headNow.stderr.trim()}',
          );
        }
        final actualHead = headNow.stdout.trim();
        if (worktree.baseCommit.isEmpty || actualHead != worktree.baseCommit) {
          return (
            ok: false,
            message:
                'Merge refused: detached HEAD moved from "${worktree.baseCommit}" to "$actualHead".',
          );
        }
      }
      final mainStatus = await _gitRunner([
        '-C',
        repoRoot,
        'status',
        '--porcelain',
      ]);
      if (mainStatus.exitCode != 0) {
        return (
          ok: false,
          message:
              'Merge refused: git status failed in repository: ${mainStatus.stderr.trim()}',
        );
      }
      if (mainStatus.stdout.trim().isNotEmpty) {
        return (
          ok: false,
          message:
              'Merge refused: main repository has uncommitted changes. Commit or stash them before merging.',
        );
      }
      final st = await _gitRunner(['-C', wtPath, 'status', '--porcelain']);
      if (st.exitCode != 0) {
        return (
          ok: false,
          message: 'git status failed in worktree: ${st.stderr.trim()}',
        );
      }
      if (st.stdout.trim().isNotEmpty) {
        final add = await _gitRunner(['-C', wtPath, 'add', '-A']);
        if (add.exitCode != 0) {
          return (
            ok: false,
            message: 'git add in worktree failed: ${add.stderr.trim()}',
          );
        }
        final commit = await _gitRunner([
          '-C',
          wtPath,
          'commit',
          '-m',
          'Cluster slice: ${slice.title}',
        ]);
        if (commit.exitCode != 0) {
          return (
            ok: false,
            message: 'Commit in worktree failed: ${commit.stderr.trim()}',
          );
        }
      }
      final merge = await _gitRunner([
        '-C',
        repoRoot,
        'merge',
        '--no-edit',
        branch,
      ]);
      if (merge.exitCode != 0) {
        final rawReason = merge.stderr.trim().isNotEmpty
            ? merge.stderr.trim()
            : merge.stdout.trim();
        final inMerge = await _gitRunner([
          '-C',
          repoRoot,
          'rev-parse',
          '-q',
          '--verify',
          'MERGE_HEAD',
        ]);
        final String rollbackNote;
        if (inMerge.exitCode == 1) {
          rollbackNote = 'Merge did not start; repository was not modified.';
        } else {
          final abort = await _gitRunner(['-C', repoRoot, 'merge', '--abort']);
          if (abort.exitCode != 0) {
            final reset = await _gitRunner(['-C', repoRoot, 'reset', '--merge']);
            if (reset.exitCode != 0) {
              final abortErr = abort.stderr.trim();
              final resetErr = reset.stderr.trim();
              rollbackNote =
                  'Failed to automatically abort merge (merge --abort: $abortErr; reset --merge: $resetErr). Clean up manually.';
            } else {
              rollbackNote =
                  'Merge aborted via git reset --merge and repository restored.';
            }
          } else {
            rollbackNote = 'Merge aborted and repository restored.';
          }
        }
        return (
          ok: false,
          message: 'Merge failed: $rawReason. $rollbackNote',
        );
      }
      if (!isDisposed() && runId == currentRunId) {
        updateSlice(profileId, (s) => s.copyWith(worktreeMerged: true));
        unawaited(refreshActiveDiffs());
      }
      return (ok: true, message: 'Merged $branch into repository.');
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_MERGE', e);
      return (ok: false, message: e.toString());
    } finally {
      _mergingWorktreeRuns.remove(runId);
    }
  }

  Future<void> cleanupWorktrees({
    required bool force,
    required bool protectActiveRun,
  }) async {
    if (isDisposed()) return;
    final runs = {..._worktrees.keys, ..._worktreePreparations.keys};
    await Future.wait([
      for (final runId in runs)
        if (!(runId == currentRunId && protectActiveRun))
          _cleanupWorktreeRun(runId, force: force),
    ]);
  }

  Future<void> _cleanupWorktreeRun(int runId, {bool force = false}) async {
    if (_mergingWorktreeRuns.contains(runId) ||
        !_cleaningWorktreeRuns.add(runId)) {
      return;
    }
    try {
      final preparation = _worktreePreparations[runId];
      if (preparation != null) await preparation;
      final entries = _worktrees[runId];
      if (entries == null) return;
      for (final entry in entries.entries.toList()) {
        final profileId = entry.key;
        final wt = entry.value;
        try {
          if (!force) {
            if (!wt.removed) {
              final status = await _gitRunner([
                '-C',
                wt.path,
                'status',
                '--porcelain',
              ]);
              if (status.exitCode != 0) {
                throw StateError(
                  'Keeping ${wt.path}: git status failed: ${status.stderr.trim()}',
                );
              }
              if (status.stdout.trim().isNotEmpty) {
                throw StateError(
                  'Keeping ${wt.path}: worktree has uncommitted changes',
                );
              }
            }
            if (!wt.detached) {
              final branchRef = 'refs/heads/${wt.branch}';
              // A worktree may have checked out another branch or a detached HEAD.
              for (final (dir, source, target) in [
                (wt.repo, branchRef, 'HEAD'),
                if (!wt.removed) (wt.path, 'HEAD', branchRef),
              ]) {
                final merged = await _gitRunner([
                  '-C',
                  dir,
                  'merge-base',
                  '--is-ancestor',
                  source,
                  target,
                ]);
                if (merged.exitCode != 0) {
                  final reason = merged.exitCode == 1
                      ? '$source is not merged into $target in $dir'
                      : 'git merge-base failed in $dir: ${merged.stderr.trim()}';
                  throw StateError(
                    'Skipping cleanup of ${wt.branch} at ${wt.path}: $reason',
                  );
                }
              }
            }
          }
          if (!wt.removed) {
            final result = await _gitRunner([
              '-C',
              wt.repo,
              'worktree',
              'remove',
              if (force) '--force',
              wt.path,
            ]);
            if (result.exitCode != 0) {
              throw StateError(
                'git worktree remove failed for ${wt.path}: ${result.stderr.trim()}',
              );
            }
            entries[profileId] = wt.copyWith(removed: true);
            if (runId == currentRunId) {
              updateSlice(
                profileId,
                (s) => s.copyWith(clearWorktreePath: true),
              );
            }
          }
          try {
            if (!wt.detached) {
              final deleteFlag = force ? '-D' : '-d';
              final result = await _gitRunner([
                '-C',
                wt.repo,
                'branch',
                deleteFlag,
                wt.branch,
              ]);
              if (result.exitCode != 0) {
                throw StateError(
                  'git branch $deleteFlag failed for ${wt.branch}: ${result.stderr.trim()}',
                );
              }
            }
            entries.remove(profileId);
            if (runId == currentRunId && !wt.detached) {
              updateSlice(
                profileId,
                (s) => s.copyWith(clearWorktreeBranch: true),
              );
            }
          } finally {
            _git.removeEmptyTempRoot(wt.path);
          }
        } catch (e) {
          reportCaughtError('HARNESS_WORKTREE_CLEANUP', e);
        }
      }
      if (entries.isEmpty) _worktrees.remove(runId);
    } finally {
      _cleaningWorktreeRuns.remove(runId);
      if (!isDisposed()) notify();
    }
  }
}
