import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../diag_reporter.dart';
import '../models.dart';

import 'history.dart';
import 'models.dart';
import 'worktrees.dart';

class _KeepWorktreeException implements Exception {
  const _KeepWorktreeException(this.message);
  final String message;

  @override
  String toString() => message;
}

class RunWorktrees {
  RunWorktrees(
    this._gitRunner, {
    required this.updateSlice,
    required this.isDisposed,
    required this.notify,
    required this.refreshActiveDiffs,
    this.logFilePath,
    this.releaseWorker,
    this.cleanupRetryDelays = const [
      Duration(milliseconds: 200),
      Duration(milliseconds: 500),
      Duration(milliseconds: 1000),
    ],
    this.onRunIdRestored,
  });

  static final _transientLockError = RegExp(
    r'permission denied|access is denied|being used by another process|'
    r'ebusy|device or resource busy|directory not empty|'
    r'resource temporarily unavailable|unlink of file|failed to delete|'
    r'failed to remove',
    caseSensitive: false,
  );
  static final _clusterBranchRunIdRe = RegExp(r'^repultion/cluster-(\d+)-');
  static final _windowsDrivePrefixRe = RegExp(r'^[A-Za-z]:');

  static String _canonicalPath(
    String rawPath, {
    bool simulateResolveFailure = false,
  }) {
    String path;
    var resolved = false;
    try {
      if (simulateResolveFailure) {
        throw FileSystemException('Simulated failure', rawPath);
      }
      path = File(rawPath).resolveSymbolicLinksSync();
      resolved = true;
    } on FileSystemException {
      path = p.normalize(rawPath);
    }
    path = stripWindowsVerbatimPrefix(p.normalize(path));
    path = p.normalize(path);
    if (_windowsDrivePrefixRe.hasMatch(path)) {
      path = resolved
          ? '${path[0].toLowerCase()}${path.substring(1)}'
          : path.toLowerCase();
    }
    return path;
  }

  @visibleForTesting
  static String canonicalizePathForTest(
    String rawPath, {
    bool simulateResolveFailure = false,
  }) => _canonicalPath(
    rawPath,
    simulateResolveFailure: simulateResolveFailure,
  );

  final GitCommandRunner _gitRunner;
  final void Function(String, HarnessSlice Function(HarnessSlice)) updateSlice;
  final bool Function() isDisposed;
  final VoidCallback notify;
  final Future<void> Function() refreshActiveDiffs;
  final String? Function()? logFilePath;
  final FutureOr<bool> Function(String profileId)? releaseWorker;
  final List<Duration> cleanupRetryDelays;
  final void Function(int runId)? onRunIdRestored;

  int? currentRunId;
  int _mutationEpoch = 0;
  final _worktrees = <int, Map<String, HarnessWorktree>>{};
  final _worktreePreparations = <int, Future<void>>{};
  final _cleaningWorktreeRuns = <int>{};
  final _mergingWorktreeRuns = <int>{};
  Future<void>? _registryWriteQueue;
  Future<void>? _reconcileInFlight;
  late final _git = GitWorktrees(_gitRunner);

  bool get hasRegistryFile => _resolveRegistryFile() != null;

  bool get hasActiveWorktrees =>
      _worktrees.isNotEmpty || _worktreePreparations.isNotEmpty;

  bool get merging => _mergingWorktreeRuns.isNotEmpty;
  bool get cleaning => _cleaningWorktreeRuns.isNotEmpty;
  bool isCleaningRun(int? runId) =>
      runId != null && _cleaningWorktreeRuns.contains(runId);
  bool get preparing => _worktreePreparations.containsKey(currentRunId);

  List<TrackedWorktree> get knownWorktrees {
    final entries = <TrackedWorktree>[];
    final runIds = _worktrees.keys.toList()..sort((a, b) => b.compareTo(a));
    for (final runId in runIds) {
      final byProfile = _worktrees[runId]!;
      final profileIds = byProfile.keys.toList()..sort();
      for (final profileId in profileIds) {
        entries.add(
          TrackedWorktree(
            runId: runId,
            profileId: profileId,
            worktree: byProfile[profileId]!,
          ),
        );
      }
    }
    return entries;
  }

  List<TrackedWorktree> get unmergedWorktrees => knownWorktrees
      .where((e) => !e.worktree.detached && !e.worktree.removed && !e.worktree.merged)
      .toList();

  bool hasUnmergedForRun(int? runId) =>
      runId != null &&
      (_worktrees[runId]?.values.any(
            (wt) => !wt.detached && !wt.removed && !wt.merged,
          ) ??
          false);

  HarnessWorktree? worktreeFor(String profileId, {int? runId}) =>
      _worktrees[runId ?? currentRunId]?[profileId];

  File? _resolveRegistryFile() {
    final logPath = logFilePath?.call();
    if (logPath == null || logPath.isEmpty) return null;
    try {
      final configDir = File(logPath).parent.parent;
      return File(p.join(configDir.path, 'cluster_worktrees.json'));
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_REGISTRY_PATH', e, null, 'DEBUG');
      return null;
    }
  }

  void loadRegistry() {
    final file = _resolveRegistryFile();
    if (file == null || !file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! List) {
        reportCaughtError(
          'HARNESS_WORKTREE_REGISTRY_LOAD',
          FormatException('Expected JSON array in ${file.path}'),
        );
        backupCorruptFileSync(file, 'HARNESS_WORKTREE_REGISTRY_BACKUP');
        return;
      }
      var maxRunId = 0;
      for (var i = 0; i < decoded.length; i++) {
        final item = decoded[i];
        if (item is! Map<String, dynamic>) {
          reportCaughtError(
            'HARNESS_WORKTREE_REGISTRY_LOAD',
            FormatException(
              'Skipping non-object worktree entry at index $i in ${file.path}',
            ),
          );
          continue;
        }
        final parsed = HarnessWorktree.fromRegistryJson(item);
        if (parsed == null) {
          reportCaughtError(
            'HARNESS_WORKTREE_REGISTRY_LOAD',
            FormatException(
              'Skipping malformed worktree entry at index $i in ${file.path}',
            ),
          );
          continue;
        }
        final map = _worktrees[parsed.runId] ??= {};
        map.putIfAbsent(parsed.profileId, () => parsed.worktree);
        if (parsed.runId > maxRunId) maxRunId = parsed.runId;
      }
      if (maxRunId > 0) {
        onRunIdRestored?.call(maxRunId);
      }
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_REGISTRY_LOAD', e);
      backupCorruptFileSync(file, 'HARNESS_WORKTREE_REGISTRY_BACKUP');
    }
  }

  Future<void> saveRegistry() {
    final file = _resolveRegistryFile();
    if (file == null) return Future<void>.value();
    final snapshot = [
      for (final entry in knownWorktrees)
        entry.worktree.toRegistryJson(
          runId: entry.runId,
          profileId: entry.profileId,
        ),
    ];
    final encoded = jsonEncode(snapshot);
    final previous = _registryWriteQueue;
    final next = previous == null
        ? _writeRegistryAtomic(file, encoded)
        : previous.then((_) => _writeRegistryAtomic(file, encoded));
    _registryWriteQueue = next;
    return next.whenComplete(() {
      if (identical(_registryWriteQueue, next)) _registryWriteQueue = null;
    });
  }

  Future<void> _writeRegistryAtomic(File file, String encoded) async {
    try {
      await writeFileAtomically(file, encoded);
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_REGISTRY_SAVE', e);
    }
  }

  Future<void> reconcile({String? workspaceUri}) {
    final inFlight = _reconcileInFlight;
    if (inFlight != null) return inFlight;
    late final Future<void> current;
    current = _reconcileImpl(workspaceUri: workspaceUri).whenComplete(() {
      if (identical(_reconcileInFlight, current)) {
        _reconcileInFlight = null;
      }
    });
    _reconcileInFlight = current;
    return current;
  }

  Future<void> _reconcileImpl({String? workspaceUri}) async {
    if (isDisposed()) return;
    final reposByCanonical = <String, String>{};
    void addRepo(String repo) {
      if (repo.isEmpty) return;
      reposByCanonical.putIfAbsent(_canonicalPath(repo), () => repo);
    }

    for (final map in _worktrees.values) {
      for (final wt in map.values) {
        addRepo(wt.repo);
      }
    }
    if (workspaceUri != null && workspaceUri.isNotEmpty) {
      try {
        final top = await _git.resolveGitTopLevel(workspaceUri);
        addRepo(top);
      } catch (e) {
        reportCaughtError('HARNESS_WORKTREE_RECONCILE_REPO', e, null, 'DEBUG');
      }
    }
    if (reposByCanonical.isEmpty) return;

    var changed = false;
    var maxRunId = _worktrees.keys.fold<int>(
      0,
      (maxId, id) => id > maxId ? id : maxId,
    );

    var staleEpoch = false;
    for (final repoEntry in reposByCanonical.entries) {
      if (isDisposed()) return;
      final canonRepoRoot = repoEntry.key;
      final repoRoot = repoEntry.value;
      final epoch = _mutationEpoch;
      try {
        final listRes = await _git.listWorktrees(repoRoot);
        if (isDisposed()) return;
        if (_mutationEpoch != epoch) {
          // A concurrent prepare/discard/cleanup/merge mutated _worktrees while
          // awaiting listWorktrees; skip applying this stale snapshot.
          staleEpoch = true;
          continue;
        }
        if (listRes.exitCode != 0) {
          reportCaughtError(
            'HARNESS_WORKTREE_RECONCILE',
            StateError(
              'git worktree list --porcelain failed in $repoRoot: ${listRes.stderr.trim()}',
            ),
          );
        } else {
          final parsed = parseWorktreeListPorcelain(listRes.stdout);
          if (parsed.isNotEmpty) {
            final liveByPath = {
              for (final entry in parsed) _canonicalPath(entry.path): entry,
            };
            final liveByBranch = {
              for (final entry in parsed)
                if (!entry.detached &&
                    entry.branch != null &&
                    entry.branch!.isNotEmpty)
                  entry.branch!: entry,
            };
            final trackedPaths = <String>{};
            final trackedBranches = <String>{};

            for (final runId in _worktrees.keys.toList()) {
              final entries = _worktrees[runId];
              if (entries == null) continue;
              final busy =
                  _worktreePreparations.containsKey(runId) ||
                  _mergingWorktreeRuns.contains(runId) ||
                  _cleaningWorktreeRuns.contains(runId);
              for (final profileId in entries.keys.toList()) {
                final wt = entries[profileId]!;
                if (_canonicalPath(wt.repo) != canonRepoRoot) continue;
                final normPath = _canonicalPath(wt.path);
                if (busy || wt.removed) {
                  trackedPaths.add(normPath);
                  if (wt.branch.isNotEmpty) trackedBranches.add(wt.branch);
                  continue;
                }
                final live =
                    liveByPath[normPath] ??
                    (!wt.detached && wt.branch.isNotEmpty
                        ? liveByBranch[wt.branch]
                        : null);
                if (live == null || live.prunable) {
                  entries.remove(profileId);
                  changed = true;
                  _mutationEpoch++;
                  continue;
                }
                final canonLivePath = _canonicalPath(live.path);
                trackedPaths.add(normPath);
                trackedPaths.add(canonLivePath);
                if (wt.branch.isNotEmpty) trackedBranches.add(wt.branch);
                if (live.branch != null && live.branch!.isNotEmpty) {
                  trackedBranches.add(live.branch!);
                }
                final pathChanged = canonLivePath != normPath;
                final becameDetached = !wt.detached && live.detached;
                if (pathChanged || becameDetached) {
                  entries[profileId] = wt.copyWith(
                    path: pathChanged ? live.path : null,
                    detached: becameDetached ? true : null,
                  );
                  changed = true;
                  _mutationEpoch++;
                }
              }
              if (entries.isEmpty) {
                _worktrees.remove(runId);
                _mutationEpoch++;
              }
            }

            for (final block in parsed) {
              final branch = block.branch;
              if (block.prunable ||
                  block.detached ||
                  branch == null ||
                  !branch.startsWith(kClusterWorktreeBranchPrefix)) {
                continue;
              }
              final normPath = _canonicalPath(block.path);
              if (trackedPaths.contains(normPath) ||
                  trackedBranches.contains(branch)) {
                continue;
              }
              final match = _clusterBranchRunIdRe.firstMatch(branch);
              final parsedRunId = int.tryParse(match?.group(1) ?? '');
              if (parsedRunId != null &&
                  (_worktreePreparations.containsKey(parsedRunId) ||
                      _mergingWorktreeRuns.contains(parsedRunId) ||
                      _cleaningWorktreeRuns.contains(parsedRunId))) {
                continue;
              }
              var runId = parsedRunId ?? 0;
              if (runId <= 0) {
                runId = ++maxRunId;
              } else if (runId > maxRunId) {
                maxRunId = runId;
              }
              final baseProfile = p.basename(block.path).trim();
              final profileId = baseProfile.isNotEmpty ? baseProfile : branch;
              final entries = _worktrees[runId] ??= {};
              if (entries.containsKey(profileId)) {
                runId = ++maxRunId;
                (_worktrees[runId] ??= {})[profileId] = HarnessWorktree(
                  repo: repoRoot,
                  path: block.path,
                  branch: branch,
                );
              } else {
                entries[profileId] = HarnessWorktree(
                  repo: repoRoot,
                  path: block.path,
                  branch: branch,
                );
              }
              trackedPaths.add(normPath);
              trackedBranches.add(branch);
              changed = true;
              _mutationEpoch++;
            }
          }
        }
      } catch (e) {
        reportCaughtError('HARNESS_WORKTREE_RECONCILE', e);
      }

      final prePruneEpoch = _mutationEpoch;
      try {
        final pruneRes = await _git.pruneWorktrees(repoRoot);
        if (isDisposed()) return;
        if (_mutationEpoch != prePruneEpoch) {
          staleEpoch = true;
        }
        if (pruneRes.exitCode != 0) {
          reportCaughtError(
            'HARNESS_WORKTREE_PRUNE',
            StateError(
              'git worktree prune failed in $repoRoot: ${pruneRes.stderr.trim()}',
            ),
          );
        }
      } catch (e) {
        reportCaughtError('HARNESS_WORKTREE_PRUNE', e);
      }
    }

    if (!staleEpoch && !isDisposed() && maxRunId > 0) {
      onRunIdRestored?.call(maxRunId);
    }
    if (changed) {
      await saveRegistry();
      if (!isDisposed()) notify();
    }
  }

  void adoptRun(int newRunId) {
    if (preparing || cleaning || merging) return;
    final oldRunId = currentRunId;
    if (oldRunId != null && oldRunId != newRunId) {
      final entries = _worktrees.remove(oldRunId);
      if (entries != null) {
        _worktrees[newRunId] = entries;
        _mutationEpoch++;
        unawaited(saveRegistry());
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
    bool failSliceOnError = true,
  }) async {
    final preparation = _prepareWorktrees(
      runId,
      runnable,
      stale,
      workspaceUri,
      reportFailure,
      detached: detached,
      failSliceOnError: failSliceOnError,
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
    bool failSliceOnError = true,
  }) async {
    void fail(HarnessSlice slice, String error) {
      reportFailure('${slice.accountLabel}: $error');
      if (detached || !failSliceOnError) return;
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
      if (!failSliceOnError) {
        reportCaughtError('HARNESS_SILENT_WORKTREE_FALLBACK', e, null, 'DEBUG');
        return;
      }
      for (final slice in runnable) {
        if (stale()) return;
        fail(slice, 'Worktree setup failed: $e');
        if (detached) return;
      }
      return;
    }
    var added = false;
    for (var i = 0; i < runnable.length; i++) {
      if (stale()) break;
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
        _mutationEpoch++;
        added = true;
        if (stale()) {
          await saveRegistry();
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
    if (added) {
      await saveRegistry();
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
    int? runId,
    required bool isRunning,
    bool Function()? isCancelled,
  }) async {
    if (isDisposed()) {
      return (ok: false, message: 'Cluster controller is disposed.');
    }
    if (isRunning) {
      return (
        ok: false,
        message: 'Cannot merge while a cluster run is active.',
      );
    }
    final targetRunId = runId ?? currentRunId;
    if (targetRunId == null) {
      return (ok: false, message: 'No git worktree found for this node.');
    }
    final entries = _worktrees[targetRunId];
    final worktree = entries?[profileId];
    if (entries == null || worktree == null || worktree.removed) {
      return (ok: false, message: 'No git worktree found for this node.');
    }
    if (worktree.detached) {
      return (
        ok: false,
        message: 'Read-only detached worktrees cannot be merged.',
      );
    }
    if (_cleaningWorktreeRuns.contains(targetRunId)) {
      return (
        ok: false,
        message: 'Cannot merge while worktrees are being cleaned.',
      );
    }
    if (_mergingWorktreeRuns.isNotEmpty) {
      return (ok: false, message: 'A merge is already in progress.');
    }
    _mergingWorktreeRuns.add(targetRunId);
    final repoRoot = worktree.repo;
    final wtPath = worktree.path;
    final branch = worktree.branch;
    final sliceTitle =
        targetRunId == currentRunId &&
            slice != null &&
            slice.title.trim().isNotEmpty
        ? slice.title
        : branch;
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
      if (worktree.baseBranch == null && worktree.baseCommit.isEmpty) {
        return (
          ok: false,
          message:
              'Merge refused: original base branch is unknown for this recovered worktree. Merge it manually or discard it.',
        );
      }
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
      final st = await _gitRunner([
        '-C',
        wtPath,
        'status',
        '--porcelain',
        '--untracked-files=all',
      ]);
      if (st.exitCode != 0) {
        return (
          ok: false,
          message: 'git status failed in worktree: ${st.stderr.trim()}',
        );
      }
      if (isDisposed() || (isCancelled?.call() ?? false)) {
        return (ok: false, message: 'Merge cancelled.');
      }
      if (st.stdout.trim().isNotEmpty) {
        final add = await _gitRunner(['-C', wtPath, 'add', '-A']);
        if (add.exitCode != 0) {
          return (
            ok: false,
            message: 'git add in worktree failed: ${add.stderr.trim()}',
          );
        }
        if (isDisposed() || (isCancelled?.call() ?? false)) {
          return (ok: false, message: 'Merge cancelled.');
        }
        final commit = await _gitRunner([
          '-C',
          wtPath,
          'commit',
          '-m',
          'Cluster slice: $sliceTitle',
        ]);
        if (commit.exitCode != 0) {
          return (
            ok: false,
            message: 'Commit in worktree failed: ${commit.stderr.trim()}',
          );
        }
      }
      if (isDisposed() || (isCancelled?.call() ?? false)) {
        return (ok: false, message: 'Merge cancelled.');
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
        } else if (inMerge.exitCode != 0) {
          final checkErr = inMerge.stderr.trim();
          rollbackNote =
              'Could not verify merge state (MERGE_HEAD check exited ${inMerge.exitCode}'
              '${checkErr.isNotEmpty ? ': $checkErr' : ''}); inspect repository manually.';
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
      entries[profileId] = worktree.copyWith(merged: true);
      _mutationEpoch++;
      await saveRegistry();
      if (!isDisposed()) {
        if (targetRunId == currentRunId && slice != null) {
          updateSlice(profileId, (s) => s.copyWith(worktreeMerged: true));
        } else {
          notify();
        }
        unawaited(refreshActiveDiffs());
      }
      return (ok: true, message: 'Merged $branch into repository.');
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_MERGE', e);
      return (ok: false, message: e.toString());
    } finally {
      _mergingWorktreeRuns.remove(targetRunId);
    }
  }

  /// Silently integrates worktrees produced by [runId]:
  /// - Worktrees with no uncommitted edits, no untracked/ignored outputs, and
  ///   no new commits are removed safely (without `--force`).
  /// - Only completed (`done`) worktrees with edits are auto-merged into the
  ///   repository; clean merges are then removed safely so no stale copies remain.
  /// - Worktrees from failed/cancelled/timed-out workers or with merge conflicts
  ///   are preserved untouched and reported in `pendingConflicts`.
  Future<
    ({
      List<String> mergedProfiles,
      List<String> cleanedEmptyProfiles,
      Map<String, String> pendingConflicts,
    })
  >
  autoIntegrateRun(
    int runId,
    List<HarnessSlice> slices, {
    required bool isRunning,
    bool Function()? isCancelled,
  }) async {
    final merged = <String>[];
    final cleanedEmpty = <String>[];
    final pendingConflicts = <String, String>{};
    bool stopped() => isDisposed() || (isCancelled?.call() ?? false);
    if (stopped()) {
      return (
        mergedProfiles: merged,
        cleanedEmptyProfiles: cleanedEmpty,
        pendingConflicts: pendingConflicts,
      );
    }
    final entries = _worktrees[runId];
    if (entries == null || entries.isEmpty) {
      return (
        mergedProfiles: merged,
        cleanedEmptyProfiles: cleanedEmpty,
        pendingConflicts: pendingConflicts,
      );
    }

    final sliceByProfile = {for (final s in slices) s.profileId: s};
    for (final profileId in entries.keys.toList()) {
      if (stopped()) break;
      final wt = _worktrees[runId]?[profileId];
      if (wt == null || wt.removed || wt.detached || wt.merged) continue;

      final slice = sliceByProfile[profileId];
      final hasChanges = await _worktreeHasChanges(wt);
      if (stopped()) break;
      if (!hasChanges) {
        final cleanup = await discardWorktree(
          runId,
          profileId,
          force: false,
          protectActiveRun: false,
          isCancelled: isCancelled,
        );
        if (cleanup.removed > 0) {
          cleanedEmpty.add(profileId);
        }
        continue;
      }

      if (slice == null || slice.status != HarnessNodeRunStatus.completed) {
        pendingConflicts[profileId] =
            'Skipped auto-merge because worker finished with status ${slice?.status.name ?? 'unknown'}; changes preserved in ${wt.branch}.';
        continue;
      }

      final mergeRes = await mergeWorktreeSlice(
        profileId,
        slice,
        runId: runId,
        isRunning: isRunning,
        isCancelled: isCancelled,
      );
      if (stopped()) {
        if (mergeRes.ok) {
          merged.add(profileId);
        }
        break;
      }
      if (mergeRes.ok) {
        merged.add(profileId);
        await discardWorktree(
          runId,
          profileId,
          force: false,
          protectActiveRun: false,
          isCancelled: isCancelled,
        );
      } else {
        pendingConflicts[profileId] = mergeRes.message;
      }
    }

    return (
      mergedProfiles: merged,
      cleanedEmptyProfiles: cleanedEmpty,
      pendingConflicts: pendingConflicts,
    );
  }

  Future<bool> _worktreeHasChanges(HarnessWorktree wt) async {
    final status = await _gitRunner([
      '-C',
      wt.path,
      'status',
      '--porcelain',
      '--untracked-files=all',
      '--ignored=matching',
    ]);
    if (status.exitCode != 0) return true;
    if (status.stdout.trim().isNotEmpty) return true;
    if (wt.baseCommit.isEmpty) return false;
    final revList = await _gitRunner([
      '-C',
      wt.path,
      'rev-list',
      '--count',
      '${wt.baseCommit}..HEAD',
    ]);
    if (revList.exitCode != 0) return true;
    final count = int.tryParse(revList.stdout.trim()) ?? 0;
    return count > 0;
  }

  Future<WorktreeCleanupResult> cleanupWorktrees({
    required bool force,
    required bool protectActiveRun,
  }) async {
    if (isDisposed()) return const WorktreeCleanupResult();
    final runs = {..._worktrees.keys, ..._worktreePreparations.keys};
    final results = await Future.wait([
      for (final runId in runs)
        if (!(runId == currentRunId && protectActiveRun))
          _cleanupWorktreeRun(runId, force: force),
    ]);
    var removed = 0;
    var kept = 0;
    final failed = <String>[];
    for (final res in results) {
      removed += res.removed;
      kept += res.kept;
      failed.addAll(res.failed);
    }
    return WorktreeCleanupResult(removed: removed, kept: kept, failed: failed);
  }

  Future<WorktreeCleanupResult> discardWorktree(
    int runId,
    String profileId, {
    bool force = true,
    bool protectActiveRun = false,
    bool Function()? isCancelled,
  }) async {
    if (isDisposed() || (isCancelled?.call() ?? false)) {
      return const WorktreeCleanupResult();
    }
    if (protectActiveRun && runId == currentRunId) {
      return const WorktreeCleanupResult(
        failed: ['Cannot discard worktree while the run is active'],
      );
    }
    if (_worktreePreparations.containsKey(runId)) {
      return const WorktreeCleanupResult(
        failed: ['Cannot discard worktree while worktrees are being prepared'],
      );
    }
    if (_mergingWorktreeRuns.contains(runId)) {
      return const WorktreeCleanupResult(
        failed: ['Cannot discard worktree while merge is in progress'],
      );
    }
    if (!_cleaningWorktreeRuns.add(runId)) {
      return const WorktreeCleanupResult(
        failed: ['Worktree cleanup is already in progress'],
      );
    }
    try {
      final entries = _worktrees[runId];
      final wt = entries?[profileId];
      if (entries == null || wt == null) {
        return const WorktreeCleanupResult();
      }
      final res = await _cleanupSingleEntry(
        runId,
        entries,
        profileId,
        wt,
        force: force,
        isCancelled: isCancelled,
      );
      if (entries.isEmpty) {
        _worktrees.remove(runId);
        _mutationEpoch++;
      }
      await saveRegistry();
      return res;
    } finally {
      _cleaningWorktreeRuns.remove(runId);
      if (!isDisposed()) notify();
    }
  }

  Future<WorktreeCleanupResult> _cleanupWorktreeRun(
    int runId, {
    bool force = false,
  }) async {
    if (_mergingWorktreeRuns.contains(runId) ||
        !_cleaningWorktreeRuns.add(runId)) {
      return const WorktreeCleanupResult();
    }
    var removed = 0;
    var kept = 0;
    final failed = <String>[];
    try {
      final preparation = _worktreePreparations[runId];
      if (preparation != null) await preparation;
      final entries = _worktrees[runId];
      if (entries == null) return const WorktreeCleanupResult();
      for (final entry in entries.entries.toList()) {
        final res = await _cleanupSingleEntry(
          runId,
          entries,
          entry.key,
          entry.value,
          force: force,
        );
        removed += res.removed;
        kept += res.kept;
        failed.addAll(res.failed);
      }
      if (entries.isEmpty) {
        _worktrees.remove(runId);
        _mutationEpoch++;
      }
      await saveRegistry();
      return WorktreeCleanupResult(
        removed: removed,
        kept: kept,
        failed: failed,
      );
    } finally {
      _cleaningWorktreeRuns.remove(runId);
      if (!isDisposed()) notify();
    }
  }

  Future<WorktreeCleanupResult> _cleanupSingleEntry(
    int runId,
    Map<String, HarnessWorktree> entries,
    String profileId,
    HarnessWorktree wt, {
    required bool force,
    bool Function()? isCancelled,
  }) async {
    bool stopped() => isDisposed() || (isCancelled?.call() ?? false);
    if (stopped()) return const WorktreeCleanupResult(kept: 1);
    try {
      var branchMissing = false;
      if (wt.removed && !wt.detached) {
        final verify = await _gitRunner([
          '-C',
          wt.repo,
          'rev-parse',
          '--verify',
          '--quiet',
          'refs/heads/${wt.branch}',
        ]);
        branchMissing = verify.exitCode == 1;
        if (stopped()) return const WorktreeCleanupResult(kept: 1);
      }
      if (!wt.removed) {
        final release = releaseWorker;
        if (release != null) {
          final released = await release(profileId);
          if (stopped()) return const WorktreeCleanupResult(kept: 1);
          if (!released) {
            reportCaughtError(
              'HARNESS_WORKTREE_CLEANUP',
              StateError(
                'releaseWorker returned false for $profileId before removing ${wt.path}',
              ),
              null,
              'DEBUG',
            );
            if (!force) {
              throw _KeepWorktreeException(
                'Keeping ${wt.path}: worker $profileId is not quiescent',
              );
            }
          }
        }
      }
      if (!force) {
        if (!wt.removed) {
          if (stopped()) return const WorktreeCleanupResult(kept: 1);
          final status = await _gitRunner([
            '-C',
            wt.path,
            'status',
            '--porcelain',
            '--untracked-files=all',
            '--ignored=matching',
          ]);
          if (stopped()) return const WorktreeCleanupResult(kept: 1);
          if (status.exitCode != 0) {
            throw _KeepWorktreeException(
              'Keeping ${wt.path}: git status failed: ${status.stderr.trim()}',
            );
          }
          if (status.stdout.trim().isNotEmpty) {
            throw _KeepWorktreeException(
              'Keeping ${wt.path}: worktree has uncommitted changes',
            );
          }
        }
        if (!wt.detached && !branchMissing) {
          final branchRef = 'refs/heads/${wt.branch}';
          // A worktree may have checked out another branch or a detached HEAD.
          for (final (dir, source, target) in [
            (wt.repo, branchRef, 'HEAD'),
            if (!wt.removed) (wt.path, 'HEAD', branchRef),
          ]) {
            if (stopped()) return const WorktreeCleanupResult(kept: 1);
            final merged = await _gitRunner([
              '-C',
              dir,
              'merge-base',
              '--is-ancestor',
              source,
              target,
            ]);
            if (stopped()) return const WorktreeCleanupResult(kept: 1);
            if (merged.exitCode != 0) {
              final reason = merged.exitCode == 1
                  ? '$source is not merged into $target in $dir'
                  : 'git merge-base failed in $dir: ${merged.stderr.trim()}';
              throw _KeepWorktreeException(
                'Skipping cleanup of ${wt.branch} at ${wt.path}: $reason',
              );
            }
          }
        }
      }
      if (stopped()) return const WorktreeCleanupResult(kept: 1);
      if (!wt.removed) {
        final result = await _removeWorktreeWithRetry(
          wt,
          force: force,
        );
        if (result.exitCode != 0) {
          throw StateError(
            'git worktree remove failed for ${wt.path}: ${result.stderr.trim()}',
          );
        }
        entries[profileId] = wt.copyWith(removed: true);
        _mutationEpoch++;
        unawaited(saveRegistry());
        if (runId == currentRunId) {
          updateSlice(
            profileId,
            (s) => s.copyWith(clearWorktreePath: true),
          );
        }
      }
      try {
        if (!wt.detached && !branchMissing) {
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
        _mutationEpoch++;
        if (runId == currentRunId && !wt.detached) {
          updateSlice(
            profileId,
            (s) => s.copyWith(clearWorktreeBranch: true),
          );
        }
        return const WorktreeCleanupResult(removed: 1);
      } finally {
        _git.removeEmptyTempRoot(wt.path);
      }
    } on _KeepWorktreeException catch (e) {
      reportCaughtError('HARNESS_WORKTREE_CLEANUP', e);
      return const WorktreeCleanupResult(kept: 1);
    } catch (e) {
      reportCaughtError('HARNESS_WORKTREE_CLEANUP', e);
      return WorktreeCleanupResult(failed: [e.toString()]);
    }
  }

  Future<({int exitCode, String stdout, String stderr})>
  _removeWorktreeWithRetry(
    HarnessWorktree wt, {
    required bool force,
  }) async {
    final args = [
      '-C',
      wt.repo,
      'worktree',
      'remove',
      if (force) '--force',
      wt.path,
    ];
    var result = await _gitRunner(args);
    if (result.exitCode == 0) return result;
    for (final delay in cleanupRetryDelays) {
      if (!_transientLockError.hasMatch(result.stderr) || isDisposed()) break;
      await Future<void>.delayed(delay);
      if (isDisposed()) break;
      result = await _gitRunner(args);
      if (result.exitCode == 0) return result;
    }
    return result;
  }
}
