import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../controllers/workspace.dart';
import '../git_discard.dart';
import '../models.dart';
import '../session.dart';
import 'git_process.dart';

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
    this._environment,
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
  final NotifyChanges _notify;
  final bool Function(VcsState) _isCurrentVcsSnapshot;
  final RpcCall _rpc;
  final ReportCaught _reportCaught;
  final Future<void> Function() _refreshActiveDiffs;
  final Map<String, String>? _environment;

  Future<({bool ok, String output})> Function(List<String> args, String repo)?
  debugGitRunner;

  Future<ProcessResult> Function(String workspace)? debugGitRootRunner;

  static String _normalizeRepoKey(String key) =>
      stripWindowsVerbatimPrefix(key);

  static bool _repoKeysMatchOrOverlap(String candidate, String repoKey) {
    final normCandidate = _normalizeRepoKey(candidate);
    final normRepo = _normalizeRepoKey(repoKey);
    return normCandidate == normRepo ||
        p.isWithin(normRepo, normCandidate) ||
        p.isWithin(normCandidate, normRepo);
  }

  static bool _isGitDirSegment(String part) =>
      part.replaceFirst(RegExp(r'[. ]+$'), '').toLowerCase() == '.git';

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

  String? get _cloudConversationId => _workspace.activeCloudConversationId;

  bool get _isRemoteVcs =>
      _cloudConversationId != null ||
      (_session.activeRemoteId != null && _session.activeRemoteId!.isNotEmpty);

  String? get _effectiveVcsWorkspaceUri => _workspace.activeVcsWorkspaceUri;

  static String _resolveGitTargetUri(String pathOrUri, String workspaceUri) {
    final trimmed = pathOrUri.trim();
    if (trimmed.isEmpty) return workspaceUri;
    if (trimmed.startsWith('file://')) return trimmed;
    final cleanRel = trimmed.replaceAll('\\', '/').replaceFirst(RegExp(r'^/+'), '');
    if (trimmed.startsWith('/') && !RegExp(r'^/[A-Za-z]:').hasMatch(trimmed)) {
      return Uri(scheme: 'file', path: trimmed).toString();
    }
    if (workspaceUri.startsWith('file://')) {
      final base = workspaceUri.endsWith('/')
          ? workspaceUri.substring(0, workspaceUri.length - 1)
          : workspaceUri;
      final encodedRel = cleanRel
          .split('/')
          .where((seg) => seg.isNotEmpty)
          .map(Uri.encodeComponent)
          .join('/');
      return encodedRel.isEmpty ? base : '$base/$encodedRel';
    }
    return pathToFileUri(p.join(workspaceUri, trimmed));
  }

  static List<int>? _decodeRpcFileBytes(Object? raw) {
    if (raw == null) return null;
    final str = raw.toString();
    if (str.isEmpty) return const [];
    try {
      return base64.decode(str);
    } on FormatException {
      return utf8.encode(str);
    }
  }

  static bool _isNotFoundError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('not_found') ||
        msg.contains('not found') ||
        msg.contains('does not exist') ||
        msg.contains('no such file') ||
        msg.contains('code 5');
  }

  Future<({bool ok, String output})> _changeGitIndex(
    String method,
    String path,
    VcsState? snapshot,
  ) async {
    final ws = _effectiveVcsWorkspaceUri;
    final cloudId = _cloudConversationId;
    final isRemote = _isRemoteVcs;
    final context = _session.serverContext;
    final generation = _workspace.workspaceGeneration;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        generation == _workspace.workspaceGeneration &&
        _cloudConversationId == cloudId;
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
    if (snapshot != null) {
      if (isRemote) {
        if (!_isCurrentVcsSnapshot(snapshot)) {
          return fail(
            'The Git repository changed before the operation could run.',
          );
        }
      } else if (await _gitRootForSnapshot(snapshot) == null ||
          !current() ||
          !_isCurrentVcsSnapshot(snapshot)) {
        return fail(
          'The Git repository changed before the operation could run.',
        );
      }
    }

    try {
      final targetUri = _resolveGitTargetUri(path, ws);
      final result = await _rpc(method, {
        'workspaceUri': ws,
        'uris': [targetUri],
        'conversationId': ?cloudId,
      });
      if (!current()) return fail('The Git workspace changed during $method.');
      final (ok, output) = _gitRpcResult(result);
      if (!ok) {
        return fail(output.isNotEmpty ? output : '$method failed for $path.');
      }
      _notify({});
      return (ok: true, output: output);
    } catch (e) {
      return fail(e is StateError ? e.message.toString() : e.toString());
    }
  }

  static (bool, String) _gitRpcResult(Map<String, dynamic> result) {
    final output =
        [result['error'], result['stderr'], result['message'], result['output']]
            .nonNulls
            .map((value) => value.toString().trim())
            .where((text) => text.isNotEmpty)
            .toSet()
            .join('\n');
    final exitCode = result['exitCode'];
    final ok =
        result['ok'] != false &&
        result['success'] != false &&
        result['value'] != false &&
        (exitCode is! num || exitCode == 0) &&
        result['error']?.toString().trim().isNotEmpty != true;
    return (ok, output);
  }

  Future<bool> gitCommit(String message) async {
    final ws = _effectiveVcsWorkspaceUri;
    final cloudId = _cloudConversationId;
    final trimmed = message.trim();
    if (ws == null || trimmed.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    final context = _session.serverContext;
    final generation = _workspace.workspaceGeneration;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        generation == _workspace.workspaceGeneration &&
        _cloudConversationId == cloudId;
    _session.lastError = null;
    _notify({});
    try {
      final result = await _rpc('GitCommit', {
        'workspaceUri': ws,
        'message': trimmed,
        'conversationId': ?cloudId,
      });
      if (!current()) return false;
      final (ok, output) = _gitRpcResult(result);
      if (!ok) {
        _session.lastError = output.isEmpty ? 'GitCommit failed.' : output;
        _notify({});
      }
      return ok;
    } catch (e) {
      if (current()) {
        _session.lastError = e.toString();
        _notify({});
      }
      return false;
    }
  }

  Future<String?> generateCommitMessage() async {
    final ws = _effectiveVcsWorkspaceUri;
    final cloudId = _cloudConversationId;
    if (ws == null || !_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GenerateCommitMessage', {
        'workspaceUri': ws,
        'conversationId': ?cloudId,
      });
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
    final generation = _workspace.workspaceGeneration;
    try {
      final debugResult = await debugGitRootRunner?.call(resolvedWorkspace);
      final result = debugResult == null
          ? await runGitProcess(
              ['rev-parse', '--show-toplevel'],
              workingDirectory: resolvedWorkspace,
              environment: _environment,
            )
          : GitResult(debugResult.exitCode, debugResult.stdout as String, '');
      if (!result.ok) return null;
      final root = result.stdout.replaceFirst(RegExp(r'\r?\n$'), '');
      final resolvedRoot = await Directory(root).resolveSymbolicLinks();
      final currentWorkspace = await Directory(workspace)
          .resolveSymbolicLinks();
      if (!_session.disposed &&
          generation == _workspace.workspaceGeneration &&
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
    final declaredPath = fileUriToPath(snapshot.repoPath);
    if (snapshot.repoPath.isNotEmpty && declaredPath.isEmpty) return null;
    final generation = _workspace.workspaceGeneration;
    try {
      final resolvedWorkspace =
          resolved ?? await Directory(workspace).resolveSymbolicLinks();
      if (generation != _workspace.workspaceGeneration ||
          !_isCurrentVcsSnapshot(snapshot)) {
        return null;
      }
      final root = await _resolveGitRoot(
        workspace,
        resolved: resolvedWorkspace,
      );
      if (root == null) return null;
      if (declaredPath.isNotEmpty) {
        final declared = await Directory(declaredPath).resolveSymbolicLinks();
        if (!p.equals(root, declared)) return null;
      }
      final currentWorkspace = await Directory(workspace)
          .resolveSymbolicLinks();
      return generation == _workspace.workspaceGeneration &&
              _isCurrentVcsSnapshot(snapshot) &&
              p.equals(_workspace.gitRoots[currentWorkspace] ?? '', root)
          ? root
          : null;
    } on FileSystemException {
      return null;
    }
  }

  Future<GitResult> _runGit(
    List<String> args, {
    String? repo,
    bool network = false,
  }) async {
    repo ??= activeRepoFsPath;
    if (repo == null) return const GitResult(-1, '', 'No active workspace');
    try {
      return await runGitProcess(
        args,
        workingDirectory: repo,
        network: network,
        environment: _environment,
      );
    } catch (e) {
      return GitResult(-1, '', e.toString());
    }
  }

  Future<({bool ok, String output})> _runGitAction(
    List<String> args, {
    String? repo,
    bool network = false,
  }) async {
    final result = await _runGit(args, repo: repo, network: network);
    final output = [
      result.stdout.trim(),
      result.stderr.trim(),
    ].where((text) => text.isNotEmpty).join('\n');
    return (ok: result.ok, output: output);
  }

  Future<({bool ok, String output})> gitFetch() {
    if (_cloudConversationId != null) {
      return Future.value((
        ok: false,
        output: 'This Git action is not available in Cloud conversations.',
      ));
    }
    return _runGitAction(['fetch', '--all', '--prune'], network: true);
  }

  Future<({bool ok, String output})> gitPull() {
    if (_cloudConversationId != null) {
      return Future.value((
        ok: false,
        output: 'This Git action is not available in Cloud conversations.',
      ));
    }
    return _runWorkingTreeGit(['pull'], network: true);
  }

  Future<({bool ok, String output})> gitPush() async {
    if (_isRemoteVcs) {
      final ws = _effectiveVcsWorkspaceUri;
      final cloudId = _cloudConversationId;
      if (_session.disposed || ws == null || !_session.serverStatus.isRunning) {
        return (
          ok: false,
          output: 'No active Git workspace with a running language server.',
        );
      }
      try {
        final result = await _rpc('GitPush', {
          'workspaceUri': ws,
          'conversationId': ?cloudId,
        });
        final (ok, output) = _gitRpcResult(result);
        final reviewUrl = result['reviewUrl']?.toString().trim() ?? '';
        final message = output.isNotEmpty ? output : reviewUrl;
        return (ok: ok, output: message);
      } catch (e) {
        return (ok: false, output: e.toString());
      }
    }
    return _runGitAction(['push'], network: true);
  }

  bool matchesActiveRepo(String? expectedRepoPath) {
    final workspace = activeRepoFsPath;
    if (_session.disposed || workspace == null) return false;
    return _matchesExpectedRepo(workspace, expectedRepoPath);
  }

  bool _matchesExpectedRepo(String workspace, String? expectedRepoPath) {
    final expected = expectedRepoPath?.trim() ?? '';
    if (expected.isEmpty) return true;
    final wsKey = WorkspaceController.fileKey(workspace);
    final expKey = WorkspaceController.fileKey(expected);
    if (wsKey == expKey) return true;
    final resolvedWs = _workspace.resolvedWorkspaceKeys[wsKey];
    final resolvedExp = _workspace.resolvedWorkspaceKeys[expKey];
    if (resolvedWs != null &&
        (resolvedWs == expKey || resolvedWs == resolvedExp)) {
      return true;
    }
    return false;
  }

  Future<List<({String name, bool isCurrent})>> gitListBranches({
    String? expectedRepoPath,
  }) async {
    if (_cloudConversationId != null) return const [];
    final workspace = activeRepoFsPath;
    if (_session.disposed || workspace == null) return const [];
    if (!_matchesExpectedRepo(workspace, expectedRepoPath)) return const [];
    final workspaceGeneration = _workspace.workspaceGeneration;
    final res = await _runGit(
      ['branch', '--format=%(HEAD)|%(refname:lstrip=2)'],
      repo: workspace,
    );
    if (_session.disposed ||
        workspaceGeneration != _workspace.workspaceGeneration ||
        activeRepoFsPath != workspace ||
        !_matchesExpectedRepo(workspace, expectedRepoPath)) {
      return const [];
    }
    if (!res.ok) return const [];
    final branches = <({String name, bool isCurrent})>[];
    for (final line in const LineSplitter().convert(res.stdout)) {
      final separator = line.indexOf('|');
      if (separator == -1) continue;
      final name = line.substring(separator + 1);
      if (name.isNotEmpty) {
        branches.add((
          name: name,
          isCurrent: line.substring(0, separator) == '*',
        ));
      }
    }
    return branches;
  }

  Future<({bool ok, String output})> gitCheckoutBranch(
    String name, {
    String? expectedRepoPath,
  }) {
    if (_cloudConversationId != null) {
      return Future.value((
        ok: false,
        output: 'This Git action is not available in Cloud conversations.',
      ));
    }
    return _runWorkingTreeGit(
      ['switch', '--no-guess', '--', name],
      expectedRepoPath: expectedRepoPath,
    );
  }

  Future<({bool ok, String output})> gitCreateBranch(String name) {
    if (_cloudConversationId != null) {
      return Future.value((
        ok: false,
        output: 'This Git action is not available in Cloud conversations.',
      ));
    }
    return _runWorkingTreeGit(['switch', '-c', name.trim()]);
  }

  Future<({bool ok, String output})> _runWorkingTreeGit(
    List<String> args, {
    bool network = false,
    String? expectedRepoPath,
  }) async {
    final workspace = activeRepoFsPath;
    if (_session.disposed || workspace == null) {
      return (ok: false, output: 'No active Git repository');
    }
    if (!_matchesExpectedRepo(workspace, expectedRepoPath)) {
      return (
        ok: false,
        output: 'Active workspace does not match selected project',
      );
    }
    final wsKey = WorkspaceController.fileKey(workspace);
    final resolvedWsKey = _workspace.resolvedWorkspaceKeys[wsKey] ?? wsKey;
    if (_workspace.isGitWorkingTreeBusyFor(workspace) ||
        _workspace.savingTargets.isNotEmpty) {
      return (
        ok: false,
        output: 'Wait for the current file or Git operation to finish',
      );
    }
    final context = _session.serverContext;
    final workspaceGeneration = _workspace.workspaceGeneration;
    final op = ++_workspace.gitWorkingTreeOp;
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        workspaceGeneration == _workspace.workspaceGeneration &&
        workspace == activeRepoFsPath &&
        op == _workspace.gitWorkingTreeOp;
    _workspace.activeWorkingTreeOps[op] = (
      workspaceKey: resolvedWsKey,
      repoKey: null,
    );
    _workspace.activeWorkingTreeAliases[op] = wsKey;
    _notify({ChangeSlice.workspace});
    try {
      final repo = await _resolveGitRoot(workspace);
      if (!isCurrent()) {
        return (ok: false, output: 'The Git repository changed');
      }
      if (repo == null) return (ok: false, output: 'No active Git repository');
      final resolvedWorkspace = _resolveWorkspacePath(workspace);
      if (resolvedWorkspace != null) {
        _workspace.resolvedWorkspaceKeys[wsKey] = WorkspaceController.fileKey(
          resolvedWorkspace,
        );
      }
      bool isCurrentRepo() =>
          p.equals(_workspace.gitRoots[resolvedWorkspace] ?? '', repo);
      if (!isCurrentRepo()) {
        return (ok: false, output: 'The Git repository changed');
      }
      final repoKey = WorkspaceController.fileKey(repo);
      final normRepoKey = _normalizeRepoKey(repoKey);
      final repoBusy = _workspace.activeWorkingTreeOps.entries.any((entry) {
        if (entry.key == op) return false;
        final otherRepoKey = entry.value.repoKey;
        if (otherRepoKey != null) {
          return _normalizeRepoKey(otherRepoKey) == normRepoKey;
        }
        final otherWsKey = entry.value.workspaceKey;
        final otherAlias = _workspace.activeWorkingTreeAliases[entry.key];
        final otherResolvedWs = _workspace.resolvedWorkspaceKeys[otherWsKey];
        final candidates = <String>[
          otherWsKey,
          ?otherAlias,
          ?otherResolvedWs,
          if (otherAlias != null) ?_workspace.resolvedWorkspaceKeys[otherAlias],
        ];
        return candidates.any(
          (candidate) => _repoKeysMatchOrOverlap(candidate, normRepoKey),
        );
      });
      if (repoBusy) {
        return (
          ok: false,
          output: 'Wait for the current file or Git operation to finish',
        );
      }
      _workspace.activeWorkingTreeOps[op] = (
        workspaceKey: resolvedWorkspace == null
            ? resolvedWsKey
            : WorkspaceController.fileKey(resolvedWorkspace),
        repoKey: repoKey,
      );
      final result = debugGitRunner != null
          ? await debugGitRunner!(args, repo)
          : await _runGitAction(args, repo: repo, network: network);
      final current = isCurrent() && isCurrentRepo();
      if (!_session.disposed) {
        final lastOpen = _workspace.lastOpenKey;
        var affectsLastOpen = false;
        if (!current && lastOpen != null) {
          affectsLastOpen =
              p.isWithin(repoKey, lastOpen) ||
              p.isWithin(
                repoKey,
                await WorkspaceController.fileTargetKey(lastOpen),
              );
        }
        if (current || affectsLastOpen) {
          _workspace.currentWorkingTreeRevision++;
        }
        await _refreshFileAfterGit(repo);
      }
      if (!current) {
        return (ok: false, output: 'The Git repository changed');
      }
      await _refreshActiveDiffs();
      return result;
    } finally {
      _workspace.activeWorkingTreeOps.remove(op);
      _workspace.activeWorkingTreeAliases.remove(op);
      if (!_session.disposed) _notify({ChangeSlice.workspace});
    }
  }

  Future<void> _refreshFileAfterGit(String repo, {String? onlyKey}) async {
    final uri = _workspace.openedFileUri;
    if (uri == null) return;
    final key = WorkspaceController.fileKey(uri);
    final path = fileUriToPath(uri);
    final request = _workspace.openRequest;
    final generation = _workspace.workspaceGeneration;
    final revision = _workspace.currentWorkingTreeRevision;
    bool isCurrent() =>
        !_session.disposed &&
        _workspace.openedFileUri == uri &&
        request == _workspace.openRequest &&
        generation == _workspace.workspaceGeneration &&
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
      final decoded = WorkspaceController.decodeFileContent(
        kind == FilePreviewKind.binary ? null : bytes,
      );
      _workspace.openedFileUri = exists ? uri : null;
      _workspace.openedFileBase = kind == FilePreviewKind.binary ? null : bytes;
      _workspace.openedFileTarget = target;
      _workspace.openedFileRemote = false;
      _workspace.openedFileKind = kind;
      _workspace.openedFileSizeBytes = exists ? stat.size : null;
      _workspace.openedFileContent = decoded.text;
      _workspace.openedFileReadOnlyEncoding = decoded.readOnlyEncoding;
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
    Future<bool> Function()? confirmDiscard,
    bool Function()? isCurrent,
    FutureOr<void> Function()? debugBeforeIndexCheck,
  }) async {
    if (_isRemoteVcs) {
      final ws = _effectiveVcsWorkspaceUri;
      final cloudId = _cloudConversationId;
      if (_session.disposed ||
          ws == null ||
          !_session.serverStatus.isRunning ||
          (snapshot != null && !_isCurrentVcsSnapshot(snapshot))) {
        return (ok: false, output: 'The Git repository changed');
      }
      final context = _session.serverContext;
      final generation = _workspace.workspaceGeneration;
      if (confirmDiscard != null && !await confirmDiscard()) {
        return (ok: false, output: 'Cancelled');
      }
      if (_session.disposed ||
          context != _session.serverContext ||
          generation != _workspace.workspaceGeneration ||
          _cloudConversationId != cloudId ||
          !(isCurrent?.call() ?? true) ||
          (snapshot != null && !_isCurrentVcsSnapshot(snapshot))) {
        return (ok: false, output: 'The Git repository changed');
      }
      try {
        final targetUri = _resolveGitTargetUri(relPath, ws);
        final result = await _rpc('GitDiscard', {
          'workspaceUri': ws,
          'uris': [targetUri],
          'unstagedOnly': true,
          'conversationId': ?cloudId,
        });
        final (ok, output) = _gitRpcResult(result);
        if (ok) await _refreshActiveDiffs();
        return (ok: ok, output: output);
      } catch (e) {
        return (ok: false, output: e.toString());
      }
    }
    final workspace = activeRepoFsPath;
    if (workspace == null ||
        _session.disposed ||
        (snapshot != null && !_isCurrentVcsSnapshot(snapshot))) {
      return (ok: false, output: 'The Git repository changed');
    }
    final generation = _workspace.workspaceGeneration;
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
          generation != _workspace.workspaceGeneration ||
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
            (isCurrent?.call() ?? true) &&
            generation == _workspace.workspaceGeneration &&
            activeRepoFsPath == workspace &&
            !_workspace.gitWorkingTreeBusy &&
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
        confirmDiscard: confirmDiscard,
        initialStamp: before,
        beforeIndexCheck: debugBeforeIndexCheck,
        gitEnvironment: _environment,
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
        parts.any((part) => _isGitDirSegment(part)) ||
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

  @visibleForTesting
  Duration gitBlobTimeout = const Duration(minutes: 2);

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
    var expired = false;
    void Function()? stopProcess;
    try {
      final norm = p.posix.joinAll(p.split(relPath));
      // Note: --filters runs configured eol/smudge filters from .gitattributes
      // and .git/config (just like checkout), so CRLF working copies match the
      // index/HEAD in inline diffs (WS-5).
      Future<Uint8List?> read() async {
        if (expired) {
          throw TimeoutException('git cat-file timed out', gitBlobTimeout);
        }
        final process = await startGitProcess(
          ['cat-file', '--filters', '$revision:$norm'],
          workingDirectory: repo,
          environment: _environment,
        );
        final stdout = StreamIterator(process.stdout);
        final stderr = StreamIterator(process.stderr);
        var stdoutStarted = false;
        var stderrStarted = false;
        var stopped = false;
        void cancelPipe(
          Stream<List<int>> raw,
          StreamIterator<List<int>> iterator,
          bool started,
        ) {
          if (started) {
            iterator.cancel().ignore();
          } else {
            raw.listen(null).cancel().ignore();
          }
        }

        void stop() {
          if (stopped) return;
          stopped = true;
          process.kill(ProcessSignal.sigkill);
          // A child process may still hold the pipes open after Git exits.
          cancelPipe(process.stdout, stdout, stdoutStarted);
          cancelPipe(process.stderr, stderr, stderrStarted);
        }

        stopProcess = stop;
        // Process.start cannot be cancelled. Clean up if it resolves after timeout.
        if (expired) {
          stop();
          throw TimeoutException('git cat-file timed out', gitBlobTimeout);
        }
        final stderrDone = () async {
          stderrStarted = true;
          while (await stderr.moveNext()) {}
        }();
        stderrDone.ignore();
        final bytes = BytesBuilder(copy: false);
        try {
          stdoutStarted = true;
          while (await stdout.moveNext()) {
            final chunk = stdout.current;
            if (bytes.length + chunk.length > limit) {
              throw FileSystemException(
                'Git file exceeds the $limit byte limit',
                relPath,
              );
            }
            bytes.add(chunk);
          }
          if (expired) {
            throw TimeoutException('git cat-file timed out', gitBlobTimeout);
          }
          final (code, _) = await (process.exitCode, stderrDone).wait;
          return code == 0 ? bytes.takeBytes() : null;
        } catch (_) {
          stop();
          rethrow;
        } finally {
          stopProcess = null;
          if (!stopped) {
            cancelPipe(process.stdout, stdout, stdoutStarted);
            cancelPipe(process.stderr, stderr, stderrStarted);
          }
        }
      }

      return await read().timeout(
        gitBlobTimeout,
        onTimeout: () {
          expired = true;
          stopProcess?.call();
          throw TimeoutException('git cat-file timed out', gitBlobTimeout);
        },
      );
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

  Future<List<int>?> _readRemoteVcsContent(
    String uri, {
    required String? cloudId,
    bool staged = false,
    String? commitId,
  }) async {
    try {
      final resp = await _rpc('GetVersionControlFileContent', {
        'uri': uri,
        if (staged) 'staged': true,
        if (!staged && commitId != null) 'commitId': commitId,
        'conversationId': ?cloudId,
      });
      return _decodeRpcFileBytes(resp['content']);
    } catch (e) {
      if (_isNotFoundError(e)) return null;
      _reportCaught('VCS_FILE_CONTENT', e, null, 'DEBUG');
      return null;
    }
  }

  Future<List<int>?> _readRemoteWorkingContent(
    String uri, {
    required String? cloudId,
  }) async {
    try {
      final resp = await _rpc('ReadFile', {
        'uri': uri,
        'userInitiated': true,
        'conversationId': ?cloudId,
      });
      return _decodeRpcFileBytes(resp['content']);
    } catch (e) {
      if (_isNotFoundError(e)) return null;
      _reportCaught('VCS_READ_FILE', e, null, 'DEBUG');
      return null;
    }
  }

  Future<({List<int>? original, List<int>? modified})?> gitChangeDiff(
    VcsState snapshot,
    VcsChangeItem change,
  ) async {
    if (_isRemoteVcs) {
      final ws = _effectiveVcsWorkspaceUri;
      final cloudId = _cloudConversationId;
      if (_session.disposed ||
          ws == null ||
          !_session.serverStatus.isRunning ||
          !_isCurrentVcsSnapshot(snapshot)) {
        return null;
      }
      final context = _session.serverContext;
      final uri = _resolveGitTargetUri(change.targetPathOrUri, ws);
      final List<int>? original;
      final List<int>? modified;
      if (change.staged) {
        original = await _readRemoteVcsContent(
          uri,
          cloudId: cloudId,
          commitId: 'HEAD',
        );
        modified = await _readRemoteVcsContent(
          uri,
          cloudId: cloudId,
          staged: true,
        );
      } else {
        original = await _readRemoteVcsContent(
          uri,
          cloudId: cloudId,
          staged: true,
        );
        modified = await _readRemoteWorkingContent(uri, cloudId: cloudId);
      }
      if (_session.disposed ||
          context != _session.serverContext ||
          _cloudConversationId != cloudId ||
          !_isCurrentVcsSnapshot(snapshot)) {
        return null;
      }
      return (original: original, modified: modified);
    }
    final generation = _workspace.workspaceGeneration;
    final repo = await _gitRootForSnapshot(snapshot);
    if (repo == null ||
        generation != _workspace.workspaceGeneration ||
        !_isCurrentVcsSnapshot(snapshot)) {
      return null;
    }
    final rel = change.path;
    final path = p.normalize(p.join(repo, rel));
    if (p.isAbsolute(rel) ||
        p
            .split(rel)
            .any((part) => part == '..' || _isGitDirSegment(part)) ||
        !p.isWithin(repo, path) ||
        await _hasSymlinkedAncestorWithin(repo, path)) {
      return null;
    }
    final index = await _gitBlob(repo, '', rel);
    final original = change.staged ? await _gitBlob(repo, 'HEAD', rel) : index;
    if (_session.disposed ||
        _workspace.workspaceGeneration != generation ||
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
        generation != _workspace.workspaceGeneration ||
        !_isCurrentVcsSnapshot(snapshot)) {
      return null;
    }
    return (original: original, modified: modified);
  }

  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) async {
    if (_cloudConversationId != null) return const [];
    final res = await _runGit([
      'log',
      '-n',
      '$limit',
      '--pretty=format:%h%x1f%s%x1f%an%x1f%cr',
    ]);
    if (!res.ok || res.stdout.isEmpty) return const [];
    final out = <({String hash, String subject, String author, String when})>[];
    for (final line in const LineSplitter().convert(res.stdout)) {
      final p = line.split('\x1f');
      if (p.length >= 4) {
        out.add((hash: p[0], subject: p[1], author: p[2], when: p[3]));
      }
    }
    return out;
  }

  Future<({bool ok, String output})> gitStashPush([String message = '']) {
    if (_cloudConversationId != null) {
      return Future.value((
        ok: false,
        output: 'This Git action is not available in Cloud conversations.',
      ));
    }
    return _runWorkingTreeGit(
      message.trim().isEmpty
          ? ['stash', 'push', '-u']
          : ['stash', 'push', '-u', '-m', message.trim()],
    );
  }

  Future<({bool ok, String output})> gitStashPop() {
    if (_cloudConversationId != null) {
      return Future.value((
        ok: false,
        output: 'This Git action is not available in Cloud conversations.',
      ));
    }
    return _runWorkingTreeGit(['stash', 'pop']);
  }

  /// Fetches commit changed files and line stats via `GetCommitDetails`.
  Future<CommitDetails?> getCommitDetails(
    String commitId, {
    String? workspaceUri,
  }) async {
    final trimmed = commitId.trim();
    if (trimmed.isEmpty || !_session.serverStatus.isRunning) return null;
    final ws = workspaceUri ?? _effectiveVcsWorkspaceUri;
    if (ws == null || ws.isEmpty) return null;
    try {
      final resp = await _rpc('GetCommitDetails', {
        'workspaceUri': ws,
        'commitId': trimmed,
      });
      return CommitDetails.fromJson(trimmed, resp);
    } catch (e) {
      _reportCaught('COMMIT_DETAILS', e, null, 'DEBUG');
      return null;
    }
  }

  /// Fetches GitHub PR statuses via `GetGitHubPullRequests`.
  Future<List<GitHubPullRequestStatus>> getGitHubPullRequests(
    List<GitHubPullRequestRef> refs,
  ) async {
    if (refs.isEmpty || !_session.serverStatus.isRunning) return const [];
    try {
      final resp = await _rpc('GetGitHubPullRequests', {
        'pullRequests': [for (final r in refs) r.toJson()],
      });
      final raw = resp['statuses'] as List<dynamic>? ?? const [];
      return List<GitHubPullRequestStatus>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(GitHubPullRequestStatus.fromJson),
      );
    } catch (e) {
      _reportCaught('GITHUB_PRS', e, null, 'DEBUG');
      return const [];
    }
  }

  /// Deletes a Git worktree via `DeleteWorktree`.
  Future<({bool ok, String? error})> deleteWorktree({
    required String worktreeDirUri,
    String? repoUri,
  }) async {
    final wt = worktreeDirUri.trim();
    if (wt.isEmpty || !_session.serverStatus.isRunning) {
      return (ok: false, error: 'Language server is not running.');
    }
    final repo = (repoUri ?? _effectiveVcsWorkspaceUri ?? '').trim();
    try {
      final resp = await _rpc('DeleteWorktree', {
        'worktreeDirUri': wt,
        if (repo.isNotEmpty) 'repoUri': repo,
      });
      final err =
          (resp['errorMessage'] ?? resp['error_message'] ?? '').toString().trim();
      final ok = resp['success'] != false && err.isEmpty;
      return (ok: ok, error: err.isEmpty ? null : err);
    } catch (e) {
      _reportCaught('DELETE_WORKTREE', e);
      return (ok: false, error: e.toString());
    }
  }

  /// Checks out a commit via `CheckoutCommit`.
  Future<({bool ok, String? error})> checkoutCommit(
    String commitId, {
    String? workspaceUri,
    String? mode,
  }) async {
    final cid = commitId.trim();
    final ws = (workspaceUri ?? _effectiveVcsWorkspaceUri ?? '').trim();
    if (cid.isEmpty || ws.isEmpty || !_session.serverStatus.isRunning) {
      return (ok: false, error: 'Workspace or commit ID missing.');
    }
    try {
      await _rpc('CheckoutCommit', {
        'workspaceUri': ws,
        'commitId': cid,
        'mode': ?mode,
      });
      return (ok: true, error: null);
    } catch (e) {
      _reportCaught('CHECKOUT_COMMIT', e);
      return (ok: false, error: e.toString());
    }
  }

  /// Fetches repository branch metadata via `GetRepoInfos`.
  Future<List<RepoInfoItem>> getRepoInfos(List<String> repoUris) async {
    final cleaned = repoUris
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (cleaned.isEmpty || !_session.serverStatus.isRunning) return const [];
    try {
      final resp = await _rpc('GetRepoInfos', {'repoUris': cleaned});
      final raw = resp['repos'] as List<dynamic>? ?? const [];
      return List<RepoInfoItem>.unmodifiable(
        raw.whereType<Map<String, dynamic>>().map(RepoInfoItem.fromJson),
      );
    } catch (e) {
      _reportCaught('GET_REPO_INFOS', e, null, 'DEBUG');
      return const [];
    }
  }
}
