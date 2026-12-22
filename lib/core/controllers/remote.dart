import 'dart:async';
import 'dart:io';

import '../models.dart';
import '../session.dart';

typedef StartRemoteStreamFn = void Function(
  String streamId,
  String profileId,
  String service,
  String method,
  Map<String, dynamic> body,
  void Function(Map<String, dynamic> payload) onMessage, {
  void Function(String? error)? onClose,
});

/// Manages SSH remote hosts via `exa.remoting.RemotingService` and switches
/// the active workspace/conversation routing between This Computer and SSH.
class RemoteController {
  RemoteController({
    required this._session,
    required this._rpc,
    required this._startPoolStream,
    required this._stopPoolStream,
    required this._readPrimaryProfileId,
    required this._notify,
    required this._reportCaught,
    required this._onRemoteChanged,
    required this._setExecutionMode,
  });

  final ServerSession _session;
  final RpcCall _rpc;
  final StartRemoteStreamFn _startPoolStream;
  final void Function(String streamId) _stopPoolStream;
  final String Function() _readPrimaryProfileId;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final Future<void> Function() _onRemoteChanged;
  final void Function(String mode) _setExecutionMode;

  List<RemoteHostDescriptor> _availableRemotes = const [];
  Map<String, RemoteHostDescriptor> _connectedRemotes = const {};
  bool _loadingRemotes = false;
  String? _connectingRemoteHop;
  String? _connectingStreamId;
  String? _connectError;
  RemoteConnectionPrompt? _pendingPrompt;
  Completer<({bool ok, String? remoteId, String? error})>? _connectCompleter;
  int _connectSeq = 0;

  List<RemoteHostDescriptor> get availableRemotes =>
      List.unmodifiable(_availableRemotes);

  Map<String, RemoteHostDescriptor> get connectedRemotes =>
      Map.unmodifiable(_connectedRemotes);

  String? get activeRemoteId => _session.activeRemoteId;

  RemoteHostDescriptor? get activeRemote => _session.activeRemoteDescriptor;

  bool get isSshRemoteActive =>
      _session.activeRemoteId != null && _session.activeRemoteId!.isNotEmpty;

  bool get loadingRemotes => _loadingRemotes;

  String? get connectingRemoteHop => _connectingRemoteHop;

  bool get isConnectingRemote => _connectingRemoteHop != null;

  RemoteConnectionPrompt? get pendingPrompt => _pendingPrompt;

  String? get connectError => _connectError;

  String? connectedRemoteIdForHop(String remoteMultiHop) {
    final normalized = normalizeSshMultiHop(remoteMultiHop) ?? remoteMultiHop;
    for (final entry in _connectedRemotes.entries) {
      if (entry.value.remoteMultiHop == normalized ||
          entry.value.remoteMultiHop == remoteMultiHop) {
        return entry.key;
      }
    }
    return null;
  }

  void resetState() {
    cancelConnect();
    _session.activeRemoteId = null;
    _session.activeRemoteDescriptor = null;
    _availableRemotes = const [];
    _connectedRemotes = const {};
    _loadingRemotes = false;
    _connectError = null;
    _pendingPrompt = null;
  }

  Future<void> refreshRemotes() async {
    if (_session.disposed) return;
    _loadingRemotes = true;
    _notify({ChangeSlice.server, ChangeSlice.workspace});

    final discovered = <RemoteHostDescriptor>[];
    final seenHops = <String>{};
    final connected = <String, RemoteHostDescriptor>{};

    void addRemote(RemoteHostDescriptor desc) {
      if (desc.remoteMultiHop.trim().isEmpty) return;
      if (seenHops.add(desc.remoteMultiHop)) {
        discovered.add(desc);
      }
    }

    if (_session.serverStatus.isRunning) {
      try {
        final listRes = await _rpc(
          'ListRemotes',
          const {'includeAutodetected': true, 'includeSaved': true},
          kRemotingService,
          const Duration(seconds: 15),
        );
        final rawList = listRes['remotes'];
        if (rawList is List) {
          for (final item in rawList) {
            if (item is Map<String, dynamic>) {
              addRemote(RemoteHostDescriptor.fromJson(item));
            } else if (item is Map) {
              addRemote(
                RemoteHostDescriptor.fromJson(Map<String, dynamic>.from(item)),
              );
            }
          }
        }
      } catch (e) {
        _reportCaught('LIST_REMOTES', e, null, 'DEBUG');
      }

      try {
        final connRes = await _rpc(
          'ListConnectedRemotes',
          const {},
          kRemotingService,
          const Duration(seconds: 15),
        );
        final rawMap = connRes['remotes'];
        if (rawMap is Map) {
          for (final entry in rawMap.entries) {
            final key = entry.key.toString();
            final val = entry.value;
            if (key.isEmpty || val is! Map) continue;
            final desc = RemoteHostDescriptor.fromJson(
              Map<String, dynamic>.from(val),
            );
            connected[key] = desc;
            addRemote(desc);
          }
        }
      } catch (e) {
        _reportCaught('LIST_CONNECTED_REMOTES', e, null, 'DEBUG');
      }
    }

    // Fall back to parsing local ~/.ssh/config so SSH hosts are discoverable
    // even if ListRemotes is unavailable or hasn't returned them yet.
    for (final host in _loadLocalSshConfigHostsSync()) {
      final hop = normalizeSshMultiHop(host);
      if (hop == null) continue;
      addRemote(
        RemoteHostDescriptor(
          remoteMultiHop: hop,
          name: host,
          description: 'From ~/.ssh/config',
          type: 'ssh',
        ),
      );
    }

    if (_session.disposed) return;
    _availableRemotes = discovered;
    _connectedRemotes = connected;
    if (_session.activeRemoteId != null &&
        !connected.containsKey(_session.activeRemoteId) &&
        _session.serverStatus.isRunning) {
      // Keep descriptor if server returned empty map on an unsupported build;
      // otherwise sync descriptor metadata.
      if (connected.isNotEmpty) {
        _session.activeRemoteId = null;
        _session.activeRemoteDescriptor = null;
      }
    } else if (_session.activeRemoteId != null) {
      _session.activeRemoteDescriptor =
          connected[_session.activeRemoteId] ?? _session.activeRemoteDescriptor;
    }
    _loadingRemotes = false;
    _notify({ChangeSlice.server, ChangeSlice.workspace});
  }

  List<String> _loadLocalSshConfigHostsSync() {
    try {
      final home =
          Platform.environment['USERPROFILE'] ??
          Platform.environment['HOME'] ??
          '';
      if (home.isEmpty) return const [];
      final cfg = File(
        '$home${Platform.pathSeparator}.ssh${Platform.pathSeparator}config',
      );
      if (!cfg.existsSync()) return const [];
      if (cfg.lengthSync() > 256 * 1024) return const [];
      return parseAutodetectedSshConfigHosts(cfg.readAsStringSync());
    } catch (e) {
      _reportCaught('SSH_CONFIG_FALLBACK', e, null, 'DEBUG');
      return const [];
    }
  }

  Future<({bool ok, String? remoteId, String? error})> connectRemote(
    String hostOrMultiHop, {
    String? name,
    bool save = false,
  }) async {
    if (_session.disposed) {
      return (ok: false, remoteId: null, error: 'Controller disposed.');
    }
    if (!_session.serverStatus.isRunning) {
      return (
        ok: false,
        remoteId: null,
        error: 'Language server is not running.',
      );
    }
    final normalizedHop = normalizeSshMultiHop(hostOrMultiHop);
    if (normalizedHop == null) {
      _connectError =
          'Invalid SSH host. Use an alias from ~/.ssh/config or user@host[:port].';
      _notify({ChangeSlice.server, ChangeSlice.workspace});
      return (ok: false, remoteId: null, error: _connectError);
    }

    final existingId = connectedRemoteIdForHop(normalizedHop);
    if (existingId != null) {
      await selectRemoteHost(existingId);
      return (ok: true, remoteId: existingId, error: null);
    }

    cancelConnect();
    final streamId = 'remoting_connect_${++_connectSeq}';
    final completer = Completer<({bool ok, String? remoteId, String? error})>();
    _connectingStreamId = streamId;
    _connectingRemoteHop = normalizedHop;
    _connectError = null;
    _pendingPrompt = null;
    _connectCompleter = completer;
    _notify({ChangeSlice.server, ChangeSlice.workspace});

    String? lastRemoteId;

    void finish(({bool ok, String? remoteId, String? error}) result) {
      if (_connectingStreamId == streamId) {
        _connectingStreamId = null;
        _connectingRemoteHop = null;
        _pendingPrompt = null;
        _connectCompleter = null;
        _connectError = result.ok ? null : result.error;
        _notify({ChangeSlice.server, ChangeSlice.workspace});
      }
      if (!completer.isCompleted) {
        completer.complete(result);
      }
    }

    _startPoolStream(
      streamId,
      _readPrimaryProfileId(),
      kRemotingService,
      'ConnectRemote',
      {'remoteMultiHop': normalizedHop},
      (payload) {
        if (_connectingStreamId != streamId || _session.disposed) return;
        final rid =
            payload['remoteId']?.toString() ??
            payload['remote_id']?.toString() ??
            '';
        if (rid.isNotEmpty) {
          lastRemoteId = rid;
        }

        final promptRaw = payload['prompt'];
        if (promptRaw is Map) {
          final msg = promptRaw['message']?.toString() ?? '';
          final secret =
              promptRaw['isSecret'] == true || promptRaw['is_secret'] == true;
          _pendingPrompt = RemoteConnectionPrompt(
            remoteId: lastRemoteId ?? '',
            message: msg.isNotEmpty ? msg : 'Authentication required',
            isSecret: secret,
          );
          _notify({ChangeSlice.server, ChangeSlice.workspace});
          return;
        }

        final statusRaw = payload['status'];
        if (statusRaw is Map) {
          final code = (statusRaw['code'] as num?)?.toInt() ?? 0;
          final msg = statusRaw['message']?.toString() ?? '';
          if (code != 0) {
            _stopPoolStream(streamId);
            finish((
              ok: false,
              remoteId: null,
              error: msg.isNotEmpty ? msg : 'SSH connection failed (code $code)',
            ));
            return;
          }
          if (lastRemoteId != null && lastRemoteId!.isNotEmpty) {
            final connectedId = lastRemoteId!;
            final desc = RemoteHostDescriptor(
              remoteMultiHop: normalizedHop,
              name: (name ?? '').trim().isNotEmpty
                  ? name!.trim()
                  : sshHostLabelFromMultiHop(normalizedHop),
              type: 'ssh',
            );
            _connectedRemotes = {..._connectedRemotes, connectedId: desc};
            if (!_availableRemotes.any(
              (r) => r.remoteMultiHop == normalizedHop,
            )) {
              _availableRemotes = [..._availableRemotes, desc];
            }
            _stopPoolStream(streamId);
            finish((ok: true, remoteId: connectedId, error: null));
            unawaited(() async {
              if (save) {
                await saveRemote(desc);
              }
              await selectRemoteHost(connectedId);
            }());
          }
        }
      },
      onClose: (err) {
        if (_connectingStreamId != streamId || completer.isCompleted) return;
        if (err != null && err.trim().isNotEmpty) {
          finish((ok: false, remoteId: null, error: err.trim()));
          return;
        }
        if (lastRemoteId != null && lastRemoteId!.isNotEmpty) {
          final connectedId = lastRemoteId!;
          final desc = RemoteHostDescriptor(
            remoteMultiHop: normalizedHop,
            name: (name ?? '').trim().isNotEmpty
                ? name!.trim()
                : sshHostLabelFromMultiHop(normalizedHop),
            type: 'ssh',
          );
          _connectedRemotes = {..._connectedRemotes, connectedId: desc};
          finish((ok: true, remoteId: connectedId, error: null));
          unawaited(() async {
            if (save) {
              await saveRemote(desc);
            }
            await selectRemoteHost(connectedId);
          }());
          return;
        }
        finish((
          ok: false,
          remoteId: null,
          error: 'SSH connection closed before completing.',
        ));
      },
    );

    return completer.future;
  }

  Future<bool> respondToPrompt(String response) async {
    final prompt = _pendingPrompt;
    if (prompt == null || !_session.serverStatus.isRunning) return false;
    try {
      await _rpc(
        'RespondToPrompt',
        {'remoteId': prompt.remoteId, 'response': response},
        kRemotingService,
        const Duration(seconds: 30),
      );
      _pendingPrompt = null;
      _notify({ChangeSlice.server, ChangeSlice.workspace});
      return true;
    } catch (e) {
      _connectError = 'Prompt response failed: $e';
      _reportCaught('REMOTE_PROMPT', e);
      _notify({ChangeSlice.server, ChangeSlice.workspace});
      return false;
    }
  }

  void cancelConnect() {
    final streamId = _connectingStreamId;
    final completer = _connectCompleter;
    _connectingStreamId = null;
    _connectingRemoteHop = null;
    _pendingPrompt = null;
    _connectCompleter = null;
    if (streamId != null) {
      _stopPoolStream(streamId);
    }
    if (completer != null && !completer.isCompleted) {
      completer.complete((
        ok: false,
        remoteId: null,
        error: 'SSH connection cancelled.',
      ));
    }
    _notify({ChangeSlice.server, ChangeSlice.workspace});
  }

  Future<bool> saveRemote(RemoteHostDescriptor descriptor) async {
    if (!_session.serverStatus.isRunning) return false;
    try {
      await _rpc(
        'SaveRemote',
        {'descriptor': descriptor.toJson()},
        kRemotingService,
        const Duration(seconds: 15),
      );
      await refreshRemotes();
      return true;
    } catch (e) {
      _reportCaught('SAVE_REMOTE', e, null, 'DEBUG');
      return false;
    }
  }

  Future<bool> disconnectRemote(String remoteId) async {
    if (!_session.serverStatus.isRunning) return false;
    try {
      await _rpc(
        'DisconnectRemote',
        {'remoteId': remoteId},
        kRemotingService,
        const Duration(seconds: 15),
      );
      final next = Map<String, RemoteHostDescriptor>.of(_connectedRemotes)
        ..remove(remoteId);
      _connectedRemotes = next;
      if (_session.activeRemoteId == remoteId) {
        await selectRemoteHost(null);
      } else {
        _notify({ChangeSlice.server, ChangeSlice.workspace});
      }
      return true;
    } catch (e) {
      _reportCaught('DISCONNECT_REMOTE', e);
      return false;
    }
  }

  Future<void> selectRemoteHost(String? remoteId) async {
    final normalized = (remoteId ?? '').trim().isEmpty ? null : remoteId!.trim();
    final descriptor = normalized == null ? null : _connectedRemotes[normalized];
    if (_session.activeRemoteId == normalized &&
        (normalized == null || _session.settings.executionMode != 'cloud')) {
      return;
    }
    _session.activeRemoteId = normalized;
    _session.activeRemoteDescriptor = descriptor;
    if (normalized != null && _session.settings.executionMode == 'cloud') {
      _setExecutionMode('local');
    }
    _notify({
      ChangeSlice.server,
      ChangeSlice.workspace,
      ChangeSlice.sidebar,
      ChangeSlice.conversation,
      ChangeSlice.mainConversation,
    });
    await _onRemoteChanged();
  }
}
