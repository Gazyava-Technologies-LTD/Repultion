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
  final Map<String, Future<void>> _pendingConvPermissionSync = {};
  final Map<String, String> _syncedConvPermissionPresets = {};

  String get globalPermissionPreset => _globalPermissionPreset;
  Map<String, dynamic> get permissionSettingsRaw => _permissionSettingsRaw;
  RemoteControlInfo get remoteControlInfo => _remoteControlInfo;
  RemoteControlPairingSecret? get remoteControlPairing => _remoteControlPairing;
  bool get mintingRemoteControlPairing => _mintingRemoteControlPairing;
  List<RemoteControlSessionItem> get remoteControlSessions =>
      _remoteControlSessions;
  String? get cloudUnavailableReason => _cloudUnavailableReason;
  String get effectivePermissionPreset =>
      _state.localPermissionPreset ?? _globalPermissionPreset;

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
    _pendingConvPermissionSync.clear();
    _syncedConvPermissionPresets.clear();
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
      _state.localPermissionPreset = preset;
      _notify({ChangeSlice.mainConversation});
      final cid = _state.activeCascadeId;
      if (cid != null && cid.isNotEmpty && _session.serverStatus.isRunning) {
        unawaited(_startConversationPermissionSync(cid, preset));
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
      try {
        var cloudRpcSucceeded = false;
        try {
          await rpc('UpdatePermissionSettings', {'preset': preset});
          cloudRpcSucceeded = true;
        } catch (e) {
          if (!_isUnsupportedPermissionRpcError(e)) rethrow;
        }
        // UpdatePermissionSettings routes to cloudproxy (BACKEND_TYPE_REMOTE_AICODE)
        // on language_server 2.x and never writes local/SSH jetbox_state_store.
        // Always persist the full preset bundle via JetboxWriteState so local
        // and SSH hosts actually apply Turbo/Auto/Request Review.
        try {
          await _writePermissionPresetToJetbox(preset);
        } catch (e) {
          if (!cloudRpcSucceeded) rethrow;
          _reportCaught('PERMISSIONS_JETBOX_SYNC', e, null, 'DEBUG');
        }
        if (_session.disposed ||
            context != _session.serverContext ||
            request != _permissionPresetRequest) {
          return;
        }
        _confirmedGlobalPermissionPreset = preset;
        _hasServerConfirmedGlobalPreset = true;
        if (_pendingLocalRollback?.request == request) {
          _pendingLocalRollback = null;
        }
        if (cascadeId != null && cascadeId.isNotEmpty) {
          unawaited(_startConversationPermissionSync(cascadeId, preset));
        }
        if (cloudRpcSucceeded) {
          await _refreshServerSettings();
        } else if (_session.activeRemoteId == null) {
          unawaited(loadGeminiUserSettings());
        }
      } catch (e) {
        if (_session.disposed ||
            context != _session.serverContext ||
            request != _permissionPresetRequest) {
          return;
        }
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

  /// Ensures any conversation-scoped permission override (such as selecting
  /// `Turbo` in the composer on a new draft or existing chat) is synced to
  /// `language_server` before `SendUserCascadeMessage` executes. Returns `null`
  /// synchronously when no sync is needed so ordinary sends add zero latency.
  Future<void>? ensureConversationPermissionSynced(String cascadeId) {
    if (_session.disposed || !_session.serverStatus.isRunning) return null;
    final pending = _pendingConvPermissionSync[cascadeId];
    final localPreset = _state.localPermissionPreset;
    if (localPreset == null || localPreset.isEmpty) return pending;
    if (_syncedConvPermissionPresets[cascadeId] == localPreset &&
        pending == null) {
      return null;
    }
    return _startConversationPermissionSync(cascadeId, localPreset);
  }

  Future<void> _startConversationPermissionSync(
    String cascadeId,
    String preset,
  ) {
    final future = _syncConversationPermissionPreset(cascadeId, preset);
    _pendingConvPermissionSync[cascadeId] = future;
    future.whenComplete(() {
      if (identical(_pendingConvPermissionSync[cascadeId], future)) {
        _pendingConvPermissionSync.remove(cascadeId);
      }
    });
    return future;
  }

  Future<void> _syncConversationPermissionPreset(
    String cascadeId,
    String preset,
  ) async {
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
      if (_session.disposed || context != _session.serverContext) return;
      // Standalone local/SSH language_server rejects per-conversation
      // permissionPreset when enable-conversation-scoped-permissions is off;
      // apply the preset via JetboxWriteState so Turbo actually takes effect.
      try {
        await _writePermissionPresetToJetbox(preset);
        if (!_session.disposed && context == _session.serverContext) {
          _syncedConvPermissionPresets[cascadeId] = preset;
        }
      } catch (fallbackError) {
        _reportCaught('PERMISSIONS_JETBOX_SYNC', fallbackError, null, 'DEBUG');
      }
    }
  }

  /// Synchronizes the user's selected permission preset (e.g. `Turbo`) when
  /// switching to an SSH remote host so a fresh remote `language_server` does
  /// not stay on its default approval policy while the UI displays `Turbo`.
  Future<void> syncPermissionsForRemoteHost() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    // Clear any chat-specific override from the previous host before syncing
    // so the first message on the new host inherits the host's global preset.
    final clearedLocalOverride = _state.localPermissionPreset != null;
    _state.localPermissionPreset = null;
    _pendingLocalRollback = null;
    _pendingConvPermissionSync.clear();
    _syncedConvPermissionPresets.clear();
    final remoteId = _session.activeRemoteId;
    if (remoteId == null || remoteId.isEmpty) {
      await refreshServerSettings();
      if (clearedLocalOverride && !_session.disposed) {
        _notify({ChangeSlice.mainConversation});
      }
      return;
    }
    final context = _session.serverContext;
    // Sync only the user's global preset so a chat-specific local override
    // (saveAsGlobal: false) never leaks into the SSH host's global settings.
    final desiredPreset = _globalPermissionPreset;
    try {
      Map<String, dynamic> ps = const {};
      var remotePreset = '';
      try {
        ps = await rpc('GetPermissionSettings');
        if (_session.disposed || context != _session.serverContext) return;
        _permissionSettingsRaw = ps;
        remotePreset = ps['globalPreset']?.toString() ?? '';
      } catch (e) {
        if (!_isUnsupportedPermissionRpcError(e)) rethrow;
      }
      if (desiredPreset.isNotEmpty &&
          desiredPreset != 'AGENT_PERMISSION_PRESET_UNSPECIFIED' &&
          remotePreset != desiredPreset) {
        try {
          await rpc('UpdatePermissionSettings', {'preset': desiredPreset});
        } catch (e) {
          if (!_isUnsupportedPermissionRpcError(e)) rethrow;
        }
        if (_session.disposed || context != _session.serverContext) return;
        _confirmedGlobalPermissionPreset = desiredPreset;
        _globalPermissionPreset = desiredPreset;
        _permissionSettingsRaw = {...ps, 'globalPreset': desiredPreset};
      } else if (remotePreset.isNotEmpty &&
          remotePreset != 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
        _confirmedGlobalPermissionPreset = remotePreset;
        _globalPermissionPreset = remotePreset;
      }
      // GetPermissionSettings/UpdatePermissionSettings route to cloudproxy on
      // language_server 2.x, so remotePreset matching desiredPreset only proves
      // cloud settings match — the SSH host's own jetbox_state_store can still
      // hold its default approval policy. Always sync JetboxWriteState on SSH.
      final jetboxPreset = _globalPermissionPreset;
      if (jetboxPreset.isNotEmpty &&
          jetboxPreset != 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
        try {
          await _writePermissionPresetToJetbox(jetboxPreset);
        } catch (e) {
          _reportCaught('PERMISSIONS_JETBOX_REMOTE_SYNC', e, null, 'DEBUG');
        }
        if (_session.disposed || context != _session.serverContext) return;
      }
      _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
    } catch (e) {
      _reportCaught('PERMISSIONS_REMOTE_SYNC', e, null, 'DEBUG');
    }
  }
}
