import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';
import '../models.dart';

typedef GitCommandRunner =
    Future<({int exitCode, String stdout, String stderr})> Function(
      List<String> args,
    );

Future<({int exitCode, String stdout, String stderr})> defaultGitRunner(
  List<String> args,
) async {
  final res = await Process.run('git', args);
  return (
    exitCode: res.exitCode,
    stdout: res.stdout?.toString() ?? '',
    stderr: res.stderr?.toString() ?? '',
  );
}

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

  Future<({String? path, String? branch, String? error})> createGitWorktree(
    String repoRoot,
    int runId,
    int index,
    String profileId,
  ) async {
    final safeId = profileId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final branch = 'repultion/cluster-$runId-$index-$stamp';
    final wtRoot = Directory(
      p.join(Directory.systemTemp.path, 'repultion_worktrees'),
    );
    try {
      if (!wtRoot.existsSync()) {
        wtRoot.createSync(recursive: true);
      }
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_DIR', e);
      return (path: null, branch: null, error: e.toString());
    }
    final wtPath = p.join(
      wtRoot.path,
      'r${runId}_n${index}_${pid}_${stamp}_$safeId',
    );
    try {
      final res = await _gitRunner([
        '-C',
        repoRoot,
        'worktree',
        'add',
        '-b',
        branch,
        wtPath,
        'HEAD',
      ]);
      if (res.exitCode == 0) {
        return (path: wtPath, branch: branch, error: null);
      }
      return (
        path: null,
        branch: null,
        error: res.stderr.trim().isNotEmpty
            ? res.stderr.trim()
            : 'git worktree add failed',
      );
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_ADD', e);
      return (path: null, branch: null, error: e.toString());
    }
  }

  Future<String?> collectWorktreeDiffStat(String wtPath) async {
    try {
      final status = await _gitRunner(['-C', wtPath, 'status', '--short']);
      final diff = await _gitRunner(['-C', wtPath, 'diff', '--stat']);
      final parts = <String>[
        if (status.exitCode == 0 && status.stdout.trim().isNotEmpty)
          status.stdout.trim(),
        if (diff.exitCode == 0 && diff.stdout.trim().isNotEmpty)
          diff.stdout.trim(),
      ];
      return parts.isEmpty ? null : parts.join('\n');
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_DIFF', e, null, 'DEBUG');
      return null;
    }
  }
}
