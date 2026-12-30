import 'dart:async';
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
  bool _checkingConnection = false;
  bool _pairing = false;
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

  /// Tracks already-pushed `HistoryMessage.id` hashes per stream during this
  /// session to avoid redundant `/v1/sync/push` payloads.
  final Map<String, Set<String>> _syncedMessageIdsByStream = {};
  final Set<String> _inFlightSyncStreams = {};

  ClientSettings get settings => _readSettings();
  bool get enabled => settings.memrovaEnabled;
  bool get hasToken => settings.memrovaToken.trim().isNotEmpty;
  bool get isConfigured =>
      enabled && settings.memrovaUrl.trim().isNotEmpty && hasToken;

  bool get checkingConnection => _checkingConnection;
  bool get pairing => _pairing;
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

  /// Resolves the Memrova project ID for the active workspace (binding first,
  /// then global default `memrovaProjectId`).
  String get activeProjectId {
    final ws = settings.activeWorkspaceUri?.trim();
    if (ws != null && ws.isNotEmpty) {
      final bound = settings.memrovaProjectBindings[ws]?.trim();
      if (bound != null && isValidMemrovaProjectId(bound)) {
        return bound;
      }
    }
    final fallback = settings.memrovaProjectId.trim();
    return isValidMemrovaProjectId(fallback) ? fallback : '';
  }

  /// Active Memrova stream name (`project:<id>` or `global`).
  String get activeStream {
    final pid = activeProjectId;
    return pid.isNotEmpty ? 'project:$pid' : 'global';
  }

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
  _detectWorkspaceGitInfo() async {
    final wsUri = settings.activeWorkspaceUri?.trim();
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
      remote = redactMemrovaText(rem.stdout.trim(), maxLength: 512);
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
    _detectedBranch = branch;
    return (
      branch: branch,
      head: head,
      remote: remote,
      dirtyPaths: dirtyPaths,
    );
  }

  Future<bool> checkConnection({String? overrideUrl}) async {
    _checkingConnection = true;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      final client = _client(overrideUrl: overrideUrl);
      final ok = await client.health();
      _healthy = ok;
      if (!ok) {
        _lastError = 'Memrova /health returned not ok.';
        return false;
      }
      if (hasToken) {
        try {
          _capabilities = await client.capabilities();
          _projects = await client.listProjects();
        } catch (e) {
          _lastError = e.toString();
          return false;
        }
      } else {
        _capabilities = null;
      }
      _lastStatusNotice = hasToken
          ? 'Connected to Memrova'
          : 'Server reachable — pair a device to authenticate.';
      return true;
    } catch (e) {
      _healthy = false;
      _capabilities = null;
      _lastError = e.toString();
      return false;
    } finally {
      _checkingConnection = false;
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
    _pairing = true;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      final effectiveUrl = normalizeMemrovaEndpoint(
        overrideUrl ?? settings.memrovaUrl,
      );
      final name = sanitizeMemrovaDeviceName(
        deviceName?.trim().isNotEmpty == true
            ? deviceName!
            : 'Repultion ${Platform.localHostname}',
      );
      final client = _client(overrideUrl: effectiveUrl, overrideToken: '');
      final grant = await client.claimPairing(code: code, deviceName: name);
      if (grant.token.isEmpty) {
        _lastError = 'Server returned an empty device token.';
        return false;
      }
      await _updateSettings(
        settings.copyWith(
          memrovaEnabled: true,
          memrovaUrl: effectiveUrl,
          memrovaToken: grant.token,
          memrovaDeviceId: grant.id,
        ),
      );
      _healthy = true;
      final authed = _client(
        overrideUrl: effectiveUrl,
        overrideToken: grant.token,
      );
      try {
        _capabilities = await authed.capabilities();
        _projects = await authed.listProjects();
      } catch (e) {
        reportCaughtError('MEMROVA_POST_PAIR', e, null, 'DEBUG');
      }
      _lastStatusNotice = 'Device paired successfully.';
      return true;
    } catch (e) {
      _lastError = e.toString();
      return false;
    } finally {
      _pairing = false;
      _emit();
    }
  }

  Future<void> disconnect() async {
    await _updateSettings(
      settings.copyWith(
        memrovaToken: '',
        memrovaDeviceId: '',
      ),
    );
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
    _lastError = null;
    _emit();
    try {
      _projects = await _client().listProjects();
    } catch (e) {
      _lastError = e.toString();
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
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      final client = _client();
      if (createIfMissing && !_projects.contains(projectId)) {
        try {
          await client.createProject(projectId);
        } on MemrovaApiException catch (e) {
          if (e.statusCode != 409) rethrow;
        }
      }
      final wsUri = settings.activeWorkspaceUri?.trim();
      final nextBindings = Map<String, String>.from(
        settings.memrovaProjectBindings,
      );
      if (wsUri != null && wsUri.isNotEmpty) {
        final fsPath = fileUriToPath(wsUri);
        final rootHash = await memrovaSha256Hex(
          fsPath.isNotEmpty ? fsPath : wsUri,
        );
        final gitInfo = await _detectWorkspaceGitInfo();
        await client.bindProject(
          profile: _readActiveProfileId(),
          projectId: projectId,
          rootHash: rootHash,
          remote: gitInfo.remote,
        );
        nextBindings[wsUri] = projectId;
      }
      await _updateSettings(
        settings.copyWith(
          memrovaProjectId: projectId,
          memrovaProjectBindings: nextBindings,
        ),
      );
      try {
        _projects = await client.listProjects();
      } catch (e) {
        reportCaughtError('MEMROVA_PROJECTS', e, null, 'DEBUG');
      }
      _lastStatusNotice = 'Bound workspace to project:$projectId';
      return true;
    } catch (e) {
      _lastError = e.toString();
      return false;
    } finally {
      _emit();
    }
  }

  Future<void> refreshInspector({String? query}) async {
    if (!isConfigured) return;
    _loadingInspector = true;
    _lastError = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo();
      final client = _client();
      final stream = activeStream;
      final results = await Future.wait([
        client.getContext(
          stream: stream,
          branch: gitInfo.branch,
          head: gitInfo.head,
          query: query,
        ),
        client.listHandoffs(stream: stream, branch: gitInfo.branch),
      ]);
      _contextPacket = results[0] as MemrovaContextPacket;
      _handoffs = results[1] as List<MemrovaHandoffRecord>;
      _healthy = true;
    } catch (e) {
      _lastError = e.toString();
    } finally {
      _loadingInspector = false;
      _emit();
    }
  }

  Future<void> searchMemory(String query) async {
    if (!isConfigured) return;
    _searching = true;
    _lastError = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo();
      _searchResult = await _client().search(
        stream: activeStream,
        query: query.trim().isEmpty ? null : query.trim(),
        branch: gitInfo.branch,
      );
    } catch (e) {
      _lastError = e.toString();
    } finally {
      _searching = false;
      _emit();
    }
  }

  /// Normalizes finished chat steps into Memrova `HistoryMessage` operations
  /// and pushes any unsent messages via `POST /v1/sync/push`.
  /// Returns the pushed/known message IDs (in order) so callers like handoff or
  /// remember can cite valid server-side evidence IDs.
  Future<List<String>> syncConversationSteps({
    required String cascadeId,
    required List<ChatStep> steps,
    String? title,
    String? model,
    bool force = false,
  }) async {
    if (!isConfigured || cascadeId.trim().isEmpty) return const [];
    if (!force && !settings.memrovaAutoSync) return const [];
    final stream = activeStream;
    if (_inFlightSyncStreams.contains(stream)) return const [];

    _inFlightSyncStreams.add(stream);
    _syncing = true;
    _lastError = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo();
      final profile = sanitizeMemrovaId(
        _readActiveProfileId(),
        fallback: 'default',
      );
      final convHash = await memrovaSha256Hex('antigravity:$profile:$cascadeId');
      final syncedSet = _syncedMessageIdsByStream.putIfAbsent(
        stream,
        () => <String>{},
      );
      final allMessageIds = <String>[];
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

        final nativeKey = await memrovaSha256Hex(
          'antigravity:$cascadeId:${step.index}:$role',
        );
        final msgId = await memrovaSha256Hex(
          'antigravity:$profile:$cascadeId:${step.index}:$role:$seq',
        );
        allMessageIds.add(msgId);
        if (!force && syncedSet.contains(msgId)) {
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
          'seq': seq,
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

      if (pendingOps.isNotEmpty) {
        final pushed = await _pushOperationsBatched(stream, pendingOps);
        for (final id in pushed) {
          syncedSet.add(id);
        }
        _lastSyncedAt = DateTime.now();
        _lastSyncedMessageCount = pushed.length;
      }
      return allMessageIds;
    } catch (e) {
      _lastError = e.toString();
      reportCaughtError('MEMROVA_SYNC', e, null, 'DEBUG');
      return const [];
    } finally {
      _inFlightSyncStreams.remove(stream);
      _syncing = false;
      _emit();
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

  Future<List<String>> _pushOperationsBatched(
    String stream,
    List<Map<String, dynamic>> ops,
  ) async {
    final client = _client();
    final acceptedIds = <String>[];
    for (var i = 0; i < ops.length; i += 64) {
      final batch = ops.sublist(i, i + 64 > ops.length ? ops.length : i + 64);
      var attempts = 0;
      while (true) {
        attempts++;
        final page = await client.pull(stream: stream);
        try {
          final receipts = await client.push(
            stream: stream,
            epoch: page.epoch,
            barrier: page.barrier,
            operations: batch,
          );
          for (var j = 0; j < receipts.length && j < batch.length; j++) {
            if (receipts[j].isAccepted) {
              acceptedIds.add(batch[j]['entity_id'].toString());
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
    return acceptedIds;
  }

  Future<String?> _ensureAnchorMessageId({
    required String stream,
    required String fallbackText,
    required String branch,
  }) async {
    final cid = _readActiveCascadeId();
    if (cid != null && cid.isNotEmpty) {
      final syncedIds = await syncConversationSteps(
        cascadeId: cid,
        steps: _readActiveSteps(),
        title: _readActiveConversationTitle(),
        model: _readActiveModelLabel(),
        force: true,
      );
      if (syncedIds.isNotEmpty) return syncedIds.last;
    }
    // Synthesize a single source message so Memrova evidence checks succeed
    // even when saving a standalone note or Swarm summary.
    final now = DateTime.now().toUtc();
    final profile = sanitizeMemrovaId(
      _readActiveProfileId(),
      fallback: 'default',
    );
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
        'profile': profile,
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
    final pushed = await _pushOperationsBatched(stream, [op]);
    return pushed.isNotEmpty ? pushed.first : null;
  }

  Future<bool> saveHandoff({
    required String goal,
    required String nextStep,
    List<String> done = const [],
    List<String> pending = const [],
    List<String> failedAttempts = const [],
    String? taskId,
    String lifecycle = 'in_progress',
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
    _savingHandoff = true;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo();
      final stream = activeStream;
      final sourceId = await _ensureAnchorMessageId(
        stream: stream,
        fallbackText: 'Handoff: $cleanGoal\nNext: $cleanNext',
        branch: gitInfo.branch,
      );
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
        if (activeProjectId.isNotEmpty) 'project_id': activeProjectId,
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
      final receipt = await _client().saveHandoff(
        stream: stream,
        opId: opId,
        entityId: entityId,
        baseRev: existing?.revision,
        payload: payload,
      );
      if (!receipt.isAccepted) {
        _lastError =
            'Memrova rejected handoff (${receipt.outcome}: ${receipt.code ?? 'unknown'}).';
        return false;
      }
      _lastStatusNotice = 'Handoff saved to $stream (rev ${receipt.revision ?? 1}).';
      unawaited(refreshInspector());
      return true;
    } catch (e) {
      _lastError = e.toString();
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
    _savingMemory = true;
    _lastError = null;
    _lastStatusNotice = null;
    _emit();
    try {
      final gitInfo = await _detectWorkspaceGitInfo();
      final stream = activeStream;
      final sourceId = await _ensureAnchorMessageId(
        stream: stream,
        fallbackText: cleanBody,
        branch: gitInfo.branch,
      );
      if (sourceId == null) {
        _lastError = 'Could not sync source message for memory evidence.';
        return false;
      }
      final nowMicros = DateTime.now().microsecondsSinceEpoch;
      final receipt = await _client().remember(
        stream: stream,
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
      if (!receipt.isAccepted) {
        _lastError =
            'Memrova rejected memory (${receipt.outcome}: ${receipt.code ?? 'unknown'}).';
        return false;
      }
      _lastStatusNotice = 'Saved memory note to $stream.';
      return true;
    } catch (e) {
      _lastError = e.toString();
      return false;
    } finally {
      _savingMemory = false;
      _emit();
    }
  }

  /// Automatically records a structured handoff checkpoint after a Swarm run
  /// finishes when `memrovaSwarmAutoHandoff` is enabled.
  Future<void> recordSwarmHandoff({
    required String prompt,
    required HarnessRunOutcome outcome,
    required List<HarnessSlice> slices,
    required List<ClusterSwarmMessage> boardMessages,
    required String synthesizedOutput,
  }) async {
    if (!isConfigured || !settings.memrovaSwarmAutoHandoff) return;
    if (prompt.trim().isEmpty) return;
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
    super.dispose();
  }
}
