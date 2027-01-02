import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../agy_ffi.dart';
import '../git_discard.dart';
import '../models.dart';
import '../session.dart';

enum FilePreviewKind { text, markdown, notebook, image, binary }

const Set<String> _kImageExtensions = {
  '.png',
  '.jpg',
  '.jpeg',
  '.webp',
  '.gif',
  '.bmp',
};

const Set<String> _kBinaryExtensions = {
  '.pdf',
  '.docx',
  '.doc',
  '.xlsx',
  '.xls',
  '.pptx',
  '.ppt',
  '.zip',
  '.7z',
  '.rar',
  '.tar',
  '.gz',
  '.bz2',
  '.xz',
  '.exe',
  '.dll',
  '.so',
  '.dylib',
  '.msi',
  '.apk',
  '.ipa',
  '.mp4',
  '.mkv',
  '.avi',
  '.mov',
  '.webm',
  '.mp3',
  '.wav',
  '.flac',
  '.ogg',
  '.sqlite',
  '.db',
  '.pb',
  '.bin',
  '.wasm',
  '.ico',
  '.ttf',
  '.otf',
  '.woff',
  '.woff2',
};

class WorkspaceController {
  WorkspaceController({
    required this._callIsFileDirty,
    required this._readCanNavigateFileBack,
    required this._callOpenFile,
    required this._readCanNavigateFileForward,
    required this._session,
    required this._rpc,
    required this._refreshSlashCommands,
    required this._notify,
    required this._reportCaught,
    required this._stopWatch,
    required this._releaseInactiveCaches,
    required this._updateClientSettings,
    required this._watchPlugins,
    required this._refreshPlugins,
    required this._refreshCustomizations,
    required this._refreshTriggersAndSidecars,
    required this._refreshMcpServers,
    required this._callLoadDirectory,
    required this._watch,
    required this._recordBreadcrumb,
    this._readActiveCascadeId,
    this._readActiveIsCloud,
    this._readActiveConversationSummary,
    this._warmUpCloudEnvironment,
    this._readArtifactSnapshotUrl,
  });

  final bool Function(String) _callIsFileDirty;
  final bool Function() _readCanNavigateFileBack;
  final Future<void> Function(String, {bool recordHistory}) _callOpenFile;
  final bool Function() _readCanNavigateFileForward;
  final ServerSession _session;
  final RpcCall _rpc;
  final Future<void> Function({bool force, bool clearOnError})
  _refreshSlashCommands;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final void Function(String) _stopWatch;
  final void Function({bool includeLiveImages}) _releaseInactiveCaches;
  final void Function(ClientSettings) _updateClientSettings;
  final void Function() _watchPlugins;
  final Future<void> Function() _refreshPlugins;
  final Future<void> Function() _refreshCustomizations;
  final Future<void> Function() _refreshTriggersAndSidecars;
  final Future<void> Function() _refreshMcpServers;
  final Future<void> Function(String) _callLoadDirectory;
  final void Function(String, String, String, Map<String, dynamic>) _watch;
  final void Function(String) _recordBreadcrumb;
  final String? Function()? _readActiveCascadeId;
  final bool Function()? _readActiveIsCloud;
  final ConversationSummary? Function()? _readActiveConversationSummary;
  final Future<void> Function(String cascadeId, {bool force})?
  _warmUpCloudEnvironment;
  final String? Function(String uri)? _readArtifactSnapshotUrl;

  final Map<String, String> _urlArtifactCache = {};

  static String? _validatedHttpUrl(String? raw) {
    if (raw == null) return null;
    final clean = raw.trim();
    if (clean.isEmpty) return null;
    final parsed = Uri.tryParse(clean);
    if (parsed == null) return null;
    final scheme = parsed.scheme.toLowerCase();
    return ((scheme == 'http' || scheme == 'https') && parsed.host.isNotEmpty)
        ? clean
        : null;
  }

  /// Reads and parses an Antigravity `.url.json` / `.url` artifact into its
  /// target `http`/`https` URL, mirroring `NJ` in `ref_ui/main.js`.
  Future<String?> resolveUrlArtifact(String fileUri, {String? knownUrl}) async {
    final direct = _validatedHttpUrl(knownUrl);
    if (direct != null) return direct;
    if (!isUrlArtifactUri(fileUri)) return null;
    final fromSnapshot = _validatedHttpUrl(
      _readArtifactSnapshotUrl?.call(fileUri),
    );
    if (fromSnapshot != null) return fromSnapshot;
    final parsed = parseFileLineFragment(fileUri);
    final path = fileUriToPath(parsed.cleanUri);
    if (path.isEmpty) return null;
    final normalizedUri = parsed.cleanUri.startsWith('file://')
        ? parsed.cleanUri
        : pathToFileUri(path);
    final cloudId = activeCloudConversationId;
    final preferServer =
        cloudId != null ||
        (_session.activeRemoteId != null &&
            _session.activeRemoteId!.isNotEmpty);
    final cacheKey = '${cloudId ?? ''}\x00$normalizedUri';
    // Local URL artifacts are small and editable; always read the current file
    // instead of returning a stale, unversioned cache entry. Retain the remote
    // cache for Cloud/SSH artifacts when the server becomes unavailable.
    if (preferServer) {
      final cached = _urlArtifactCache[cacheKey];
      if (cached != null) return cached;
    }

    try {
      List<int>? bytes;
      if (!preferServer) {
        bytes = await readWorkingFile(File(path), limit: 64 * 1024);
      }
      if (bytes == null && _session.serverStatus.isRunning) {
        bytes = await _readServerFile(normalizedUri, maxBytes: 64 * 1024);
      }
      if (bytes == null || bytes.isEmpty) return null;
      final url = extractUrlArtifactTarget(
        utf8.decode(bytes, allowMalformed: true),
      );
      if (url != null && preferServer) {
        if (_urlArtifactCache.length >= 256) {
          _urlArtifactCache.remove(_urlArtifactCache.keys.first);
        }
        _urlArtifactCache[cacheKey] = url;
      }
      return url;
    } catch (e) {
      _reportCaught('URL_ARTIFACT_READ', e, null, 'DEBUG');
      return null;
    }
  }

  /// Reads a Cloud/SSH file via chunked `ReadFile` (up to 200 MB).
  /// When [fileUri] matches the currently opened preview, uses its captured
  /// source scope (serverContext, Cloud conversationId, SSH remoteId) so
  /// switching chats or hosts never silently reads from a different source.
  Future<({bool ok, Uint8List? bytes, String? error})> readRemoteFileBytes(
    String fileUri,
  ) async {
    if (_session.disposed || !_session.serverStatus.isRunning) {
      return (ok: false, bytes: null, error: 'Language server is not running.');
    }
    final parsed = parseFileLineFragment(fileUri);
    final path = fileUriToPath(parsed.cleanUri);
    if (path.isEmpty) {
      return (ok: false, bytes: null, error: 'Invalid file URI.');
    }
    final normalizedUri = parsed.cleanUri.startsWith('file://')
        ? parsed.cleanUri
        : pathToFileUri(path);
    final matchesOpened =
        openedFileUri != null && fileKey(openedFileUri!) == fileKey(normalizedUri);
    String? cloudOverride;
    String? remoteOverride;
    var useOverrides = false;
    if (matchesOpened && openedFileSourceScope != null) {
      if (openedFileServerContext != null &&
          openedFileServerContext != _session.serverContext) {
        return (
          ok: false,
          bytes: null,
          error: 'Cannot download file because the active host changed.',
        );
      }
      if (openedFileRemoteId != _session.activeRemoteId) {
        return (
          ok: false,
          bytes: null,
          error: 'Cannot download file because the active remote host changed.',
        );
      }
      if (openedFileFromCloud) {
        cloudOverride = openedFileCloudId;
        remoteOverride = openedFileRemoteId;
        useOverrides = true;
      } else if (openedFileSourceScope == 'local' &&
          activeCloudConversationId != null) {
        return (
          ok: false,
          bytes: null,
          error:
              'Cannot download local file from an active Cloud conversation.',
        );
      }
    }
    try {
      final bytes = await _readServerFile(
        normalizedUri,
        maxBytes: maxRemoteDownloadBytes,
        cloudIdOverride: cloudOverride,
        remoteIdOverride: remoteOverride,
        useOverrides: useOverrides,
      );
      if (bytes == null) {
        return (ok: false, bytes: null, error: 'File content is unavailable.');
      }
      return (
        ok: true,
        bytes: bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
        error: null,
      );
    } catch (e) {
      _reportCaught('REMOTE_DOWNLOAD', e, null, 'DEBUG');
      return (ok: false, bytes: null, error: e.toString());
    }
  }

  /// Downloads a Cloud/SSH file via chunked `ReadFile` (up to 200 MB) and
  /// writes it asynchronously to [destinationPath].
  Future<({bool ok, int bytes, String? error})> downloadRemoteFile(
    String fileUri,
    String destinationPath,
  ) async {
    final res = await readRemoteFileBytes(fileUri);
    if (!res.ok || res.bytes == null) {
      return (ok: false, bytes: 0, error: res.error);
    }
    try {
      final target = File(destinationPath);
      await target.parent.create(recursive: true);
      await target.writeAsBytes(res.bytes!, flush: true);
      return (ok: true, bytes: res.bytes!.length, error: null);
    } catch (e) {
      _reportCaught('REMOTE_DOWNLOAD', e, null, 'DEBUG');
      return (ok: false, bytes: 0, error: e.toString());
    }
  }

  static bool _isVmNotRunningError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('vmnotrunning') ||
        msg.contains('vm is not running') ||
        msg.contains('vm not running') ||
        msg.contains('environment is stopped') ||
        msg.contains('sandbox is stopped');
  }

  String? get activeCloudConversationId {
    if (_readActiveIsCloud?.call() != true) return null;
    final id = _readActiveCascadeId?.call()?.trim();
    return (id != null && id.isNotEmpty) ? id : null;
  }

  String? get _activeCloudConversationId => activeCloudConversationId;

  String? get activeCloudWorkspaceUri {
    if (activeCloudConversationId == null) return null;
    final summaryUris = _readActiveConversationSummary?.call()?.workspaceUris;
    if (summaryUris != null) {
      for (final uri in summaryUris) {
        final trimmed = uri.trim();
        if (trimmed.isNotEmpty) {
          return trimmed.startsWith('file://')
              ? trimmed
              : pathToFileUri(trimmed);
        }
      }
    }
    return 'file:///home/antigravity';
  }

  String? get activeVcsWorkspaceUri =>
      activeCloudConversationId != null
          ? activeCloudWorkspaceUri
          : _session.settings.activeWorkspaceUri;

  List<String> trackedWorkspaces = const [];
  String? currentDirUri;
  List<WorkspaceEntry> _dirEntries = const [];
  int _directoryRequest = 0;
  int workspaceGeneration = 0;
  final gitRoots = <String, String>{};
  final resolvedWorkspaceKeys = <String, String>{};
  final _sweptReviewRoots = <String>{};
  String? _vcsStreamId;
  String? _vcsWorkspaceUri;
  String? _vcsConversationId;
  int _vcsWatchSeq = 0;
  String? openedFileUri;
  String openedFileContent = '';
  List<int>? openedFileBase;
  String? openedFileTarget;
  bool openedFileRemote = false;
  bool openedFileFromCloud = false;
  int? openedFileServerContext;
  String? openedFileCloudId;
  String? openedFileRemoteId;
  String? openedFileSourceScope;
  bool openedFileReadOnlyEncoding = false;

  final fileEdits =
      <
        String,
        ({
          int revision,
          String text,
          bool prependBom,
          List<int>? base,
          String? target,
          bool remote,
        })
      >{};

  final fileConflicts =
      <String, ({List<int>? disk, String target, bool remote})>{};

  static const maxTextPreviewBytes = 2 * 1024 * 1024;
  static const maxImagePreviewBytes = 16 * 1024 * 1024;
  static const maxRemoteDownloadBytes = 200 * 1024 * 1024;
  final savingFiles = <String>{};
  final savingTargets = <String>{};
  final activeWorkingTreeOps = <int, ({String workspaceKey, String? repoKey})>{};
  final activeWorkingTreeAliases = <int, String>{};
  int gitWorkingTreeOp = 0;
  int currentWorkingTreeRevision = 0;
  int _fileRevision = 0;
  int openRequest = 0;
  String? lastOpenKey;

  bool get gitWorkingTreeBusy =>
      isGitWorkingTreeBusyFor(_session.settings.activeWorkspaceUri);

  static String _normalizeBusyKey(String key) {
    final stripped = stripWindowsVerbatimPrefix(key);
    final normalized = Platform.isWindows ? stripped.toLowerCase() : stripped;
    // Trim trailing separators without collapsing roots (`/` or `C:\`).
    final trimmed = normalized.replaceFirst(
      RegExp(r'(?<![A-Za-z]:)[\\/]+$'),
      '',
    );
    return trimmed.isEmpty ? normalized : trimmed;
  }

  bool isGitWorkingTreeBusyFor(String? workspaceUriOrPath) {
    if (activeWorkingTreeOps.isEmpty) return false;
    if (workspaceUriOrPath == null || workspaceUriOrPath.isEmpty) return false;
    final rawWsKey = fileKey(workspaceUriOrPath);
    final wsKey = _normalizeBusyKey(rawWsKey);
    final rawResolvedWsKey =
        resolvedWorkspaceKeys[rawWsKey] ?? resolvedWorkspaceKeys[wsKey];
    final resolvedWsKey = rawResolvedWsKey == null
        ? null
        : _normalizeBusyKey(rawResolvedWsKey);
    String? repoKey;
    for (final entry in gitRoots.entries) {
      final entryKey = _normalizeBusyKey(fileKey(entry.key));
      if (entryKey == wsKey ||
          (resolvedWsKey != null && entryKey == resolvedWsKey)) {
        repoKey = _normalizeBusyKey(fileKey(entry.value));
        break;
      }
    }
    for (final entry in activeWorkingTreeOps.entries) {
      final op = entry.value;
      final opWsKey = _normalizeBusyKey(op.workspaceKey);
      final opRepoKey = op.repoKey == null
          ? null
          : _normalizeBusyKey(op.repoKey!);
      final rawOpAlias = activeWorkingTreeAliases[entry.key];
      final opAlias = rawOpAlias == null
          ? null
          : _normalizeBusyKey(rawOpAlias);
      final opKey = opRepoKey ?? opWsKey;
      final matchesWorkspace =
          wsKey == opWsKey ||
          (resolvedWsKey != null && resolvedWsKey == opWsKey) ||
          (opAlias != null &&
              (wsKey == opAlias ||
                  (resolvedWsKey != null && resolvedWsKey == opAlias))) ||
          (opRepoKey != null &&
              (wsKey == opRepoKey ||
                  p.isWithin(opRepoKey, wsKey) ||
                  (resolvedWsKey != null &&
                      (resolvedWsKey == opRepoKey ||
                          p.isWithin(opRepoKey, resolvedWsKey)))));
      final matchesRepo =
          repoKey != null &&
          (repoKey == opKey ||
              p.isWithin(opKey, repoKey) ||
              (opRepoKey == null && p.isWithin(repoKey, opWsKey)));
      if (matchesWorkspace || matchesRepo) {
        return true;
      }
    }
    return false;
  }

  FilePreviewKind openedFileKind = FilePreviewKind.text;

  int? openedFileSizeBytes;

  int? _openedFileHighlightStart;

  int? _openedFileHighlightEnd;

  final List<String> _fileNavHistory = [];
  int _fileNavIndex = -1;
  List<String> _searchResults = const [];
  int _fileSearchRequestId = 0;

  VcsState _vcsState = const VcsState();

  String _currentFileSourceScope({
    String? cloudIdOverride,
    String? remoteIdOverride,
    bool useOverrides = false,
  }) {
    final profileId = _session.settings.activeAccountId;
    final cloudId = useOverrides ? cloudIdOverride : _activeCloudConversationId;
    if (cloudId != null && cloudId.isNotEmpty) {
      return 'cloud:$profileId:$cloudId';
    }
    final remoteId = useOverrides ? remoteIdOverride : _session.activeRemoteId;
    if (remoteId != null && remoteId.isNotEmpty) {
      return 'remote:$profileId:$remoteId';
    }
    return 'local';
  }

  /// Returns an edit/conflict map key isolated by file source (local vs SSH
  /// remote host vs Cloud conversation). Local files retain plain [fileKey]
  /// for compatibility with git/review dirty checks.
  String editKeyFor(String uri, {String? scope}) {
    final resolvedScope = scope ?? _currentFileSourceScope();
    final pathKey = fileKey(uri);
    if (resolvedScope == 'local') return pathKey;
    return '$resolvedScope::$pathKey';
  }

  String get _openedFileEditKey {
    final uri = openedFileUri;
    if (uri == null) return '';
    return editKeyFor(uri, scope: openedFileSourceScope);
  }

  List<WorkspaceEntry> get dirEntries => _dirEntries;
  bool isFileDirty(String uri) => fileEdits.containsKey(editKeyFor(uri));

  int? fileEditRevision(String uri) => fileEdits[editKeyFor(uri)]?.revision;

  bool get openedFileDirty =>
      openedFileUri != null &&
      ((openedFileSourceScope == null ||
              openedFileSourceScope == _currentFileSourceScope())
          ? _callIsFileDirty(openedFileUri!)
          : fileEdits.containsKey(_openedFileEditKey));

  bool get isOpenedFileContextCurrent =>
      openedFileUri != null &&
      openedFileSourceScope != null &&
      openedFileServerContext == _session.serverContext &&
      openedFileSourceScope == _currentFileSourceScope();

  bool get openedFileReadOnly =>
      openedFileReadOnlyEncoding ||
      openedFileFromCloud ||
      activeCloudConversationId != null ||
      (openedFileUri != null &&
          openedFileSourceScope != null &&
          !isOpenedFileContextCurrent);

  bool get savingOpenedFile =>
      openedFileUri != null &&
      (savingFiles.contains(_openedFileEditKey) ||
          savingTargets.contains(openedFileTarget));

  ({List<int>? disk, String target, bool remote})? get openedFileConflict {
    final uri = openedFileUri;
    return uri == null ? null : fileConflicts[_openedFileEditKey];
  }

  static String fileKey(String uri) {
    final localPath = fileUriToPath(uri);
    if (localPath.isEmpty) return uri;
    final path = p.normalize(p.absolute(localPath));
    return Platform.isWindows ? path.toLowerCase() : path;
  }

  int? get openedFileHighlightStart => _openedFileHighlightStart;

  int? get openedFileHighlightEnd => _openedFileHighlightEnd;

  bool get canNavigateFileBack => _fileNavIndex > 0;

  bool get canNavigateFileForward =>
      _fileNavIndex >= 0 && _fileNavIndex + 1 < _fileNavHistory.length;

  Future<void> navigateFileBack() async {
    if (!_readCanNavigateFileBack()) return;
    _fileNavIndex--;
    await _callOpenFile(_fileNavHistory[_fileNavIndex], recordHistory: false);
  }

  Future<void> navigateFileForward() async {
    if (!_readCanNavigateFileForward()) return;
    _fileNavIndex++;
    await _callOpenFile(_fileNavHistory[_fileNavIndex], recordHistory: false);
  }

  /// Parses `#L123` or `#L123-L145` line fragments from a file URI/path.
  static ({String cleanUri, int? startLine, int? endLine})
  parseFileLineFragment(String rawUri) {
    final hashIdx = rawUri.indexOf('#');
    if (hashIdx < 0) {
      return (cleanUri: rawUri, startLine: null, endLine: null);
    }
    final clean = rawUri.substring(0, hashIdx);
    final frag = rawUri.substring(hashIdx + 1);
    final m = RegExp(
      r'^L?(\d+)(?:-L?(\d+))?$',
      caseSensitive: false,
    ).firstMatch(frag);
    if (m == null) {
      return (cleanUri: clean, startLine: null, endLine: null);
    }
    final start = int.tryParse(m.group(1)!);
    final end = m.group(2) != null ? int.tryParse(m.group(2)!) : start;
    return (cleanUri: clean, startLine: start, endLine: end);
  }

  static FilePreviewKind classifyFilePreviewKind(String pathOrUri) {
    final lower = pathOrUri.toLowerCase();
    final ext = p.extension(lower);
    if (_kImageExtensions.contains(ext)) return FilePreviewKind.image;
    if (ext == '.md' || ext == '.markdown' || ext == '.mdx') {
      return FilePreviewKind.markdown;
    }
    if (ext == '.ipynb') return FilePreviewKind.notebook;
    if (_kBinaryExtensions.contains(ext)) return FilePreviewKind.binary;
    return FilePreviewKind.text;
  }

  /// Heuristic binary detector matching git/VS Code: any NUL byte or
  /// excessive non-whitespace control bytes in the prefix indicates binary.
  static bool isLikelyBinaryBytes(List<int> sample) {
    if (sample.isEmpty) return false;
    var suspicious = 0;
    final len = sample.length > 4096 ? 4096 : sample.length;
    for (var i = 0; i < len; i++) {
      final b = sample[i];
      if (b == 0) return true;
      if (b < 7 || (b > 14 && b < 32 && b != 27)) {
        suspicious++;
      }
    }
    return suspicious / len > 0.15;
  }

  List<String> get searchResults => _searchResults;

  VcsState get vcsState => _vcsState;

  Future<void> refreshWorkspaces() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GetWorkspaceInfos');
      if (_session.disposed || context != _session.serverContext) return;
      final infos = resp['workspaceInfos'] as List<dynamic>? ?? const [];
      final uris = <String>[];
      for (final info in infos) {
        if (info is Map<String, dynamic>) {
          final uri = info['workspaceUri']?.toString() ?? '';
          if (uri.isNotEmpty) uris.add(uri);
        }
      }
      for (final r in _session.settings.recentWorkspaces) {
        if (!uris.contains(r)) uris.add(r);
      }
      trackedWorkspaces = uris;

      await _refreshSlashCommands();
      if (_session.disposed || context != _session.serverContext) return;
      _notify({ChangeSlice.workspace});
    } catch (e) {
      _reportCaught('WORKSPACES', e);
    }
  }

  void invalidateWorkingTreeOperation() {
    gitWorkingTreeOp++;
  }

  bool get hasVcsWatch => _vcsStreamId != null;

  void resetWorkspaceWatch({bool closePreview = false}) {
    workspaceGeneration++;
    gitRoots.clear();
    resolvedWorkspaceKeys.clear();
    invalidateWorkingTreeOperation();
    final stream = _vcsStreamId;
    _vcsStreamId = null;
    _vcsWorkspaceUri = null;
    _vcsConversationId = null;
    _vcsState = const VcsState();
    _urlArtifactCache.clear();
    if (closePreview) {
      // Close active preview on host/profile switch while preserving scoped
      // dirty drafts in fileEdits so no unsaved edits are lost or cross-written.
      closeOpenedFile();
    }
    if (stream != null) _stopWatch(stream);
    _releaseInactiveCaches();
  }

  void _ensureVcsWatch({
    required String? targetUri,
    required String? cloudConversationId,
    bool notifyOnReset = false,
  }) {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    if (targetUri == null || targetUri.isEmpty) {
      if (_vcsStreamId != null) {
        final previous = _vcsStreamId!;
        _vcsStreamId = null;
        _vcsWorkspaceUri = null;
        _vcsConversationId = null;
        _vcsState = const VcsState();
        _stopWatch(previous);
        if (notifyOnReset) _notify({ChangeSlice.workspace});
      }
      return;
    }
    if (_vcsStreamId != null &&
        _vcsWorkspaceUri == targetUri &&
        _vcsConversationId == cloudConversationId) {
      return;
    }
    final previous = _vcsStreamId;
    final stream = cloudConversationId == null
        ? 'vcs_state_$workspaceGeneration'
        : 'vcs_state_${workspaceGeneration}_${++_vcsWatchSeq}';
    _vcsStreamId = stream;
    _vcsWorkspaceUri = targetUri;
    _vcsConversationId = cloudConversationId;
    _vcsState = const VcsState();
    if (previous != null) _stopWatch(previous);
    _watch(stream, kLanguageServerService, 'WatchVersionControlState', {
      'workspaceUri': targetUri,
      'conversationId': ?cloudConversationId,
    });
    if (notifyOnReset) _notify({ChangeSlice.workspace});
  }

  void syncVcsWatchForConversation() {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final cloudId = activeCloudConversationId;
    final targetUri = cloudId != null
        ? activeCloudWorkspaceUri
        : (_session.settings.activeWorkspaceUri ?? currentDirUri);
    _ensureVcsWatch(
      targetUri: targetUri,
      cloudConversationId: cloudId,
      notifyOnReset: true,
    );
  }

  void restoreWatch() {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final cloudId = activeCloudConversationId;
    if (cloudId != null) {
      _ensureVcsWatch(
        targetUri: activeCloudWorkspaceUri,
        cloudConversationId: cloudId,
      );
      return;
    }
    final targetUri = currentDirUri;
    if (targetUri == null || targetUri.isEmpty) return;
    final context = _session.serverContext;
    final generation = workspaceGeneration;
    unawaited(
      _rpc('AddTrackedWorkspace', {'workspace': targetUri}).catchError((
        Object e,
      ) {
        if (!_session.disposed &&
            context == _session.serverContext &&
            generation == workspaceGeneration) {
          _reportCaught('TRACK_WORKSPACE', e, null, 'DEBUG');
        }
        return <String, dynamic>{};
      }),
    );
    _ensureVcsWatch(targetUri: targetUri, cloudConversationId: null);
  }

  Future<void> openWorkspace(String fsPathOrUri) async {
    if (_session.disposed) return;
    final uri = pathToFileUri(fsPathOrUri);
    final activeUri = _session.settings.activeWorkspaceUri;
    final workspaceChanged =
        activeUri == null || fileKey(activeUri) != fileKey(uri);
    final targetUri = workspaceChanged ? uri : activeUri;
    final targetKey = fileKey(targetUri);
    final fsPath = fileUriToPath(targetUri);
    if (fsPath.isNotEmpty && _sweptReviewRoots.add(targetKey)) {
      unawaited(sweepLeftoverReviewFiles(fsPath));
    }
    if (workspaceChanged) {
      resetWorkspaceWatch();
      openRequest++;
      _dirEntries = const [];
      _fileSearchRequestId++;
      _searchResults = const [];
    }
    final context = _session.serverContext;
    final generation = workspaceGeneration;
    _directoryRequest++;
    currentDirUri = targetUri;
    final recent = [
      targetUri,
      ..._session.settings.recentWorkspaces.where(
        (w) => fileKey(w) != targetKey,
      ),
    ].take(12).toList();
    _updateClientSettings(
      _session.settings.copyWith(
        activeWorkspaceUri: targetUri,
        recentWorkspaces: recent,
      ),
    );
    final alreadyTracked = trackedWorkspaces.any(
      (w) => fileKey(w) == targetKey,
    );
    if (!alreadyTracked) {
      trackedWorkspaces = [targetUri, ...trackedWorkspaces];
    }

    if (fsPath.isNotEmpty) {
      unawaited(
        Directory(fsPath)
            .resolveSymbolicLinks()
            .then((resolved) {
              if (!_session.disposed &&
                  context == _session.serverContext &&
                  generation == workspaceGeneration) {
                final resolvedKey = fileKey(resolved);
                if (resolvedWorkspaceKeys[targetKey] != resolvedKey) {
                  resolvedWorkspaceKeys[targetKey] = resolvedKey;
                  if (activeWorkingTreeOps.isNotEmpty) {
                    _notify({ChangeSlice.workspace});
                  }
                }
              }
            })
            .catchError((Object e) {
              if (e is! FileSystemException) {
                _reportCaught('WORKSPACE_RESOLVE', e, null, 'DEBUG');
              }
            }),
      );
    }

    if (!_session.disposed &&
        context == _session.serverContext &&
        generation == workspaceGeneration &&
        _session.serverStatus.isRunning) {
      final trackWorkspace = _rpc('AddTrackedWorkspace', {
        'workspace': targetUri,
      }).catchError((Object e) {
        _reportCaught('TRACK_WORKSPACE', e, null, 'DEBUG');
        return <String, dynamic>{};
      });
      if (workspaceChanged) {
        _watchPlugins();
        unawaited(_refreshPlugins());
        unawaited(_refreshCustomizations());
        unawaited(_refreshTriggersAndSidecars());
        unawaited(_refreshMcpServers());
        unawaited(
          trackWorkspace.then((_) async {
            if (!_session.disposed &&
                context == _session.serverContext &&
                generation == workspaceGeneration &&
                _session.serverStatus.isRunning) {
              await _refreshSlashCommands(
                force: !alreadyTracked || activeUri != null,
                clearOnError: true,
              );
            }
          }),
        );
      } else {
        unawaited(trackWorkspace);
      }
      await _callLoadDirectory(targetUri);
      if (_session.disposed ||
          context != _session.serverContext ||
          generation != workspaceGeneration ||
          _session.settings.activeWorkspaceUri != targetUri ||
          !_session.serverStatus.isRunning) {
        return;
      }
      if (activeCloudConversationId == null) {
        _ensureVcsWatch(targetUri: targetUri, cloudConversationId: null);
      }
    }
    _notify({ChangeSlice.workspace});
  }

  Future<void> loadDirectory(String dirUri) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final request = ++_directoryRequest;
    final generation = workspaceGeneration;
    if (currentDirUri != dirUri) _dirEntries = const [];
    currentDirUri = dirUri;
    _notify({ChangeSlice.workspace});
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _directoryRequest &&
        generation == workspaceGeneration;
    try {
      final cloudId = _activeCloudConversationId;
      final resp = await _rpc('ReadDir', {
        'uri': dirUri,
        'userInitiated': true,
        'conversationId': ?cloudId,
      });
      if (!isCurrent()) return;
      final entries =
          (resp['entries'] as List<dynamic>? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(WorkspaceEntry.fromJson)
              .toList()
            ..sort((a, b) {
              if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
              return a.name.toLowerCase().compareTo(b.name.toLowerCase());
            });
      _dirEntries = entries;
      _notify({ChangeSlice.workspace});
    } catch (e) {
      if (!isCurrent()) return;
      final cloudId = _activeCloudConversationId;
      if (cloudId != null && _isVmNotRunningError(e)) {
        unawaited(_warmUpCloudEnvironment?.call(cloudId, force: true));
        _session.lastError =
            'Cloud environment is starting up. Please try again in a moment.';
      } else {
        _session.lastError = e.toString();
      }
      _notify({});
    }
  }

  static ({String text, bool readOnlyEncoding}) decodeFileContent(
    List<int>? bytes,
  ) {
    if (bytes == null) return (text: '', readOnlyEncoding: false);
    try {
      return (text: utf8.decode(bytes), readOnlyEncoding: false);
    } on FormatException {
      // ignore-silent-catch: the error is surfaced as the editor's read-only banner.
      return (
        text: utf8.decode(bytes, allowMalformed: true),
        readOnlyEncoding: true,
      );
    }
  }

  static bool _hasUtf8Bom(List<int>? bytes) =>
      bytes != null &&
      bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF;

  // Utf8Decoder strips a leading BOM from the editor text.
  static String _textForWrite(String text, bool prependBom) =>
      prependBom ? '\uFEFF$text' : text;

  static bool _matchesEditBase(String text, List<int>? base, bool prependBom) =>
      base != null &&
      listEquals(utf8.encode(_textForWrite(text, prependBom)), base);

  Future<void> openFile(String fileUri, {bool recordHistory = true}) async {
    await _openFile(fileUri, recordHistory: recordHistory);
  }

  void closeOpenedFile() {
    if (openedFileUri == null &&
        openedFileContent.isEmpty &&
        openedFileBase == null &&
        openedFileTarget == null) {
      return;
    }
    openRequest++;
    openedFileUri = null;
    openedFileContent = '';
    openedFileBase = null;
    openedFileTarget = null;
    openedFileRemote = false;
    openedFileFromCloud = false;
    openedFileServerContext = null;
    openedFileCloudId = null;
    openedFileRemoteId = null;
    openedFileSourceScope = null;
    openedFileReadOnlyEncoding = false;
    _notify({ChangeSlice.workspace});
  }

  Future<bool> _openFile(
    String fileUri, {
    required bool recordHistory,
    int? discardRevision,
  }) async {
    final parsed = parseFileLineFragment(fileUri);
    final path = fileUriToPath(parsed.cleanUri);
    if (path.isEmpty) return false;
    final normalizedUri = parsed.cleanUri.startsWith('file://')
        ? parsed.cleanUri
        : pathToFileUri(path);
    final fsPath = fileUriToPath(normalizedUri);
    if (fsPath.isEmpty) return false;
    _recordBreadcrumb('open_file:${p.basename(fileUri)}');
    final request = ++openRequest;
    final workingTreeRevision = currentWorkingTreeRevision;
    final generation = workspaceGeneration;
    if (recordHistory) {
      if (_fileNavIndex >= 0 && _fileNavIndex + 1 < _fileNavHistory.length) {
        _fileNavHistory.removeRange(_fileNavIndex + 1, _fileNavHistory.length);
      }
      if (_fileNavHistory.isEmpty || _fileNavHistory.last != fileUri) {
        _fileNavHistory.add(fileUri);
        if (_fileNavHistory.length > 40) _fileNavHistory.removeAt(0);
      }
      _fileNavIndex = _fileNavHistory.length - 1;
    }
    final openCloudId = _activeCloudConversationId;
    final openRemoteId = _session.activeRemoteId;
    final openScope = _currentFileSourceScope(
      cloudIdOverride: openCloudId,
      remoteIdOverride: openRemoteId,
      useOverrides: true,
    );
    final key = editKeyFor(normalizedUri, scope: openScope);
    lastOpenKey = key;
    var kind = classifyFilePreviewKind(fsPath);
    final serverContext = _session.serverContext;
    var usedServer = false;
    bool isCurrent() =>
        !_session.disposed &&
        request == openRequest &&
        serverContext == _session.serverContext &&
        openScope == _currentFileSourceScope() &&
        (discardRevision == null ||
            (generation == workspaceGeneration &&
                fileEdits[key]?.revision == discardRevision &&
                !savingOpenedFile));
    try {
      final cloudId = openCloudId;
      final preferServer =
          cloudId != null || (openRemoteId != null && openRemoteId.isNotEmpty);
      final localFile = File(fsPath);
      final target = preferServer
          ? editKeyFor(fsPath, scope: openScope)
          : await fileTargetKey(fsPath);
      final stat = preferServer ? null : await localFile.stat();
      if (stat != null && stat.type == FileSystemEntityType.notFound) {
        try {
          await localFile.resolveSymbolicLinks();
        } on FileSystemException catch (e) {
          final code = e.osError?.errorCode;
          final isMissing = code == 2 || (Platform.isWindows && code == 3);
          if (!isMissing) rethrow;
        }
      }
      final sizeBytes =
          stat != null && stat.type == FileSystemEntityType.file
          ? stat.size
          : null;
      final tooLarge =
          sizeBytes != null &&
          sizeBytes >
              (kind == FilePreviewKind.image
                  ? maxImagePreviewBytes
                  : maxTextPreviewBytes);
      if (tooLarge) kind = FilePreviewKind.binary;
      if (!isCurrent()) return false;

      List<int>? disk;
      List<int>? base;
      if (kind == FilePreviewKind.image) {
        if ((preferServer ||
                (stat != null && stat.type == FileSystemEntityType.notFound)) &&
            _session.serverStatus.isRunning) {
          usedServer = true;
          base = await _readServerFile(
            normalizedUri,
            maxBytes: maxImagePreviewBytes,
          );
        }
      } else if (kind != FilePreviewKind.binary) {
        disk = preferServer ? null : await readWorkingFile(localFile);
        base = disk;
        if (disk == null &&
            (preferServer ||
                (stat != null && stat.type == FileSystemEntityType.notFound)) &&
            (preferServer ||
                !fileEdits.containsKey(key) ||
                (discardRevision != null && fileEdits[key]?.remote == true)) &&
            _session.serverStatus.isRunning) {
          usedServer = true;
          base = await _readServerFile(normalizedUri);
        }
        if (base != null &&
            kind == FilePreviewKind.text &&
            isLikelyBinaryBytes(base.take(4096).toList())) {
          kind = FilePreviewKind.binary;
          base = null;
        }
      }
      final diskTarget = preferServer ? target : await fileTargetKey(fsPath);
      final localAppeared =
          !preferServer && usedServer && await localFile.exists();
      if (!isCurrent()) return false;
      if (workingTreeRevision != currentWorkingTreeRevision || localAppeared) {
        return await _openFile(
          fileUri,
          recordHistory: false,
          discardRevision: discardRevision,
        );
      }
      if (diskTarget != target) {
        throw StateError('File target changed while opening');
      }
      if (discardRevision != null) {
        fileEdits.remove(key);
        fileConflicts.remove(key);
      }
      final latestEdit = fileEdits[key];
      final remote = usedServer && base != null;
      final effectiveBase = latestEdit == null ? base : latestEdit.base;
      final decoded = decodeFileContent(effectiveBase);
      openedFileUri = normalizedUri;
      openedFileContent = latestEdit?.text ?? decoded.text;
      openedFileReadOnlyEncoding = decoded.readOnlyEncoding;
      openedFileFromCloud = cloudId != null;
      openedFileServerContext = serverContext;
      openedFileCloudId = cloudId;
      openedFileRemoteId = openRemoteId;
      openedFileSourceScope = openScope;
      openedFileBase = effectiveBase;
      openedFileTarget = latestEdit == null ? target : latestEdit.target;
      openedFileRemote = latestEdit?.remote ?? remote;
      if (latestEdit != null) {
        final editKind = classifyFilePreviewKind(fsPath);
        if (!tooLarge || editKind != FilePreviewKind.image) kind = editKind;
        if (preferServer && latestEdit.remote) {
          // Verify reopened SSH/remote dirty draft against fresh server bytes
          // so switching hosts A -> B -> A restores the draft AND surfaces any
          // server-side change as a conflict.
          if (diskTarget == latestEdit.target &&
              listEquals(base, latestEdit.base)) {
            fileConflicts.remove(key);
          } else {
            fileConflicts[key] = (disk: base, target: diskTarget, remote: true);
          }
        } else if (!latestEdit.remote ||
            (stat != null && stat.type != FileSystemEntityType.notFound)) {
          if (!tooLarge &&
              !latestEdit.remote &&
              diskTarget == latestEdit.target &&
              listEquals(disk, latestEdit.base)) {
            fileConflicts.remove(key);
          } else {
            fileConflicts[key] = (
              disk: disk,
              target: diskTarget,
              remote: false,
            );
          }
        }
      }
      if (discardRevision == null) {
        _openedFileHighlightStart = parsed.startLine;
        _openedFileHighlightEnd = parsed.endLine;
      }
      openedFileKind = kind;
      openedFileSizeBytes = sizeBytes ?? base?.length;
      _notify({ChangeSlice.workspace});
      return true;
    } catch (e) {
      if (isCurrent()) {
        final opened = openedFileUri;
        lastOpenKey = opened == null ? null : _openedFileEditKey;
        _session.lastError = e.toString();
        _notify({});
      }
      return false;
    }
  }

  void updateOpenedFileContent(String next) {
    final uri = openedFileUri;
    if (uri == null ||
        openedFileReadOnly ||
        openedFileKind == FilePreviewKind.binary ||
        openedFileKind == FilePreviewKind.image ||
        next == openedFileContent) {
      return;
    }
    openedFileContent = next;
    final key = _openedFileEditKey;
    final base = openedFileBase;
    final prependBom = fileEdits[key]?.prependBom ?? _hasUtf8Bom(base);
    // Keep an edit made during WriteFile until the actual new base is known.
    if (!savingFiles.contains(key) &&
        _matchesEditBase(next, base, prependBom)) {
      if (prependBom != _hasUtf8Bom(base)) {
        openedFileContent = decodeFileContent(base).text;
      }
      fileEdits.remove(key);
      fileConflicts.remove(key);
      _notify({ChangeSlice.workspace});
      return;
    }
    fileEdits[key] = (
      revision: ++_fileRevision,
      text: next,
      prependBom: prependBom,
      base: base,
      target: openedFileTarget,
      remote: openedFileRemote,
    );
    _notify({ChangeSlice.workspace});
  }

  Future<bool> discardOpenedFileEdits() async {
    final uri = openedFileUri;
    if (uri == null) return false;
    return discardFileEdits(uri, scope: openedFileSourceScope);
  }

  Future<bool> discardFileEdits(String uri, {String? scope}) async {
    final key = editKeyFor(uri, scope: scope);
    final edit = fileEdits[key];
    if (_session.disposed ||
        edit == null ||
        savingFiles.contains(key) ||
        savingTargets.contains(edit.target)) {
      return false;
    }
    if (openedFileUri case final opened? when _openedFileEditKey == key) {
      if (lastOpenKey != key) return false;
      return _openFile(
        opened,
        recordHistory: false,
        discardRevision: edit.revision,
      );
    }
    if (lastOpenKey == key) return false;
    fileEdits.remove(key);
    fileConflicts.remove(key);
    _notify({ChangeSlice.workspace});
    return true;
  }

  Future<void> saveOpenedFile() async {
    final uri = openedFileUri;
    if (uri == null || !_session.serverStatus.isRunning) return;
    if (openedFileFromCloud || activeCloudConversationId != null) {
      _session.lastError =
          'Editing files is not supported in Cloud conversations.';
      _notify({});
      return;
    }
    final capturedScope = openedFileSourceScope ?? _currentFileSourceScope();
    if ((openedFileServerContext != null &&
            openedFileServerContext != _session.serverContext) ||
        capturedScope != _currentFileSourceScope()) {
      _session.lastError =
          'Cannot save file because the active host or conversation context changed.';
      _notify({});
      return;
    }
    if (gitWorkingTreeBusy) {
      _session.lastError =
          'Git operation in progress, try again when it finishes.';
      _notify({});
      return;
    }
    final key = _openedFileEditKey;
    final edit = fileEdits[key];
    final writeTarget = edit?.target;
    if (edit == null ||
        openedFileReadOnlyEncoding ||
        decodeFileContent(edit.base).readOnlyEncoding ||
        writeTarget == null ||
        savingTargets.contains(key) ||
        savingTargets.contains(writeTarget) ||
        !savingFiles.add(key)) {
      return;
    }
    savingTargets.add(writeTarget);
    final serverContext = _session.serverContext;
    final capturedRemoteId = openedFileRemoteId;
    final isRemoteHost =
        (capturedRemoteId != null && capturedRemoteId.isNotEmpty) ||
        capturedScope.startsWith('remote:');
    _notify({ChangeSlice.workspace});
    try {
      final path = fileUriToPath(uri);
      String target;
      List<int>? disk;
      bool remote;
      if (isRemoteHost) {
        // SSH remote files are scoped strictly to the remote backend and must
        // never stat/read local filesystem paths that happen to share the path.
        target = editKeyFor(path, scope: capturedScope);
        disk = await _readServerFile(
          uri,
          remoteIdOverride: capturedRemoteId,
          useOverrides: true,
        );
        if (_session.disposed ||
            serverContext != _session.serverContext ||
            capturedScope != _currentFileSourceScope()) {
          return;
        }
        remote = true;
        if (!edit.remote || target != edit.target || !listEquals(disk, edit.base)) {
          fileConflicts[key] = (disk: disk, target: target, remote: true);
          _session.lastError =
              'File changed on disk. Compare with your edits before saving.';
          return;
        }
      } else {
        final file = File(path);
        target = await fileTargetKey(path);
        disk = await readWorkingFile(file);
        remote = false;
        if (edit.remote && disk == null) {
          final serverBytes = await _readServerFile(uri);
          if (_session.disposed ||
              serverContext != _session.serverContext ||
              capturedScope != _currentFileSourceScope()) {
            return;
          }
          target = await fileTargetKey(path);
          disk = await readWorkingFile(file);
          remote = disk == null;
          disk ??= serverBytes;
        }
        final currentTarget = await fileTargetKey(path);
        if (_session.disposed ||
            serverContext != _session.serverContext ||
            capturedScope != _currentFileSourceScope()) {
          return;
        }
        if (currentTarget != target ||
            remote != edit.remote ||
            target != edit.target ||
            !listEquals(disk, edit.base)) {
          fileConflicts[key] = (disk: disk, target: target, remote: remote);
          _session.lastError =
              'File changed on disk. Compare with your edits before saving.';
          return;
        }
      }
      final textForWrite = _textForWrite(edit.text, edit.prependBom);
      await _rpc('WriteFile', {'uri': uri, 'content': textForWrite});
      if (_session.disposed ||
          serverContext != _session.serverContext ||
          capturedScope != _currentFileSourceScope()) {
        return;
      }
      if (lastOpenKey == key) currentWorkingTreeRevision++;
      final base = utf8.encode(textForWrite);
      final latest = fileEdits[key] ?? edit;
      // The first U+FEFF may now belong to the base's BOM. Move only that
      // character out of the editor text, and honor a newer edit that removed it.
      final prefixBecameBom =
          _hasUtf8Bom(base) &&
          !latest.prependBom &&
          latest.text.startsWith('\uFEFF');
      final text = prefixBecameBom ? latest.text.substring(1) : latest.text;
      final prependBom = prefixBecameBom || latest.prependBom;
      final clean =
          latest.revision == edit.revision ||
          _matchesEditBase(text, base, prependBom);
      if (openedFileUri != null && _openedFileEditKey == key) {
        openedFileBase = base;
        openedFileTarget = target;
        openedFileRemote = remote;
        openedFileContent = clean ? utf8.decode(base) : text;
      }
      if (clean) {
        fileEdits.remove(key);
      } else {
        fileEdits[key] = (
          revision: latest.revision,
          text: text,
          prependBom: prependBom,
          base: base,
          target: target,
          remote: remote,
        );
      }
      fileConflicts.remove(key);
    } catch (e) {
      if (!_session.disposed && serverContext == _session.serverContext) {
        _session.lastError = e.toString();
      }
    } finally {
      savingFiles.remove(key);
      savingTargets.remove(writeTarget);
      if (!_session.disposed) {
        final latest = fileEdits[key];
        if (latest != null &&
            _matchesEditBase(latest.text, latest.base, latest.prependBom)) {
          if (openedFileUri != null &&
              _openedFileEditKey == key &&
              latest.prependBom != _hasUtf8Bom(latest.base)) {
            openedFileContent = decodeFileContent(latest.base).text;
          }
          fileEdits.remove(key);
          fileConflicts.remove(key);
        }
        _notify({ChangeSlice.workspace});
      }
    }
  }

  static Future<List<int>?> readWorkingFile(
    File file, {
    int limit = maxTextPreviewBytes,
  }) async {
    final type = await FileSystemEntity.type(file.path);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file) {
      throw FileSystemException('Expected a regular file', file.path);
    }
    final input = await file.open();
    try {
      final length = await input.length();
      if (length <= limit) {
        final bytes = await input.read(length + 1);
        if (bytes.length <= length) return bytes;
        throw FileSystemException(
          'File grew while it was being read',
          file.path,
        );
      }
      throw FileSystemException(
        'File exceeds the $limit byte limit',
        file.path,
      );
    } finally {
      await input.close();
    }
  }

  Future<List<int>?> _readServerFile(
    String uri, {
    int maxBytes = maxTextPreviewBytes,
    String? cloudIdOverride,
    String? remoteIdOverride,
    bool useOverrides = false,
  }) async {
    final serverContext = _session.serverContext;
    final cloudId = useOverrides ? cloudIdOverride : _activeCloudConversationId;
    final remoteId = useOverrides ? remoteIdOverride : _session.activeRemoteId;
    final builder = BytesBuilder(copy: false);
    var totalBytes = 0;
    const maxChunks = 256;
    for (var chunkIndex = 0; chunkIndex < maxChunks; chunkIndex++) {
      final Map<String, dynamic> response;
      try {
        response = await _rpc('ReadFile', {
          'uri': uri,
          'userInitiated': true,
          'conversationId': ?cloudId,
          if (totalBytes > 0) 'offset': totalBytes,
        });
      } catch (e) {
        if (cloudId != null && _isVmNotRunningError(e)) {
          unawaited(_warmUpCloudEnvironment?.call(cloudId, force: true));
          throw StateError(
            'Cloud environment is starting up. Please try again in a moment.',
          );
        }
        rethrow;
      }
      if (_session.disposed ||
          serverContext != _session.serverContext ||
          remoteId != _session.activeRemoteId ||
          (!useOverrides && cloudId != _activeCloudConversationId)) {
        throw StateError('File read cancelled because the active session changed.');
      }
      final content = response['content']?.toString();
      if (content == null) {
        if (chunkIndex == 0) return null;
        throw StateError(
          'Incomplete file read: server returned no continuation content after truncated chunk.',
        );
      }
      final remaining = maxBytes - totalBytes;
      if (content.length > (remaining + 2) ~/ 3 * 4) {
        throw const FormatException('File exceeds the preview byte limit');
      }
      List<int> chunkBytes;
      try {
        chunkBytes = base64.decode(content);
      } on FormatException {
        final text = utf8.encode(content);
        if (text.length <= remaining) {
          chunkBytes = text;
        } else {
          throw const FormatException('File exceeds the preview byte limit');
        }
      }
      if (totalBytes + chunkBytes.length > maxBytes) {
        throw const FormatException('File exceeds the preview byte limit');
      }
      final truncated = response['truncated'] == true;
      if (chunkIndex == 0 && !truncated) {
        return chunkBytes;
      }
      if (chunkBytes.isEmpty && truncated) {
        throw StateError(
          'Incomplete file read: continuation chunk returned 0 bytes while truncated.',
        );
      }
      if (chunkBytes.isNotEmpty) {
        builder.add(chunkBytes);
        totalBytes += chunkBytes.length;
      }
      if (!truncated) {
        return builder.takeBytes();
      }
    }
    throw const FormatException('File exceeds the preview byte limit');
  }

  static Future<String> fileTargetKey(String path) async {
    final file = File(path);
    try {
      return fileKey(await file.resolveSymbolicLinks());
    } on FileSystemException {
      try {
        return fileKey(
          p.join(await file.parent.resolveSymbolicLinks(), p.basename(path)),
        );
      } on FileSystemException {
        return fileKey(path);
      }
    }
  }

  void keepOpenedFileEditsAfterComparison(
    String uri,
    ({List<int>? disk, String target, bool remote}) comparison,
  ) {
    if (openedFileUri != uri) return;
    final key = _openedFileEditKey;
    final edit = fileEdits[key];
    final disk = comparison.disk;
    if (lastOpenKey != key ||
        edit == null ||
        fileConflicts[key] != comparison ||
        savingOpenedFile ||
        (disk != null && isLikelyBinaryBytes(disk)) ||
        decodeFileContent(disk).readOnlyEncoding) {
      return;
    }
    openedFileBase = comparison.disk;
    openedFileTarget = comparison.target;
    openedFileRemote = comparison.remote;
    fileConflicts.remove(key);
    // The comparison updates the disk baseline. The edit controls the output BOM.
    if (_matchesEditBase(edit.text, disk, edit.prependBom)) {
      if (edit.prependBom != _hasUtf8Bom(disk)) {
        openedFileContent = decodeFileContent(disk).text;
      }
      fileEdits.remove(key);
      _notify({ChangeSlice.workspace});
      return;
    }
    fileEdits[key] = (
      revision: ++_fileRevision,
      text: edit.text,
      prependBom: edit.prependBom,
      base: disk,
      target: comparison.target,
      remote: comparison.remote,
    );
    _notify({ChangeSlice.workspace});
  }

  /// Read-only workspace file search that does not mutate [searchResults] or
  /// notify [ChangeSlice.workspace].
  Future<List<String>> queryWorkspaceFiles(String query) async {
    final ws = activeVcsWorkspaceUri;
    final cloudId = activeCloudConversationId;
    final trimmedQuery = query.trim();
    if (ws == null ||
        trimmedQuery.isEmpty ||
        !_session.serverStatus.isRunning) {
      return const [];
    }
    try {
      final resp = await _rpc('SearchFiles', {
        'workspaceUri': ws,
        'query': trimmedQuery,
        'conversationId': ?cloudId,
      });
      final raw =
          (resp['results'] ?? resp['matches'] ?? resp['files'] ?? resp['uris'])
              as List<dynamic>? ??
          const [];
      return raw
          .map(
            (e) => e is Map
                ? (e['absoluteUri'] ??
                          e['uri'] ??
                          e['path'] ??
                          e['relativePath'] ??
                          '')
                      .toString()
                : e.toString(),
          )
          .where((s) => s.isNotEmpty)
          .toList();
    } catch (e) {
      _reportCaught('FILE_SEARCH', e, null, 'DEBUG');
      return const [];
    }
  }

  Future<void> searchFilesInWorkspace(String query) async {
    final context = _session.serverContext;
    final requestId = ++_fileSearchRequestId;
    final ws = activeVcsWorkspaceUri;
    final cloudId = activeCloudConversationId;
    final trimmedQuery = query.trim();
    if (ws == null ||
        trimmedQuery.isEmpty ||
        !_session.serverStatus.isRunning) {
      _searchResults = const [];
      _notify({ChangeSlice.workspace});
      return;
    }
    final results = await queryWorkspaceFiles(trimmedQuery);
    if (_session.disposed ||
        context != _session.serverContext ||
        requestId != _fileSearchRequestId ||
        ws != activeVcsWorkspaceUri ||
        cloudId != activeCloudConversationId) {
      return;
    }
    _searchResults = results;
    _notify({ChangeSlice.workspace});
  }

  static bool _vcsChangesEqual(List<VcsChangeItem> a, List<VcsChangeItem> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].path != b[i].path ||
          a[i].status != b[i].status ||
          a[i].staged != b[i].staged) {
        return false;
      }
    }
    return true;
  }

  static bool _vcsStatesEqual(VcsState a, VcsState b) =>
      identical(a, b) ||
      (a.vcsType == b.vcsType &&
          a.currentRef == b.currentRef &&
          a.repoPath == b.repoPath &&
          a.commitsAhead == b.commitsAhead &&
          a.commitsBehind == b.commitsBehind &&
          a.environmentState == b.environmentState &&
          _vcsChangesEqual(a.stagedChanges, b.stagedChanges) &&
          _vcsChangesEqual(a.workingChanges, b.workingChanges));

  bool isCurrentVcsSnapshot(VcsState snapshot) =>
      !_session.disposed &&
      _vcsStatesEqual(snapshot, _vcsState) &&
      _vcsWorkspaceUri != null &&
      _vcsWorkspaceUri == activeVcsWorkspaceUri &&
      _vcsConversationId == activeCloudConversationId;

  void applyVcsEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == _vcsStreamId &&
        _vcsWorkspaceUri == activeVcsWorkspaceUri &&
        _vcsConversationId == activeCloudConversationId) {
      _vcsState = VcsState.fromJson(payload);
      slices.add(ChangeSlice.workspace);
      return;
    }
  }

  Future<List<LspLocation>> lspGetDefinition({
    required String fileUri,
    required int line,
    required int column,
  }) async {
    if (!_session.serverStatus.isRunning || fileUri.trim().isEmpty) {
      return const [];
    }
    try {
      final resp = await _rpc('GetDefinition', {
        'fileUri': fileUri.trim(),
        'line': line < 0 ? 0 : line,
        'column': column < 0 ? 0 : column,
      });
      final raw = resp['locations'] as List<dynamic>? ?? const [];
      return List<LspLocation>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(LspLocation.fromJson)
            .where((l) => l.uri.isNotEmpty),
      );
    } catch (e) {
      _reportCaught('LSP_GET_DEFINITION', e, null, 'DEBUG');
      return const [];
    }
  }

  Future<LspReferencesResult> lspGetReferences({
    required String fileUri,
    required int line,
    required int column,
    bool includeDeclaration = true,
  }) async {
    if (!_session.serverStatus.isRunning || fileUri.trim().isEmpty) {
      return const LspReferencesResult();
    }
    try {
      final resp = await _rpc('GetReferences', {
        'fileUri': fileUri.trim(),
        'line': line < 0 ? 0 : line,
        'column': column < 0 ? 0 : column,
        'includeDeclaration': includeDeclaration,
      });
      return LspReferencesResult.fromJson(resp);
    } catch (e) {
      _reportCaught('LSP_GET_REFERENCES', e, null, 'DEBUG');
      return const LspReferencesResult();
    }
  }

  Future<LspHoverResult?> lspGetHover({
    required String fileUri,
    required int line,
    required int column,
  }) async {
    if (!_session.serverStatus.isRunning || fileUri.trim().isEmpty) {
      return null;
    }
    try {
      final resp = await _rpc('GetHover', {
        'fileUri': fileUri.trim(),
        'line': line < 0 ? 0 : line,
        'column': column < 0 ? 0 : column,
      });
      final hover = LspHoverResult.fromJson(resp);
      return hover.isEmpty ? null : hover;
    } catch (e) {
      _reportCaught('LSP_GET_HOVER', e, null, 'DEBUG');
      return null;
    }
  }

  final Map<String, WorkspaceTrustStatus> _workspaceTrustByScopedPath = {};

  String _trustScopePrefix({int? context, String? remoteId}) =>
      '${context ?? _session.serverContext}|${remoteId ?? _session.activeRemoteId ?? 'local'}|';

  WorkspaceTrustStatus? workspaceTrustFor(String? pathOrUri) {
    final trimmed = pathOrUri?.trim() ?? '';
    if (trimmed.isEmpty) return null;
    final prefix = _trustScopePrefix();
    return _workspaceTrustByScopedPath['$prefix${fileKey(trimmed)}'] ??
        _workspaceTrustByScopedPath['$prefix${fileKey(fileUriToPath(trimmed))}'];
  }

  Future<WorkspaceTrustStatus?> setWorkspaceTrust({
    required List<String> paths,
    required bool trusted,
    String? projectId,
  }) async {
    final cleaned = paths
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    if (cleaned.isEmpty || !_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    final remoteId = _session.activeRemoteId;
    try {
      final resp = await _rpc('SetWorkspaceTrust', {
        'paths': cleaned,
        'trusted': trusted,
        if (projectId != null && projectId.trim().isNotEmpty)
          'projectId': projectId.trim(),
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          remoteId != _session.activeRemoteId) {
        return null;
      }
      final status = WorkspaceTrustStatus.fromJson(
        resp,
        fallbackTrusted: trusted,
        fallbackPaths: cleaned,
      );
      final prefix = _trustScopePrefix(context: context, remoteId: remoteId);
      for (final p in cleaned) {
        _workspaceTrustByScopedPath['$prefix${fileKey(p)}'] = status;
        _workspaceTrustByScopedPath['$prefix${fileKey(fileUriToPath(p))}'] =
            status;
      }
      _notify({ChangeSlice.workspace, ChangeSlice.settings});
      return status;
    } catch (e) {
      _reportCaught('SET_WORKSPACE_TRUST', e);
      return null;
    }
  }
}
