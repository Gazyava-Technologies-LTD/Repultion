import 'dart:async';

import '../agy_ffi.dart';

import '../session.dart';
import '../chat/state.dart';
import '../chat/trajectory.dart';

class StreamSubscriptions {
  StreamSubscriptions({
    required this._session,
    required this._readPrimaryProfileId,
    required this._backend,
    required this._reportCaught,
    required this._appendLog,
    required this._state,
    required this._trajectory,
  });

  final ServerSession _session;
  final String Function() _readPrimaryProfileId;
  final AgyCoreBackend _backend;
  final void Function(String, Object, [StackTrace?, String]) _reportCaught;
  final void Function(String) _appendLog;
  final ConversationState _state;
  final TrajectoryController _trajectory;

  final watches = <String, void Function()>{};

  final streamGenerations = <String, int>{};

  int _nextStreamGeneration = 0;

  final _reconnectTimers = <String, Timer>{};

  final retryDelays = <String, int>{};

  final Map<
    String,
    ({
      void Function(Map<String, dynamic> payload) onMessage,
      void Function(String? error)? onClose,
    })
  >
  customStreamListeners = {};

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
    streamGenerations[streamId] = ++_nextStreamGeneration;
    customStreamListeners[streamId] = (onMessage: onMessage, onClose: onClose);
    final trimmed = profileId.trim();
    try {
      if (trimmed.isEmpty || trimmed == _readPrimaryProfileId()) {
        _backend.startStream(streamId, service, method, body);
      } else {
        _backend.poolStartStream(streamId, trimmed, service, method, body);
      }
    } catch (e) {
      customStreamListeners.remove(streamId);
      _reportCaught('POOL_STREAM', e);
      onClose?.call(e.toString());
    }
  }

  void stopPoolStream(String streamId) {
    customStreamListeners.remove(streamId);
    streamGenerations[streamId] = ++_nextStreamGeneration;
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
    Map<String, dynamic> body,
  ) {
    _reconnectTimers.remove(id)?.cancel();
    retryDelays.remove(id);
    void subscribe() {
      streamGenerations[id] = ++_nextStreamGeneration;
      _backend.startStream(id, service, method, body);
    }

    watches[id] = subscribe;
    try {
      subscribe();
    } catch (error) {
      _appendLog('[stream] $id failed: $error');
      retryWatch(id);
    }
  }

  void watchConversation(String id, {bool split = false}) {
    watch(
      split ? 'agent_state_split' : 'agent_state',
      kLanguageServerService,
      'StreamAgentStateUpdates',
      {
        'conversationId': id,
        'subscriberId': split
            ? 'agy_client_flutter_split'
            : 'agy_client_flutter',
      },
    );
  }

  void stopWatch(String id) {
    streamGenerations[id] = ++_nextStreamGeneration;
    _reconnectTimers.remove(id)?.cancel();
    retryDelays.remove(id);
    watches.remove(id);
    _backend.stopStream(id);
  }

  void clearWatches() {
    streamGenerations.clear();
    for (final timer in _reconnectTimers.values) {
      timer.cancel();
    }
    _reconnectTimers.clear();
    retryDelays.clear();
    watches.clear();
  }

  void retryWatch(String id) {
    final subscribe = watches[id];
    if (subscribe == null || _reconnectTimers.containsKey(id)) return;
    final context = _session.serverContext;
    final delay = retryDelays[id] ?? 1500;
    retryDelays[id] = (delay * 2).clamp(1500, 30000);
    _reconnectTimers[id] = Timer(Duration(milliseconds: delay), () {
      _reconnectTimers.remove(id);
      if (_session.disposed ||
          context != _session.serverContext ||
          !_session.serverStatus.isRunning ||
          watches[id] != subscribe) {
        return;
      }
      try {
        subscribe();
        final cid = _state.currentActiveCascadeId;
        if (id == 'agent_state' && cid != null) {
          unawaited(_trajectory.syncActiveTrajectory(cid));
        }
        final splitId = _state.currentSplitCascadeId;
        if (id == 'agent_state_split' && splitId != null) {
          unawaited(_trajectory.syncSplitTrajectory(splitId));
        }
      } catch (error) {
        _appendLog('[stream] $id reconnect failed: $error');
        retryWatch(id);
      }
    });
  }
}
