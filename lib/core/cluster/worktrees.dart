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

const kClusterWorktreeBranchPrefix = 'repultion/cluster-';

class HarnessWorktree {
  const HarnessWorktree({
    required this.repo,
    required this.path,
    required this.branch,
    this.baseCommit = '',
    this.baseBranch,
    this.removed = false,
    this.detached = false,
    this.merged = false,
  });

  final String repo;
  final String path;
  final String branch;
  final String baseCommit;
  final String? baseBranch;
  final bool removed;
  final bool detached;
  final bool merged;

  HarnessWorktree copyWith({
    String? path,
    bool? removed,
    bool? detached,
    bool? merged,
  }) => HarnessWorktree(
    repo: repo,
    path: path ?? this.path,
    branch: branch,
    baseCommit: baseCommit,
    baseBranch: baseBranch,
    removed: removed ?? this.removed,
    detached: detached ?? this.detached,
    merged: merged ?? this.merged,
  );

  Map<String, dynamic> toRegistryJson({
    required int runId,
    required String profileId,
  }) => {
    'runId': runId,
    'profileId': profileId,
    'repoRoot': repo,
    'path': path,
    'branch': branch,
    'baseCommit': baseCommit,
    if (baseBranch != null) 'baseBranch': baseBranch,
    if (detached) 'detached': true,
    if (removed) 'removed': true,
    if (merged) 'merged': true,
  };

  static ({int runId, String profileId, HarnessWorktree worktree})?
  fromRegistryJson(Map<String, dynamic> json) {
    final rawRunId = json['runId'];
    final runId = rawRunId is num
        ? rawRunId.toInt()
        : int.tryParse(rawRunId?.toString() ?? '');
    final profileId = json['profileId']?.toString().trim() ?? '';
    final repo = json['repoRoot']?.toString().trim() ?? '';
    final path = json['path']?.toString().trim() ?? '';
    final branch = json['branch']?.toString().trim() ?? '';
    final detached = json['detached'] == true;
    if (runId == null ||
        runId <= 0 ||
        profileId.isEmpty ||
        repo.isEmpty ||
        path.isEmpty ||
        (!detached && !branch.startsWith(kClusterWorktreeBranchPrefix))) {
      return null;
    }
    return (
      runId: runId,
      profileId: profileId,
      worktree: HarnessWorktree(
        repo: repo,
        path: path,
        branch: branch,
        baseCommit: json['baseCommit']?.toString() ?? '',
        baseBranch: json['baseBranch']?.toString(),
        removed: json['removed'] == true,
        detached: detached,
        merged: json['merged'] == true,
      ),
    );
  }
}

class TrackedWorktree {
  const TrackedWorktree({
    required this.runId,
    required this.profileId,
    required this.worktree,
  });

  final int runId;
  final String profileId;
  final HarnessWorktree worktree;
}

class WorktreeCleanupResult {
  const WorktreeCleanupResult({
    this.removed = 0,
    this.kept = 0,
    this.failed = const [],
  });

  final int removed;
  final int kept;
  final List<String> failed;

  String get summary {
    if (removed == 0 && kept == 0 && failed.isEmpty) {
      return 'No worktrees to clean.';
    }
    final parts = <String>[
      if (removed > 0) 'Cleaned $removed worktree${removed == 1 ? '' : 's'}',
      if (kept > 0) 'kept $kept',
      if (failed.isNotEmpty) 'failed ${failed.length} (${failed.first})',
    ];
    return '${parts.join(', ')}.';
  }
}

List<({String path, String? branch, bool detached, bool prunable})>
parseWorktreeListPorcelain(String stdout) {
  final result = <({String path, String? branch, bool detached, bool prunable})>[];
  String? path;
  String? branch;
  var detached = false;
  var prunable = false;

  void flush() {
    if (path != null && path!.isNotEmpty) {
      result.add((
        path: path!,
        branch: branch,
        detached: detached,
        prunable: prunable,
      ));
    }
    path = null;
    branch = null;
    detached = false;
    prunable = false;
  }

  for (final rawLine in stdout.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      flush();
      continue;
    }
    if (line.startsWith('worktree ')) {
      flush();
      path = line.substring('worktree '.length).trim();
    } else if (line.startsWith('branch ')) {
      final ref = line.substring('branch '.length).trim();
      branch = ref.startsWith('refs/heads/')
          ? ref.substring('refs/heads/'.length)
          : ref;
    } else if (line == 'detached') {
      detached = true;
    } else if (line == 'prunable' || line.startsWith('prunable ')) {
      prunable = true;
    }
  }
  flush();
  return result;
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

  Future<({int exitCode, String stdout, String stderr})> listWorktrees(
    String repoRoot,
  ) => _gitRunner(['-C', repoRoot, 'worktree', 'list', '--porcelain']);

  Future<({int exitCode, String stdout, String stderr})> pruneWorktrees(
    String repoRoot,
  ) => _gitRunner(['-C', repoRoot, 'worktree', 'prune']);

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
    final branch = detached
        ? null
        : '$kClusterWorktreeBranchPrefix$runId-$index-$stamp';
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
    if (!p.equals(
      _canonicalTempParent(root.parent),
      _canonicalTempParent(Directory.systemTemp),
    )) {
      return;
    }
    _deleteEmptyTempRootSync(root);
  }

  static String _canonicalTempParent(Directory dir) {
    String path;
    try {
      path = dir.resolveSymbolicLinksSync();
    } on FileSystemException {
      path = dir.path;
    }
    return p.normalize(stripWindowsVerbatimPrefix(path));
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
