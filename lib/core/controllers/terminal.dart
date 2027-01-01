import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import '../agy_ffi.dart';
import '../chat/state.dart';
import '../models.dart';
import '../models/terminal_output.dart';
import '../session.dart';

class _TerminalInputStream {
  _TerminalInputStream(this.streamId);

  String streamId;
  int ackedOffset = 0;
  final List<int> pendingBytes = <int>[];
  int failedSends = 0;
  bool syncBroken = false;
}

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
  final Map<String, TerminalOutputBuffer> _terminalOutputs = {};
  final Map<String, Completer<void>> _closingTerminals = {};
  final Map<String, (int, int)> _lastTerminalSizes = {};
  static const int _maxPendingInputBytes = 64 * 1024;
  static const int _maxFailedInputSends = 8;
  static const int _maxPartialAckRounds = 32;

  static bool _isUncertainInputFailure(Object error) {
    if (error is TimeoutException) return true;
    final msg = error.toString().toLowerCase();
    return msg.contains('timeout') ||
        msg.contains('timed out') ||
        msg.contains('deadline') ||
        msg.contains('unavailable') ||
        msg.contains('connection') ||
        msg.contains('socket') ||
        msg.contains('broken pipe') ||
        msg.contains('reset by peer') ||
        msg.contains('eof');
  }

  final Map<String, _TerminalInputStream> _inputStreams = {};
  final Map<String, (int, String?, String?, String, String?)> _terminalScopes =
      {};
  int _inputStreamSeq = 0;
  final Map<
    String,
    ({
      (int, int, String?, String?, String, String?) context,
      Object owner,
      Future<void> tail,
    })
  >
  _inputChains = {};
  String? _activeTerminalId;
  int _terminalGeneration = 0;
  int _terminalListRequest = 0;
  bool isTerminalInCurrentScope(String terminalId) {
    if (!sessionsById.containsKey(terminalId)) return false;
    final recordedScope = _terminalScopes[terminalId];
    return recordedScope == null || recordedScope == _terminalScope;
  }

  List<TerminalSession> get terminals => [
    for (final s in sessionsById.values)
      if (isTerminalInCurrentScope(s.terminalId)) s,
  ];

  String? get activeTerminalId => activeTerminal?.terminalId;

  TerminalSession? get activeTerminal {
    final current = _activeTerminalId;
    if (current != null && isTerminalInCurrentScope(current)) {
      return sessionsById[current];
    }
    return terminals.firstOrNull;
  }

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

  String? get _effectiveWorkspaceUri {
    final convUris = _state.activeConversationSummary?.workspaceUris;
    if (convUris != null) {
      for (final uri in convUris) {
        final trimmed = uri.trim();
        if (trimmed.isNotEmpty) return trimmed;
      }
    }
    if (_state.activeIsCloud) return null;
    final draftUris = _state.draftProject?.workspaceUris;
    if (draftUris != null) {
      for (final uri in draftUris) {
        final trimmed = uri.trim();
        if (trimmed.isNotEmpty) return trimmed;
      }
    }
    final ws = _session.settings.activeWorkspaceUri?.trim();
    return (ws != null && ws.isNotEmpty) ? ws : null;
  }

  (int, String?, String?, String, String?) get _terminalScope {
    final cascadeId = _state.activeCascadeId;
    final activeProjectId = _state.activeConversationSummary?.projectId ?? '';
    final projectId = activeProjectId.isNotEmpty
        ? activeProjectId
        : (_state.draftProject?.id ?? '');
    return (
      _session.serverContext,
      _session.activeRemoteId,
      cascadeId,
      projectId,
      _effectiveWorkspaceUri,
    );
  }

  Map<String, dynamic> _terminalContextBodyForScope(
    (int, String?, String?, String, String?) scope,
  ) {
    final (_, _, cascadeId, projectId, workspaceUri) = scope;
    return {
      if (workspaceUri != null && workspaceUri.isNotEmpty)
        'workspaceUri': workspaceUri,
      if (cascadeId != null && cascadeId.isNotEmpty)
        'conversationId': cascadeId,
      if (projectId.isNotEmpty) 'projectId': projectId,
    };
  }

  int? _parseInt64(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  Future<void> refreshTerminals() => _reconcileTerminals();

  Future<void> _reconcileTerminals({bool restartStreams = true}) async {
    if (!_session.serverStatus.isRunning) return;
    final generation = _terminalGeneration;
    final scope = _terminalScope;
    final request = ++_terminalListRequest;
    try {
      final resp = await _rpc(
        'ListTerminals',
        _terminalContextBodyForScope(scope),
      );
      if (_session.disposed ||
          generation != _terminalGeneration ||
          request != _terminalListRequest ||
          scope != _terminalScope) {
        return;
      }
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
          ptyModes:
              _terminalOutputs[id]?.baseModes ??
              local?.ptyModes ??
              const TerminalPtyModes(),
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
        _terminalScopes[session.terminalId] = scope;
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
      _terminalOutputs
          .putIfAbsent(id, TerminalOutputBuffer.new)
          .expectReplay(session.output);
    } catch (e) {
      _terminalStreams.remove(id);
      _session.lastError = userMessage(e);
    }
  }

  void _removeTerminal(String terminalId) {
    _inputChains.remove(terminalId);
    _inputStreams.remove(terminalId);
    _terminalScopes.remove(terminalId);
    _terminalOutputs.remove(terminalId);
    _lastTerminalSizes.remove(terminalId);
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
    _inputStreams.clear();
    _terminalScopes.clear();
    _terminalGeneration++;
    _terminalListRequest++;
    for (final id in sessionsById.keys.toList()) {
      _removeTerminal(id);
    }
  }

  Future<void> createTerminal() async {
    if (!_session.serverStatus.isRunning) return;
    final generation = _terminalGeneration;
    final scope = _terminalScope;
    try {
      final resp = await _rpc(
        'CreateTerminal',
        _terminalContextBodyForScope(scope),
      );
      if (_session.disposed ||
          generation != _terminalGeneration ||
          scope != _terminalScope) {
        return;
      }
      final info = resp['terminal'] as Map<String, dynamic>?;
      if (info != null) {
        final session = TerminalSession.fromJson(info);
        if (session.terminalId.isNotEmpty) {
          _terminalListRequest++;
          final current = sessionsById.putIfAbsent(
            session.terminalId,
            () => session,
          );
          _terminalScopes[session.terminalId] = scope;
          _activeTerminalId = session.terminalId;
          _ensureTerminalStream(current);
          _notify({ChangeSlice.terminal});
        }
      }
    } catch (e) {
      if (_session.disposed ||
          generation != _terminalGeneration ||
          scope != _terminalScope) {
        return;
      }
      _session.lastError = userMessage(e);
      _notify({});
    }
  }

  void selectTerminal(String terminalId) {
    final session = sessionsById[terminalId];
    if (session == null ||
        !_session.serverStatus.isRunning ||
        !isTerminalInCurrentScope(terminalId)) {
      return;
    }
    _activeTerminalId = terminalId;
    _ensureTerminalStream(session);
    _notify({ChangeSlice.terminal});
  }

  (int, int, String?, String?, String, String?) get _inputContext {
    final (serverCtx, remoteId, cascadeId, projectId, workspaceUri) =
        _terminalScope;
    return (
      _terminalGeneration,
      serverCtx,
      remoteId,
      cascadeId,
      projectId,
      workspaceUri,
    );
  }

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
          final bytes = utf8.encode(input);
          if (bytes.isEmpty) return;
          final stream = _inputStreams.putIfAbsent(
            terminalId,
            () => _TerminalInputStream(
              'term-in-$_terminalGeneration-${++_inputStreamSeq}',
            ),
          );
          if (stream.syncBroken) {
            _session.lastError =
                'Terminal input stream is paused after a synchronization error. Reopen the terminal to resume input.';
            _notify({ChangeSlice.terminal});
            return;
          }
          if (stream.pendingBytes.length + bytes.length >
              _maxPendingInputBytes) {
            _session.lastError =
                'Terminal input buffer full (${stream.pendingBytes.length} pending bytes); input was paused to prevent corruption.';
            _notify({ChangeSlice.terminal});
            return;
          }
          stream.pendingBytes.addAll(bytes);

          var rounds = 0;
          var zeroProgressRounds = 0;
          while (stream.pendingBytes.isNotEmpty &&
              isCurrent() &&
              _callCanSendTerminalInput(terminalId)) {
            if (++rounds > _maxPartialAckRounds) {
              _session.lastError =
                  'Terminal input was only partially acknowledged; remaining bytes are buffered for retry.';
              _notify({ChangeSlice.terminal});
              return;
            }
            final payload = Uint8List.fromList(stream.pendingBytes);
            final sentOffset = stream.ackedOffset;
            try {
              final resp = await _rpc('SendTerminalInput', {
                'terminalId': terminalId,
                'input': base64Encode(payload),
                'inputStreamId': stream.streamId,
                'inputOffset': sentOffset,
              });
              if (!isCurrent()) return;
              final acked = _parseInt64(resp['ackedOffset']);
              if (acked == null) {
                // Legacy/mock servers that omit ackedOffset accept the full payload.
                stream.pendingBytes.removeRange(0, payload.length);
                stream.ackedOffset = sentOffset + payload.length;
                stream.failedSends = 0;
                break;
              }
              if (acked < sentOffset || acked > sentOffset + payload.length) {
                stream.syncBroken = true;
                _session.lastError =
                    'Terminal input paused: server acknowledged offset $acked outside [$sentOffset, ${sentOffset + payload.length}].';
                _notify({ChangeSlice.terminal});
                return;
              }
              final advance = acked - sentOffset;
              if (advance == 0) {
                zeroProgressRounds++;
                stream.failedSends++;
                if (zeroProgressRounds >= 3 ||
                    stream.failedSends >= _maxFailedInputSends) {
                  stream.syncBroken = true;
                  _session.lastError =
                      'Terminal input paused: server acknowledged 0 bytes at offset $sentOffset.';
                  _notify({ChangeSlice.terminal});
                  return;
                }
                continue;
              }
              stream.pendingBytes.removeRange(0, advance);
              stream.ackedOffset = acked;
              stream.failedSends = 0;
              zeroProgressRounds = 0;
            } catch (e) {
              // ignore-silent-catch: a retired terminal's failure is stale.
              if (!isCurrent()) return;
              _reportCaught('TERMINAL_INPUT', e);
              if (!_isUncertainInputFailure(e)) {
                // Explicit server rejection: drop the rejected payload and rotate
                // streamId so subsequent input never collides with offset 0 of
                // the previous streamId or replays the rejected payload.
                stream.pendingBytes.clear();
                stream.ackedOffset = 0;
                stream.streamId =
                    'term-in-$_terminalGeneration-${++_inputStreamSeq}';
                stream.failedSends = 0;
                _session.lastError = userMessage(e);
                _notify({ChangeSlice.terminal});
                return;
              }
              stream.failedSends++;
              if (stream.failedSends >= _maxFailedInputSends) {
                // Rotate to a fresh streamId and pause with a clear error rather
                // than ever sending new bytes at offset 0 of the old streamId.
                stream.pendingBytes.clear();
                stream.ackedOffset = 0;
                stream.streamId =
                    'term-in-$_terminalGeneration-${++_inputStreamSeq}';
                stream.failedSends = 0;
                stream.syncBroken = true;
                _session.lastError =
                    'Terminal input paused after repeated delivery failures: ${userMessage(e)}';
              } else {
                // Uncertain outcome (e.g. timeout/network failure): keep
                // unacknowledged bytes buffered on the same (streamId, ackedOffset)
                // so the next send synchronizes idempotently via server dedup
                // without re-executing already accepted commands or overwriting offset 0.
                _session.lastError = userMessage(e);
              }
              _notify({ChangeSlice.terminal});
              return;
            }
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

  Future<void> resizeTerminal(String terminalId, int cols, int rows) async {
    if (!_callCanSendTerminalInput(terminalId)) return;
    final clampedCols = cols.clamp(20, 500);
    final clampedRows = rows.clamp(5, 200);
    final nextSize = (clampedCols, clampedRows);
    if (_lastTerminalSizes[terminalId] == nextSize) return;
    _lastTerminalSizes[terminalId] = nextSize;
    final context = _inputContext;
    try {
      await _rpc('SendTerminalInput', {
        'terminalId': terminalId,
        'resize': {'cols': clampedCols, 'rows': clampedRows},
      });
    } catch (e) {
      if (_session.disposed || context != _inputContext) return;
      if (_lastTerminalSizes[terminalId] == nextSize) {
        _lastTerminalSizes.remove(terminalId);
      }
      _reportCaught('TERMINAL_RESIZE', e, null, 'DEBUG');
    }
  }

  bool canSendTerminalInput(String terminalId) {
    final session = sessionsById[terminalId];
    final recordedScope = _terminalScopes[terminalId];
    if (recordedScope != null && recordedScope != _terminalScope) return false;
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
        !isTerminalInCurrentScope(terminalId) ||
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
      _session.lastError = userMessage(e);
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
        final buf = _terminalOutputs[tid]!;
        final updated = buf.append(existing.output, output);
        if (updated != existing.output || buf.baseModes != existing.ptyModes) {
          _session.receivedTerminalOutput = true;
          next = next.copyWith(output: updated, ptyModes: buf.baseModes);
        }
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

  /// Clears the locally rendered scrollback; the PTY and its live modes keep running.
  void clearTerminalOutput(String terminalId) {
    if (!isTerminalInCurrentScope(terminalId)) return;
    final existing = sessionsById[terminalId];
    if (existing == null || existing.output.isEmpty) return;
    final buf = _terminalOutputs[terminalId];
    buf?.clearDisplay();
    sessionsById[terminalId] = existing.copyWith(
      output: '',
      ptyModes: buf?.baseModes ?? existing.ptyModes,
    );
    _notify({ChangeSlice.terminal});
  }

  void onTerminalClosed(String streamId) {
    final terminalId = streamId.substring(5);
    if (_terminalStreams.remove(terminalId)) {
      _terminalOutputs[terminalId]!.finishReplay();
      unawaited(_reconcileTerminals(restartStreams: false));
    }
  }
}
