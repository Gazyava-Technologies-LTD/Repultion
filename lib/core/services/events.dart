import 'dart:async';
import 'dart:io';

import '../account_harness.dart';
import '../agy_ffi.dart';
import '../chat/state.dart';
import '../cluster/workers.dart';
import '../controllers/terminal.dart';
import '../models.dart';
import '../session.dart';
import 'rpc.dart';
import 'stream.dart';

class EventPoller {
  EventPoller({
    required this._session,
    required this._backend,
    required this._readInTray,
    required this._readActiveIsRunning,
    required this.harness,
    required this._rpc,
    required this._workers,
    required this._state,
    required this._terminal,
    required this._streams,
    required this._applyServerStatus,
    required this._readAccounts,
    required this._handleStreamMessage,
    required this._handleLoginUrl,
    required this._appendLog,
    required this._recordBatch,
    required this._notify,
    required this._reportCaught,
    this._readHasActiveVoice,
    this._handleVoiceState,
    this._handleVoiceModeState,
    this._handleVoiceTranscript,
  });

  final ServerSession _session;
  final AgyCoreBackend _backend;
  final bool Function() _readInTray;
  final bool Function() _readActiveIsRunning;
  final AccountHarnessOrchestrator harness;
  final RpcDispatcher _rpc;
  final WorkerPool _workers;
  final ConversationState _state;
  final TerminalController _terminal;
  final StreamSubscriptions _streams;
  final void Function(ServerStatus, Set<ChangeSlice>) _applyServerStatus;
  final List<AccountProfile> Function() _readAccounts;
  final void Function(String, Map<String, dynamic>, Set<ChangeSlice>)
  _handleStreamMessage;
  final void Function(String, Set<ChangeSlice>) _handleLoginUrl;
  final void Function(String) _appendLog;
  final void Function(int) _recordBatch;
  final NotifyChanges _notify;
  final _dirtyWhileInTray = <ChangeSlice>{};
  final ReportCaught _reportCaught;
  final bool Function()? _readHasActiveVoice;
  final void Function(Map<String, dynamic>)? _handleVoiceState;
  final void Function(Map<String, dynamic>)? _handleVoiceModeState;
  final void Function(Map<String, dynamic>)? _handleVoiceTranscript;
  Timer? _pollTimer;
  Timer? _yieldTimer;
  Timer? _wakeupCoalesceTimer;
  Completer<void>? _yieldCompleter;
  bool _pollInFlight = false;
  bool _pollQueued = false;
  bool _wakeupRegistered = false;
  bool _lastBatchWasStreamOnly = false;
  DateTime? _lastStreamBatchAt;

  /// Minimum interval between consecutive stream-only wakeup drains (~83 Hz),
  /// coalescing rapid token micro-bursts into single UI frames without delaying
  /// RPC results or the first token of a turn.
  static Duration get _streamCoalesceWindow =>
      Platform.environment['FLUTTER_TEST'] == 'true'
      ? Duration.zero
      : const Duration(milliseconds: 12);

  bool get wakeupRegistered => _wakeupRegistered;

  void registerWakeup() {
    if (_session.disposed || _wakeupRegistered || !_backend.supportsEventWakeup) {
      return;
    }
    try {
      _backend.setEventWakeup(onBackendEventWakeup);
      _wakeupRegistered = true;
    } catch (e, stack) {
      _wakeupRegistered = false;
      _reportCaught('EVENT_WAKEUP', e, stack);
    }
  }

  void unregisterWakeup() {
    _wakeupRegistered = false;
    if (_backend.supportsEventWakeup) _backend.setEventWakeup(null);
  }

  /// Computes the adaptive FFI event-poll interval (slowed down dramatically
  /// when hidden in the Windows system tray to keep idle CPU near 0%).
  static Duration computePollInterval({
    required bool inTray,
    required bool activeIsRunning,
    required bool hasPendingRpcs,
    required bool isStarting,
    required bool loadingConversation,
    required bool hasTerminals,
    bool hasTerminalOutput = false,
    bool hasActiveVoice = false,
    bool supportsEventWakeup = false,
  }) {
    if (supportsEventWakeup) return Duration(seconds: inTray ? 15 : 5);
    if (inTray) {
      return Duration(
        milliseconds:
            (activeIsRunning || hasPendingRpcs || hasActiveVoice) ? 350 : 1500,
      );
    }
    final needsFastPoll =
        activeIsRunning ||
        hasPendingRpcs ||
        isStarting ||
        loadingConversation ||
        hasActiveVoice ||
        (hasTerminals && hasTerminalOutput);
    return Duration(milliseconds: needsFastPoll ? 33 : 200);
  }

  Duration? _pollTimerInterval;

  void scheduleNextPoll({bool onlyIfFaster = false}) {
    if (_session.disposed || _pollInFlight || _pollQueued) return;
    final useWakeup = _wakeupRegistered;
    if (useWakeup && _pollTimer?.isActive == true) return;
    final interval = computePollInterval(
      inTray: _readInTray(),
      activeIsRunning: _readActiveIsRunning() || harness.isRunning,
      hasPendingRpcs: _rpc.pendingRpcs.isNotEmpty,
      isStarting:
          _session.serverStatus.isStarting ||
          _workers.poolWorkers.values.any((worker) => worker.status.isStarting),
      loadingConversation: _state.loadingConversation,
      hasTerminals: _terminal.sessionsById.isNotEmpty,
      hasTerminalOutput: _session.receivedTerminalOutput,
      hasActiveVoice: _readHasActiveVoice?.call() ?? false,
      supportsEventWakeup: useWakeup,
    );
    if (onlyIfFaster &&
        _pollTimer?.isActive == true &&
        _pollTimerInterval != null &&
        interval >= _pollTimerInterval!) {
      return;
    }
    _pollTimer?.cancel();
    _pollTimerInterval = interval;
    _pollTimer = Timer(interval, () => unawaited(_pollEvents()));
  }

  void onBackendEventWakeup() {
    if (_session.disposed || _pollQueued || !_backend.hasPendingEvents()) {
      return;
    }
    _pollQueued = true;
    if (_pollInFlight) return;
    final window = _streamCoalesceWindow;
    final lastAt = _lastStreamBatchAt;
    if (_wakeupRegistered &&
        _lastBatchWasStreamOnly &&
        window > Duration.zero &&
        lastAt != null) {
      final elapsed = DateTime.now().difference(lastAt);
      if (elapsed < window) {
        final remaining = window - elapsed;
        _wakeupCoalesceTimer?.cancel();
        _wakeupCoalesceTimer = Timer(remaining, () {
          _wakeupCoalesceTimer = null;
          if (!_session.disposed && !_pollInFlight) {
            unawaited(_pollEvents());
          }
        });
        return;
      }
    }
    scheduleMicrotask(() => unawaited(_pollEvents()));
  }

  Future<void> _pollEvents() async {
    if (_session.disposed || _pollInFlight) return;
    _pollTimer?.cancel();
    _wakeupCoalesceTimer?.cancel();
    _wakeupCoalesceTimer = null;
    _pollInFlight = true;
    try {
      do {
        _pollQueued = false;
        final context = _session.serverContext;
        final streamGenerations = _streams.snapshotGenerations();
        _session.receivedTerminalOutput = false;
        final events = await _backend.pollEventsAsync();
        if (_session.disposed) return;
        final streamOnly =
            events.isNotEmpty &&
            events.every((e) => e.type == 'streamMessage');
        _lastBatchWasStreamOnly = streamOnly;
        _lastStreamBatchAt = streamOnly ? DateTime.now() : null;
        if (context == _session.serverContext) {
          _applyPolledEvents(events, streamGenerations);
        } else {
          final ownerEvents = events.where(
            (event) =>
                event.type == 'rpcResult' ||
                event.type == 'poolWorkerStatus' ||
                event.type == 'voiceState' ||
                event.type == 'voiceModeState' ||
                event.type == 'voiceTranscript' ||
                ((event.type == 'streamMessage' ||
                        event.type == 'streamClosed') &&
                    _streams.isPoolStream(
                      event.raw['streamId']?.toString() ?? '',
                    )),
          );
          _applyPolledEvents(ownerEvents.toList(), streamGenerations);
        }
        if (_session.disposed ||
            !_wakeupRegistered ||
            !_backend.hasPendingEvents()) {
          break;
        }
        // Give the UI event loop a turn during a sustained burst (coalescing
        // pure stream bursts to ~1 frame while draining RPCs immediately).
        final yieldCompleter = Completer<void>();
        _yieldCompleter = yieldCompleter;
        _yieldTimer = Timer(
          streamOnly ? _streamCoalesceWindow : Duration.zero,
          () {
            _yieldTimer = null;
            if (identical(_yieldCompleter, yieldCompleter)) {
              _yieldCompleter = null;
            }
            if (!yieldCompleter.isCompleted) yieldCompleter.complete();
          },
        );
        await yieldCompleter.future;
      } while (!_session.disposed);
    } catch (e, stack) {
      _reportCaught('POLL_EVENTS', e, stack);
    } finally {
      _pollQueued = false;
      _pollInFlight = false;
      scheduleNextPoll();
    }
  }

  Set<ChangeSlice> takePendingChanges() {
    final pending = Set<ChangeSlice>.of(_dirtyWhileInTray);
    _dirtyWhileInTray.clear();
    return pending;
  }

  void _applyPolledEvents(
    List<CoreEvent> events,
    Map<String, int> streamGenerations,
  ) {
    if (events.isEmpty) return;
    _recordBatch(events.length);

    final slices = <ChangeSlice>{};
    try {
      for (final ev in events) {
        try {
          switch (ev.type) {
            case 'serverStatus':
              final rawStatus =
                  ev.raw['status'] as Map<String, dynamic>? ?? const {};
              _applyServerStatus(ServerStatus.fromJson(rawStatus), slices);
              harness.onWorkerStatusChanged();

            case 'poolWorkerStatus':
              final profileId = ev.raw['profileId']?.toString() ?? '';
              final rawStatus =
                  ev.raw['status'] as Map<String, dynamic>? ?? const {};
              if (profileId != _rpc.primaryProfileId &&
                  _readAccounts().any((account) => account.id == profileId)) {
                final next = ServerStatus.fromJson(rawStatus);
                final previous = _workers.poolWorkers[profileId]?.status;
                _workers.updatePoolWorker(profileId, next);
                final workerChanged =
                    previous != null &&
                    previous.isRunning &&
                    !previous.sameRunningProcess(next);
                if (next.state == 'stopped' || next.isError || workerChanged) {
                  _streams.closeCustomStreamsForProfile(
                    profileId,
                    next.state == 'stopped'
                        ? 'Server stopped'
                        : 'Server restarted',
                  );
                }
                harness.onWorkerStatusChanged();
              }

            case 'rpcResult':
              _rpc.completeRpc(ev);

            case 'streamMessage':
            case 'streamClosed':
              _streams.handleEvent(
                ev,
                streamGenerations,
                slices,
                onMessage: _handleStreamMessage,
                onTerminalClosed: _terminal.onTerminalClosed,
              );

            case 'openExternalUrl':
              _handleLoginUrl(ev.raw['url']?.toString() ?? '', slices);

            case 'voiceState':
              _handleVoiceState?.call(ev.raw);

            case 'voiceModeState':
              _handleVoiceModeState?.call(ev.raw);

            case 'voiceTranscript':
              _handleVoiceTranscript?.call(ev.raw);

            case 'logLine':
              final line = ev.raw['line']?.toString() ?? '';
              if (line.isNotEmpty) _appendLog(line);
          }
        } catch (e, stack) {
          _reportCaught('APPLY_EVENT', e, stack);
        }
      }
    } finally {
      if (_readInTray()) {
        _dirtyWhileInTray.addAll(slices);
      } else if (slices.isNotEmpty) {
        _notify(slices);
      }
    }
  }

  void cancelPoll() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _wakeupCoalesceTimer?.cancel();
    _wakeupCoalesceTimer = null;
    _yieldTimer?.cancel();
    _yieldTimer = null;
    final yieldCompleter = _yieldCompleter;
    _yieldCompleter = null;
    if (yieldCompleter != null && !yieldCompleter.isCompleted) {
      yieldCompleter.complete();
    }
  }
}
