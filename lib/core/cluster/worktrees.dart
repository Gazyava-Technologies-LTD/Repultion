import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';
import '../models.dart';
import '../services/git_process.dart';

typedef GitCommandRunner =
    Future<({int exitCode, String stdout, String stderr})> Function(
      List<String> args,
    );

class HarnessWorktree {
  const HarnessWorktree({
    required this.repo,
    required this.path,
    required this.branch,
    this.baseCommit = '',
    this.baseBranch,
    this.removed = false,
    this.detached = false,
  });

  final String repo;
  final String path;
  final String branch;
  final String baseCommit;
  final String? baseBranch;
  final bool removed;
  final bool detached;

  HarnessWorktree copyWith({bool? removed}) => HarnessWorktree(
    repo: repo,
    path: path,
    branch: branch,
    baseCommit: baseCommit,
    baseBranch: baseBranch,
    removed: removed ?? this.removed,
    detached: detached,
  );
}

Future<({int exitCode, String stdout, String stderr})> defaultGitRunner(
  List<String> args,
) async {
  var workDir = Directory.current.path;
  var command = args;
  if (args.length >= 2 && args[0] == '-C') {
    workDir = args[1];
    command = args.sublist(2);
  }
  final res = await runGitProcess(command, workingDirectory: workDir);
  return (exitCode: res.exitCode, stdout: res.stdout, stderr: res.stderr);
}

Future<String?> collectWorktreeDiffStat(
  String worktreePath, [
  String? baseCommit,
  GitCommandRunner gitRunner = defaultGitRunner,
]) =>
    GitWorktrees(gitRunner).collectWorktreeDiffStat(worktreePath, baseCommit);

class GitWorktrees {
  GitWorktrees(this._gitRunner);

  final GitCommandRunner _gitRunner;
  Future<String> resolveGitTopLevel(String? wsUri) async {
    if (wsUri == null || wsUri.isEmpty) {
      throw StateError('Worktrees mode requires an active Git workspace.');
    }
    final fsPath = fileUriToPath(wsUri);
    if (fsPath.isEmpty) {
      throw StateError('Worktrees mode requires a local Git workspace.');
    }
    final res = await _gitRunner([
      '-C',
      fsPath,
      'rev-parse',
      '--show-toplevel',
    ]);
    if (res.exitCode != 0 || res.stdout.trim().isEmpty) {
      throw StateError(
        'git rev-parse failed for $fsPath: ${res.stderr.trim()}',
      );
    }
    return res.stdout.trim();
  }

  Future<({int exitCode, String stdout, String stderr})> readCurrentBranch(
    String repoRoot,
  ) => _gitRunner([
    '-C',
    repoRoot,
    'symbolic-ref',
    '--quiet',
    '--short',
    'HEAD',
  ]);

  Future<String?> dirtyMainRepoWarning(String? wsUri) async {
    final String repo;
    try {
      repo = await resolveGitTopLevel(wsUri);
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_DIRTY_CHECK', e, null, 'DEBUG');
      return null;
    }
    try {
      final st = await _gitRunner(['-C', repo, 'status', '--porcelain']);
      if (st.exitCode != 0) {
        final detail = st.stderr.trim().isNotEmpty
            ? st.stderr.trim()
            : 'exit code ${st.exitCode}';
        reportCaughtError(
          'HARNESS_WORKTREE_DIRTY_CHECK',
          StateError('git status --porcelain failed in $repo: $detail'),
        );
        return 'Could not verify repository status before creating worktrees ($detail). Worktrees branch from HEAD and may miss uncommitted changes.';
      }
      final dirty = st.stdout.trimRight();
      if (dirty.isEmpty) return null;
      final lines = dirty.split('\n');
      final preview = lines.take(5).join('\n');
      final suffix = lines.length > 5 ? '\n…and ${lines.length - 5} more' : '';
      return 'Main repository has uncommitted changes. Worktrees branch from HEAD and will not include them, which can cause merge conflicts.\n$preview$suffix';
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_DIRTY_CHECK', e);
      return 'Could not verify repository status before creating worktrees: $e. Worktrees branch from HEAD and may miss uncommitted changes.';
    }
  }

  Future<
    ({
      String? path,
      String? branch,
      String? baseCommit,
      String? baseBranch,
      String? error,
    })
  >
  createGitWorktree(
    String repoRoot,
    int runId,
    int index,
    String profileId, {
    bool detached = false,
  }) async {
    final safeId = profileId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final branch = detached ? null : 'repultion/cluster-$runId-$index-$stamp';
    final String baseCommit;
    final String? baseBranch;
    try {
      final head = await _gitRunner(['-C', repoRoot, 'rev-parse', 'HEAD']);
      if (head.exitCode != 0 || head.stdout.trim().isEmpty) {
        return (
          path: null,
          branch: null,
          baseCommit: null,
          baseBranch: null,
          error: head.stderr.trim().isNotEmpty
              ? head.stderr.trim()
              : 'git rev-parse HEAD failed',
        );
      }
      baseCommit = head.stdout.trim();
      if (detached) {
        baseBranch = null;
      } else {
        final branchRes = await readCurrentBranch(repoRoot);
        if (branchRes.exitCode != 0 && branchRes.exitCode != 1) {
          return (
            path: null,
            branch: null,
            baseCommit: null,
            baseBranch: null,
            error: branchRes.stderr.trim().isNotEmpty
                ? branchRes.stderr.trim()
                : 'git symbolic-ref HEAD failed',
          );
        }
        final trimmedBranch = branchRes.stdout.trim();
        baseBranch = branchRes.exitCode == 0 && trimmedBranch.isNotEmpty
            ? trimmedBranch
            : null;
      }
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_BASE', e);
      return (
        path: null,
        branch: null,
        baseCommit: null,
        baseBranch: null,
        error: e.toString(),
      );
    }

    final Directory wtRoot;
    try {
      wtRoot = await Directory.systemTemp.createTemp('repultion_wt_');
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_DIR', e);
      return (
        path: null,
        branch: null,
        baseCommit: null,
        baseBranch: null,
        error: e.toString(),
      );
    }
    final wtPath = p.join(
      wtRoot.path,
      'r${runId}_n${index}_${pid}_${stamp}_$safeId',
    );
    try {
      final addArgs = detached
          ? ['-C', repoRoot, 'worktree', 'add', '--detach', wtPath, baseCommit]
          : ['-C', repoRoot, 'worktree', 'add', '-b', branch!, wtPath, baseCommit];
      final res = await _gitRunner(addArgs);
      if (res.exitCode == 0) {
        return (
          path: wtPath,
          branch: branch,
          baseCommit: baseCommit,
          baseBranch: baseBranch,
          error: null,
        );
      }
      _deleteEmptyTempRootSync(wtRoot);
      return (
        path: null,
        branch: null,
        baseCommit: null,
        baseBranch: null,
        error: res.stderr.trim().isNotEmpty
            ? res.stderr.trim()
            : 'git worktree add failed',
      );
    } catch (e) {
      _deleteEmptyTempRootSync(wtRoot);
      reportCaughtError('HARNESS_WORKTREE_ADD', e);
      return (
        path: null,
        branch: null,
        baseCommit: null,
        baseBranch: null,
        error: e.toString(),
      );
    }
  }

  void removeEmptyTempRoot(String wtPath) {
    final root = Directory(wtPath).parent;
    if (!p.basename(root.path).startsWith('repultion_wt_')) return;
    if (p.normalize(root.parent.path) !=
        p.normalize(Directory.systemTemp.path)) {
      return;
    }
    _deleteEmptyTempRootSync(root);
  }

  void _deleteEmptyTempRootSync(Directory root) {
    try {
      if (FileSystemEntity.typeSync(root.path, followLinks: false) ==
              FileSystemEntityType.directory &&
          root.listSync(followLinks: false).isEmpty) {
        root.deleteSync();
      }
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_DIR_CLEANUP', e, null, 'DEBUG');
    }
  }

  Future<String?> collectWorktreeDiffStat(
    String wtPath, [
    String? baseCommit,
  ]) async {
    try {
      final parts = <String>[];
      final base = baseCommit?.trim() ?? '';
      if (base.isNotEmpty) {
        final committedDiff = await _gitRunner([
          '-C',
          wtPath,
          'diff',
          '--stat',
          '$base...HEAD',
        ]);
        if (committedDiff.exitCode == 0 &&
            committedDiff.stdout.trim().isNotEmpty) {
          parts.add(committedDiff.stdout.trim());
        }
        final log = await _gitRunner([
          '-C',
          wtPath,
          'log',
          '--oneline',
          '$base..HEAD',
        ]);
        if (log.exitCode == 0 && log.stdout.trim().isNotEmpty) {
          parts.add(log.stdout.trim());
        }
      }
      final status = await _gitRunner(['-C', wtPath, 'status', '--short']);
      final diff = await _gitRunner(['-C', wtPath, 'diff', '--stat']);
      if (status.exitCode == 0 && status.stdout.trim().isNotEmpty) {
        parts.add(status.stdout.trim());
      }
      if (diff.exitCode == 0 && diff.stdout.trim().isNotEmpty) {
        parts.add(diff.stdout.trim());
      }
      return parts.isEmpty ? null : parts.join('\n');
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_DIFF', e, null, 'DEBUG');
      return null;
    }
  }
}
