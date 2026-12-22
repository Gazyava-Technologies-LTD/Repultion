import 'dart:async';
import 'dart:collection';

import '../agy_ffi.dart';
import '../chat/state.dart';
import '../models.dart';
import '../models/terminal_output.dart';
import '../session.dart';

class TerminalController {
  TerminalController({
    required this._session,
    required this._rpc,
    required this._notify,
    required this._reportCaught,
    required this._backend,
    required this._state,
    required this._callCanSendTerminalInput,
  });

  final ServerSession _session;
  final RpcCall _rpc;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final AgyCoreBackend _backend;
  final ConversationState _state;
  final bool Function(String) _callCanSendTerminalInput;
  final Map<String, TerminalSession> sessionsById = {};
  final Map<String, String> _terminalDrafts = {};
  final Set<String> _terminalStreams = {};
  final Map<String, TerminalOutputDecoder> _terminalDecoders = {};
  final Map<String, Completer<void>> _closingTerminals = {};
  final Map<
    String,
    ({(int, int, String?) context, Object owner, Future<void> tail})
  >
  _inputChains = {};
  String? _activeTerminalId;
  int _terminalGeneration = 0;
  int _terminalListRequest = 0;
  List<TerminalSession> get terminals => sessionsById.values.toList();

  String? get activeTerminalId => _activeTerminalId;

  TerminalSession? get activeTerminal =>
      _activeTerminalId == null ? null : sessionsById[_activeTerminalId];

  int get terminalGeneration => _terminalGeneration;
  String terminalDraft(String terminalId) => _terminalDrafts[terminalId] ?? '';

  void setTerminalDraft(String terminalId, String text) {
    if (!sessionsById.containsKey(terminalId)) return;
    if (text.isEmpty) {
      _terminalDrafts.remove(terminalId);
    } else {
      _terminalDrafts[terminalId] = text;
    }
  }

  Future<void> refreshTerminals() => _reconcileTerminals();

  Future<void> _reconcileTerminals({bool restartStreams = true}) async {
    if (!_session.serverStatus.isRunning) return;
    final request = ++_terminalListRequest;
    try {
      final resp = await _rpc('ListTerminals');
      if (_session.disposed || request != _terminalListRequest) return;
      final list = resp['terminals'] as List<dynamic>? ?? const [];
      final sessions = <String, TerminalSession>{};
      for (final raw in list.whereType<Map<String, dynamic>>()) {
        final remote = TerminalSession.fromJson(raw);
        final id = remote.terminalId;
        if (id.isEmpty) continue;
        final local = sessionsById[id];
        sessions[id] = TerminalSession(
          terminalId: id,
          pid: remote.pid ?? local?.pid,
          title: raw['title'] == null && local != null
              ? local.title
              : remote.title,
          cwd: raw['cwd'] == null && local != null ? local.cwd : remote.cwd,
          workspaceUri: raw['workspaceUri'] == null && local != null
              ? local.workspaceUri
              : remote.workspaceUri,
          output: local?.output ?? '',
          exitCode: (raw['exitCode'] as num?)?.toInt() ?? local?.exitCode,
        );
      }
      for (final id in sessionsById.keys.toList()) {
        if (!sessions.containsKey(id)) {
          _removeTerminal(id);
        }
      }
      for (final session in sessions.values) {
        final isNew = !sessionsById.containsKey(session.terminalId);
        sessionsById[session.terminalId] = session;
        if (isNew || restartStreams) _ensureTerminalStream(session);
      }
      _activeTerminalId ??= sessionsById.keys.firstOrNull;
      _notify({ChangeSlice.terminal});
    } catch (e) {
      _reportCaught('TERMINALS', e);
    }
  }

  void _ensureTerminalStream(TerminalSession session) {
    final id = session.terminalId;
    if (session.exitCode != null ||
        _closingTerminals.containsKey(id) ||
        !_terminalStreams.add(id)) {
      return;
    }
    try {
      const method = 'StreamTerminalOutput';
      final service = _session.resolveServiceForRpc(
        kLanguageServerService,
        method,
      );
      _backend.startStream('term_$id', service, method, {'terminalId': id});
      _terminalDecoders
          .putIfAbsent(id, TerminalOutputDecoder.new)
          .expectReplay(session.output);
    } catch (e) {
      _terminalStreams.remove(id);
      _session.lastError = e.toString();
    }
  }

  void _removeTerminal(String terminalId) {
    _inputChains.remove(terminalId);
    _terminalDecoders.remove(terminalId);
    _closingTerminals.remove(terminalId)?.complete();
    if (_terminalStreams.remove(terminalId)) {
      _backend.stopStream('term_$terminalId');
    }
    sessionsById.remove(terminalId);
    _terminalDrafts.remove(terminalId);
    if (_activeTerminalId == terminalId) _activeTerminalId = null;
  }

  void resetTerminals() {
    _inputChains.clear();
    _terminalGeneration++;
    _terminalListRequest++;
    for (final id in sessionsById.keys.toList()) {
      _removeTerminal(id);
    }
  }

  Future<void> createTerminal() async {
    if (!_session.serverStatus.isRunning) return;
    final generation = _terminalGeneration;
    try {
      final resp = await _rpc('CreateTerminal', {
        if (_session.settings.activeWorkspaceUri != null)
          'workspaceUri': _session.settings.activeWorkspaceUri,
        if (_state.activeCascadeId != null)
          'conversationId': _state.activeCascadeId,
      });
      if (_session.disposed || generation != _terminalGeneration) return;
      final info = resp['terminal'] as Map<String, dynamic>?;
      if (info != null) {
        final session = TerminalSession.fromJson(info);
        if (session.terminalId.isNotEmpty) {
          _terminalListRequest++;
          final current = sessionsById.putIfAbsent(
            session.terminalId,
            () => session,
          );
          _activeTerminalId = session.terminalId;
          _ensureTerminalStream(current);
          _notify({ChangeSlice.terminal});
        }
      }
    } catch (e) {
      if (_session.disposed || generation != _terminalGeneration) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  void selectTerminal(String terminalId) {
    final session = sessionsById[terminalId];
    if (session == null || !_session.serverStatus.isRunning) return;
    _activeTerminalId = terminalId;
    _ensureTerminalStream(session);
    _notify({ChangeSlice.terminal});
  }

  (int, int, String?) get _inputContext =>
      (_terminalGeneration, _session.serverContext, _session.activeRemoteId);

  Future<void> sendTerminalInput(String terminalId, String input) async {
    if (!_callCanSendTerminalInput(terminalId)) return;
    final context = _inputContext;
    final chain = _inputChains[terminalId];
    final previous = chain?.context == context ? chain : null;
    // A terminal ID can be reused after its previous session was removed.
    final owner = previous?.owner ?? Object();

    bool isCurrent() =>
        !_session.disposed &&
        context == _inputContext &&
        identical(_inputChains[terminalId]?.owner, owner);

    late final Future<void> next;
    next = (previous?.tail ?? Future<void>.value())
        .then((_) async {
          // Already accepted input can continue if closing is rejected.
          while (isCurrent()) {
            final closing = _closingTerminals[terminalId];
            if (closing == null) break;
            await closing.future;
          }
          if (!isCurrent() || !_callCanSendTerminalInput(terminalId)) return;
          try {
            await _rpc('SendTerminalInput', {
              'terminalId': terminalId,
              'input': input,
            });
          } catch (e) {
            // ignore-silent-catch: a retired terminal's failure is stale.
            if (!isCurrent()) return;
            _reportCaught('TERMINAL_INPUT', e);
            _session.lastError = e.toString();
            _notify({});
          }
        })
        .whenComplete(() {
          if (identical(_inputChains[terminalId]?.tail, next)) {
            _inputChains.remove(terminalId);
          }
        });
    _inputChains[terminalId] = (context: context, owner: owner, tail: next);
    await next;
  }

  bool canSendTerminalInput(String terminalId) {
    final session = sessionsById[terminalId];
    return !_session.disposed &&
        _session.serverStatus.isRunning &&
        session != null &&
        session.exitCode == null &&
        !_closingTerminals.containsKey(terminalId);
  }

  Future<void> closeTerminal(String terminalId) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        !sessionsById.containsKey(terminalId) ||
        _closingTerminals.containsKey(terminalId)) {
      return;
    }
    final context = _inputContext;
    final closing = Completer<void>();
    _closingTerminals[terminalId] = closing;

    bool isCurrent() =>
        !_session.disposed &&
        context == _inputContext &&
        identical(_closingTerminals[terminalId], closing);

    try {
      await _rpc('CloseTerminal', {'terminalId': terminalId, 'force': true});
      if (!isCurrent()) return;
      _terminalListRequest++;
      _removeTerminal(terminalId);
      _activeTerminalId ??= sessionsById.keys.firstOrNull;
    } catch (e) {
      // ignore-silent-catch: a retired terminal's failure is stale.
      if (!isCurrent()) return;
      _reportCaught('TERMINAL_CLOSE', e);
      _session.lastError = e.toString();
    } finally {
      if (identical(_closingTerminals[terminalId], closing)) {
        _closingTerminals.remove(terminalId)?.complete();
      }
    }
    _notify({ChangeSlice.terminal});
  }

  void applyTerminalEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId.startsWith('term_')) {
      final tid = streamId.substring(5);
      final existing = sessionsById[tid];
      if (existing == null || !_terminalStreams.contains(tid)) return;
      var next = existing;
      if (payload['output'] case final String output) {
        next = _appendTerminalOutput(next, _terminalDecoders[tid]!.add(output));
      }
      if (payload['title'] is String &&
          (payload['title'] as String).isNotEmpty) {
        next = next.copyWith(title: payload['title'] as String);
      }
      if (payload['cwd'] is String && (payload['cwd'] as String).isNotEmpty) {
        next = next.copyWith(cwd: payload['cwd'] as String);
      }
      if (payload['exitCode'] is num) {
        next = next.copyWith(exitCode: (payload['exitCode'] as num).toInt());
      }
      if (!identical(existing, next)) {
        sessionsById[tid] = next;
        slices.add(ChangeSlice.terminal);
      }
    }
  }

  TerminalSession _appendTerminalOutput(TerminalSession session, String text) {
    if (text.isEmpty) return session;
    _session.receivedTerminalOutput = true;
    return session.copyWith(output: trimTerminalBuffer(session.output + text));
  }

  void onTerminalClosed(String streamId) {
    final terminalId = streamId.substring(5);
    if (_terminalStreams.remove(terminalId)) {
      final session = sessionsById[terminalId]!;
      final pending = _terminalDecoders[terminalId]!.finishReplay();
      if (pending.isNotEmpty) {
        sessionsById[terminalId] = _appendTerminalOutput(session, pending);
        _notify({ChangeSlice.terminal});
      }
      unawaited(_reconcileTerminals(restartStreams: false));
    }
  }
}
