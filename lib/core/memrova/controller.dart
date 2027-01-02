import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../cluster/models.dart';
import '../diag_reporter.dart';
import '../models.dart';
import 'client.dart';
import 'mcp_registration.dart';
import 'models.dart';

typedef MemrovaGitRunner =
    Future<({int exitCode, String stdout, String stderr})> Function(
      List<String> args,
    );

class _MemrovaScopeSnapshot {
  const _MemrovaScopeSnapshot({
    required this.generation,
    required this.baseUrl,
    required this.token,
    required this.deviceId,
    required this.profileId,
    required this.workspaceUri,
    required this.projectId,
    required this.stream,
  });

  final int generation;
  final String baseUrl;
  final String token;
  final String deviceId;
  final String profileId;
  final String workspaceUri;
  final String projectId;
  final String stream;

  bool sameIdentity(_MemrovaScopeSnapshot other) =>
      generation == other.generation &&
      baseUrl == other.baseUrl &&
      token == other.token &&
      deviceId == other.deviceId &&
      profileId == other.profileId &&
      workspaceUri == other.workspaceUri &&
      projectId == other.projectId &&
      stream == other.stream;
}

class _PendingSyncRequest {
  _PendingSyncRequest({
    required this.scope,
    required this.requireActiveWorkspaceMatch,
    required this.cascadeId,
    required this.steps,
    required this.title,
    required this.model,
    required this.force,
    required this.completers,
  });

  final _MemrovaScopeSnapshot scope;
  final bool requireActiveWorkspaceMatch;
  final String cascadeId;
  final List<ChatStep> steps;
  final String? title;
  final String? model;
  final bool force;
  final List<Completer<List<String>>> completers;
}

typedef _PushBatchResult = ({
  List<String> acceptedIds,
  List<String> rejectedIds,
  String? firstRejection,
  bool aborted,
});

/// Coordinates Repultion's native integration with a self-hosted Memrova
/// server: pairing, project binding, context/handoff/search inspection,
/// incremental `/v1/sync/push`, Swarm auto-handoff, and stdio MCP/Skill setup.
class MemrovaController extends ChangeNotifier {
  MemrovaController({
    required this._readSettings,
    required this._updateSettings,
    required this._readHomeDir,
    required this._reloadMcpServers,
    required this._readActiveProfileId,
    required this._readActiveCascadeId,
    required this._readActiveSteps,
    required this._readActiveConversationTitle,
    required this._readActiveModelLabel,
    this.httpClientFactory,
    MemrovaGitRunner? gitRunner,
  }) : _gitRunner = gitRunner ?? _defaultGitRunner;

  final ClientSettings Function() _readSettings;
  final FutureOr<void> Function(ClientSettings next) _updateSettings;
  final String Function() _readHomeDir;
  final Future<void> Function({String? serverName}) _reloadMcpServers;
  final String Function() _readActiveProfileId;
  final String? Function() _readActiveCascadeId;
  final List<ChatStep> Function() _readActiveSteps;
  final String? Function() _readActiveConversationTitle;
  final String? Function() _readActiveModelLabel;
  final MemrovaHttpClientFactory? httpClientFactory;
  final MemrovaGitRunner _gitRunner;

  bool _disposed = false;
  int _checkInFlightCount = 0;
  int _pairingInFlightCount = 0;
  bool _loadingInspector = false;
  bool _searching = false;
  bool _syncing = false;
  bool _savingHandoff = false;
  bool _savingMemory = false;
  bool _updatingMcp = false;

  bool? _healthy;
  MemrovaCapabilities? _capabilities;
  List<String> _projects = const [];
  MemrovaContextPacket? _contextPacket;
  List<MemrovaHandoffRecord> _handoffs = const [];
  MemrovaSearchResult? _searchResult;
  MemrovaRegistrationStatus? _registrationStatus;

  String? _lastError;
  String? _lastStatusNotice;
  String _detectedBranch = 'main';
  DateTime? _lastSyncedAt;
  int _lastSyncedMessageCount = 0;

  /// Monotonic scope epoch incremented whenever server origin, credentials,
  /// active profile, or pairing state changes so in-flight async work aborts
  /// instead of pushing stale data under a new identity.
  int _scopeGeneration = 0;

  /// Tracks already-pushed `HistoryMessage.id` hashes per stream during this
  /// session to avoid redundant `/v1/sync/push` payloads.
  final Map<String, Set<String>> _syncedMessageIdsByStream = {};
  final Set<String> _inFlightSyncStreams = {};
  final Map<String, LinkedHashMap<String, _PendingSyncRequest>>
      _pendingSyncQueuesByStream = {};

  ClientSettings get settings => _readSettings();
  bool get enabled => settings.memrovaEnabled;
  bool get hasToken => settings.memrovaToken.trim().isNotEmpty;
  bool get isConfigured =>
      enabled && settings.memrovaUrl.trim().isNotEmpty && hasToken;

  bool get checkingConnection => _checkInFlightCount > 0;
  bool get pairing => _pairingInFlightCount > 0;
  bool get loadingInspector => _loadingInspector;
  bool get searching => _searching;
  bool get syncing => _syncing;
  bool get savingHandoff => _savingHandoff;
  bool get savingMemory => _savingMemory;
  bool get updatingMcp => _updatingMcp;

  bool? get healthy => _healthy;
  MemrovaCapabilities? get capabilities => _capabilities;
  List<String> get projects => List.unmodifiable(_projects);
  MemrovaContextPacket? get contextPacket => _contextPacket;
  List<MemrovaHandoffRecord> get handoffs => List.unmodifiable(_handoffs);
  MemrovaSearchResult? get searchResult => _searchResult;
  MemrovaRegistrationStatus? get registrationStatus => _registrationStatus;

  String? get lastError => _lastError;
  String? get lastStatusNotice => _lastStatusNotice;
  String get detectedBranch => _detectedBranch;
  DateTime? get lastSyncedAt => _lastSyncedAt;
  int get lastSyncedMessageCount => _lastSyncedMessageCount;

  /// Resolves the Memrova project ID for a given workspace URI. When a
  /// workspace URI is active, only its explicit binding in
  /// `memrovaProjectBindings` is used (never falling back to another
  /// workspace's project). When no workspace is open, falls back to the global
  /// `memrovaProjectId`.
  String projectIdForWorkspace(String? workspaceUri) {
    final ws = workspaceUri?.trim();
    if (ws != null && ws.isNotEmpty) {
      final bound = settings.memrovaProjectBindings[ws]?.trim();
      return (bound != null && isValidMemrovaProjectId(bound)) ? bound : '';
    }
    final fallback = settings.memrovaProjectId.trim();
    return isValidMemrovaProjectId(fallback) ? fallback : '';
  }

  /// Resolves the Memrova project ID for the currently active workspace.
  String get activeProjectId =>
      projectIdForWorkspace(settings.activeWorkspaceUri);

  /// Resolves the Memrova stream name (`project:<id>` or `global`) for
  /// [workspaceUri].
  String streamForWorkspace(String? workspaceUri) {
    final pid = projectIdForWorkspace(workspaceUri);
    return pid.isNotEmpty ? 'project:$pid' : 'global';
  }

  /// True when [workspaceUri] identifies a concrete workspace that has not been
  /// explicitly bound to a Memrova project yet.
  bool isWorkspaceUnbound(String? workspaceUri) {
    final ws = workspaceUri?.trim();
    return ws != null && ws.isNotEmpty && projectIdForWorkspace(ws).isEmpty;
  }

  /// Active Memrova stream name (`project:<id>` or `global`).
  String get activeStream => streamForWorkspace(settings.activeWorkspaceUri);

  static String? _originKey(String rawUrl) {
    try {
      final normalized = normalizeMemrovaEndpoint(rawUrl);
      final uri = Uri.parse(normalized);
      return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}:${uri.port}';
    } on FormatException {
      return null;
    }
  }

  void _cancelPendingSyncs() {
    if (_pendingSyncQueuesByStream.isEmpty) return;
    final queues = List<LinkedHashMap<String, _PendingSyncRequest>>.of(
      _pendingSyncQueuesByStream.values,
    );
    _pendingSyncQueuesByStream.clear();
    for (final queue in queues) {
      for (final req in queue.values) {
        for (final c in req.completers) {
          if (!c.isCompleted) c.complete(const []);
        }
      }
    }
  }

  /// Toggles Memrova integration. Disabling immediately invalidates in-flight
  /// sync, pairing, and pending queues.
  Future<void> setEnabled(bool value) async {
    if (!value) {
      invalidateScope();
    }
    await _updateSettings(settings.copyWith(memrovaEnabled: value));
    _emit();
  }

  /// Invalidates all in-flight Memrova requests and clears session-scoped
  /// caches (e.g. on profile switch, server change, or disconnect).
  void invalidateScope() {
    _scopeGeneration++;
    _syncedMessageIdsByStream.clear();
    _cancelPendingSyncs();
    _contextPacket = null;
    _handoffs = const [];
    _searchResult = null;
    _emit();
  }

  _MemrovaScopeSnapshot _captureScope({String? workspaceUriOverride}) {
    final ws = (workspaceUriOverride ?? settings.activeWorkspaceUri)?.trim() ?? '';
    final projectId = projectIdForWorkspace(ws);
    return _MemrovaScopeSnapshot(
      generation: _scopeGeneration,
      baseUrl: settings.memrovaUrl,
      token: settings.memrovaToken,
      deviceId: settings.memrovaDeviceId,
      profileId: sanitizeMemrovaId(_readActiveProfileId(), fallback: 'default'),
      workspaceUri: ws,
      projectId: projectId,
      stream: projectId.isNotEmpty ? 'project:$projectId' : 'global',
    );
  }

  bool _isScopeValid(
    _MemrovaScopeSnapshot snap, {
    bool requireActiveWorkspaceMatch = true,
  }) {
    if (_disposed) return false;
    if (_scopeGeneration != snap.generation) return false;
    final current = settings;
    if (!current.memrovaEnabled) return false;
    if (current.memrovaUrl != snap.baseUrl) return false;
    if (current.memrovaToken != snap.token) return false;
    if (current.memrovaDeviceId != snap.deviceId) return false;
    if (sanitizeMemrovaId(_readActiveProfileId(), fallback: 'default') !=
        snap.profileId) {
      return false;
    }
    if (requireActiveWorkspaceMatch &&
        (current.activeWorkspaceUri?.trim() ?? '') != snap.workspaceUri) {
      return false;
    }
    if (streamForWorkspace(snap.workspaceUri) != snap.stream) {
      return false;
    }
    return true;
  }

  MemrovaHttpClient _clientForScope(_MemrovaScopeSnapshot snap) =>
      MemrovaHttpClient(
        baseUrl: snap.baseUrl,
        token: snap.token,
        clientFactory: httpClientFactory,
      );

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  MemrovaHttpClient _client({String? overrideUrl, String? overrideToken}) =>
      MemrovaHttpClient(
        baseUrl: overrideUrl ?? settings.memrovaUrl,
        token: overrideToken ?? settings.memrovaToken,
        clientFactory: httpClientFactory,
      );

  static Future<({int exitCode, String stdout, String stderr})>
  _defaultGitRunner(List<String> args) async {
    try {
      final result = await Process.run('git', args);
      return (
        exitCode: result.exitCode,
        stdout: result.stdout.toString(),
        stderr: result.stderr.toString(),
      );
    } catch (e) {
      return (exitCode: 127, stdout: '', stderr: e.toString());
    }
  }

  Future<({String branch, String? head, String? remote, List<String> dirtyPaths})>
  _detectWorkspaceGitInfo({String? workspaceUri}) async {
    final wsUri = (workspaceUri ?? settings.activeWorkspaceUri)?.trim();
    if (wsUri == null || wsUri.isEmpty) {
      return (
        branch: 'main',
        head: null,
        remote: null,
        dirtyPaths: const <String>[],
      );
    }
    final fsPath = fileUriToPath(wsUri);
    if (fsPath.isEmpty) {
      return (
        branch: 'main',
        head: null,
        remote: null,
        dirtyPaths: const <String>[],
      );
    }
    var branch = 'main';
    String? head;
    String? remote;
    final dirtyPaths = <String>[];

    final br = await _gitRunner([
      '-C',
      fsPath,
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ]);
    if (br.exitCode == 0) {
      final trimmed = br.stdout.trim();
      if (trimmed.isNotEmpty && trimmed != 'HEAD') {
        branch = trimmed;
      }
    }
    final rev = await _gitRunner(['-C', fsPath, 'rev-parse', 'HEAD']);
    if (rev.exitCode == 0) {
      final trimmed = rev.stdout.trim();
      if (isValidGitHead(trimmed)) head = trimmed;
    }
    final rem = await _gitRunner([
      '-C',
      fsPath,
      'config',
      '--get',
      'remote.origin.url',
    ]);
    if (rem.exitCode == 0 && rem.stdout.trim().isNotEmpty) {
      remote = sanitizeMemrovaGitRemote(rem.stdout.trim());
    }
    final status = await _gitRunner(['-C', fsPath, 'status', '--porcelain']);
    if (status.exitCode == 0 && status.stdout.trim().isNotEmpty) {
      for (final line in status.stdout.split('\n')) {
        if (line.length < 4) continue;
        var rel = line.substring(3).trim();
        final arrow = rel.indexOf(' -> ');
        if (arrow != -1) rel = rel.substring(arrow + 4).trim();
        rel = rel.replaceAll('\\', '/');
        if (rel.isNotEmpty &&
            !rel.startsWith('/') &&
            !rel.contains(':') &&
            !rel.contains('..')) {
          dirtyPaths.add(rel);
          if (dirtyPaths.length >= 64) break;
        }
      }
    }
    if (wsUri == (settings.activeWorkspaceUri?.trim() ?? '')) {
      _detectedBranch = branch;
    }
    return (
      branch: branch,
      head: head,
      remote: remote,
      dirtyPaths: dirtyPaths,
    );
  }

  /// Updates the configured Memrova server URL. Whenever the server origin
  /// (scheme/host/port) changes, existing device credentials and project
  /// bindings are cleared atomically before any network probe so a token from
  /// server A is never sent to server B.
  Future<bool> updateServerUrl(String rawUrl, {bool check = true}) async {
    final normalized = normalizeMemrovaEndpoint(rawUrl);
    final oldOrigin = _originKey(settings.memrovaUrl);
    final newOrigin = _originKey(normalized);
    final originChanged = oldOrigin != newOrigin;

    if (originChanged) {
      _scopeGeneration++;
      _syncedMessageIdsByStream.clear();
      _cancelPendingSyncs();
      _healthy = null;
      _capabilities = null;
      _projects = const [];
      _contextPacket = null;
      _handoffs = const [];
      _searchResult = null;
      _lastError = null;
      _lastStatusNotice = null;
      await _updateSettings(
        settings.copyWith(
          memrovaUrl: normalized,
          memrovaToken: '',
          memrovaDeviceId: '',
          memrovaProjectId: '',
          memrovaProjectBindings: const {},
        ),
      );
      _emit();
    } else if (settings.memrovaUrl != normalized) {
      await _updateSettings(settings.copyWith(memrovaUrl: normalized));
      _emit();
    }

    if (!check) return true;
    return checkConnection(overrideUrl: normalized);
  }

  /// Saves a manually supplied device token bound atomically to [overrideUrl]
  /// (or the current server URL), clearing prior project bindings when the
  /// server origin changes, and verifies the connection.
  Future<bool> setManualToken(
    String rawToken, {
    String? overrideUrl,
  }) async {
    final tok = rawToken.trim();
    if (tok.isEmpty) return false;
    final targetUrl = normalizeMemrovaEndpoint(
      overrideUrl ?? settings.memrovaUrl,
    );
    final originChanged =
        _originKey(settings.memrovaUrl) != _originKey(targetUrl);
    _scopeGeneration++;
    _syncedMessageIdsByStream.clear();
    _cancelPendingSyncs();
    _healthy = null;
    _capabilities = null;
    _projects = const [];
    _contextPacket = null;
    _handoffs = const [];
    _searchResult = null;
    _lastError = null;
    _lastStatusNotice = null;
    await _updateSettings(
      settings.copyWith(
        memrovaEnabled: true,
        memrovaUrl: targetUrl,
        memrovaToken: tok,
        memrovaDeviceId: '',
        memrovaProjectId: originChanged ? '' : settings.memrovaProjectId,
        memrovaProjectBindings: originChanged
            ? const {}
            : settings.memrovaProjectBindings,
      ),
    );
    _emit();
    return checkConnection(overrideUrl: targetUrl);
  }

  Future<bool> checkConnection({String? overrideUrl}) async {
    final generation = _scopeGeneration;
    _checkInFlightCount++;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      final effectiveUrl = normalizeMemrovaEndpoint(
        overrideUrl ?? settings.memrovaUrl,
      );
      final sameOrigin =
          _originKey(settings.memrovaUrl) == _originKey(effectiveUrl);
      final effectiveToken = sameOrigin ? settings.memrovaToken.trim() : '';
      final client = _client(
        overrideUrl: effectiveUrl,
        overrideToken: effectiveToken,
      );
      final ok = await client.health();
      if (_disposed || generation != _scopeGeneration) return false;
      _healthy = ok;
      if (!ok) {
        _lastError = 'Memrova /health returned not ok.';
        return false;
      }
      if (effectiveToken.isNotEmpty) {
        try {
          final caps = await client.capabilities();
          if (_disposed || generation != _scopeGeneration) return false;
          final projs = await client.listProjects();
          if (_disposed || generation != _scopeGeneration) return false;
          _capabilities = caps;
          _projects = projs;
        } catch (e) {
          if (_disposed || generation != _scopeGeneration) return false;
          _lastError = e.toString();
          return false;
        }
      } else {
        _capabilities = null;
      }
      _lastStatusNotice = effectiveToken.isNotEmpty
          ? 'Connected to Memrova'
          : 'Server reachable — pair a device to authenticate.';
      return true;
    } catch (e) {
      if (_disposed || generation != _scopeGeneration) return false;
      _healthy = false;
      _capabilities = null;
      _lastError = e.toString();
      return false;
    } finally {
      _checkInFlightCount--;
      _emit();
    }
  }

  Future<bool> claimPairingCode(
    String rawCode, {
    String? deviceName,
    String? overrideUrl,
  }) async {
    final code = rawCode.trim();
    if (!isValidMemrovaPairingCode(code)) {
      _lastError =
          'Invalid pairing code format (expected 16 hex chars, dot, 32 token chars).';
      _emit();
      return false;
    }
    final startGeneration = _scopeGeneration;
    final startSettings = settings;
    final startUrl = startSettings.memrovaUrl;
    final startToken = startSettings.memrovaToken;
    final startDeviceId = startSettings.memrovaDeviceId;
    final startEnabled = startSettings.memrovaEnabled;
    final startProfileId = sanitizeMemrovaId(
      _readActiveProfileId(),
      fallback: 'default',
    );

    bool isPairingStillCurrent() {
      if (_disposed) return false;
      if (_scopeGeneration != startGeneration) return false;
      final current = settings;
      if (current.memrovaUrl != startUrl) return false;
      if (current.memrovaToken != startToken) return false;
      if (current.memrovaDeviceId != startDeviceId) return false;
      if (startEnabled && !current.memrovaEnabled) return false;
      if (sanitizeMemrovaId(_readActiveProfileId(), fallback: 'default') !=
          startProfileId) {
        return false;
      }
      return true;
    }

    _pairingInFlightCount++;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      final effectiveUrl = normalizeMemrovaEndpoint(
        overrideUrl ?? startUrl,
      );
      final originChanged =
          _originKey(startUrl) != _originKey(effectiveUrl);
      final name = sanitizeMemrovaDeviceName(
        deviceName?.trim().isNotEmpty == true
            ? deviceName!
            : 'Repultion ${Platform.localHostname}',
      );
      final client = _client(overrideUrl: effectiveUrl, overrideToken: '');
      final grant = await client.claimPairing(code: code, deviceName: name);
      if (!isPairingStillCurrent()) return false;
      if (grant.token.isEmpty) {
        _lastError = 'Server returned an empty device token.';
        return false;
      }
      _scopeGeneration++;
      final postPairGen = _scopeGeneration;
      _syncedMessageIdsByStream.clear();
      _cancelPendingSyncs();
      _contextPacket = null;
      _handoffs = const [];
      _searchResult = null;
      await _updateSettings(
        settings.copyWith(
          memrovaEnabled: true,
          memrovaUrl: effectiveUrl,
          memrovaToken: grant.token,
          memrovaDeviceId: grant.id,
          memrovaProjectId: originChanged ? '' : settings.memrovaProjectId,
          memrovaProjectBindings: originChanged
              ? const {}
              : settings.memrovaProjectBindings,
        ),
      );
      if (_disposed || postPairGen != _scopeGeneration) return false;
      _healthy = true;
      final authed = _client(
        overrideUrl: effectiveUrl,
        overrideToken: grant.token,
      );
      try {
        final caps = await authed.capabilities();
        final projs = await authed.listProjects();
        if (!_disposed && postPairGen == _scopeGeneration) {
          _capabilities = caps;
          _projects = projs;
        }
      } catch (e) {
        reportCaughtError('MEMROVA_POST_PAIR', e, null, 'DEBUG');
      }
      if (!_disposed && postPairGen == _scopeGeneration) {
        _lastStatusNotice = 'Device paired successfully.';
      }
      return true;
    } catch (e) {
      if (isPairingStillCurrent()) {
        _lastError = e.toString();
      }
      return false;
    } finally {
      _pairingInFlightCount--;
      _emit();
    }
  }

  Future<void> disconnect() async {
    _scopeGeneration++;
    _cancelPendingSyncs();
    await _updateSettings(
      settings.copyWith(
        memrovaToken: '',
        memrovaDeviceId: '',
      ),
    );
    _healthy = null;
    _capabilities = null;
    _projects = const [];
    _contextPacket = null;
    _handoffs = const [];
    _searchResult = null;
    _syncedMessageIdsByStream.clear();
    _lastStatusNotice = 'Disconnected from Memrova.';
    _lastError = null;
    _emit();
  }

  Future<void> refreshProjects() async {
    if (!isConfigured) return;
    final scope = _captureScope();
    final client = _clientForScope(scope);
    _lastError = null;
    _emit();
    try {
      final list = await client.listProjects();
      if (!_isScopeValid(scope, requireActiveWorkspaceMatch: false)) return;
      _projects = list;
    } catch (e) {
      if (_isScopeValid(scope, requireActiveWorkspaceMatch: false)) {
        _lastError = e.toString();
      }
    } finally {
      _emit();
    }
  }

  Future<bool> bindCurrentWorkspace(
    String rawProjectId, {
    bool createIfMissing = true,
  }) async {
    final projectId = rawProjectId.trim().toLowerCase();
    if (!isValidMemrovaProjectId(projectId)) {
      _lastError =
          'Project ID must match ^[a-z0-9][a-z0-9_-]{0,63}\$ (lowercase letters, digits, _ or -).';
      _emit();
      return false;
    }
    if (!isConfigured) {
      _lastError = 'Pair and enable Memrova before binding a project.';
      _emit();
      return false;
    }
    final scope = _captureScope();
    final client = _clientForScope(scope);
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      if (createIfMissing && !_projects.contains(projectId)) {
        try {
          await client.createProject(projectId);
        } on MemrovaApiException catch (e) {
          if (e.statusCode != 409) rethrow;
        }
      }
      if (!_isScopeValid(scope)) return false;

      final wsUri = scope.workspaceUri;
      final nextBindings = Map<String, String>.from(
        settings.memrovaProjectBindings,
      );
      if (wsUri.isNotEmpty) {
        final fsPath = fileUriToPath(wsUri);
        final rootHash = await memrovaSha256Hex(
          fsPath.isNotEmpty ? fsPath : wsUri,
        );
        final gitInfo = await _detectWorkspaceGitInfo(workspaceUri: wsUri);
        if (!_isScopeValid(scope)) return false;
        await client.bindProject(
          profile: scope.profileId,
          projectId: projectId,
          rootHash: rootHash,
          remote: gitInfo.remote,
        );
        if (!_isScopeValid(scope)) return false;
        nextBindings[wsUri] = projectId;
        await _updateSettings(
          settings.copyWith(memrovaProjectBindings: nextBindings),
        );
      } else {
        await _updateSettings(
          settings.copyWith(
            memrovaProjectId: projectId,
            memrovaProjectBindings: nextBindings,
          ),
        );
      }
      try {
        final projs = await client.listProjects();
        if (!_disposed && _scopeGeneration == scope.generation) {
          _projects = projs;
        }
      } catch (e) {
        reportCaughtError('MEMROVA_PROJECTS', e, null, 'DEBUG');
      }
      _lastStatusNotice = 'Bound workspace to project:$projectId';
      return true;
    } catch (e) {
      if (!_disposed && _scopeGeneration == scope.generation) {
        _lastError = e.toString();
      }
      return false;
    } finally {
      _emit();
    }
  }

  Future<void> refreshInspector({String? query}) async {
    if (!isConfigured) return;
    final scope = _captureScope();
    final client = _clientForScope(scope);
    _loadingInspector = true;
    _lastError = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo(
        workspaceUri: scope.workspaceUri,
      );
      if (!_isScopeValid(scope)) return;
      final results = await Future.wait([
        client.getContext(
          stream: scope.stream,
          branch: gitInfo.branch,
          head: gitInfo.head,
          query: query,
        ),
        client.listHandoffs(stream: scope.stream, branch: gitInfo.branch),
      ]);
      if (!_isScopeValid(scope)) return;
      _contextPacket = results[0] as MemrovaContextPacket;
      _handoffs = results[1] as List<MemrovaHandoffRecord>;
      _healthy = true;
    } catch (e) {
      if (_isScopeValid(scope)) {
        _lastError = e.toString();
      }
    } finally {
      _loadingInspector = false;
      _emit();
    }
  }

  Future<void> searchMemory(String query) async {
    if (!isConfigured) return;
    final scope = _captureScope();
    final client = _clientForScope(scope);
    _searching = true;
    _lastError = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo(
        workspaceUri: scope.workspaceUri,
      );
      if (!_isScopeValid(scope)) return;
      final result = await client.search(
        stream: scope.stream,
        query: query.trim().isEmpty ? null : query.trim(),
        branch: gitInfo.branch,
      );
      if (!_isScopeValid(scope)) return;
      _searchResult = result;
    } catch (e) {
      if (_isScopeValid(scope)) {
        _lastError = e.toString();
      }
    } finally {
      _searching = false;
      _emit();
    }
  }

  /// Normalizes finished chat steps into Memrova `HistoryMessage` operations
  /// and pushes any unsent messages via `POST /v1/sync/push`.
  /// Returns only the confirmed (already-synced or newly-accepted) message IDs
  /// in order so callers like handoff or remember never cite rejected evidence.
  Future<List<String>> syncConversationSteps({
    required String cascadeId,
    required List<ChatStep> steps,
    String? title,
    String? model,
    bool force = false,
    String? workspaceUriOverride,
  }) async {
    if (!isConfigured || cascadeId.trim().isEmpty) return const [];
    if (!force && !settings.memrovaAutoSync) return const [];
    final effectiveWs =
        (workspaceUriOverride ?? settings.activeWorkspaceUri)?.trim() ?? '';
    if (!force && isWorkspaceUnbound(effectiveWs)) return const [];

    final scope = _captureScope(workspaceUriOverride: workspaceUriOverride);
    final stream = scope.stream;
    final requireActiveWsMatch = workspaceUriOverride == null;

    if (_inFlightSyncStreams.contains(stream)) {
      final completer = Completer<List<String>>();
      final queue = _pendingSyncQueuesByStream.putIfAbsent(
        stream,
        () => LinkedHashMap<String, _PendingSyncRequest>(),
      );
      final queueKey = '${scope.workspaceUri}\u0000$cascadeId';
      final existing = queue[queueKey];
      if (existing != null &&
          existing.scope.sameIdentity(scope) &&
          existing.requireActiveWorkspaceMatch == requireActiveWsMatch) {
        queue[queueKey] = _PendingSyncRequest(
          scope: scope,
          requireActiveWorkspaceMatch: requireActiveWsMatch,
          cascadeId: cascadeId,
          steps: List<ChatStep>.of(steps),
          title: title,
          model: model,
          force: existing.force || force,
          completers: [...existing.completers, completer],
        );
      } else {
        if (existing != null) {
          for (final c in existing.completers) {
            if (!c.isCompleted) c.complete(const []);
          }
        }
        queue[queueKey] = _PendingSyncRequest(
          scope: scope,
          requireActiveWorkspaceMatch: requireActiveWsMatch,
          cascadeId: cascadeId,
          steps: List<ChatStep>.of(steps),
          title: title,
          model: model,
          force: force,
          completers: [completer],
        );
      }
      return completer.future;
    }

    return _executeSyncWithScope(
      scope: scope,
      requireActiveWsMatch: requireActiveWsMatch,
      cascadeId: cascadeId,
      steps: List<ChatStep>.of(steps),
      title: title,
      model: model,
      force: force,
    );
  }

  Future<List<String>> _executeSyncWithScope({
    required _MemrovaScopeSnapshot scope,
    required bool requireActiveWsMatch,
    required String cascadeId,
    required List<ChatStep> steps,
    required String? title,
    required String? model,
    required bool force,
  }) async {
    final stream = scope.stream;
    final client = _clientForScope(scope);
    _inFlightSyncStreams.add(stream);
    _syncing = true;
    _lastError = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo(
        workspaceUri: scope.workspaceUri,
      );
      if (!_isScopeValid(
        scope,
        requireActiveWorkspaceMatch: requireActiveWsMatch,
      )) {
        return const [];
      }
      final profile = scope.profileId;
      final convHash = await memrovaSha256Hex('antigravity:$profile:$cascadeId');
      if (!_isScopeValid(
        scope,
        requireActiveWorkspaceMatch: requireActiveWsMatch,
      )) {
        return const [];
      }
      final syncedSet = _syncedMessageIdsByStream.putIfAbsent(
        stream,
        () => <String>{},
      );
      final allMessageIds = <String>[];
      final alreadyConfirmedIds = <String>{};
      final pendingOps = <Map<String, dynamic>>[];

      final cleanTitle = (title != null && title.trim().isNotEmpty)
          ? redactMemrovaText(title.trim(), maxLength: 512)
          : null;
      final cleanModel = (model != null && model.trim().isNotEmpty)
          ? redactMemrovaText(model.trim(), maxLength: 512)
          : null;
      final cleanBranch = redactMemrovaText(gitInfo.branch, maxLength: 512);

      var seq = 0;
      for (final step in steps) {
        String? role;
        String rawText = '';
        if (step.kind == ChatStepKind.userInput) {
          role = 'user';
          rawText = step.displayUserText;
        } else if (step.kind == ChatStepKind.plannerResponse &&
            !step.isRunning) {
          role = 'assistant';
          rawText = step.text;
        } else {
          continue;
        }
        final redacted = redactMemrovaText(rawText);
        if (redacted.isEmpty) continue;

        final stableSeq = step.index >= 0 ? step.index : seq;
        final nativeKey = await memrovaSha256Hex(
          'antigravity:$cascadeId:${step.index}:$role',
        );
        final msgId = await memrovaSha256Hex(
          'antigravity:$profile:$cascadeId:${step.index}:$role:$stableSeq',
        );
        allMessageIds.add(msgId);
        if (!force && syncedSet.contains(msgId)) {
          alreadyConfirmedIds.add(msgId);
          seq++;
          continue;
        }
        final occurredAt =
            (step.completedAt ?? step.startedAt ?? DateTime.now())
                .toUtc()
                .toIso8601String();
        final payload = <String, dynamic>{
          'id': msgId,
          'conversation_id': convHash,
          'source': 'antigravity',
          'profile': profile,
          'native_id': nativeKey,
          'native_key': nativeKey,
          'seq': stableSeq,
          'role': role,
          'kind': 'text',
          'occurred_at': occurredAt,
          'redacted_text': redacted,
          'origin_type': 'log',
          if (cleanBranch.isNotEmpty) 'branch': cleanBranch,
          if (cleanModel != null && cleanModel.isNotEmpty) 'model': cleanModel,
          if (cleanTitle != null && cleanTitle.isNotEmpty) 'title': cleanTitle,
        };
        pendingOps.add({
          'type': 'message.put',
          'op_id': 'op_${msgId.substring(0, 24)}',
          'entity_id': msgId,
          'base_rev': null,
          'payload': payload,
        });
        seq++;
      }

      if (!_isScopeValid(
        scope,
        requireActiveWorkspaceMatch: requireActiveWsMatch,
      )) {
        return const [];
      }

      final confirmedIds = <String>{...alreadyConfirmedIds};
      if (pendingOps.isNotEmpty) {
        final batchResult = await _pushOperationsBatched(
          client: client,
          stream: stream,
          ops: pendingOps,
          isScopeValid: () => _isScopeValid(
            scope,
            requireActiveWorkspaceMatch: requireActiveWsMatch,
          ),
        );
        if (batchResult.aborted ||
            !_isScopeValid(
              scope,
              requireActiveWorkspaceMatch: requireActiveWsMatch,
            )) {
          return const [];
        }
        for (final id in batchResult.acceptedIds) {
          syncedSet.add(id);
          confirmedIds.add(id);
        }
        if (batchResult.acceptedIds.isNotEmpty) {
          _lastSyncedAt = DateTime.now();
          _lastSyncedMessageCount = batchResult.acceptedIds.length;
        }
        if (batchResult.rejectedIds.isNotEmpty) {
          final detail = batchResult.firstRejection != null
              ? ' (${batchResult.firstRejection})'
              : '';
          _lastError =
              'Memrova rejected ${batchResult.rejectedIds.length} message(s)$detail.';
        }
      }
      return [
        for (final id in allMessageIds)
          if (confirmedIds.contains(id)) id,
      ];
    } catch (e) {
      if (_isScopeValid(
        scope,
        requireActiveWorkspaceMatch: requireActiveWsMatch,
      )) {
        _lastError = e.toString();
      }
      reportCaughtError('MEMROVA_SYNC', e, null, 'DEBUG');
      return const [];
    } finally {
      _inFlightSyncStreams.remove(stream);
      _syncing = _inFlightSyncStreams.isNotEmpty;
      _emit();
      _drainNextPendingSync(stream);
    }
  }

  void _drainNextPendingSync(String stream) {
    while (true) {
      final queue = _pendingSyncQueuesByStream[stream];
      if (queue == null || queue.isEmpty) {
        _pendingSyncQueuesByStream.remove(stream);
        return;
      }
      final firstKey = queue.keys.first;
      final req = queue.remove(firstKey)!;
      if (queue.isEmpty) {
        _pendingSyncQueuesByStream.remove(stream);
      }
      final stillValid =
          _isScopeValid(
            req.scope,
            requireActiveWorkspaceMatch: req.requireActiveWorkspaceMatch,
          ) &&
          (req.force || settings.memrovaAutoSync) &&
          (req.force || !isWorkspaceUnbound(req.scope.workspaceUri));
      if (!stillValid) {
        for (final c in req.completers) {
          if (!c.isCompleted) c.complete(const []);
        }
        continue;
      }
      unawaited(_runPendingSync(req));
      return;
    }
  }

  Future<void> _runPendingSync(_PendingSyncRequest req) async {
    try {
      final result = await _executeSyncWithScope(
        scope: req.scope,
        requireActiveWsMatch: req.requireActiveWorkspaceMatch,
        cascadeId: req.cascadeId,
        steps: req.steps,
        title: req.title,
        model: req.model,
        force: req.force,
      );
      for (final c in req.completers) {
        if (!c.isCompleted) c.complete(result);
      }
    } catch (e) {
      reportCaughtError('MEMROVA_PENDING_SYNC', e, null, 'DEBUG');
      for (final c in req.completers) {
        if (!c.isCompleted) c.complete(const []);
      }
    }
  }

  Future<int> syncActiveConversationNow() async {
    final cid = _readActiveCascadeId();
    if (cid == null || cid.isEmpty) {
      _lastError = 'No active conversation to sync.';
      _emit();
      return 0;
    }
    final beforeCount = _lastSyncedMessageCount;
    final ids = await syncConversationSteps(
      cascadeId: cid,
      steps: _readActiveSteps(),
      title: _readActiveConversationTitle(),
      model: _readActiveModelLabel(),
      force: true,
    );
    if (_lastError == null) {
      _lastStatusNotice = ids.isEmpty
          ? 'No completed text messages to sync.'
          : 'Synced ${ids.length} messages to $activeStream.';
      _emit();
    }
    return ids.isEmpty ? beforeCount : ids.length;
  }

  Future<_PushBatchResult> _pushOperationsBatched({
    required MemrovaHttpClient client,
    required String stream,
    required List<Map<String, dynamic>> ops,
    required bool Function() isScopeValid,
  }) async {
    final acceptedIds = <String>[];
    final rejectedIds = <String>[];
    String? firstRejection;
    for (var i = 0; i < ops.length; i += 64) {
      if (!isScopeValid()) {
        return (
          acceptedIds: acceptedIds,
          rejectedIds: rejectedIds,
          firstRejection: firstRejection,
          aborted: true,
        );
      }
      final batch = ops.sublist(i, i + 64 > ops.length ? ops.length : i + 64);
      var attempts = 0;
      while (true) {
        attempts++;
        if (!isScopeValid()) {
          return (
            acceptedIds: acceptedIds,
            rejectedIds: rejectedIds,
            firstRejection: firstRejection,
            aborted: true,
          );
        }
        final page = await client.pull(stream: stream);
        if (!isScopeValid()) {
          return (
            acceptedIds: acceptedIds,
            rejectedIds: rejectedIds,
            firstRejection: firstRejection,
            aborted: true,
          );
        }
        try {
          final receipts = await client.push(
            stream: stream,
            epoch: page.epoch,
            barrier: page.barrier,
            operations: batch,
          );
          if (!isScopeValid()) {
            return (
              acceptedIds: acceptedIds,
              rejectedIds: rejectedIds,
              firstRejection: firstRejection,
              aborted: true,
            );
          }
          for (var j = 0; j < batch.length; j++) {
            final entityId = batch[j]['entity_id'].toString();
            if (j < receipts.length && receipts[j].isAccepted) {
              acceptedIds.add(entityId);
            } else {
              rejectedIds.add(entityId);
              if (firstRejection == null) {
                if (j < receipts.length) {
                  final r = receipts[j];
                  firstRejection =
                      '${r.outcome}${r.code != null ? ': ${r.code}' : ''}';
                } else {
                  firstRejection = 'missing receipt';
                }
              }
            }
          }
          break;
        } on MemrovaApiException catch (e) {
          if ((e.statusCode == 409 || e.statusCode == 412) && attempts < 2) {
            continue;
          }
          rethrow;
        }
      }
    }
    return (
      acceptedIds: acceptedIds,
      rejectedIds: rejectedIds,
      firstRejection: firstRejection,
      aborted: false,
    );
  }

  Future<String?> _ensureAnchorMessageId({
    required _MemrovaScopeSnapshot scope,
    required MemrovaHttpClient client,
    required bool requireActiveWorkspaceMatch,
    required bool allowActiveChatSync,
    required String fallbackText,
    required String branch,
  }) async {
    if (allowActiveChatSync && settings.memrovaAutoSync) {
      final cid = _readActiveCascadeId();
      if (cid != null && cid.isNotEmpty) {
        final syncedIds = await syncConversationSteps(
          cascadeId: cid,
          steps: _readActiveSteps(),
          title: _readActiveConversationTitle(),
          model: _readActiveModelLabel(),
          force: true,
          workspaceUriOverride: scope.workspaceUri.isEmpty
              ? null
              : scope.workspaceUri,
        );
        if (!_isScopeValid(
          scope,
          requireActiveWorkspaceMatch: requireActiveWorkspaceMatch,
        )) {
          return null;
        }
        if (syncedIds.isNotEmpty) return syncedIds.last;
      }
    }
    if (!_isScopeValid(
      scope,
      requireActiveWorkspaceMatch: requireActiveWorkspaceMatch,
    )) {
      return null;
    }
    // Synthesize a single source message so Memrova evidence checks succeed
    // without silently exporting an unrelated or auto-sync-disabled chat.
    final now = DateTime.now().toUtc();
    final key = 'antigravity:note:${now.microsecondsSinceEpoch}';
    final convHash = await memrovaSha256Hex('conv:$key');
    final msgHash = await memrovaSha256Hex('msg:$key');
    final op = <String, dynamic>{
      'type': 'message.put',
      'op_id': 'op_${msgHash.substring(0, 24)}',
      'entity_id': msgHash,
      'base_rev': null,
      'payload': {
        'id': msgHash,
        'conversation_id': convHash,
        'source': 'antigravity',
        'profile': scope.profileId,
        'native_id': msgHash,
        'native_key': msgHash,
        'seq': 0,
        'role': 'assistant',
        'kind': 'text',
        'occurred_at': now.toIso8601String(),
        'redacted_text': redactMemrovaText(fallbackText),
        'origin_type': 'log',
        'branch': redactMemrovaText(branch, maxLength: 512),
      },
    };
    final result = await _pushOperationsBatched(
      client: client,
      stream: scope.stream,
      ops: [op],
      isScopeValid: () => _isScopeValid(
        scope,
        requireActiveWorkspaceMatch: requireActiveWorkspaceMatch,
      ),
    );
    if (result.aborted) return null;
    return result.acceptedIds.isNotEmpty ? result.acceptedIds.first : null;
  }

  Future<bool> saveHandoff({
    required String goal,
    required String nextStep,
    List<String> done = const [],
    List<String> pending = const [],
    List<String> failedAttempts = const [],
    String? taskId,
    String lifecycle = 'in_progress',
    bool allowActiveChatSync = true,
    String? sourceWorkspaceUri,
  }) async {
    if (!isConfigured) {
      _lastError = 'Configure and enable Memrova first.';
      _emit();
      return false;
    }
    final cleanGoal = redactMemrovaText(goal, maxLength: 2048);
    final cleanNext = redactMemrovaText(nextStep, maxLength: 2048);
    if (cleanGoal.isEmpty || cleanNext.isEmpty) {
      _lastError = 'Goal and next step are required for a handoff.';
      _emit();
      return false;
    }
    final scope = _captureScope(workspaceUriOverride: sourceWorkspaceUri);
    final requireActiveWsMatch = sourceWorkspaceUri == null;
    final client = _clientForScope(scope);
    _savingHandoff = true;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo(
        workspaceUri: scope.workspaceUri,
      );
      if (!_isScopeValid(
        scope,
        requireActiveWorkspaceMatch: requireActiveWsMatch,
      )) {
        return false;
      }
      final sourceId = await _ensureAnchorMessageId(
        scope: scope,
        client: client,
        requireActiveWorkspaceMatch: requireActiveWsMatch,
        allowActiveChatSync: allowActiveChatSync,
        fallbackText: 'Handoff: $cleanGoal\nNext: $cleanNext',
        branch: gitInfo.branch,
      );
      if (!_isScopeValid(
        scope,
        requireActiveWorkspaceMatch: requireActiveWsMatch,
      )) {
        return false;
      }
      if (sourceId == null) {
        _lastError = 'Could not sync source message for handoff evidence.';
        return false;
      }
      final safeTaskId = sanitizeMemrovaId(
        taskId?.trim().isNotEmpty == true
            ? taskId!
            : 'task_${_readActiveCascadeId() ?? DateTime.now().millisecondsSinceEpoch}',
        fallback: 'task_repultion',
      );
      final entityId = sanitizeMemrovaId('handoff_$safeTaskId');
      final existing = _handoffs
          .where((h) => h.entityId == entityId || h.taskId == safeTaskId)
          .firstOrNull;
      List<String> cleanList(List<String> items) => [
        for (final item in items)
          if (redactMemrovaText(item, maxLength: 2048).isNotEmpty)
            redactMemrovaText(item, maxLength: 2048),
      ].take(32).toList();

      final payload = <String, dynamic>{
        'task_id': safeTaskId,
        if (scope.projectId.isNotEmpty) 'project_id': scope.projectId,
        'branch': redactMemrovaText(gitInfo.branch, maxLength: 256),
        if (isValidGitHead(gitInfo.head)) 'head': gitInfo.head,
        'goal': cleanGoal,
        'done': cleanList(done),
        'checks': const <Map<String, dynamic>>[],
        'pending': cleanList(pending),
        'failed_attempts': cleanList(failedAttempts),
        'dirty_paths': gitInfo.dirtyPaths,
        'next': cleanNext,
        'sources': [sourceId],
        'updated_at': DateTime.now().toUtc().toIso8601String(),
        'lifecycle': lifecycle,
      };
      final opId = 'op_handoff_${DateTime.now().microsecondsSinceEpoch}';
      final receipt = await client.saveHandoff(
        stream: scope.stream,
        opId: opId,
        entityId: entityId,
        baseRev: existing?.revision,
        payload: payload,
      );
      if (!_isScopeValid(
        scope,
        requireActiveWorkspaceMatch: requireActiveWsMatch,
      )) {
        return false;
      }
      if (!receipt.isAccepted) {
        _lastError =
            'Memrova rejected handoff (${receipt.outcome}: ${receipt.code ?? 'unknown'}).';
        return false;
      }
      _lastStatusNotice =
          'Handoff saved to ${scope.stream} (rev ${receipt.revision ?? 1}).';
      if (requireActiveWsMatch) {
        unawaited(refreshInspector());
      }
      return true;
    } catch (e) {
      if (_isScopeValid(
        scope,
        requireActiveWorkspaceMatch: requireActiveWsMatch,
      )) {
        _lastError = e.toString();
      }
      return false;
    } finally {
      _savingHandoff = false;
      _emit();
    }
  }

  Future<bool> saveMemoryNote({
    required String kind,
    required String body,
    String status = 'user_stated',
    bool allowActiveChatSync = true,
  }) async {
    if (!isConfigured) {
      _lastError = 'Configure and enable Memrova first.';
      _emit();
      return false;
    }
    final cleanBody = redactMemrovaText(body, maxLength: 8192);
    if (cleanBody.isEmpty) {
      _lastError = 'Memory text cannot be empty.';
      _emit();
      return false;
    }
    final scope = _captureScope();
    final client = _clientForScope(scope);
    _savingMemory = true;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo(
        workspaceUri: scope.workspaceUri,
      );
      if (!_isScopeValid(scope)) return false;
      final sourceId = await _ensureAnchorMessageId(
        scope: scope,
        client: client,
        requireActiveWorkspaceMatch: true,
        allowActiveChatSync: allowActiveChatSync,
        fallbackText: cleanBody,
        branch: gitInfo.branch,
      );
      if (!_isScopeValid(scope)) return false;
      if (sourceId == null) {
        _lastError = 'Could not sync source message for memory evidence.';
        return false;
      }
      final nowMicros = DateTime.now().microsecondsSinceEpoch;
      final receipt = await client.remember(
        stream: scope.stream,
        opId: 'op_mem_$nowMicros',
        entityId: 'mem_$nowMicros',
        payload: {
          'kind': kind,
          'body': cleanBody,
          'status': status,
          'evidence': [
            {'message_id': sourceId},
          ],
          'branch': redactMemrovaText(gitInfo.branch, maxLength: 256),
          if (_readActiveModelLabel()?.trim().isNotEmpty == true)
            'model': redactMemrovaText(_readActiveModelLabel()!, maxLength: 256),
        },
      );
      if (!_isScopeValid(scope)) return false;
      if (!receipt.isAccepted) {
        _lastError =
            'Memrova rejected memory (${receipt.outcome}: ${receipt.code ?? 'unknown'}).';
        return false;
      }
      _lastStatusNotice = 'Saved memory note to ${scope.stream}.';
      return true;
    } catch (e) {
      if (_isScopeValid(scope)) {
        _lastError = e.toString();
      }
      return false;
    } finally {
      _savingMemory = false;
      _emit();
    }
  }

  /// Automatically records a structured handoff checkpoint after a Swarm run
  /// finishes when `memrovaSwarmAutoHandoff` is enabled. Always synthesizes a
  /// standalone Swarm anchor message instead of exporting the active chat so
  /// disabled `memrovaAutoSync` and unrelated open chats are never leaked.
  Future<void> recordSwarmHandoff({
    required String prompt,
    required HarnessRunOutcome outcome,
    required List<HarnessSlice> slices,
    required List<ClusterSwarmMessage> boardMessages,
    required String synthesizedOutput,
    String? sourceWorkspaceUri,
  }) async {
    if (!isConfigured || !settings.memrovaSwarmAutoHandoff) return;
    if (prompt.trim().isEmpty) return;
    final effectiveWs =
        (sourceWorkspaceUri ?? settings.activeWorkspaceUri)?.trim() ?? '';
    if (isWorkspaceUnbound(effectiveWs)) return;
    try {
      final done = <String>[];
      final pending = <String>[];
      final failed = <String>[];
      for (final s in slices) {
        final label = s.rosterName.isNotEmpty
            ? '@${s.rosterName}'
            : s.accountLabel;
        if (s.status == HarnessNodeRunStatus.completed) {
          done.add('$label: ${s.title}');
        } else if (s.status == HarnessNodeRunStatus.failed ||
            s.status == HarnessNodeRunStatus.timedOut) {
          final reason = s.error?.trim().isNotEmpty == true
              ? ' (${s.error!.trim()})'
              : '';
          failed.add('$label: ${s.title}$reason');
          pending.add('Retry or inspect $label (${s.title})');
        } else if (s.status != HarnessNodeRunStatus.skipped) {
          pending.add('$label: ${s.title} (${s.status.name})');
        }
      }
      final nextStep = outcome == HarnessRunOutcome.success
          ? (synthesizedOutput.trim().isNotEmpty
                ? synthesizedOutput.trim()
                : 'Review merged Swarm edits and run final verification.')
          : 'Resolve pending or failed Swarm worker slices before merging.';
      final lifecycle = switch (outcome) {
        HarnessRunOutcome.success => 'done',
        HarnessRunOutcome.failed || HarnessRunOutcome.timedOut => 'blocked',
        _ => 'in_progress',
      };
      await saveHandoff(
        goal: prompt,
        nextStep: nextStep,
        done: done,
        pending: pending,
        failedAttempts: failed,
        taskId: 'swarm_${DateTime.now().millisecondsSinceEpoch}',
        lifecycle: lifecycle,
        allowActiveChatSync: false,
        sourceWorkspaceUri: effectiveWs.isEmpty ? null : effectiveWs,
      );
    } catch (e, st) {
      reportCaughtError('MEMROVA_SWARM_HANDOFF', e, st, 'DEBUG');
    }
  }

  Future<void> refreshRegistrationStatus() async {
    final home = _readHomeDir();
    if (home.isEmpty) return;
    try {
      _registrationStatus = await MemrovaLocalRegistration(homeDir: home).inspect();
      _emit();
    } catch (e) {
      reportCaughtError('MEMROVA_REG_INSPECT', e, null, 'DEBUG');
    }
  }

  Future<bool> registerMcpAndSkill({
    required String cliPath,
    required String memrovaHomePath,
  }) async {
    final home = _readHomeDir();
    if (home.isEmpty) {
      _lastError = 'Could not resolve user home directory.';
      _emit();
      return false;
    }
    _updatingMcp = true;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      await _updateSettings(
        settings.copyWith(
          memrovaCliPath: cliPath.trim(),
          memrovaHomePath: memrovaHomePath.trim(),
        ),
      );
      _registrationStatus = await MemrovaLocalRegistration(
        homeDir: home,
      ).register(cliPath: cliPath, memrovaHomePath: memrovaHomePath);
      await _reloadMcpServers(serverName: 'memrova');
      _lastStatusNotice = 'Registered Memrova MCP server and SKILL.md.';
      return true;
    } catch (e) {
      _lastError = e.toString();
      return false;
    } finally {
      _updatingMcp = false;
      _emit();
    }
  }

  Future<bool> removeMcpAndSkill() async {
    final home = _readHomeDir();
    if (home.isEmpty) return false;
    _updatingMcp = true;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      _registrationStatus =
          await MemrovaLocalRegistration(homeDir: home).remove();
      await _reloadMcpServers();
      _lastStatusNotice = 'Removed Memrova MCP server and SKILL.md.';
      return true;
    } catch (e) {
      _lastError = e.toString();
      return false;
    } finally {
      _updatingMcp = false;
      _emit();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _scopeGeneration++;
    _cancelPendingSyncs();
    super.dispose();
  }
}
