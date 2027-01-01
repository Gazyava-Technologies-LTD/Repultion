import 'dart:async';
import 'dart:convert';

import '../agy_ffi.dart';
import '../chat/state.dart';
import '../chat/trajectory.dart';
import '../models.dart';
import '../session.dart';

class StreamSubscriptions {
  StreamSubscriptions({
    required this._session,
    required this._readPrimaryProfileId,
    required this._backend,
    required this._reportCaught,
    required this._appendLog,
    required this._state,
    required this._trajectory,
    this._isPoolRoutePrimary,
  });

  final ServerSession _session;
  final String Function() _readPrimaryProfileId;
  final AgyCoreBackend _backend;
  final ReportCaught _reportCaught;
  final void Function(String) _appendLog;
  final ConversationState _state;
  final TrajectoryController _trajectory;
  final bool Function(String profileId)? _isPoolRoutePrimary;
  final _watches = <String, void Function()>{};
  final _activeWatchSpecs =
      <String, ({int context, String service, String method, String bodyJson})>{};
  final _streamGenerations = <String, int>{};
  int _nextStreamGeneration = 0;
  final _reconnectTimers = <String, Timer>{};
  final _retryDelays = <String, int>{};

  final Map<
    String,
    ({
      String? profileId,
      void Function(Map<String, dynamic> payload) onMessage,
      void Function(String? error)? onClose,
    })
  >
  _customStreamListeners = {};

  Map<String, int> snapshotGenerations() => Map.of(_streamGenerations);

  bool isPoolStream(String streamId) {
    final listener = _customStreamListeners[streamId];
    return listener != null && listener.profileId != null;
  }

  void handleEvent(
    CoreEvent event,
    Map<String, int> generations,
    Set<ChangeSlice> slices, {
    required void Function(String, Map<String, dynamic>, Set<ChangeSlice>)
    onMessage,
    required void Function(String) onTerminalClosed,
  }) {
    final streamId = event.raw['streamId']?.toString() ?? '';
    // A watch can be replaced while the native poll is awaiting its batch.
    if (generations[streamId] != _streamGenerations[streamId]) return;
    if (event.type == 'streamMessage') {
      final payload = event.raw['payload'];
      if (payload is Map<String, dynamic>) {
        final custom = _customStreamListeners[streamId];
        if (custom != null) {
          custom.onMessage(payload);
        } else {
          _retryDelays.remove(streamId);
          onMessage(streamId, payload, slices);
        }
      }

      return;
    }
    final err = event.raw['error']?.toString();
    _activeWatchSpecs.remove(streamId);
    final custom = _customStreamListeners.remove(streamId);
    if (custom != null) {
      custom.onClose?.call(err);
    } else if (streamId.startsWith('term_')) {
      onTerminalClosed(streamId);
    } else {
      _retryWatch(streamId);
    }
    if (err != null && err.isNotEmpty) {
      _appendLog('[stream] $streamId closed: $err');
      slices.add(ChangeSlice.server);
    }
  }

  void clearPoolListeners() => _customStreamListeners.clear();

  void restoreSubscriptions({
    required bool Function() activeIsCloud,
    required void Function() watchPlugins,
  }) {
    // A server restart invalidates native subscriptions without closing
    // either pane. The user may already have selected another chat during bootstrap.
    final active = _state.activeCascadeId;
    if (active != null && !_watches.containsKey('agent_state')) {
      watchConversation(active);
      unawaited(_trajectory.syncActiveTrajectory(active));
      if (activeIsCloud()) _trajectory.ensureCloudSyncTimer(active);
    }
    final split = _state.splitCascadeId;
    if (split != null && !_watches.containsKey('agent_state_split')) {
      watchConversation(split, split: true);
      unawaited(_trajectory.syncSplitTrajectory(split));
    }

    // Start live subscriptions for summaries (local + Cloud), MCP, and plugins.
    watch(
      'summaries_local',
      kLanguageServerService,
      'JetboxSubscribeToSummaries',
      const {},
    );
    watch(
      'summaries_cloud',
      kLanguageServerService,
      'JetboxSubscribeToSummaries',
      const {'backend': 'BACKEND_TYPE_REMOTE_AICODE'},
    );
    watch(
      'mcp_states',
      kLanguageServerService,
      'SubscribeToMcpServerStates',
      {},
    );
    watchPlugins();
    watch('sidecars', kLanguageServerService, 'SubscribeToSidecars', const {});
    watch(
      'remote_control_sessions',
      kLanguageServerService,
      'SubscribeRemoteControlSessions',
      const {},
    );
  }

  void stopProfileWatches() {
    stopWatch('agent_state');
    _trajectory.cancelCloudSync();
    stopWatch('summaries_local');
    stopWatch('summaries_cloud');
    stopWatch('mcp_states');
    stopWatch('plugins');
    stopWatch('sidecars');
    stopWatch('remote_control_sessions');
  }

  void startPoolStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
    void Function(Map<String, dynamic> payload) onMessage, {
    void Function(String? error)? onClose,
  }) {
    if (_session.disposed) return;
    _streamGenerations[streamId] = ++_nextStreamGeneration;
    final trimmed = profileId.trim();
    final isPrimary = _isPoolRoutePrimary != null
        ? _isPoolRoutePrimary(trimmed)
        : (trimmed.isEmpty || trimmed == _readPrimaryProfileId());
    if (isPrimary && trimmed.isNotEmpty && trimmed != _readPrimaryProfileId()) {
      onClose?.call('Switching account');
      return;
    }
    _customStreamListeners[streamId] = (
      profileId: isPrimary ? null : trimmed,
      onMessage: onMessage,
      onClose: onClose,
    );
    try {
      if (isPrimary) {
        _backend.startStream(streamId, service, method, body);
      } else {
        _backend.poolStartStream(streamId, trimmed, service, method, body);
      }
    } catch (e) {
      _customStreamListeners.remove(streamId);
      _reportCaught('POOL_STREAM', e);
      onClose?.call(e.toString());
    }
  }

  void closeCustomStreamsForProfile(String? profileId, String reason) {
    final target = profileId?.trim();
    final isPrimaryTarget =
        target == null || target.isEmpty || target == _readPrimaryProfileId();
    final matching = <({String id, void Function(String? error)? onClose})>[];
    _customStreamListeners.removeWhere((streamId, listener) {
      final matches = isPrimaryTarget
          ? listener.profileId == null || listener.profileId == target
          : listener.profileId == target;
      if (matches) {
        _streamGenerations[streamId] = ++_nextStreamGeneration;
        matching.add((id: streamId, onClose: listener.onClose));
      }
      return matches;
    });
    for (final entry in matching) {
      try {
        _backend.stopStream(entry.id);
      } catch (e) {
        _reportCaught('STOP_POOL_STREAM', e);
      }
      entry.onClose?.call(reason);
    }
  }

  void stopPoolStream(String streamId) {
    _customStreamListeners.remove(streamId);
    _streamGenerations[streamId] = ++_nextStreamGeneration;
    try {
      _backend.stopStream(streamId);
    } catch (e) {
      _reportCaught('STOP_POOL_STREAM', e);
    }
  }

  void watch(
    String id,
    String service,
    String method,
    Map<String, dynamic> body, {
    bool force = false,
  }) {
    final effectiveService = _session.resolveServiceForRpc(service, method);
    final spec = (
      context: _session.serverContext,
      service: effectiveService,
      method: method,
      bodyJson: jsonEncode(body),
    );
    // Avoid tearing down and restarting an already-live identical stream
    // (which causes `wsasend: An established connection was aborted` on the
    // language_server side when re-selecting the same chat or restoring watches).
    if (!force &&
        _watches.containsKey(id) &&
        !_reconnectTimers.containsKey(id) &&
        _activeWatchSpecs[id] == spec) {
      return;
    }
    _reconnectTimers.remove(id)?.cancel();
    _retryDelays.remove(id);
    void subscribe() {
      _streamGenerations[id] = ++_nextStreamGeneration;
      final resolvedService = _session.resolveServiceForRpc(service, method);
      _activeWatchSpecs[id] = (
        context: _session.serverContext,
        service: resolvedService,
        method: method,
        bodyJson: spec.bodyJson,
      );
      _backend.startStream(id, resolvedService, method, body);
    }

    _watches[id] = subscribe;
    try {
      subscribe();
    } catch (error) {
      _activeWatchSpecs.remove(id);
      _appendLog('[stream] $id failed: $error');
      _retryWatch(id);
    }
  }

  void watchConversation(String id, {bool split = false, bool force = false}) {
    final pending = _state.pendingStartCascade(id);
    if (pending != null) {
      final context = _session.serverContext;
      unawaited(
        pending
            .then((_) {
              if (_session.disposed ||
                  context != _session.serverContext ||
                  !_session.serverStatus.isRunning) {
                return;
              }
              final expectedId = split
                  ? _state.splitCascadeId
                  : _state.activeCascadeId;
              if (expectedId != id) return;
              watchConversation(id, split: split, force: force);
            })
            .catchError((Object e) {
              _reportCaught('START_CASCADE_BARRIER', e, null, 'DEBUG');
            }),
      );
      return;
    }
    watch(
      split ? 'agent_state_split' : 'agent_state',
      kLanguageServerService,
      'StreamAgentStateUpdates',
      {
        'conversationId': id,
        'subscriberId': split
            ? 'agy_client_flutter_split'
            : 'agy_client_flutter',
        'initialStepsPageBounds': const {'startIndex': -50},
        'trajectoryVerbosity': 'CLIENT_TRAJECTORY_VERBOSITY_PROD_UI',
      },
      force: force,
    );
  }

  void stopWatch(String id) {
    _streamGenerations[id] = ++_nextStreamGeneration;
    _reconnectTimers.remove(id)?.cancel();
    _retryDelays.remove(id);
    _watches.remove(id);
    _activeWatchSpecs.remove(id);
    _backend.stopStream(id);
  }

  void clearWatches() {
    for (final id in _watches.keys) {
      _streamGenerations.remove(id);
    }
    for (final timer in _reconnectTimers.values) {
      timer.cancel();
    }
    _reconnectTimers.clear();
    _retryDelays.clear();
    _watches.clear();
    _activeWatchSpecs.clear();
  }

  void _retryWatch(String id) {
    final subscribe = _watches[id];
    if (subscribe == null || _reconnectTimers.containsKey(id)) return;
    final context = _session.serverContext;
    final delay = _retryDelays[id] ?? 1500;
    _retryDelays[id] = (delay * 2).clamp(1500, 30000);
    _reconnectTimers[id] = Timer(Duration(milliseconds: delay), () {
      _reconnectTimers.remove(id);
      if (_session.disposed ||
          context != _session.serverContext ||
          !_session.serverStatus.isRunning ||
          _watches[id] != subscribe) {
        return;
      }
      try {
        subscribe();
        final cid = _state.activeCascadeId;
        if (id == 'agent_state' && cid != null) {
          unawaited(_trajectory.syncActiveTrajectory(cid));
        }
        final splitId = _state.splitCascadeId;
        if (id == 'agent_state_split' && splitId != null) {
          unawaited(_trajectory.syncSplitTrajectory(splitId));
        }
      } catch (error) {
        _appendLog('[stream] $id reconnect failed: $error');
        _retryWatch(id);
      }
    });
  }
}
