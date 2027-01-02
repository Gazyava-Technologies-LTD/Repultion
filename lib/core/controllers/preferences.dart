import 'dart:async';

import '../agy_ffi.dart';
import '../chat/state.dart';
import '../models.dart';
import '../session.dart';

/// Antigravity 2.0 `userSettings` patch for each permission preset
/// (mirrors `bM` in `ref_ui/main.js`), persisted via `JetboxWriteState`.
Map<String, dynamic> permissionPresetUserSettingsPatch(String preset) =>
    switch (preset) {
      'AGENT_PERMISSION_PRESET_TURBO' => const {
        'permissionPreset': 'AGENT_PERMISSION_PRESET_TURBO',
        'autoExecutionPolicy': 'CASCADE_COMMANDS_AUTO_EXECUTION_EAGER',
        'nonWorkspaceFileAccessPolicy': 'AGENT_SETTING_POLICY_ALLOW',
        'enableTerminalSandbox': false,
      },
      'AGENT_PERMISSION_PRESET_REQUEST_REVIEW' ||
      'AGENT_PERMISSION_PRESET_REVIEW' => const {
        'permissionPreset': 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        'autoExecutionPolicy': 'CASCADE_COMMANDS_AUTO_EXECUTION_OFF',
        'nonWorkspaceFileAccessPolicy': 'AGENT_SETTING_POLICY_ASK',
        'enableTerminalSandbox': false,
      },
      _ => const {
        'permissionPreset': 'AGENT_PERMISSION_PRESET_AUTO',
        'autoExecutionPolicy': 'CASCADE_COMMANDS_AUTO_EXECUTION_AUTO',
        'nonWorkspaceFileAccessPolicy': 'AGENT_SETTING_POLICY_ASK',
        'enableTerminalSandbox': true,
      },
    };

bool _isUnsupportedPermissionRpcError(Object error) {
  final msg = error.toString().toLowerCase();
  return msg.contains('unimplemented') ||
      msg.contains('not implemented') ||
      msg.contains('unsupported') ||
      msg.contains('not supported') ||
      msg.contains('unknown method');
}

class ServerPreferences {
  ServerPreferences({
    required this._session,
    required this._state,
    required this._notify,
    required this._reportCaught,
    required this.rpc,
    required this.updateClientSettings,
    required this.loadGeminiUserSettings,
    this.readGeminiUserSettings,
    required this._refreshServerSettings,
    required this._refreshCloudEnvironments,
    required this._refreshSlashCommands,
    required this._readSelectedModelOption,
    this._hasRemoteModelOverride,
    this._selectRemoteDefaultModel,
    this._clearDraftProject,
    this._onCloudModeSelected,
  });

  final ServerSession _session;
  final ConversationState _state;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final RpcCall rpc;
  final void Function(ClientSettings) updateClientSettings;
  final Future<void> Function() loadGeminiUserSettings;
  final GeminiUserSettings Function()? readGeminiUserSettings;
  final Future<void> Function() _refreshServerSettings;
  final Future<void> Function() _refreshCloudEnvironments;
  final Future<void> Function() _refreshSlashCommands;
  final ModelOption? Function() _readSelectedModelOption;
  final bool Function()? _hasRemoteModelOverride;
  final void Function(ModelOption)? _selectRemoteDefaultModel;
  final void Function()? _clearDraftProject;
  final void Function()? _onCloudModeSelected;

  String _confirmedGlobalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';
  String _globalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';
  ({int request, String? cascadeId, int selectionRevision, String? preset})?
  _pendingLocalRollback;
  int _permissionPresetRequest = 0;
  bool _hasServerConfirmedGlobalPreset = false;
  Map<String, dynamic> _permissionSettingsRaw = const {};
  RemoteControlInfo _remoteControlInfo = const RemoteControlInfo();
  RemoteControlPairingSecret? _remoteControlPairing;
  bool _mintingRemoteControlPairing = false;
  List<RemoteControlSessionItem> _remoteControlSessions = const [];
  String? _cloudUnavailableReason;
  final Map<String, String> _convLocalPermissionPresets = {};
  final Map<String, Future<void>> _pendingConvPermissionSync = {};
  final Map<String, Future<void>> _convPermissionSyncChain = {};
  final Map<String, int> _convPermissionSyncGen = {};
  final Map<String, String> _syncedConvPermissionPresets = {};
  Future<void>? _globalPresetWriteChain;
  ({int context, Future<void> future})? _inFlightGlobalPresetWrite;
  ({int context, String preset})? _unreconciledCloudGlobalPreset;
  ({int context, String preset})? _unreconciledJetboxGlobalPreset;
  ({int context, String desiredPreset, String error})?
  _unconfirmedBackendPermissionSync;
  final Map<String, ({int context, int gen, String desiredPreset, String error})>
  _unconfirmedConvPermissionSync = {};

  String? get draftLocalPermissionPreset =>
      _state.activeCascadeId == null ? _state.localPermissionPreset : null;

  String? localPermissionPresetFor(String? cascadeId) =>
      (cascadeId == null || cascadeId.isEmpty)
      ? null
      : _convLocalPermissionPresets[cascadeId];

  /// Promotes a draft's captured local permission override (`activeCascadeId
  /// == null` before `StartCascade`) onto the newly created [cascadeId] so
  /// pre-send sync applies `UpdateConversationAnnotations` for that chat
  /// without reading whatever live conversation the user switched to while
  /// `StartCascade` was in flight.
  void promoteDraftPermissionPreset(String cascadeId, String? draftPreset) {
    if (cascadeId.isEmpty || draftPreset == null || draftPreset.isEmpty) return;
    if (!_convLocalPermissionPresets.containsKey(cascadeId)) {
      _convLocalPermissionPresets[cascadeId] = draftPreset;
    }
  }

  String get globalPermissionPreset => _globalPermissionPreset;
  Map<String, dynamic> get permissionSettingsRaw => _permissionSettingsRaw;
  RemoteControlInfo get remoteControlInfo => _remoteControlInfo;
  RemoteControlPairingSecret? get remoteControlPairing => _remoteControlPairing;
  bool get mintingRemoteControlPairing => _mintingRemoteControlPairing;
  List<RemoteControlSessionItem> get remoteControlSessions =>
      _remoteControlSessions;
  String? get cloudUnavailableReason => _cloudUnavailableReason;
  String get effectivePermissionPreset {
    final activeId = _state.activeCascadeId;
    if (activeId != null && activeId.isNotEmpty) {
      return _convLocalPermissionPresets[activeId] ??
          _state.localPermissionPreset ??
          _globalPermissionPreset;
    }
    return _state.localPermissionPreset ?? _globalPermissionPreset;
  }

  void resetProfile() {
    _permissionPresetRequest++;
    _hasServerConfirmedGlobalPreset = false;
    _confirmedGlobalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';
    _globalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';
    _pendingLocalRollback = null;
    _state.localPermissionPreset = null;
    _permissionSettingsRaw = const {};
    _remoteControlInfo = const RemoteControlInfo();
    _remoteControlPairing = null;
    _mintingRemoteControlPairing = false;
    _remoteControlSessions = const [];
    _session.cloudEnvironments = const [];
    _cloudUnavailableReason = null;
    _convLocalPermissionPresets.clear();
    _pendingConvPermissionSync.clear();
    _convPermissionSyncChain.clear();
    _convPermissionSyncGen.clear();
    _syncedConvPermissionPresets.clear();
    _inFlightGlobalPresetWrite = null;
    _unreconciledCloudGlobalPreset = null;
    _unreconciledJetboxGlobalPreset = null;
    _unconfirmedBackendPermissionSync = null;
    _unconfirmedConvPermissionSync.clear();
  }

  Future<void> _enqueueGlobalPresetWrite(
    int context,
    Future<void> Function() action,
  ) {
    final prev = _globalPresetWriteChain;
    ({int context, Future<void> future})? record;
    final next = () async {
      if (prev != null) await prev;
      try {
        await action();
      } finally {
        if (record != null && identical(_inFlightGlobalPresetWrite, record)) {
          _inFlightGlobalPresetWrite = null;
        }
      }
    }();
    Future<void>? tail;
    tail = () async {
      try {
        await next;
      } catch (e) {
        _reportCaught('PERMISSIONS_GLOBAL_CHAIN', e, null, 'DEBUG');
      } finally {
        if (identical(_globalPresetWriteChain, tail)) {
          _globalPresetWriteChain = null;
        }
      }
    }();
    _globalPresetWriteChain = tail;
    record = (context: context, future: next);
    _inFlightGlobalPresetWrite = record;
    return next;
  }

  void applyRemoteControlSessionsEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId != 'remote_control_sessions') return;
    final rawSessions = payload['sessions'] as List<dynamic>? ?? const [];
    final dedup = <String, RemoteControlSessionItem>{};
    for (final raw in rawSessions) {
      if (raw is! Map<String, dynamic>) continue;
      final item = RemoteControlSessionItem.fromJson(raw);
      final key = item.clientInstanceId.isNotEmpty
          ? 'client:${item.clientInstanceId}'
          : 'session:${item.sessionId}';
      if (key == 'session:') continue;
      final existing = dedup[key];
      if (existing == null) {
        dedup[key] = item;
      } else if (existing.deviceLabel.isEmpty && item.deviceLabel.isNotEmpty) {
        dedup[key] = item;
      }
    }
    _remoteControlSessions = List<RemoteControlSessionItem>.unmodifiable(
      dedup.values,
    );
    slices.add(ChangeSlice.settings);
  }

  /// Mints a short-lived Remote Control pairing secret / code via
  /// `MintRemoteControlPairingSecret`.
  Future<RemoteControlPairingSecret?> mintRemoteControlPairingSecret() async {
    if (!_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    _mintingRemoteControlPairing = true;
    _notify({ChangeSlice.settings});
    try {
      final resp = await rpc(
        'MintRemoteControlPairingSecret',
        const {},
        kLanguageServerService,
        const Duration(seconds: 10),
      );
      if (_session.disposed || context != _session.serverContext) return null;
      final secret = RemoteControlPairingSecret.fromJson(resp);
      _remoteControlPairing = secret;
      return secret;
    } catch (e) {
      _reportCaught('REMOTE_CONTROL_PAIRING', e, null, 'DEBUG');
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = 'Failed to generate pairing code: $e';
        _notify({});
      }
      return null;
    } finally {
      if (!_session.disposed && context == _session.serverContext) {
        _mintingRemoteControlPairing = false;
        _notify({ChangeSlice.settings});
      }
    }
  }

  /// Unpairs a connected Remote Control companion device via
  /// `UnpairRemoteControlDevice`.
  Future<bool> unpairRemoteControlDevice(String clientInstanceId) async {
    final id = clientInstanceId.trim();
    if (id.isEmpty || !_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    try {
      await rpc(
        'UnpairRemoteControlDevice',
        {'clientInstanceId': id},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed || context != _session.serverContext) return true;
      _remoteControlSessions = _remoteControlSessions
          .where((s) => s.clientInstanceId != id)
          .toList(growable: false);
      _notify({ChangeSlice.settings});
      return true;
    } catch (e) {
      _reportCaught('REMOTE_CONTROL_UNPAIR', e, null, 'DEBUG');
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = 'Failed to unpair device: $e';
        _notify({});
      }
      return false;
    }
  }

  void setPlannerMode(String mode) {
    if (mode != 'planning' && mode != 'fast') return;
    updateClientSettings(_session.settings.copyWith(plannerMode: mode));
    _notify({ChangeSlice.mainConversation});
  }

  void setExecutionMode(String mode) {
    if (mode != 'local' && mode != 'cloud') return;
    final changed = _session.settings.executionMode != mode;
    final draftProject = _state.draftProject;
    final clearIncompatibleDraft =
        draftProject != null && draftProject.isCloud != (mode == 'cloud');
    updateClientSettings(_session.settings.copyWith(executionMode: mode));
    if (clearIncompatibleDraft) {
      if (_clearDraftProject != null) {
        _clearDraftProject();
      } else {
        _state.draftProject = null;
      }
    }
    if (changed || clearIncompatibleDraft) {
      _notify({
        ChangeSlice.mainConversation,
        if (clearIncompatibleDraft) ChangeSlice.sidebar,
      });
    }
    if (changed && _session.serverStatus.isRunning) {
      unawaited(_refreshSlashCommands());
      if (mode == 'cloud') {
        _onCloudModeSelected?.call();
      }
    }
  }

  Future<void> setPermissionPreset(
    String preset, {
    bool saveAsGlobal = false,
  }) async {
    if (!saveAsGlobal) {
      _pendingLocalRollback = null;
      final cid = _state.activeCascadeId;
      final prevConvPreset = (cid != null && cid.isNotEmpty)
          ? _convLocalPermissionPresets[cid]
          : null;
      final prevLocalPreset = _state.localPermissionPreset;
      final selectionRevision = _state.activeSelectionRevision;
      _state.localPermissionPreset = preset;
      if (cid != null && cid.isNotEmpty) {
        _convLocalPermissionPresets[cid] = preset;
      }
      _notify({ChangeSlice.mainConversation});
      if (cid != null && cid.isNotEmpty && _session.serverStatus.isRunning) {
        final context = _session.serverContext;
        final prevUnconfirmed = _unconfirmedConvPermissionSync[cid];
        final syncFuture = _startConversationPermissionSync(cid, preset);
        final gen = _convPermissionSyncGen[cid] ?? 0;
        try {
          await syncFuture;
        } catch (e) {
          if (_session.disposed || context != _session.serverContext) return;
          if (gen == (_convPermissionSyncGen[cid] ?? 0)) {
            if (_convLocalPermissionPresets[cid] == preset) {
              if (prevConvPreset != null) {
                _convLocalPermissionPresets[cid] = prevConvPreset;
              } else {
                _convLocalPermissionPresets.remove(cid);
              }
            }
            if (prevUnconfirmed != null && prevUnconfirmed.context == context) {
              _unconfirmedConvPermissionSync[cid] = (
                context: context,
                gen: gen,
                desiredPreset: prevUnconfirmed.desiredPreset,
                error: prevUnconfirmed.error,
              );
            }
          }
          if (_state.activeCascadeId == cid &&
              _state.activeSelectionRevision == selectionRevision &&
              _state.localPermissionPreset == preset) {
            _state.localPermissionPreset = prevLocalPreset;
          }
          _session.lastError =
              'Failed to save conversation permission preset: ${userMessage(e)}';
          _notify({ChangeSlice.mainConversation});
        }
      }
      return;
    }
    final cascadeId = _state.activeCascadeId;
    final selectionRevision = _state.activeSelectionRevision;
    final pending = _pendingLocalRollback;
    final baseLocal =
        (pending != null &&
            pending.cascadeId == cascadeId &&
            pending.selectionRevision == selectionRevision)
        ? pending.preset
        : _state.localPermissionPreset;
    final request = ++_permissionPresetRequest;
    _pendingLocalRollback = _session.serverStatus.isRunning
        ? (
            request: request,
            cascadeId: cascadeId,
            selectionRevision: selectionRevision,
            preset: baseLocal,
          )
        : null;
    _state.localPermissionPreset = preset;
    _globalPermissionPreset = preset;
    _notify({ChangeSlice.mainConversation, ChangeSlice.settings});
    if (_session.serverStatus.isRunning) {
      final context = _session.serverContext;
      bool isStale() =>
          _session.disposed ||
          context != _session.serverContext ||
          request != _permissionPresetRequest;
      try {
        await _enqueueGlobalPresetWrite(context, () async {
          if (isStale()) return;
          final previousConfirmed = _confirmedGlobalPermissionPreset;
          var cloudRpcSucceeded = false;
          try {
            await rpc('UpdatePermissionSettings', {'preset': preset});
            cloudRpcSucceeded = true;
            if (!_session.disposed && context == _session.serverContext) {
              _unreconciledCloudGlobalPreset = (
                context: context,
                preset: preset,
              );
            }
          } catch (e) {
            if (!_isUnsupportedPermissionRpcError(e)) {
              if (!isStale()) {
                await _compensateUnreconciledBackends(
                  context: context,
                  previousConfirmed: previousConfirmed,
                  causeError: e,
                );
              }
              rethrow;
            }
          }
          // Check generation again before writing Jetbox so a superseded global
          // preset (e.g. delayed Turbo) can never overwrite a newer stricter one.
          if (isStale()) return;
          // UpdatePermissionSettings routes to cloudproxy (BACKEND_TYPE_REMOTE_AICODE)
          // on language_server 2.x and never writes local/SSH jetbox_state_store.
          // Fail closed on real Jetbox errors, and compensate any unreconciled
          // cloud/Jetbox writes (including from earlier superseded ops) so both
          // stores stay consistent.
          try {
            await _writePermissionPresetToJetbox(preset);
            if (!_session.disposed && context == _session.serverContext) {
              _unreconciledJetboxGlobalPreset = (
                context: context,
                preset: preset,
              );
            }
          } catch (e) {
            final allowSkipJetbox =
                cloudRpcSucceeded && _isUnsupportedPermissionRpcError(e);
            if (!allowSkipJetbox) {
              if (!isStale()) {
                await _compensateUnreconciledBackends(
                  context: context,
                  previousConfirmed: previousConfirmed,
                  causeError: e,
                );
              }
              rethrow;
            }
            _reportCaught('PERMISSIONS_JETBOX_SYNC', e, null, 'DEBUG');
          }
          if (isStale()) return;
          _confirmedGlobalPermissionPreset = preset;
          _hasServerConfirmedGlobalPreset = true;
          if (_unreconciledCloudGlobalPreset?.context == context) {
            _unreconciledCloudGlobalPreset = null;
          }
          if (_unreconciledJetboxGlobalPreset?.context == context) {
            _unreconciledJetboxGlobalPreset = null;
          }
          if (_unconfirmedBackendPermissionSync?.context == context) {
            _unconfirmedBackendPermissionSync = null;
          }
          if (_pendingLocalRollback?.request == request) {
            _pendingLocalRollback = null;
          }
          if (cascadeId != null && cascadeId.isNotEmpty) {
            final hadLocalOverride =
                _convLocalPermissionPresets.containsKey(cascadeId) ||
                (_syncedConvPermissionPresets[cascadeId] != null &&
                    _syncedConvPermissionPresets[cascadeId] != preset) ||
                _unconfirmedConvPermissionSync.containsKey(cascadeId);
            if (hadLocalOverride) {
              final convSyncFuture = _startConversationPermissionSync(
                cascadeId,
                preset,
              );
              final convGen = _convPermissionSyncGen[cascadeId] ?? 0;
              try {
                await convSyncFuture;
                if (!isStale() &&
                    convGen == (_convPermissionSyncGen[cascadeId] ?? 0)) {
                  _convLocalPermissionPresets.remove(cascadeId);
                  _unconfirmedConvPermissionSync.remove(cascadeId);
                }
              } catch (e) {
                if (_isUnsupportedPermissionRpcError(e)) {
                  if (!isStale() &&
                      convGen == (_convPermissionSyncGen[cascadeId] ?? 0)) {
                    _convLocalPermissionPresets.remove(cascadeId);
                    _unconfirmedConvPermissionSync.remove(cascadeId);
                  }
                } else if (!isStale() &&
                    convGen == (_convPermissionSyncGen[cascadeId] ?? 0)) {
                  _unconfirmedConvPermissionSync[cascadeId] = (
                    context: context,
                    gen: convGen,
                    desiredPreset: preset,
                    error:
                        'Failed to update conversation permission annotation: ${userMessage(e)}',
                  );
                  _session.lastError =
                      _unconfirmedConvPermissionSync[cascadeId]!.error;
                  _notify({
                    ChangeSlice.mainConversation,
                    ChangeSlice.settings,
                  });
                }
              }
            } else {
              unawaited(
                _startConversationPermissionSync(
                  cascadeId,
                  preset,
                  ignoreErrors: true,
                ),
              );
            }
          }
          if (cloudRpcSucceeded) {
            await _refreshServerSettings();
          } else if (_session.activeRemoteId == null) {
            unawaited(loadGeminiUserSettings());
          }
        });
      } catch (e) {
        if (isStale()) return;
        final shouldRollbackLocal = _pendingLocalRollback?.request == request;
        final rollbackLocal = shouldRollbackLocal
            ? _pendingLocalRollback!.preset
            : null;
        if (shouldRollbackLocal) {
          _pendingLocalRollback = null;
        }
        if (shouldRollbackLocal &&
            _state.activeCascadeId == cascadeId &&
            _state.activeSelectionRevision == selectionRevision &&
            _state.localPermissionPreset == preset) {
          _state.localPermissionPreset = rollbackLocal;
        }
        if (_globalPermissionPreset == preset) {
          _globalPermissionPreset = _confirmedGlobalPermissionPreset;
        }
        _session.lastError =
            'Failed to save permission preset: ${userMessage(e)}';
        _notify({ChangeSlice.mainConversation, ChangeSlice.settings});
      }
    }
  }

  void selectDefaultModel(ModelOption option) {
    final prevGlobal = _session.settings.selectedModel;
    final changed =
        prevGlobal != option.id || _readSelectedModelOption()?.id != option.id;
    updateClientSettings(_session.settings.copyWith(selectedModel: option.id));
    if (changed && _session.serverStatus.isRunning) {
      unawaited(_refreshSlashCommands());
    }
  }

  void selectModel(ModelOption option) {
    final activeId = _state.activeCascadeId;
    if (activeId != null && activeId.isNotEmpty) {
      final changed = _readSelectedModelOption()?.id != option.id;
      _state.pickModelForConversation(activeId, option);
      _notify({
        ChangeSlice.mainConversation,
        if (_state.splitCascadeId == activeId) ChangeSlice.splitConversation,
      });
      if (changed && _session.serverStatus.isRunning) {
        unawaited(_refreshSlashCommands());
      }
      return;
    }
    if (activeId == null &&
        _state.activeIsCloud &&
        (_hasRemoteModelOverride?.call() ?? false)) {
      final changed = _readSelectedModelOption()?.id != option.id;
      _selectRemoteDefaultModel?.call(option);
      _notify({ChangeSlice.mainConversation});
      if (changed && _session.serverStatus.isRunning) {
        unawaited(_refreshSlashCommands());
      }
      return;
    }
    selectDefaultModel(option);
  }

  Future<void> refreshCloudEnvironments() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final resp = await rpc(
        'ListEnvironments',
        {'backend': 'BACKEND_TYPE_REMOTE_AICODE'},
        kLanguageServerService,
        const Duration(seconds: 10),
      );
      if (_session.disposed || context != _session.serverContext) return;
      final list = (resp['environments'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(CloudEnvironmentInfo.fromJson)
          .where((e) => e.isCapsule || e.isAce)
          .toList();
      _session.cloudEnvironments = list;
      // An empty successful ListEnvironments response means the account has no
      // pre-existing Capsules yet, while on-demand ACE Cloud sandboxes are ready.
      _cloudUnavailableReason = null;
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.cloudEnvironments = const [];
      final msg = e.toString().toLowerCase();
      if (msg.contains('unimplemented')) {
        _cloudUnavailableReason =
            'Cloud sandboxes are not supported by standalone local language_server (local backend only).';
      } else if (msg.contains('remote_agent_not_available') ||
          msg.contains('cloud conversations are not enabled')) {
        _cloudUnavailableReason =
            'Cloud sandboxes are not enabled for this account.';
      } else if (msg.contains('unauthenticated') ||
          msg.contains('permission_denied')) {
        _cloudUnavailableReason =
            'Sign in with an eligible account to use Cloud sandboxes.';
      } else {
        _cloudUnavailableReason =
            'Cloud environments unavailable: ${userMessage(e)}';
      }
    }
    _notify({ChangeSlice.server});
  }

  /// Adopts a permission preset loaded from local `~/.gemini/config/config.json`
  /// when running on a local host whose `GetPermissionSettings` RPC is
  /// unimplemented or returned `UNSPECIFIED`.
  void adoptLocalPermissionPresetFromConfig(GeminiUserSettings settings) {
    if (_session.disposed ||
        _session.activeRemoteId != null ||
        _hasServerConfirmedGlobalPreset) {
      return;
    }
    final localPreset = settings.resolvedPermissionPreset;
    if (localPreset.isEmpty || localPreset == _globalPermissionPreset) return;
    _confirmedGlobalPermissionPreset = localPreset;
    _globalPermissionPreset = localPreset;
    _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
  }

  Future<void> refreshServerSettings() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final presetRequest = _permissionPresetRequest;
    unawaited(loadGeminiUserSettings());
    try {
      final ps = await rpc('GetPermissionSettings');
      if (_session.disposed || context != _session.serverContext) return;
      if (presetRequest == _permissionPresetRequest) {
        _permissionSettingsRaw = ps;
        final gp = _permissionSettingsRaw['globalPreset']?.toString() ?? '';
        if (gp.isNotEmpty && gp != 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
          _confirmedGlobalPermissionPreset = gp;
          _globalPermissionPreset = gp;
          _hasServerConfirmedGlobalPreset = true;
        } else if (_session.activeRemoteId == null &&
            !_hasServerConfirmedGlobalPreset) {
          final localPreset =
              readGeminiUserSettings?.call().resolvedPermissionPreset ?? '';
          if (localPreset.isNotEmpty) {
            _confirmedGlobalPermissionPreset = localPreset;
            _globalPermissionPreset = localPreset;
          }
        }
      }
    } catch (e) {
      _reportCaught('PERMISSIONS', e, null, 'DEBUG');
      if (!_session.disposed &&
          context == _session.serverContext &&
          presetRequest == _permissionPresetRequest &&
          _session.activeRemoteId == null &&
          !_hasServerConfirmedGlobalPreset) {
        final localPreset =
            readGeminiUserSettings?.call().resolvedPermissionPreset ?? '';
        if (localPreset.isNotEmpty) {
          _confirmedGlobalPermissionPreset = localPreset;
          _globalPermissionPreset = localPreset;
        }
      }
    }
    if (_session.disposed || context != _session.serverContext) return;
    try {
      final rc = await rpc(
        'GetRemoteControlInfo',
        const {},
        kLanguageServerService,
        const Duration(seconds: 8),
      );
      if (_session.disposed || context != _session.serverContext) return;
      _remoteControlInfo = RemoteControlInfo.fromJson(rc);
    } catch (e) {
      _reportCaught('REMOTE_CONTROL', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    unawaited(_refreshCloudEnvironments());
    _notify({ChangeSlice.settings});
  }

  Future<void> _writePermissionPresetToJetbox(String preset) async {
    await rpc(
      'JetboxWriteState',
      {
        'userConfig': {
          'userSettings': permissionPresetUserSettingsPatch(preset),
        },
      },
      kLanguageServerService,
      const Duration(seconds: 8),
    );
  }

  Future<void> _compensateUnreconciledBackends({
    required int context,
    required String previousConfirmed,
    required Object causeError,
  }) async {
    if (_session.disposed || context != _session.serverContext) return;
    final unreconciledCloud = _unreconciledCloudGlobalPreset;
    final unreconciledJetbox = _unreconciledJetboxGlobalPreset;
    final needsCloudRollback =
        unreconciledCloud != null &&
        unreconciledCloud.context == context &&
        unreconciledCloud.preset != previousConfirmed;
    final needsJetboxRollback =
        unreconciledJetbox != null &&
        unreconciledJetbox.context == context &&
        unreconciledJetbox.preset != previousConfirmed;
    if (!needsCloudRollback && !needsJetboxRollback) return;

    final hasValidBaseline =
        previousConfirmed.isNotEmpty &&
        previousConfirmed != 'AGENT_PERMISSION_PRESET_UNSPECIFIED';
    var cloudRollbackOk = !needsCloudRollback;
    var jetboxRollbackOk = !needsJetboxRollback;

    if (hasValidBaseline && needsCloudRollback) {
      try {
        await rpc('UpdatePermissionSettings', {'preset': previousConfirmed});
        cloudRollbackOk = true;
        if (!_session.disposed &&
            context == _session.serverContext &&
            _unreconciledCloudGlobalPreset?.context == context) {
          _unreconciledCloudGlobalPreset = null;
        }
      } catch (rollbackError) {
        _reportCaught(
          'PERMISSIONS_CLOUD_ROLLBACK',
          rollbackError,
          null,
          'WARN',
        );
      }
    }
    if (_session.disposed || context != _session.serverContext) return;
    if (hasValidBaseline && needsJetboxRollback) {
      try {
        await _writePermissionPresetToJetbox(previousConfirmed);
        jetboxRollbackOk = true;
        if (!_session.disposed &&
            context == _session.serverContext &&
            _unreconciledJetboxGlobalPreset?.context == context) {
          _unreconciledJetboxGlobalPreset = null;
        }
      } catch (rollbackError) {
        _reportCaught(
          'PERMISSIONS_JETBOX_ROLLBACK',
          rollbackError,
          null,
          'WARN',
        );
      }
    }
    if (_session.disposed || context != _session.serverContext) return;
    if (!cloudRollbackOk || !jetboxRollbackOk) {
      _hasServerConfirmedGlobalPreset = false;
      _unconfirmedBackendPermissionSync = (
        context: context,
        desiredPreset: previousConfirmed,
        error:
            'Cloud and local permission settings are out of sync after failed save: ${userMessage(causeError)}',
      );
    }
  }

  /// Ensures any conversation-scoped permission override belonging specifically
  /// to [cascadeId] (plus any in-flight or unconfirmed global preset write for
  /// the current backend) is confirmed before `SendUserCascadeMessage` executes.
  /// Returns `null` synchronously when no sync is needed so ordinary sends add
  /// zero latency. When async confirmation is required, re-checks generations
  /// after each await so a newer preset chosen mid-flight (e.g. Turbo -> Request
  /// Review) must also be confirmed before sending.
  Future<void>? ensureConversationPermissionSynced(String cascadeId) {
    if (_session.disposed || !_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    final hasInFlightGlobal =
        _inFlightGlobalPresetWrite != null &&
        _inFlightGlobalPresetWrite!.context == context;
    final hasUnconfirmedGlobal =
        _unconfirmedBackendPermissionSync?.context == context;
    final hasPendingConv = _pendingConvPermissionSync.containsKey(cascadeId);
    final unconfirmedConv = _unconfirmedConvPermissionSync[cascadeId];
    final hasUnconfirmedConv =
        unconfirmedConv != null &&
        unconfirmedConv.context == context &&
        unconfirmedConv.gen == (_convPermissionSyncGen[cascadeId] ?? 0);
    final convPreset = _convLocalPermissionPresets[cascadeId];
    final needsConvSync =
        convPreset != null &&
        convPreset.isNotEmpty &&
        _syncedConvPermissionPresets[cascadeId] != convPreset;
    if (!hasInFlightGlobal &&
        !hasUnconfirmedGlobal &&
        !hasPendingConv &&
        !hasUnconfirmedConv &&
        !needsConvSync) {
      return null;
    }
    return _awaitConversationPermissionsConverged(cascadeId, context);
  }

  Future<void> _awaitConversationPermissionsConverged(
    String cascadeId,
    int expectedContext,
  ) async {
    while (true) {
      if (_session.disposed ||
          !_session.serverStatus.isRunning ||
          _session.serverContext != expectedContext) {
        throw StateError(
          'Server context changed before confirming permission settings.',
        );
      }
      final globalReqBefore = _permissionPresetRequest;
      final convGenBefore = _convPermissionSyncGen[cascadeId] ?? 0;

      Future<void>? globalFuture =
          _inFlightGlobalPresetWrite != null &&
              _inFlightGlobalPresetWrite!.context == expectedContext
          ? _inFlightGlobalPresetWrite!.future
          : null;
      final unconfirmedGlobal = _unconfirmedBackendPermissionSync;
      if (globalFuture == null &&
          unconfirmedGlobal != null &&
          unconfirmedGlobal.context == expectedContext) {
        globalFuture = _reconcileUnconfirmedBackendPermissionSync(
          expectedContext,
          unconfirmedGlobal.desiredPreset,
        );
      }

      final pendingConv = _pendingConvPermissionSync[cascadeId];
      final unconfirmedConv = _unconfirmedConvPermissionSync[cascadeId];
      final currentConvGen = _convPermissionSyncGen[cascadeId] ?? 0;
      final convPreset = _convLocalPermissionPresets[cascadeId];
      Future<void>? convFuture;
      if (pendingConv != null) {
        convFuture = pendingConv;
      } else if (unconfirmedConv != null &&
          unconfirmedConv.context == expectedContext &&
          unconfirmedConv.gen == currentConvGen) {
        final retryFuture = _startConversationPermissionSync(
          cascadeId,
          unconfirmedConv.desiredPreset,
        );
        final retryGen = _convPermissionSyncGen[cascadeId] ?? 0;
        convFuture = () async {
          try {
            await retryFuture;
          } catch (_) {
            // Keep the unconfirmed marker armed at the new retry generation so
            // subsequent sends remain blocked until confirmed or superseded.
            if (!_session.disposed &&
                expectedContext == _session.serverContext &&
                retryGen == (_convPermissionSyncGen[cascadeId] ?? 0)) {
              _unconfirmedConvPermissionSync[cascadeId] = (
                context: expectedContext,
                gen: retryGen,
                desiredPreset: unconfirmedConv.desiredPreset,
                error: unconfirmedConv.error,
              );
            }
            rethrow;
          }
          if (!_session.disposed &&
              expectedContext == _session.serverContext &&
              retryGen == (_convPermissionSyncGen[cascadeId] ?? 0)) {
            _unconfirmedConvPermissionSync.remove(cascadeId);
            if (_convLocalPermissionPresets[cascadeId] !=
                unconfirmedConv.desiredPreset) {
              _convLocalPermissionPresets.remove(cascadeId);
            }
          }
        }();
      } else if (convPreset != null &&
          convPreset.isNotEmpty &&
          _syncedConvPermissionPresets[cascadeId] != convPreset) {
        convFuture = _startConversationPermissionSync(cascadeId, convPreset);
      }

      if (globalFuture == null && convFuture == null) {
        return;
      }

      if (globalFuture != null && convFuture != null) {
        await Future.wait([globalFuture, convFuture]);
      } else if (globalFuture != null) {
        await globalFuture;
      } else {
        await convFuture!;
      }

      if (_session.disposed ||
          !_session.serverStatus.isRunning ||
          _session.serverContext != expectedContext) {
        throw StateError(
          'Server context changed before confirming permission settings.',
        );
      }
      final globalChanged =
          globalReqBefore != _permissionPresetRequest ||
          (_inFlightGlobalPresetWrite != null &&
              _inFlightGlobalPresetWrite!.context == expectedContext) ||
          _unconfirmedBackendPermissionSync?.context == expectedContext;
      final postUnconfirmedConv = _unconfirmedConvPermissionSync[cascadeId];
      final convChanged =
          convGenBefore != (_convPermissionSyncGen[cascadeId] ?? 0) ||
          _pendingConvPermissionSync.containsKey(cascadeId) ||
          (postUnconfirmedConv != null &&
              postUnconfirmedConv.context == expectedContext &&
              postUnconfirmedConv.gen ==
                  (_convPermissionSyncGen[cascadeId] ?? 0)) ||
          (_convLocalPermissionPresets[cascadeId] != null &&
              _syncedConvPermissionPresets[cascadeId] !=
                  _convLocalPermissionPresets[cascadeId]);
      if (!globalChanged && !convChanged) return;
    }
  }

  Future<void> _reconcileUnconfirmedBackendPermissionSync(
    int context,
    String desiredPreset,
  ) {
    return _enqueueGlobalPresetWrite(context, () async {
      if (_session.disposed ||
          !_session.serverStatus.isRunning ||
          context != _session.serverContext) {
        throw StateError('Server context changed before confirming permissions.');
      }
      final current = _unconfirmedBackendPermissionSync;
      if (current == null || current.context != context) return;
      final preset = desiredPreset.isNotEmpty
          ? desiredPreset
          : _globalPermissionPreset;
      if (preset.isEmpty || preset == 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
        throw StateError(current.error);
      }
      var cloudSucceeded = false;
      try {
        await rpc('UpdatePermissionSettings', {'preset': preset});
        cloudSucceeded = true;
        if (!_session.disposed && context == _session.serverContext) {
          _unreconciledCloudGlobalPreset = (context: context, preset: preset);
        }
      } catch (e) {
        if (!_isUnsupportedPermissionRpcError(e)) rethrow;
      }
      if (_session.disposed || context != _session.serverContext) {
        throw StateError('Server context changed before confirming permissions.');
      }
      try {
        await _writePermissionPresetToJetbox(preset);
        if (!_session.disposed && context == _session.serverContext) {
          _unreconciledJetboxGlobalPreset = (context: context, preset: preset);
        }
      } catch (e) {
        final allowSkipJetbox =
            cloudSucceeded && _isUnsupportedPermissionRpcError(e);
        if (!allowSkipJetbox) rethrow;
      }
      if (_session.disposed || context != _session.serverContext) {
        throw StateError('Server context changed before confirming permissions.');
      }
      _confirmedGlobalPermissionPreset = preset;
      _globalPermissionPreset = preset;
      _hasServerConfirmedGlobalPreset = true;
      if (_unreconciledCloudGlobalPreset?.context == context) {
        _unreconciledCloudGlobalPreset = null;
      }
      if (_unreconciledJetboxGlobalPreset?.context == context) {
        _unreconciledJetboxGlobalPreset = null;
      }
      if (_unconfirmedBackendPermissionSync?.context == context) {
        _unconfirmedBackendPermissionSync = null;
      }
      _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
    });
  }

  Future<void> _startConversationPermissionSync(
    String cascadeId,
    String preset, {
    bool ignoreErrors = false,
  }) {
    final context = _session.serverContext;
    final gen = (_convPermissionSyncGen[cascadeId] ?? 0) + 1;
    _convPermissionSyncGen[cascadeId] = gen;
    final prev = _convPermissionSyncChain[cascadeId];
    Future<void>? future;
    future = () async {
      if (prev != null) await prev;
      try {
        if (_session.disposed ||
            !_session.serverStatus.isRunning ||
            context != _session.serverContext ||
            gen != _convPermissionSyncGen[cascadeId]) {
          return;
        }
        await _syncConversationPermissionPreset(
          cascadeId,
          preset,
          ignoreErrors: ignoreErrors,
        );
        if (!_session.disposed && context == _session.serverContext) {
          final existing = _unconfirmedConvPermissionSync[cascadeId];
          if (existing != null &&
              existing.context == context &&
              existing.gen <= gen) {
            _unconfirmedConvPermissionSync.remove(cascadeId);
          }
        }
      } finally {
        if (future != null &&
            identical(_pendingConvPermissionSync[cascadeId], future)) {
          _pendingConvPermissionSync.remove(cascadeId);
        }
      }
    }();
    Future<void>? tail;
    tail = () async {
      try {
        await future;
      } catch (e) {
        _reportCaught('PERMISSIONS_CONV_CHAIN', e, null, 'DEBUG');
      } finally {
        if (identical(_convPermissionSyncChain[cascadeId], tail)) {
          _convPermissionSyncChain.remove(cascadeId);
        }
      }
    }();
    _convPermissionSyncChain[cascadeId] = tail;
    _pendingConvPermissionSync[cascadeId] = future;
    return future;
  }

  Future<void> _syncConversationPermissionPreset(
    String cascadeId,
    String preset, {
    bool ignoreErrors = false,
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await rpc(
        'UpdateConversationAnnotations',
        {
          'cascadeId': cascadeId,
          'cascadeIds': [cascadeId],
          'annotations': {'permissionPreset': preset},
          'mergeAnnotations': true,
        },
        kLanguageServerService,
        const Duration(seconds: 8),
      );
      if (!_session.disposed && context == _session.serverContext) {
        _syncedConvPermissionPresets[cascadeId] = preset;
      }
    } catch (e) {
      _reportCaught('PERMISSIONS_CONV_SYNC', e, null, 'DEBUG');
      if (!ignoreErrors) rethrow;
    }
  }

  /// Synchronizes the user's selected permission preset (e.g. `Turbo`) when
  /// switching to an SSH remote host so a fresh remote `language_server` does
  /// not stay on its default approval policy while the UI displays `Turbo`.
  Future<void> syncPermissionsForRemoteHost() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    // Clear any chat-specific override from the previous host before syncing
    // so the first message on the new host inherits the host's global preset.
    final clearedLocalOverride =
        _state.localPermissionPreset != null ||
        _convLocalPermissionPresets.isNotEmpty;
    _state.localPermissionPreset = null;
    _pendingLocalRollback = null;
    _convLocalPermissionPresets.clear();
    _pendingConvPermissionSync.clear();
    _convPermissionSyncChain.clear();
    _convPermissionSyncGen.clear();
    _syncedConvPermissionPresets.clear();
    _unreconciledCloudGlobalPreset = null;
    _unreconciledJetboxGlobalPreset = null;
    _unconfirmedBackendPermissionSync = null;
    _unconfirmedConvPermissionSync.clear();
    final remoteId = _session.activeRemoteId;
    if (remoteId == null || remoteId.isEmpty) {
      await refreshServerSettings();
      if (clearedLocalOverride && !_session.disposed) {
        _notify({ChangeSlice.mainConversation});
      }
      return;
    }
    final context = _session.serverContext;
    final request = ++_permissionPresetRequest;
    bool isStale() =>
        _session.disposed ||
        context != _session.serverContext ||
        request != _permissionPresetRequest;
    _hasServerConfirmedGlobalPreset = false;
    try {
      await _enqueueGlobalPresetWrite(context, () async {
        if (isStale()) return;
        // Sync only the user's global preset so a chat-specific local override
        // (saveAsGlobal: false) never leaks into the SSH host's global settings.
        final desiredPreset = _globalPermissionPreset;
        var targetPreset = desiredPreset;
        var cloudRpcSucceeded = false;
        var cloudUpdated = false;
        var remotePreset = '';
        Map<String, dynamic> ps = const {};
        try {
          try {
            ps = await rpc('GetPermissionSettings');
            if (isStale()) return;
            _permissionSettingsRaw = ps;
            remotePreset = ps['globalPreset']?.toString() ?? '';
          } catch (e) {
            if (!_isUnsupportedPermissionRpcError(e)) rethrow;
          }
          if (desiredPreset.isNotEmpty &&
              desiredPreset != 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
            targetPreset = desiredPreset;
            if (remotePreset != desiredPreset) {
              try {
                await rpc('UpdatePermissionSettings', {
                  'preset': desiredPreset,
                });
                cloudRpcSucceeded = true;
                cloudUpdated = true;
              } catch (e) {
                if (!_isUnsupportedPermissionRpcError(e)) rethrow;
              }
              if (isStale()) return;
            } else {
              cloudRpcSucceeded = true;
            }
          } else if (remotePreset.isNotEmpty &&
              remotePreset != 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
            targetPreset = remotePreset;
            cloudRpcSucceeded = true;
          }
          // GetPermissionSettings/UpdatePermissionSettings route to cloudproxy on
          // language_server 2.x, so remotePreset matching desiredPreset only proves
          // cloud settings match — the SSH host's own jetbox_state_store can still
          // hold its default approval policy. Always confirm JetboxWriteState on SSH
          // BEFORE marking the backend preset confirmed.
          if (targetPreset.isNotEmpty &&
              targetPreset != 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
            if (isStale()) return;
            try {
              await _writePermissionPresetToJetbox(targetPreset);
            } catch (e) {
              final allowSkipJetbox =
                  cloudRpcSucceeded && _isUnsupportedPermissionRpcError(e);
              if (!allowSkipJetbox) {
                if (cloudUpdated &&
                    remotePreset.isNotEmpty &&
                    remotePreset != 'AGENT_PERMISSION_PRESET_UNSPECIFIED' &&
                    !_session.disposed &&
                    context == _session.serverContext) {
                  try {
                    await rpc('UpdatePermissionSettings', {
                      'preset': remotePreset,
                    });
                  } catch (rollbackError) {
                    _reportCaught(
                      'PERMISSIONS_REMOTE_ROLLBACK',
                      rollbackError,
                      null,
                      'WARN',
                    );
                  }
                }
                rethrow;
              }
              _reportCaught('PERMISSIONS_JETBOX_REMOTE_SYNC', e, null, 'DEBUG');
            }
            if (isStale()) return;
            _confirmedGlobalPermissionPreset = targetPreset;
            _globalPermissionPreset = targetPreset;
            _permissionSettingsRaw = {...ps, 'globalPreset': targetPreset};
            _hasServerConfirmedGlobalPreset = true;
            if (_unconfirmedBackendPermissionSync?.context == context) {
              _unconfirmedBackendPermissionSync = null;
            }
          }
          _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
        } catch (e) {
          if (!isStale()) {
            _hasServerConfirmedGlobalPreset = false;
            _unconfirmedBackendPermissionSync = (
              context: context,
              desiredPreset: targetPreset,
              error:
                  'Failed to sync permission preset for remote host: ${userMessage(e)}',
            );
            _session.lastError = _unconfirmedBackendPermissionSync!.error;
            _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
          }
          rethrow;
        }
      });
    } catch (e) {
      // Keep selectRemoteHost resilient while leaving the send barrier armed via
      // _unconfirmedBackendPermissionSync (and rejecting any concurrent waiter).
      _reportCaught('PERMISSIONS_REMOTE_SYNC', e, null, 'DEBUG');
    }
  }
}
