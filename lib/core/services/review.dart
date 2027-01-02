import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../chat/state.dart';
import '../controllers/workspace.dart';
import '../diag_reporter.dart';
import '../git_discard.dart';
import '../models.dart';
import '../session.dart';
import 'git.dart';

class ReviewService {
  ReviewService({
    required this._git,
    required this._readActiveConversationSummary,
    required this._workspace,
    required this._session,
    required this._state,
    required this._isFileDirty,
    required this._notify,
    required this._refreshActiveDiffs,
    this._rpc,
  });

  final GitService _git;
  final ConversationSummary? Function() _readActiveConversationSummary;
  final WorkspaceController _workspace;
  final ServerSession _session;
  final ConversationState _state;
  final bool Function(String) _isFileDirty;
  final NotifyChanges _notify;
  final Future<void> Function() _refreshActiveDiffs;
  final RpcCall? _rpc;

  /// Discards file edits on the server via `DiscardFileChanges`.
  Future<bool> discardFileChanges(
    List<String> uris, {
    String? workspaceUri,
  }) async {
    final rpc = _rpc;
    if (rpc == null || !_session.serverStatus.isRunning || uris.isEmpty) {
      return false;
    }
    final resolvedWs = workspaceUri ?? _workspace.activeVcsWorkspaceUri;
    if (resolvedWs == null || resolvedWs.isEmpty) {
      return false;
    }
    final context = _session.serverContext;
    try {
      await rpc('DiscardFileChanges', {
        'workspaceUri': resolvedWs,
        'uris': uris,
      });
      if (_session.disposed || context != _session.serverContext) return true;
      await _refreshActiveDiffs();
      return true;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'DiscardFileChanges failed: $e';
        _notify({});
      }
      return false;
    }
  }

  Future<bool> revertFileDiff(FileDiffItem diff, {String? patched}) {
    final content = patched ?? diff.originalContent;
    return _applyReviewChange(
      diff,
      expected: utf8.encode(diff.modifiedContent),
      replacement:
          patched == null && diff.isNewFile && diff.originalContent.isEmpty
          ? null
          : utf8.encode(content),
      text: content,
    );
  }

  List<String> _reviewWorkspaceRoots() {
    final roots = <String>[];
    final activeWs = _git.activeRepoFsPath;
    if (activeWs != null && activeWs.isNotEmpty) {
      roots.add(activeWs);
    } else {
      final conv = _readActiveConversationSummary();
      if (conv != null) {
        for (final uri in conv.workspaceUris) {
          final fs = fileUriToPath(uri);
          if (fs.isNotEmpty) roots.add(fs);
        }
      }
    }
    return roots;
  }

  static File _validateReviewTargetFile(String uri, List<String> roots) {
    final rawPath = fileUriToPath(uri);
    if (rawPath.isEmpty) {
      throw StateError('Invalid file path');
    }
    final filePath = p.normalize(p.absolute(rawPath));
    if (roots.isEmpty) {
      throw StateError('No active workspace for review revert');
    }

    String? matchedRoot;
    String? matchedFilePath;
    for (final rawRoot in roots) {
      final normRoot = p.normalize(p.absolute(rawRoot));
      final String resolvedRoot;
      try {
        resolvedRoot = p.normalize(
          Directory(normRoot).resolveSymbolicLinksSync(),
        );
      } on FileSystemException {
        continue;
      }
      if (FileSystemEntity.typeSync(resolvedRoot, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      if (p.isWithin(resolvedRoot, filePath)) {
        matchedRoot = resolvedRoot;
        matchedFilePath = filePath;
        break;
      }
      if (p.isWithin(normRoot, filePath)) {
        final candidate = p.normalize(
          p.join(resolvedRoot, p.relative(filePath, from: normRoot)),
        );
        if (p.isWithin(resolvedRoot, candidate)) {
          matchedRoot = resolvedRoot;
          matchedFilePath = candidate;
          break;
        }
      }
    }
    if (matchedRoot == null || matchedFilePath == null) {
      throw StateError('Refusing to revert outside the active workspace');
    }

    var dir = p.dirname(matchedFilePath);
    while (!p.equals(dir, matchedRoot)) {
      if (!p.isWithin(matchedRoot, dir)) {
        throw StateError('Refusing to revert outside the active workspace');
      }
      final dirType = FileSystemEntity.typeSync(dir, followLinks: false);
      if (dirType == FileSystemEntityType.link ||
          FileSystemEntity.isLinkSync(dir)) {
        throw StateError('Refusing to traverse symlinked directory: $dir');
      }
      if (dirType != FileSystemEntityType.directory &&
          dirType != FileSystemEntityType.notFound) {
        throw StateError('Expected directory inside workspace: $dir');
      }
      dir = p.dirname(dir);
    }

    final targetType = FileSystemEntity.typeSync(
      matchedFilePath,
      followLinks: false,
    );
    if (targetType == FileSystemEntityType.link ||
        FileSystemEntity.isLinkSync(matchedFilePath)) {
      throw StateError('Refusing to follow symlink target: $matchedFilePath');
    }
    if (targetType != FileSystemEntityType.file &&
        targetType != FileSystemEntityType.notFound) {
      throw StateError('Only regular files can be reverted');
    }
    return File(matchedFilePath);
  }

  static bool _matchesPin(File file, File pin, bool pinnedByHardLink) =>
      pinnedByHardLink
      ? FileSystemEntity.identicalSync(file.path, pin.path)
      : filesHaveIdenticalBytesSync(file, pin);

  static void _checkReviewBase(
    File file,
    File? pin,
    List<int> expected, {
    bool pinnedByHardLink = true,
  }) {
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (pin == null &&
        type == FileSystemEntityType.notFound &&
        expected.isEmpty) {
      return;
    }
    if (pin != null &&
        type == FileSystemEntityType.file &&
        _matchesPin(file, pin, pinnedByHardLink)) {
      final beforeRead = pinnedByHardLink ? null : stampDiscardFile(file.path);
      final input = file.openSync();
      try {
        if (input.lengthSync() == expected.length) {
          var offset = 0;
          while (offset < expected.length) {
            final part = input.readSync(
              min(64 * 1024, expected.length - offset),
            );
            if (part.isEmpty) break;
            for (final byte in part) {
              if (byte != expected[offset]) {
                throw StateError('File changed on disk. Refresh Review first.');
              }
              offset++;
            }
          }
          if (offset == expected.length &&
              input.readByteSync() == -1 &&
              (beforeRead == null ||
                  stampDiscardFile(file.path) == beforeRead) &&
              _matchesPin(file, pin, pinnedByHardLink)) {
            return;
          }
        }
      } finally {
        input.closeSync();
      }
    }
    throw StateError('File changed on disk. Refresh Review first.');
  }

  static Future<void> _cleanReviewFiles(List<File?> files) async {
    for (final file in files.nonNulls) {
      try {
        await file.delete();
      } on PathNotFoundException {
        continue;
      } catch (e) {
        reportCaughtError('REVIEW_CLEANUP', e);
      }
    }
  }

  static Future<({File? pin, File? staged, bool pinnedByHardLink})>
  _prepareReviewChange(
    String uri,
    List<String> roots,
    List<int> expected,
    List<int>? replacement,
  ) => runDiscardFileOp(() async {
    final file = _validateReviewTargetFile(uri, roots);
    final exists =
        FileSystemEntity.typeSync(file.path, followLinks: false) ==
        FileSystemEntityType.file;
    final id = Random.secure().nextInt(1 << 32).toRadixString(16);
    final prefix = p.join(file.parent.path, '.agy-review-$pid-$id');
    File? pin;
    File? staged;
    var pinnedByHardLink = true;
    try {
      if (exists) {
        final original = File('$prefix.original');
        pinnedByHardLink = pinFileExclusiveSync(file, original);
        pin = original;
      }
      _checkReviewBase(
        file,
        pin,
        expected,
        pinnedByHardLink: pinnedByHardLink,
      );
      if (replacement != null) {
        file.parent.createSync(recursive: true);
        _validateReviewTargetFile(uri, roots);
        staged = File('$prefix.tmp')..createSync(exclusive: true);
        final output = staged.openSync(mode: FileMode.write);
        try {
          if (exists &&
              !Platform.isWindows &&
              FileSystemEntity.typeSync(file.path, followLinks: false) ==
                  FileSystemEntityType.file) {
            tryPreserveFileModeSync(file.statSync().mode, staged.path);
          }
          output.writeFromSync(replacement);
          output.flushSync();
        } finally {
          output.closeSync();
        }
      }
      return (pin: pin, staged: staged, pinnedByHardLink: pinnedByHardLink);
    } catch (_) {
      await _cleanReviewFiles([staged, pin]);
      rethrow;
    }
  });

  static Future<void> _commitReviewChange(
    String uri,
    List<String> roots,
    List<int> expected,
    ({File? pin, File? staged, bool pinnedByHardLink}) change,
  ) => runDiscardFileOp(
    () => commitReviewChangeSync(
      uri,
      roots,
      expected,
      (pin: change.pin, staged: change.staged),
      pinnedByHardLink: change.pinnedByHardLink,
    ),
  );

  static void commitReviewChangeSync(
    String uri,
    List<String> roots,
    List<int> expected,
    ({File? pin, File? staged}) change, {
    bool pinnedByHardLink = true,
  }) {
    final file = _validateReviewTargetFile(uri, roots);
    final (:pin, :staged) = change;
    final before = stampDiscardFile(file.path);
    _checkReviewBase(file, pin, expected, pinnedByHardLink: pinnedByHardLink);
    _validateReviewTargetFile(uri, roots);
    if (stampDiscardFile(file.path) != before ||
        (pin != null && !_matchesPin(file, pin, pinnedByHardLink))) {
      throw StateError('File was changed during review revert');
    }
    if (pin == null) {
      if (staged != null) publishFileExclusiveSync(staged, file);
      return;
    }

    final backup = File('${pin.path}.backup')..createSync(exclusive: true);
    try {
      file.renameSync(backup.path);
    } catch (e) {
      backup.deleteSync();
      rethrow;
    }
    try {
      _checkReviewBase(
        backup,
        pin,
        expected,
        pinnedByHardLink: pinnedByHardLink,
      );
      _validateReviewTargetFile(uri, roots);
      if (staged != null) {
        publishFileExclusiveSync(staged, file);
      } else if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw StateError('A file appeared during review revert');
      }
    } catch (error) {
      try {
        _validateReviewTargetFile(uri, roots);
        if (FileSystemEntity.typeSync(backup.path, followLinks: false) !=
            FileSystemEntityType.file) {
          throw StateError('Backup is not a regular file');
        }
        publishFileExclusiveSync(backup, file);
        backup.deleteSync();
      } catch (_) {
        throw StateError(
          'Review revert conflict: $error. File retained at ${backup.path}',
        );
      }
      throw StateError('Review revert conflict: $error');
    }
    backup.deleteSync();
  }

  static bool _sameFileDiff(FileDiffItem a, FileDiffItem b) =>
      identical(a, b) ||
      (a.uri == b.uri &&
          a.originalContent == b.originalContent &&
          a.modifiedContent == b.modifiedContent &&
          a.isArtifactFile == b.isArtifactFile &&
          a.isNewFile == b.isNewFile &&
          a.isNoop == b.isNoop &&
          a.hasModelEdited == b.hasModelEdited);

  Future<bool> _applyReviewChange(
    FileDiffItem diff, {
    required List<int> expected,
    required List<int>? replacement,
    required String text,
  }) async {
    final uri = diff.uri;
    final target = WorkspaceController.fileKey(uri);
    final generation = _workspace.workspaceGeneration;
    final serverContext = _session.serverContext;
    ({File? pin, File? staged, bool pinnedByHardLink})? prepared;
    var reserved = false;
    void checkReview() {
      if (_session.disposed ||
          generation != _workspace.workspaceGeneration ||
          serverContext != _session.serverContext ||
          _workspace.gitWorkingTreeBusy ||
          !_state.activeDiffs.any((item) => _sameFileDiff(item, diff)) ||
          _isFileDirty(uri) ||
          _workspace.savingFiles.contains(target) ||
          (!reserved && _workspace.savingTargets.contains(target)) ||
          _workspace.fileEdits.values.any((edit) => edit.target == target)) {
        throw StateError(
          'File or review changed. Save edits and refresh Review first.',
        );
      }
    }

    try {
      final isCloud = _workspace.activeCloudConversationId != null;
      final isSshRemote =
          !isCloud &&
          _session.activeRemoteId != null &&
          _session.activeRemoteId!.isNotEmpty;
      if (isCloud) {
        if (!_session.disposed) {
          _session.lastError =
              'Reverting file diffs is not supported in remote conversations.';
          _notify({});
        }
        return false;
      }
      if (isSshRemote) {
        if (replacement == null ||
            identical(text, diff.originalContent) ||
            text == diff.originalContent) {
          return await discardFileChanges([uri]);
        }
        if (!_session.disposed) {
          _session.lastError =
              'Per-hunk revert is not supported on remote SSH workspaces.';
          _notify({});
        }
        return false;
      }
      final kind = WorkspaceController.classifyFilePreviewKind(
        fileUriToPath(uri),
      );
      if (kind == FilePreviewKind.binary ||
          kind == FilePreviewKind.image ||
          diff.originalContent.contains('\uFFFD') ||
          text.contains('\uFFFD') ||
          (replacement != null &&
              WorkspaceController.isLikelyBinaryBytes(replacement))) {
        throw StateError('Review cannot restore this file as UTF-8 text.');
      }
      if (_session.disposed || _workspace.gitWorkingTreeBusy) {
        throw StateError(
          _workspace.gitWorkingTreeBusy
              ? 'Wait for the current Git operation to finish before reverting.'
              : 'Controller is disposed.',
        );
      }
      checkReview();
      _workspace.savingTargets.add(target);
      reserved = true;
      final roots = _reviewWorkspaceRoots();
      final change = await _prepareReviewChange(
        uri,
        roots,
        expected,
        replacement,
      );
      prepared = change;
      checkReview();
      await _commitReviewChange(uri, roots, expected, change);
      if (_session.disposed ||
          generation != _workspace.workspaceGeneration ||
          serverContext != _session.serverContext) {
        return true;
      }
      if (_workspace.lastOpenKey == target) {
        _workspace.currentWorkingTreeRevision++;
      }
      if (_workspace.openedFileUri != null &&
          WorkspaceController.fileKey(_workspace.openedFileUri!) == target &&
          !_workspace.fileEdits.containsKey(target)) {
        _workspace.openedFileReadOnlyEncoding = false;
        if (replacement == null) {
          _workspace.openedFileUri = null;
          _workspace.openedFileContent = '';
          _workspace.openedFileBase = null;
          _workspace.openedFileTarget = null;
          _workspace.openedFileRemote = false;
          _workspace.openedFileSizeBytes = null;
        } else {
          _workspace.openedFileContent = utf8.decode(replacement);
          _workspace.openedFileBase = replacement;
          _workspace.openedFileTarget = target;
          _workspace.openedFileRemote = false;
          _workspace.openedFileSizeBytes = replacement.length;
        }
      }
      _notify({ChangeSlice.workspace});
      await _refreshActiveDiffs();
      return true;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'Failed to revert ${diff.displayName}: $e';
        _notify({});
      }
      return false;
    } finally {
      if (prepared case final change?) {
        await _cleanReviewFiles([change.staged, change.pin]);
      }
      if (reserved) {
        _workspace.savingTargets.remove(target);
        if (!_session.disposed) _notify({ChangeSlice.workspace});
      }
    }
  }
}
