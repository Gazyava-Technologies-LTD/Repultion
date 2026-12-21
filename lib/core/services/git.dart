import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../git_discard.dart';
import '../models.dart';

import '../session.dart';
import '../controllers/workspace.dart';

class GitService {
  GitService({
    required this._callGitStageResult,
    required this._callGitUnstageResult,
    required this._session,
    required this._workspace,
    required this._notify,
    required this._isCurrentVcsSnapshot,
    required this._rpc,
    required this._reportCaught,
    required this._refreshActiveDiffs,
    required this._callGitShowHeadBytes,
  });

  final Future<({bool ok, String output})> Function(
    String, {
    VcsState? snapshot,
  })
  _callGitStageResult;
  final Future<({bool ok, String output})> Function(
    String, {
    VcsState? snapshot,
  })
  _callGitUnstageResult;
  final ServerSession _session;
  final WorkspaceController _workspace;
  final void Function(Set<ChangeSlice>, {bool shellVisible}) _notify;
  final bool Function(VcsState) _isCurrentVcsSnapshot;
  final Future<Map<String, dynamic>> Function(
    String, [
    Map<String, dynamic>,
    String,
    Duration,
  ])
  _rpc;
  final void Function(String, Object, [StackTrace?, String]) _reportCaught;
  final Future<void> Function() _refreshActiveDiffs;
  final Future<Uint8List?> Function(String) _callGitShowHeadBytes;

  Future<({bool ok, String output})> Function(List<String> args, String repo)?
  debugGitRunner;

  Future<ProcessResult> Function(String workspace)? debugGitRootRunner;

  Future<bool> gitStage(String path, {VcsState? snapshot}) async =>
      (await _callGitStageResult(path, snapshot: snapshot)).ok;

  Future<bool> gitUnstage(String path, {VcsState? snapshot}) async =>
      (await _callGitUnstageResult(path, snapshot: snapshot)).ok;

  Future<({bool ok, String output})> gitStageResult(
    String path, {
    VcsState? snapshot,
  }) => _changeGitIndex('GitStage', path, snapshot);

  Future<({bool ok, String output})> gitUnstageResult(
    String path, {
    VcsState? snapshot,
  }) => _changeGitIndex('GitUnstage', path, snapshot);

  Future<({bool ok, String output})> _changeGitIndex(
    String method,
    String path,
    VcsState? snapshot,
  ) async {
    final ws = _session.settings.activeWorkspaceUri;
    final context = _session.serverContext;
    final generation = _workspace.currentWorkspaceGeneration;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        generation == _workspace.currentWorkspaceGeneration;
    ({bool ok, String output}) fail(String output) {
      if (current()) {
        _session.lastError = output;
        _notify({});
      }
      return (ok: false, output: output);
    }

    if (_session.disposed || ws == null || !_session.serverStatus.isRunning) {
      return fail('No active Git workspace with a running language server.');
    }
    _session.lastError = null;
    if (snapshot != null &&
        (await _gitRootForSnapshot(snapshot) == null ||
            !current() ||
            !_isCurrentVcsSnapshot(snapshot))) {
      return fail('The Git repository changed before the operation could run.');
    }

    try {
      final result = await _rpc(method, {
        'workspaceUri': ws,
        'paths': [path],
      });
      if (!current()) return fail('The Git workspace changed during $method.');
      final output =
          [
                result['error'],
                result['stderr'],
                result['message'],
                result['output'],
              ].nonNulls
              .map((value) => value.toString().trim())
              .where((text) => text.isNotEmpty)
              .toSet()
              .join('\n');
      final exitCode = result['exitCode'];
      if (result['ok'] == false ||
          result['success'] == false ||
          result['value'] == false ||
          (exitCode is num && exitCode != 0) ||
          result['error']?.toString().trim().isNotEmpty == true) {
        return fail(output.isNotEmpty ? output : '$method failed for $path.');
      }
      _notify({});
      return (ok: true, output: output);
    } catch (e) {
      return fail(e is StateError ? e.message.toString() : e.toString());
    }
  }

  Future<bool> gitCommit(String message) async {
    final ws = _session.settings.activeWorkspaceUri;
    final trimmed = message.trim();
    if (ws == null || trimmed.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    final context = _session.serverContext;
    final generation = _workspace.currentWorkspaceGeneration;
    _session.lastError = null;
    _notify({});
    try {
      await _rpc('GitCommit', {'workspaceUri': ws, 'message': trimmed});
      return !_session.disposed &&
          context == _session.serverContext &&
          generation == _workspace.currentWorkspaceGeneration;
    } catch (e) {
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = e.toString();
        _notify({});
      }
      return false;
    }
  }

  Future<String?> generateCommitMessage() async {
    final ws = _session.settings.activeWorkspaceUri;
    if (ws == null || !_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GenerateCommitMessage', {'workspaceUri': ws});
      if (_session.disposed || context != _session.serverContext) return null;
      return resp['message']?.toString() ?? resp['commitMessage']?.toString();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return null;
      _session.lastError = e.toString();
      _notify({});
      return null;
    }
  }

  String? get activeRepoFsPath {
    final ws = _session.settings.activeWorkspaceUri;
    if (ws == null || ws.isEmpty) return null;
    final fs = fileUriToPath(ws);
    return fs.isNotEmpty ? fs : null;
  }

  static String? _resolveWorkspacePath(String workspace) {
    try {
      return Directory(workspace).resolveSymbolicLinksSync();
    } on FileSystemException {
      return null;
    }
  }

  Future<String?> _resolveGitRoot(String workspace, {String? resolved}) async {
    final resolvedWorkspace = resolved ?? _resolveWorkspacePath(workspace);
    if (resolvedWorkspace == null) return null;
    final cached = _workspace.gitRoots[resolvedWorkspace];
    if (cached != null) return cached;
    final generation = _workspace.currentWorkspaceGeneration;
    try {
      final result =
          await (debugGitRootRunner?.call(resolvedWorkspace) ??
              Process.run(
                'git',
                ['rev-parse', '--show-toplevel'],
                workingDirectory: resolvedWorkspace,
                stdoutEncoding: utf8,
              ));
      if (result.exitCode != 0) return null;
      final root = (result.stdout as String).replaceFirst(
        RegExp(r'\r?\n$'),
        '',
      );
      final resolvedRoot = await Directory(root).resolveSymbolicLinks();
      final currentWorkspace = await Directory(workspace)
          .resolveSymbolicLinks();
      if (!_session.disposed &&
          generation == _workspace.currentWorkspaceGeneration &&
          p.equals(currentWorkspace, resolvedWorkspace)) {
        return _workspace.gitRoots[resolvedWorkspace] = resolvedRoot;
      }
    } catch (e) {
      _reportCaught('GIT_ROOT', e, null, 'DEBUG');
    }
    return null;
  }

  Future<String?> _gitRootForSnapshot(
    VcsState snapshot, {
    String? resolved,
  }) async {
    if (!_isCurrentVcsSnapshot(snapshot)) return null;
    final workspace = activeRepoFsPath;
    if (workspace == null) return null;
    final generation = _workspace.currentWorkspaceGeneration;
    try {
      final resolvedWorkspace =
          resolved ?? await Directory(workspace).resolveSymbolicLinks();
      if (generation != _workspace.currentWorkspaceGeneration ||
          !_isCurrentVcsSnapshot(snapshot)) {
        return null;
      }
      final root = await _resolveGitRoot(
        workspace,
        resolved: resolvedWorkspace,
      );
      if (root == null) return null;
      if (snapshot.repoPath.isNotEmpty) {
        final declared = await Directory(fileUriToPath(snapshot.repoPath))
            .resolveSymbolicLinks();
        if (!p.equals(root, declared)) return null;
      }
      final currentWorkspace = await Directory(workspace)
          .resolveSymbolicLinks();
      return generation == _workspace.currentWorkspaceGeneration &&
              _isCurrentVcsSnapshot(snapshot) &&
              p.equals(_workspace.gitRoots[currentWorkspace] ?? '', root)
          ? root
          : null;
    } on FileSystemException {
      return null;
    }
  }

  Future<({bool ok, String output})> _runGit(
    List<String> args, {
    String? repo,
  }) async {
    repo ??= activeRepoFsPath;
    if (repo == null) return (ok: false, output: 'No active workspace');
    try {
      final res = await Process.run('git', args, workingDirectory: repo);
      final out = [
        res.stdout.toString().trim(),
        res.stderr.toString().trim(),
      ].where((s) => s.isNotEmpty).join('\n');
      return (ok: res.exitCode == 0, output: out);
    } catch (e) {
      return (ok: false, output: e.toString());
    }
  }

  Future<({bool ok, String output})> gitFetch() =>
      _runGit(['fetch', '--all', '--prune']);

  Future<({bool ok, String output})> gitPull() => _runWorkingTreeGit(['pull']);

  Future<({bool ok, String output})> gitPush() => _runGit(['push']);

  Future<List<({String name, bool isCurrent})>> gitListBranches() async {
    final res = await _runGit(['branch', '--format=%(HEAD)|%(refname:short)']);
    if (!res.ok) return const [];
    final out = <({String name, bool isCurrent})>[];
    for (final line in res.output.split('\n')) {
      final parts = line.split('|');
      if (parts.length == 2 && parts[1].trim().isNotEmpty) {
        out.add((name: parts[1].trim(), isCurrent: parts[0].trim() == '*'));
      }
    }
    return out;
  }

  Future<({bool ok, String output})> gitCheckoutBranch(String name) =>
      _runWorkingTreeGit(['checkout', name]);

  Future<({bool ok, String output})> gitCreateBranch(String name) =>
      _runWorkingTreeGit(['checkout', '-b', name.trim()]);

  Future<({bool ok, String output})> gitDeleteBranch(String name) =>
      _runGit(['branch', '-d', name]);

  Future<({bool ok, String output})> _runWorkingTreeGit(
    List<String> args,
  ) async {
    final workspace = activeRepoFsPath;
    if (_session.disposed || workspace == null) {
      return (ok: false, output: 'No active Git repository');
    }
    if (_workspace.currentGitWorkingTreeBusy ||
        _workspace.savingTargets.isNotEmpty) {
      return (
        ok: false,
        output: 'Wait for the current file or Git operation to finish',
      );
    }
    final context = _session.serverContext;
    final workspaceGeneration = _workspace.currentWorkspaceGeneration;
    final op = ++_workspace.gitWorkingTreeOp;
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        workspaceGeneration == _workspace.currentWorkspaceGeneration &&
        workspace == activeRepoFsPath &&
        op == _workspace.gitWorkingTreeOp;
    _workspace.currentGitWorkingTreeBusy = true;
    _notify({ChangeSlice.workspace});
    try {
      final repo = await _resolveGitRoot(workspace);
      if (!isCurrent()) {
        return (ok: false, output: 'The Git repository changed');
      }
      if (repo == null) return (ok: false, output: 'No active Git repository');
      bool isCurrentRepo() => p.equals(
        _workspace.gitRoots[_resolveWorkspacePath(workspace)] ?? '',
        repo,
      );
      if (!isCurrentRepo()) {
        return (ok: false, output: 'The Git repository changed');
      }
      final result = debugGitRunner != null
          ? await debugGitRunner!(args, repo)
          : await _runGit(args, repo: repo);
      if (!isCurrent() || !isCurrentRepo()) {
        return (ok: false, output: 'The Git repository changed');
      }
      _workspace.currentWorkingTreeRevision++;
      await _refreshFileAfterGit(repo);
      await _refreshActiveDiffs();
      return result;
    } finally {
      if (op == _workspace.gitWorkingTreeOp) {
        _workspace.currentGitWorkingTreeBusy = false;
      }
      if (!_session.disposed) _notify({ChangeSlice.workspace});
    }
  }

  Future<void> _refreshFileAfterGit(String repo, {String? onlyKey}) async {
    final uri = _workspace.currentOpenedFileUri;
    if (uri == null) return;
    final key = WorkspaceController.fileKey(uri);
    final path = fileUriToPath(uri);
    final request = _workspace.openRequest;
    final generation = _workspace.currentWorkspaceGeneration;
    final revision = _workspace.currentWorkingTreeRevision;
    bool isCurrent() =>
        !_session.disposed &&
        _workspace.currentOpenedFileUri == uri &&
        request == _workspace.openRequest &&
        generation == _workspace.currentWorkspaceGeneration &&
        revision == _workspace.currentWorkingTreeRevision;
    try {
      final target = await WorkspaceController.fileTargetKey(path);
      if (!p.isWithin(WorkspaceController.fileKey(repo), target)) return;
      if (onlyKey != null && onlyKey != key && onlyKey != target) return;
      final file = File(path);
      final stat = await file.stat();
      final exists = stat.type == FileSystemEntityType.file;
      var kind = WorkspaceController.classifyFilePreviewKind(path);
      final oversized =
          exists &&
          stat.size >
              (kind == FilePreviewKind.image
                  ? WorkspaceController.maxImagePreviewBytes
                  : WorkspaceController.maxTextPreviewBytes);
      if (oversized) kind = FilePreviewKind.binary;
      final bytes =
          exists &&
              kind != FilePreviewKind.image &&
              kind != FilePreviewKind.binary
          ? await WorkspaceController.readWorkingFile(file)
          : null;
      if (await WorkspaceController.fileTargetKey(path) != target ||
          !isCurrent()) {
        return;
      }
      final edit = _workspace.fileEdits[key];
      if (edit != null) {
        if (edit.remote && !exists) return;
        if (!oversized &&
            !edit.remote &&
            target == edit.target &&
            listEquals(bytes, edit.base)) {
          _workspace.fileConflicts.remove(key);
        } else {
          _workspace.fileConflicts[key] = (
            disk: bytes,
            target: target,
            remote: false,
          );
        }
        return;
      }
      if (bytes != null &&
          kind == FilePreviewKind.text &&
          WorkspaceController.isLikelyBinaryBytes(bytes.take(4096).toList())) {
        kind = FilePreviewKind.binary;
      }
      _workspace.currentOpenedFileUri = exists ? uri : null;
      _workspace.openedFileBase = kind == FilePreviewKind.binary ? null : bytes;
      _workspace.openedFileTarget = target;
      _workspace.openedFileRemote = false;
      _workspace.currentOpenedFileKind = kind;
      _workspace.currentOpenedFileSizeBytes = exists ? stat.size : null;
      _workspace.currentOpenedFileContent =
          bytes == null ||
              kind == FilePreviewKind.image ||
              kind == FilePreviewKind.binary
          ? ''
          : utf8.decode(bytes, allowMalformed: true);
    } catch (e) {
      if (isCurrent()) {
        _session.lastError = 'Could not refresh ${p.basename(path)}: $e';
      }
    }
  }

  Future<({bool ok, String output})> gitDiscardFile(
    String relPath, {
    VcsState? snapshot,
    Future<bool> Function()? confirmDelete,
    FutureOr<void> Function()? debugBeforeIndexCheck,
  }) async {
    final workspace = activeRepoFsPath;
    if (workspace == null ||
        _session.disposed ||
        (snapshot != null && !_isCurrentVcsSnapshot(snapshot))) {
      return (ok: false, output: 'The Git repository changed');
    }
    final generation = _workspace.currentWorkspaceGeneration;
    final requestedAt = DateTime.now();
    try {
      final (
        :resolvedWorkspace,
        :candidateRoot,
        :path,
        :before,
      ) = await _prepareGitDiscard(
        workspace,
        relPath,
        Map.of(_workspace.gitRoots),
        requestedAt,
      );
      if (_session.disposed ||
          generation != _workspace.currentWorkspaceGeneration ||
          activeRepoFsPath != workspace ||
          (snapshot != null && !_isCurrentVcsSnapshot(snapshot))) {
        return (ok: false, output: 'The Git repository changed');
      }
      final repo = snapshot == null
          ? await _resolveGitRoot(workspace, resolved: resolvedWorkspace)
          : await _gitRootForSnapshot(snapshot, resolved: resolvedWorkspace);
      if (repo == null || !p.equals(candidateRoot, repo)) {
        return (ok: false, output: 'The Git repository changed');
      }
      final key = WorkspaceController.fileKey(pathToFileUri(path));
      Future<bool> canCommit() async {
        final currentWorkspace = await Directory(workspace)
            .resolveSymbolicLinks();
        return !_session.disposed &&
            generation == _workspace.currentWorkspaceGeneration &&
            activeRepoFsPath == workspace &&
            !_workspace.currentGitWorkingTreeBusy &&
            p.equals(currentWorkspace, resolvedWorkspace) &&
            p.equals(_workspace.gitRoots[resolvedWorkspace] ?? '', repo) &&
            (snapshot == null || _isCurrentVcsSnapshot(snapshot)) &&
            !_workspace.fileEdits.containsKey(key) &&
            !_workspace.savingFiles.contains(key) &&
            !_workspace.savingTargets.contains(key) &&
            !_workspace.fileEdits.values.any((edit) => edit.target == key);
      }

      final deleted = await discardGitFile(
        repo: repo,
        relativePath: relPath,
        canCommit: canCommit,
        confirmDelete: confirmDelete,
        initialStamp: before,
        beforeIndexCheck: debugBeforeIndexCheck,
      );
      if (!_session.disposed) {
        // An in-flight ReadFile for the discarded file must read again.
        if (_workspace.lastOpenKey == key) {
          _workspace.currentWorkingTreeRevision++;
        }
        await _refreshFileAfterGit(repo, onlyKey: key);
        if (!_session.disposed) _notify({ChangeSlice.workspace});
      }
      await _refreshActiveDiffs();
      if (deleted &&
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        return (ok: false, output: 'File still exists after discard');
      }
      return (ok: true, output: '');
    } catch (e) {
      return (ok: false, output: e.toString());
    }
  }

  static Future<
    ({
      String resolvedWorkspace,
      String candidateRoot,
      String path,
      DiscardFileStamp before,
    })
  >
  _prepareGitDiscard(
    String workspace,
    String relPath,
    Map<String, String> gitRoots,
    DateTime requestedAt,
  ) => Isolate.run(() {
    final resolvedWorkspace = _resolveWorkspacePath(workspace);
    if (resolvedWorkspace == null) {
      throw StateError('The Git repository changed');
    }
    final candidateRoot =
        gitRoots[resolvedWorkspace] ?? _findDiscardRoot(resolvedWorkspace);
    final parts = p.split(relPath);
    final path = p.normalize(p.join(candidateRoot, relPath));
    if (p.isAbsolute(relPath) ||
        parts.contains('..') ||
        parts.any((part) => part.toLowerCase() == '.git') ||
        !p.isWithin(candidateRoot, path)) {
      throw StateError('Expected a file inside the active workspace');
    }
    final before = stampDiscardFile(path);
    if (before.type != FileSystemEntityType.file &&
        before.type != FileSystemEntityType.notFound) {
      throw StateError('Only regular files can be discarded');
    }
    // Detect writes made while the background isolate was starting.
    final ticks = before.windowsChangeTime;
    final changedAt = ticks == null
        ? before.changed
        : DateTime.fromMicrosecondsSinceEpoch(ticks ~/ 10 - 11644473600000000);
    if (before.type == FileSystemEntityType.file &&
        changedAt.isAfter(requestedAt)) {
      throw StateError('File changed during discard');
    }
    return (
      resolvedWorkspace: resolvedWorkspace,
      candidateRoot: candidateRoot,
      path: path,
      before: before,
    );
  });

  static String _findDiscardRoot(String workspace) {
    var directory = Directory(workspace);
    while (true) {
      final marker = FileSystemEntity.typeSync(p.join(directory.path, '.git'));
      if (marker == FileSystemEntityType.directory ||
          marker == FileSystemEntityType.file) {
        return directory.path;
      }
      final parent = directory.parent;
      if (p.equals(parent.path, directory.path)) return workspace;
      directory = parent;
    }
  }

  Future<String> gitShowHeadFile(String relPath) async {
    final bytes = await _callGitShowHeadBytes(relPath);
    return bytes == null ? '' : utf8.decode(bytes, allowMalformed: true);
  }

  Future<Uint8List?> gitShowHeadBytes(String relPath) async {
    final repo = activeRepoFsPath;
    if (repo == null) return null;
    return _gitBlob(repo, 'HEAD', relPath);
  }

  Future<Uint8List?> _gitBlob(
    String repo,
    String revision,
    String relPath,
  ) async {
    final limit =
        WorkspaceController.classifyFilePreviewKind(relPath) ==
            FilePreviewKind.image
        ? WorkspaceController.maxImagePreviewBytes
        : WorkspaceController.maxTextPreviewBytes;
    try {
      final norm = p.posix.joinAll(p.split(relPath));
      final process = await Process.start('git', [
        'show',
        '$revision:$norm',
      ], workingDirectory: repo);
      final stderr = process.stderr.drain<void>();
      final bytes = BytesBuilder(copy: false);
      try {
        await for (final chunk in process.stdout) {
          if (bytes.length + chunk.length > limit) {
            throw FileSystemException(
              'Git file exceeds the $limit byte limit',
              relPath,
            );
          }
          bytes.add(chunk);
        }
        return await process.exitCode == 0 ? bytes.takeBytes() : null;
      } catch (_) {
        process.kill();
        rethrow;
      } finally {
        await stderr;
        await process.exitCode;
      }
    } on FileSystemException {
      rethrow;
    } catch (e) {
      _reportCaught('GIT_SHOW_HEAD', e, null, 'DEBUG');
    }
    return null;
  }

  Future<bool> _hasSymlinkedAncestorWithin(String root, String filePath) async {
    if (await FileSystemEntity.type(root, followLinks: false) !=
        FileSystemEntityType.directory) {
      return true;
    }
    var dir = p.dirname(filePath);
    while (!p.equals(dir, root)) {
      if (!p.isWithin(root, dir)) return true;
      final dirType = await FileSystemEntity.type(dir, followLinks: false);
      if (dirType == FileSystemEntityType.link ||
          await FileSystemEntity.isLink(dir)) {
        return true;
      }
      if (dirType != FileSystemEntityType.directory &&
          dirType != FileSystemEntityType.notFound) {
        return true;
      }
      dir = p.dirname(dir);
    }
    return false;
  }

  Future<({List<int>? original, List<int>? modified})?> gitChangeDiff(
    VcsState snapshot,
    VcsChangeItem change,
  ) async {
    final generation = _workspace.currentWorkspaceGeneration;
    final repo = await _gitRootForSnapshot(snapshot);
    if (repo == null ||
        generation != _workspace.currentWorkspaceGeneration ||
        !_isCurrentVcsSnapshot(snapshot)) {
      return null;
    }
    final rel = change.path;
    final path = p.normalize(p.join(repo, rel));
    if (p.isAbsolute(rel) ||
        p
            .split(rel)
            .any((part) => part == '..' || part.toLowerCase() == '.git') ||
        !p.isWithin(repo, path) ||
        await _hasSymlinkedAncestorWithin(repo, path)) {
      return null;
    }
    final index = await _gitBlob(repo, '', rel);
    final original = change.staged ? await _gitBlob(repo, 'HEAD', rel) : index;
    if (_session.disposed ||
        _workspace.currentWorkspaceGeneration != generation ||
        await _hasSymlinkedAncestorWithin(repo, path)) {
      return null;
    }
    final type = await FileSystemEntity.type(path, followLinks: false);
    final modified = change.staged
        ? index
        : switch (type) {
            FileSystemEntityType.file =>
              await WorkspaceController.readWorkingFile(
                File(path),
                limit:
                    WorkspaceController.classifyFilePreviewKind(path) ==
                        FilePreviewKind.image
                    ? WorkspaceController.maxImagePreviewBytes
                    : WorkspaceController.maxTextPreviewBytes,
              ),
            FileSystemEntityType.link => utf8.encode(await Link(path).target()),
            _ => null,
          };
    if (await _hasSymlinkedAncestorWithin(repo, path) ||
        (!change.staged &&
            await FileSystemEntity.type(path, followLinks: false) != type) ||
        _session.disposed ||
        generation != _workspace.currentWorkspaceGeneration ||
        !_isCurrentVcsSnapshot(snapshot)) {
      return null;
    }
    return (original: original, modified: modified);
  }

  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) async {
    final res = await _runGit([
      'log',
      '-n',
      '$limit',
      '--pretty=format:%h%x1f%s%x1f%an%x1f%cr',
    ]);
    if (!res.ok || res.output.isEmpty) return const [];
    final out = <({String hash, String subject, String author, String when})>[];
    for (final line in res.output.split('\n')) {
      final p = line.split('\x1f');
      if (p.length >= 4) {
        out.add((hash: p[0], subject: p[1], author: p[2], when: p[3]));
      }
    }
    return out;
  }

  Future<({bool ok, String output})> gitStashPush([String message = '']) =>
      _runWorkingTreeGit(
        message.trim().isEmpty
            ? ['stash', 'push', '-u']
            : ['stash', 'push', '-u', '-m', message.trim()],
      );

  Future<({bool ok, String output})> gitStashPop() =>
      _runWorkingTreeGit(['stash', 'pop']);

  Future<List<String>> gitStashList() async {
    final res = await _runGit(['stash', 'list']);
    if (!res.ok || res.output.isEmpty) return const [];
    return res.output.split('\n').where((s) => s.trim().isNotEmpty).toList();
  }
}
