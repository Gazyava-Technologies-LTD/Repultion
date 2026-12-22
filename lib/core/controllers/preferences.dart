import 'dart:async';

import '../agy_ffi.dart';
import '../chat/state.dart';
import '../models.dart';
import '../session.dart';

class ServerPreferences {
  ServerPreferences({
    required this._session,
    required this._state,
    required this._notify,
    required this._reportCaught,
    required this.rpc,
    required this.updateClientSettings,
    required this.loadGeminiUserSettings,
    required this._refreshServerSettings,
    required this._refreshCloudEnvironments,
    required this._refreshSlashCommands,
  });

  final ServerSession _session;
  final ConversationState _state;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final RpcCall rpc;
  final void Function(ClientSettings) updateClientSettings;
  final Future<void> Function() loadGeminiUserSettings;
  final Future<void> Function() _refreshServerSettings;
  final Future<void> Function() _refreshCloudEnvironments;
  final Future<void> Function() _refreshSlashCommands;

  String _globalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';
  Map<String, dynamic> _permissionSettingsRaw = const {};
  RemoteControlInfo _remoteControlInfo = const RemoteControlInfo();
  String? _cloudUnavailableReason;

  String get globalPermissionPreset => _globalPermissionPreset;
  Map<String, dynamic> get permissionSettingsRaw => _permissionSettingsRaw;
  RemoteControlInfo get remoteControlInfo => _remoteControlInfo;
  String? get cloudUnavailableReason => _cloudUnavailableReason;
  String get effectivePermissionPreset =>
      _state.localPermissionPreset ?? _globalPermissionPreset;

  void resetProfile() {
    _globalPermissionPreset = 'AGENT_PERMISSION_PRESET_AUTO';
    _state.localPermissionPreset = null;
    _permissionSettingsRaw = const {};
    _remoteControlInfo = const RemoteControlInfo();
    _session.cloudEnvironments = const [];
    _cloudUnavailableReason = null;
  }

  void setPlannerMode(String mode) {
    if (mode != 'planning' && mode != 'fast') return;
    updateClientSettings(_session.settings.copyWith(plannerMode: mode));
    _notify({ChangeSlice.mainConversation});
  }

  void setExecutionMode(String mode) {
    if (mode != 'local' && mode != 'cloud') return;
    updateClientSettings(_session.settings.copyWith(executionMode: mode));
  }

  Future<void> setPermissionPreset(
    String preset, {
    bool saveAsGlobal = false,
  }) async {
    _state.localPermissionPreset = preset;
    if (saveAsGlobal) {
      _globalPermissionPreset = preset;
    }
    _notify({
      ChangeSlice.mainConversation,
      if (saveAsGlobal) ChangeSlice.settings,
    });
    if (saveAsGlobal && _session.serverStatus.isRunning) {
      final context = _session.serverContext;
      try {
        await rpc('UpdatePermissionSettings', {'preset': preset});
        if (_session.disposed || context != _session.serverContext) return;
        await _refreshServerSettings();
      } catch (e) {
        if (_session.disposed || context != _session.serverContext) return;
        _session.lastError = e.toString();
        _notify({});
      }
    }
  }

  void selectModel(ModelOption option) {
    final changed = _session.settings.selectedModel != option.id;
    updateClientSettings(_session.settings.copyWith(selectedModel: option.id));
    if (changed && _session.serverStatus.isRunning) {
      unawaited(_refreshSlashCommands());
    }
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
          .where((e) => e.capsuleId.isNotEmpty)
          .toList();
      _session.cloudEnvironments = list;
      _cloudUnavailableReason = list.isEmpty
          ? 'No active Cloud sandbox (Capsule) environments returned for this account.'
          : null;
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.cloudEnvironments = const [];
      final msg = e.toString().toLowerCase();
      if (msg.contains('unimplemented')) {
        _cloudUnavailableReason = 'Cloud sandboxes are not supported by standalone local language_server (local backend only).';
      } else {
        _cloudUnavailableReason = 'Cloud environments unavailable: $e';
      }
    }
    _notify({ChangeSlice.server});
  }

  Future<void> refreshServerSettings() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    unawaited(loadGeminiUserSettings());
    try {
      final ps = await rpc('GetPermissionSettings');
      if (_session.disposed || context != _session.serverContext) return;
      _permissionSettingsRaw = ps;
      final gp = _permissionSettingsRaw['globalPreset']?.toString() ?? '';
      if (gp.isNotEmpty && gp != 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
        _globalPermissionPreset = gp;
      }
    } catch (e) {
      _reportCaught('PERMISSIONS', e, null, 'DEBUG');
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
}
