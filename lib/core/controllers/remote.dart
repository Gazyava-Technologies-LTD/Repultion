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
    required this._readSshConfigHome,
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
  final String? Function() _readSshConfigHome;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final Future<void> Function() _onRemoteChanged;
  final void Function(String mode) _setExecutionMode;

  List<RemoteHostDescriptor> _availableRemotes = const [];
  Map<String, RemoteHostDescriptor> _connectedRemotes = const {};
  bool _loadingRemotes = false;
  int _remotesRequest = 0;
  String? _connectingRemoteHop;
  String? _connectingStreamId;
  String? _connectingRemoteId;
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
    _remotesRequest++;
    _cancelConnect();
    _session.activeRemoteId = null;
    _session.activeRemoteDescriptor = null;
    _availableRemotes = const [];
    _connectedRemotes = const {};
    _loadingRemotes = false;
    _connectError = null;
  }

  Future<void> refreshRemotes() async {
    if (_session.disposed) return;
    final context = _session.serverContext;
    final request = ++_remotesRequest;
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _remotesRequest;

    _loadingRemotes = true;
    _notify({ChangeSlice.server, ChangeSlice.workspace});

    final discovered = <RemoteHostDescriptor>[];
    final seenHops = <String>{};

    void addRemote(RemoteHostDescriptor desc) {
      if (desc.remoteMultiHop.trim().isEmpty) return;
      if (seenHops.add(desc.remoteMultiHop)) discovered.add(desc);
    }

    try {
      if (!isCurrent()) return;
      Map<String, RemoteHostDescriptor>? connected;
      if (_session.serverStatus.isRunning) {
        try {
          final listRes = await _rpc(
            'ListRemotes',
            const {'includeAutodetected': true, 'includeSaved': true},
            kRemotingService,
            const Duration(seconds: 15),
          );
          if (!isCurrent()) return;
          final rawList = listRes['remotes'];
          if (rawList is List) {
            for (final item in rawList.whereType<Map>()) {
              addRemote(
                RemoteHostDescriptor.fromJson(Map<String, dynamic>.from(item)),
              );
            }
          }
        } catch (e) {
          _reportCaught('LIST_REMOTES', e, null, 'DEBUG');
          if (!isCurrent()) return;
        }

        try {
          final connRes = await _rpc(
            'ListConnectedRemotes',
            const {},
            kRemotingService,
            const Duration(seconds: 15),
          );
          if (!isCurrent()) return;
          final remotes = <String, RemoteHostDescriptor>{};
          final rawMap = connRes['remotes'];
          if (rawMap is Map) {
            for (final entry in rawMap.entries) {
              final key = entry.key.toString();
              final val = entry.value;
              if (key.isEmpty || val is! Map) continue;
              remotes[key] = RemoteHostDescriptor.fromJson(
                Map<String, dynamic>.from(val),
              );
            }
          }
          connected = remotes;
        } catch (e) {
          _reportCaught('LIST_CONNECTED_REMOTES', e, null, 'DEBUG');
          if (!isCurrent()) return;
        }
      }

      // An unsupported or failed RPC leaves the last known connections intact.
      for (final remote in (connected ?? _connectedRemotes).values) {
        addRemote(remote);
      }

      // Fall back to local SSH config when the server does not list a host.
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

      _availableRemotes = discovered;
      if (connected != null) {
        _connectedRemotes = connected;
        final active = _session.activeRemoteId;
        if (active != null) {
          if (!connected.containsKey(active)) {
            await selectRemoteHost(null);
            return;
          }
          _session.activeRemoteDescriptor = connected[active];
        }
      }
    } finally {
      if (!_session.disposed && request == _remotesRequest) {
        _loadingRemotes = false;
        _notify({ChangeSlice.server, ChangeSlice.workspace});
      }
    }
  }

  List<String> _loadLocalSshConfigHostsSync() {
    try {
      final home = _readSshConfigHome();
      if (home == null || home.isEmpty) return const [];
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
    String? identityFile,
    bool clearIdentityFile = false,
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
    final trimmedKey = (identityFile ?? '').trim();
    if (trimmedKey.isNotEmpty && !isValidSshIdentityFilePath(trimmedKey)) {
      _connectError = 'Invalid SSH key path.';
      _notify({ChangeSlice.server, ChangeSlice.workspace});
      return (ok: false, remoteId: null, error: _connectError);
    }

    final existingId = connectedRemoteIdForHop(normalizedHop);
    if (existingId != null) {
      await selectRemoteHost(existingId);
      return (ok: true, remoteId: existingId, error: null);
    }

    cancelConnect();
    final attempt = ++_connectSeq;
    final streamId = 'remoting_connect_$attempt';
    final completer = Completer<({bool ok, String? remoteId, String? error})>();
    _connectingStreamId = streamId;
    _connectingRemoteHop = normalizedHop;
    _connectError = null;
    _pendingPrompt = null;
    _connectCompleter = completer;
    _notify({ChangeSlice.server, ChangeSlice.workspace});

    void finish(({bool ok, String? remoteId, String? error}) result) {
      if (_connectingStreamId == streamId) {
        _connectingStreamId = null;
        _connectingRemoteId = null;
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

    final existingSaved = _availableRemotes
        .where((r) => r.remoteMultiHop == normalizedHop)
        .firstOrNull;
    var effectiveIdentityFile = trimmedKey.isNotEmpty
        ? trimmedKey
        : (clearIdentityFile ? '' : (existingSaved?.identityFile.trim() ?? ''));

    void finishConnected(String remoteId) {
      final desc = RemoteHostDescriptor(
        remoteMultiHop: normalizedHop,
        name: (name ?? '').trim().isNotEmpty
            ? name!.trim()
            : (existingSaved?.name.trim().isNotEmpty == true
                  ? existingSaved!.name.trim()
                  : sshHostLabelFromMultiHop(normalizedHop)),
        type: 'ssh',
        identityFile: effectiveIdentityFile,
      );
      final context = _session.serverContext;
      _connectedRemotes = {..._connectedRemotes, remoteId: desc};
      final existingIdx = _availableRemotes.indexWhere(
        (r) => r.remoteMultiHop == normalizedHop,
      );
      if (existingIdx < 0) {
        _availableRemotes = [..._availableRemotes, desc];
      } else if (_availableRemotes[existingIdx].identityFile !=
          effectiveIdentityFile) {
        final next = List<RemoteHostDescriptor>.of(_availableRemotes);
        next[existingIdx] = desc;
        _availableRemotes = next;
      }
      finish((ok: true, remoteId: remoteId, error: null));
      if (_session.disposed ||
          context != _session.serverContext ||
          attempt != _connectSeq) {
        return;
      }
      unawaited(selectRemoteHost(remoteId));
      if (save && _session.activeRemoteId == remoteId) {
        unawaited(saveRemote(desc, clearIdentityFile: clearIdentityFile));
      }
    }

    _startPoolStream(
      streamId,
      _readPrimaryProfileId(),
      kRemotingService,
      'ConnectRemote',
      {
        'remoteMultiHop': normalizedHop,
        if (effectiveIdentityFile.isNotEmpty)
          'identityFile': effectiveIdentityFile,
        if (clearIdentityFile) 'clearIdentityFile': true,
      },
      (payload) {
        if (_connectingStreamId != streamId || _session.disposed) return;
        final rid =
            payload['remoteId']?.toString() ??
            payload['remote_id']?.toString() ??
            '';
        if (rid.isNotEmpty) {
          _connectingRemoteId = rid;
        }
        final payloadKey =
            (payload['identityFile'] ?? payload['identity_file'])
                ?.toString()
                .trim() ??
            '';
        if (!clearIdentityFile &&
            trimmedKey.isEmpty &&
            payloadKey.isNotEmpty) {
          effectiveIdentityFile = payloadKey;
        }

        final promptRaw = payload['prompt'];
        if (promptRaw is Map) {
          final msg = promptRaw['message']?.toString() ?? '';
          final secret =
              promptRaw['isSecret'] == true || promptRaw['is_secret'] == true;
          _pendingPrompt = RemoteConnectionPrompt(
            remoteId: _connectingRemoteId ?? '',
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
          final remoteId = _connectingRemoteId;
          if (remoteId != null) {
            _stopPoolStream(streamId);
            finishConnected(remoteId);
          }
        }
      },
      onClose: (err) {
        if (_connectingStreamId != streamId || completer.isCompleted) return;
        if (err != null && err.trim().isNotEmpty) {
          finish((ok: false, remoteId: null, error: err.trim()));
          return;
        }
        final remoteId = _connectingRemoteId;
        if (remoteId != null) {
          finishConnected(remoteId);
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
    final streamId = _connectingStreamId;
    if (prompt == null ||
        streamId == null ||
        !_session.serverStatus.isRunning) {
      return false;
    }

    bool isCurrent() =>
        _connectingStreamId == streamId && identical(_pendingPrompt, prompt);

    try {
      await _rpc(
        'RespondToPrompt',
        {
          'remoteId': _connectingRemoteId ?? prompt.remoteId,
          'response': response,
        },
        kRemotingService,
        const Duration(seconds: 30),
      );
      if (isCurrent()) {
        _pendingPrompt = null;
        _notify({ChangeSlice.server, ChangeSlice.workspace});
      }
      return true;
    } catch (e) {
      _reportCaught('REMOTE_PROMPT', e);
      if (isCurrent()) {
        _connectError = 'Prompt response failed: ${userMessage(e)}';
        _notify({ChangeSlice.server, ChangeSlice.workspace});
      }
      return false;
    }
  }

  void cancelConnect() {
    _cancelConnect();
    _notify({ChangeSlice.server, ChangeSlice.workspace});
  }

  void _cancelConnect() {
    final streamId = _connectingStreamId;
    final completer = _connectCompleter;
    _connectingStreamId = null;
    _connectingRemoteId = null;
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
  }

  Future<bool> saveRemoteHost(
    String hostOrMultiHop, {
    String? name,
    String? identityFile,
    bool clearIdentityFile = false,
  }) async {
    final normalizedHop = normalizeSshMultiHop(hostOrMultiHop);
    if (normalizedHop == null) return false;
    final trimmedKey = (identityFile ?? '').trim();
    if (trimmedKey.isNotEmpty && !isValidSshIdentityFilePath(trimmedKey)) {
      return false;
    }
    final existingSaved = _availableRemotes
        .where((r) => r.remoteMultiHop == normalizedHop)
        .firstOrNull;
    final effectiveKey = trimmedKey.isNotEmpty
        ? trimmedKey
        : (clearIdentityFile ? '' : (existingSaved?.identityFile.trim() ?? ''));
    final desc = RemoteHostDescriptor(
      remoteMultiHop: normalizedHop,
      name: (name ?? '').trim().isNotEmpty
          ? name!.trim()
          : (existingSaved?.name.trim().isNotEmpty == true
                ? existingSaved!.name.trim()
                : sshHostLabelFromMultiHop(normalizedHop)),
      type: 'ssh',
      identityFile: effectiveKey,
    );
    final saved = await saveRemote(desc, clearIdentityFile: clearIdentityFile);
    if (saved && !_session.disposed) {
      final idx = _availableRemotes.indexWhere(
        (r) => r.remoteMultiHop == normalizedHop,
      );
      final next = List<RemoteHostDescriptor>.of(_availableRemotes);
      if (idx >= 0) {
        next[idx] = desc;
      } else {
        next.insert(0, desc);
      }
      _availableRemotes = next;
      _notify({ChangeSlice.server, ChangeSlice.workspace});
    }
    return saved;
  }

  Future<bool> saveRemote(
    RemoteHostDescriptor descriptor, {
    bool clearIdentityFile = false,
  }) async {
    if (!_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    try {
      await _rpc(
        'SaveRemote',
        {
          'descriptor': descriptor.toJson(),
          if (clearIdentityFile) 'clearIdentityFile': true,
        },
        kRemotingService,
        const Duration(seconds: 15),
      );
      if (_session.disposed || context != _session.serverContext) return false;
      await refreshRemotes();
      return true;
    } catch (e) {
      _reportCaught('SAVE_REMOTE', e, null, 'DEBUG');
      return false;
    }
  }

  Future<bool> disconnectRemote(String remoteId) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    try {
      await _rpc(
        'DisconnectRemote',
        {'remoteId': remoteId},
        kRemotingService,
        const Duration(seconds: 15),
      );
      if (_session.disposed || context != _session.serverContext) return false;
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
    if (_session.disposed) return;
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
    final changed = _onRemoteChanged();
    if (_session.disposed) return;
    _notify({
      ChangeSlice.server,
      ChangeSlice.workspace,
      ChangeSlice.sidebar,
      ChangeSlice.conversation,
      ChangeSlice.mainConversation,
    });
    await changed;
  }
}
