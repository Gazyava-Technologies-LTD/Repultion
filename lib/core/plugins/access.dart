import 'dart:async';

import '../controllers/settings.dart';
import '../models.dart';
import '../services/desktop.dart';
import '../session.dart';
import 'responses.dart';

class PluginAccess {
  PluginAccess({
    required this._session,
    required this._rpc,
    required this._notify,
    required this._reportCaught,
    required this._desktop,
    required this._extensionRpc,
    required this._callRefreshMcpServers,
    required this._callPluginAuthProvidersFor,
    required this._callRefreshPluginAuthProviders,
    required this._callPluginPermissionGrantsFor,
    required this._callRefreshPluginPermissionGrants,
  });

  final ServerSession _session;
  final RpcCall _rpc;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final DesktopService _desktop;
  final ExtensionRpc _extensionRpc;
  final Future<void> Function() _callRefreshMcpServers;
  final List<PluginAuthProviderInfo> Function(String)
  _callPluginAuthProvidersFor;
  final Future<List<PluginAuthProviderInfo>> Function(String)
  _callRefreshPluginAuthProviders;
  final List<PluginPermissionGrantInfo> Function(String)
  _callPluginPermissionGrantsFor;
  final Future<List<PluginPermissionGrantInfo>> Function(String)
  _callRefreshPluginPermissionGrants;

  final Map<String, List<PluginAuthProviderInfo>> _pluginAuthProviders = {};

  final Map<String, List<PluginPermissionGrantInfo>> _pluginPermissionGrants =
      {};

  final Map<String, int> _authProviderSeq = {};
  final Map<String, int> _permissionGrantSeq = {};
  final Map<String, Timer> _authPollTimers = {};

  List<PluginAuthProviderInfo> pluginAuthProvidersFor(String pluginName) =>
      _pluginAuthProviders[pluginName] ?? const [];

  List<PluginPermissionGrantInfo> pluginPermissionGrantsFor(
    String pluginName,
  ) => _pluginPermissionGrants[pluginName] ?? const [];

  Future<List<PluginAuthProviderInfo>> refreshPluginAuthProviders(
    String pluginName,
  ) async {
    final context = _session.serverContext;
    final seq = (_authProviderSeq[pluginName] ?? 0) + 1;
    _authProviderSeq[pluginName] = seq;
    final parsed = PluginKey.parse(pluginName);
    try {
      final resp = await _extensionRpc('ListPluginAuthProviders', {
        'plugin': parsed.dirName,
        if (parsed.scope.isNotEmpty) 'scope': parsed.scope,
        'syncRemoteSignIns': true,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          seq != _authProviderSeq[pluginName] ||
          resp == null) {
        return _callPluginAuthProvidersFor(pluginName);
      }
      checkExtensionResponse(resp, 'Could not list plugin auth providers.');
      final providers = rpcItems(
        resp['providers'] ?? resp['authProviders'],
        PluginAuthProviderInfo.fromJson,
      );
      _pluginAuthProviders[pluginName] = providers;
      _notify({ChangeSlice.extensions});
      return providers;
    } catch (e) {
      _reportCaught('PLUGIN_AUTH', e, null, 'DEBUG');
      return _callPluginAuthProvidersFor(pluginName);
    }
  }

  void cancelAuthPollTimers() {
    for (final timer in _authPollTimers.values) {
      timer.cancel();
    }
    _authPollTimers.clear();
  }

  void _syncAuthPendingPoll(
    String pluginName,
    int context,
    List<PluginAuthProviderInfo> providers,
  ) {
    _authPollTimers.remove(pluginName)?.cancel();
    if (_session.disposed ||
        context != _session.serverContext ||
        !_session.serverStatus.isRunning ||
        !providers.any((provider) => provider.signInPending)) {
      return;
    }

    const maxAttempts = 10;
    var refreshing = false;
    void poll(Timer timer) {
      void stop() {
        timer.cancel();
        if (identical(_authPollTimers[pluginName], timer)) {
          _authPollTimers.remove(pluginName);
        }
      }

      if (_session.disposed ||
          context != _session.serverContext ||
          !_session.serverStatus.isRunning ||
          timer.tick > maxAttempts) {
        stop();
        return;
      }
      if (timer.tick == maxAttempts) stop();
      if (refreshing) return;
      refreshing = true;
      unawaited(() async {
        try {
          final current = await _callRefreshPluginAuthProviders(pluginName);
          if (!current.any((provider) => provider.signInPending)) stop();
        } catch (e) {
          _reportCaught('PLUGIN_AUTH', e, null, 'DEBUG');
        } finally {
          refreshing = false;
        }
      }());
    }

    _authPollTimers[pluginName] = Timer.periodic(
      const Duration(seconds: 3),
      poll,
    );
  }

  Future<String?> startPluginAuthSignIn({
    required String plugin,
    required String provider,
    String? accountId,
    bool addAccount = false,
  }) async {
    if (_session.disposed) return null;
    if (!_session.serverStatus.isRunning) {
      _desktop.setInAppNotice(
        'Connect to language_server to sign in to plugins.',
      );
      return null;
    }
    final context = _session.serverContext;
    final parsed = PluginKey.parse(plugin);
    try {
      final resp = pluginRpcResponse(
        await _rpc('StartPluginAuthSignIn', {
          'plugin': parsed.dirName,
          if (parsed.scope.isNotEmpty) 'scope': parsed.scope,
          'provider': provider,
          'accountId': ?accountId,
          if (addAccount) 'addAccount': true,
        }),
      );
      if (_session.disposed || context != _session.serverContext) return null;
      checkExtensionResponse(resp, 'Could not start plugin sign-in.');
      final url = resp['authUrl']?.toString().trim() ?? '';
      if (url.isNotEmpty) {
        await _desktop.launchExternalUrl(url);
        if (_session.disposed || context != _session.serverContext) return null;
      }
      final providers = await _callRefreshPluginAuthProviders(plugin);
      if (_session.disposed || context != _session.serverContext) return null;
      _syncAuthPendingPoll(plugin, context, providers);
      return url.isEmpty ? null : url;
    } catch (e) {
      final error = SettingsController.sanitizeConfigError(e);
      _reportCaught('PLUGIN_AUTH', error);
      if (_session.disposed || context != _session.serverContext) return null;
      _session.lastError = 'Failed to start sign-in for $provider: $error';
      _notify({ChangeSlice.extensions}, shellVisible: true);
      return null;
    }
  }

  Future<bool> signInPluginAuthWithSecret({
    required String plugin,
    required String provider,
    required String secret,
    String? accountId,
    bool addAccount = false,
  }) async {
    if (_session.disposed) return false;
    if (!_session.serverStatus.isRunning) {
      _desktop.setInAppNotice(
        'Connect to language_server to sign in to plugins.',
      );
      return false;
    }
    final context = _session.serverContext;
    final parsed = PluginKey.parse(plugin);
    try {
      final resp = pluginRpcResponse(
        await _rpc('SignInPluginAuthProvider', {
          'plugin': parsed.dirName,
          if (parsed.scope.isNotEmpty) 'scope': parsed.scope,
          'provider': provider,
          'secret': secret,
          'accountId': ?accountId,
          if (addAccount) 'addAccount': true,
        }),
      );
      if (_session.disposed || context != _session.serverContext) return false;
      checkExtensionResponse(resp, 'Could not sign in to plugin.');
      await Future.wait([
        _callRefreshPluginAuthProviders(plugin),
        _callRefreshMcpServers(),
      ]);
      return !_session.disposed &&
          context == _session.serverContext &&
          resp['connected'] == true;
    } catch (e) {
      final message = 'SignInPluginAuthProvider failed (${e.runtimeType})';
      _reportCaught('PLUGIN_AUTH', message);
      if (_session.disposed || context != _session.serverContext) return false;
      _session.lastError = 'Failed to sign in to $provider (${e.runtimeType}).';
      _notify({ChangeSlice.extensions}, shellVisible: true);
      return false;
    }
  }

  Future<bool> signOutPluginAuthProvider({
    required String plugin,
    required String provider,
    required String accountId,
  }) => _updatePluginAuthAccount(
    'SignOutPluginAuthProvider',
    plugin,
    provider,
    accountId,
  );

  Future<bool> setDefaultPluginAuthAccount({
    required String plugin,
    required String provider,
    required String accountId,
  }) => _updatePluginAuthAccount(
    'SetDefaultPluginAuthAccount',
    plugin,
    provider,
    accountId,
  );

  Future<bool> setPluginAuthAccountLabel({
    required String plugin,
    required String provider,
    required String accountId,
    required String label,
  }) => _updatePluginAuthAccount(
    'SetPluginAuthAccountLabel',
    plugin,
    provider,
    accountId,
    label: label,
  );

  Future<bool> _updatePluginAuthAccount(
    String method,
    String plugin,
    String provider,
    String accountId, {
    String? label,
  }) async {
    if (_session.disposed) return false;
    if (!_session.serverStatus.isRunning) {
      _desktop.setInAppNotice(
        'Connect to language_server to manage plugin accounts.',
      );
      return false;
    }
    final context = _session.serverContext;
    final parsed = PluginKey.parse(plugin);
    try {
      final resp = pluginRpcResponse(
        await _rpc(method, {
          'plugin': parsed.dirName,
          if (parsed.scope.isNotEmpty) 'scope': parsed.scope,
          'provider': provider,
          'accountId': accountId,
          'label': ?label,
        }),
      );
      if (_session.disposed || context != _session.serverContext) return false;
      checkExtensionResponse(resp, 'Plugin account update failed.');
      await _callRefreshPluginAuthProviders(plugin);
      return !_session.disposed && context == _session.serverContext;
    } catch (e) {
      final error = SettingsController.sanitizeConfigError(e);
      _reportCaught(method, error);
      if (_session.disposed || context != _session.serverContext) return false;
      _session.lastError = 'Failed to update $provider account: $error';
      _notify({ChangeSlice.extensions}, shellVisible: true);
      return false;
    }
  }

  Future<List<PluginPermissionGrantInfo>> refreshPluginPermissionGrants(
    String pluginName,
  ) async {
    final context = _session.serverContext;
    final seq = (_permissionGrantSeq[pluginName] ?? 0) + 1;
    _permissionGrantSeq[pluginName] = seq;
    final parsed = PluginKey.parse(pluginName);
    try {
      final resp = await _extensionRpc('ListPluginPermissionGrants', {
        'plugin': parsed.dirName,
        if (parsed.scope.isNotEmpty) 'scope': parsed.scope,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          seq != _permissionGrantSeq[pluginName] ||
          resp == null) {
        return _callPluginPermissionGrantsFor(pluginName);
      }
      checkExtensionResponse(resp, 'Could not list plugin permission grants.');
      final grants = rpcItems(
        resp['grants'],
        PluginPermissionGrantInfo.fromJson,
      );
      _pluginPermissionGrants[pluginName] = grants;
      _notify({ChangeSlice.extensions});
      return grants;
    } catch (e) {
      _reportCaught('PLUGIN_PERMISSIONS', e, null, 'DEBUG');
      return _callPluginPermissionGrantsFor(pluginName);
    }
  }

  String _grantRefreshKey(PluginPermissionGrantInfo grant) {
    final fallback = grant.plugin.isNotEmpty ? grant.plugin : grant.pluginId;
    for (final entry in _pluginPermissionGrants.entries) {
      if (entry.value.any((g) => identical(g, grant))) {
        return entry.key;
      }
    }
    bool sameGrant(PluginPermissionGrantInfo g) =>
        g.grant == grant.grant &&
        g.scope == grant.scope &&
        g.projectId == grant.projectId &&
        g.plugin == grant.plugin &&
        g.pluginId == grant.pluginId;
    if (fallback.isNotEmpty &&
        (_pluginPermissionGrants[fallback]?.any(sameGrant) ?? false)) {
      return fallback;
    }
    for (final entry in _pluginPermissionGrants.entries) {
      if (entry.value.any(sameGrant)) {
        return entry.key;
      }
    }
    return fallback;
  }

  Future<bool> revokePluginPermissionGrant(
    PluginPermissionGrantInfo grant,
  ) async {
    if (_session.disposed) return false;
    if (!_session.serverStatus.isRunning) {
      _desktop.setInAppNotice(
        'Connect to language_server to revoke permissions.',
      );
      return false;
    }
    final context = _session.serverContext;
    try {
      final resp = pluginRpcResponse(
        await _rpc('RevokePluginPermissionGrant', {
          'grant': grant.grant,
          'scope': grant.scope,
          if (grant.plugin.isNotEmpty) 'plugin': grant.plugin,
          if (grant.pluginId.isNotEmpty) 'pluginId': grant.pluginId,
          if (grant.projectId.isNotEmpty) 'projectId': grant.projectId,
        }),
      );
      if (_session.disposed || context != _session.serverContext) return false;
      checkExtensionResponse(resp, 'Could not revoke grant.');
      final refreshKey = _grantRefreshKey(grant);
      if (refreshKey.isNotEmpty) {
        await _callRefreshPluginPermissionGrants(refreshKey);
      }
      return !_session.disposed && context == _session.serverContext;
    } catch (e) {
      final error = SettingsController.sanitizeConfigError(e);
      _reportCaught('PLUGIN_PERMISSIONS', error);
      if (_session.disposed || context != _session.serverContext) return false;
      _session.lastError = 'Failed to revoke permission: $error';
      _notify({ChangeSlice.extensions}, shellVisible: true);
      return false;
    }
  }

  void clearSession() {
    _pluginAuthProviders.clear();
    _pluginPermissionGrants.clear();
    _authProviderSeq.clear();
    _permissionGrantSeq.clear();
    cancelAuthPollTimers();
  }
}
