import 'dart:async';

import '../models.dart';
import '../services/desktop.dart';
import '../session.dart';
import 'responses.dart';

class PluginMcp {
  PluginMcp({
    required this._session,
    required this._rpc,
    required this._notify,
    required this._reportCaught,
    required this._desktop,
    required this._extensionRpc,
    required this._callRefreshMcpServers,
    required this._findPluginForMcpServer,
    required this._findPluginByKey,
    required this._callPluginAuthProvidersFor,
    required this._callRefreshPluginAuthProviders,
    required this._callStartPluginAuthSignIn,
  });

  final ServerSession _session;
  final RpcCall _rpc;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final DesktopService _desktop;
  final ExtensionRpc _extensionRpc;
  final Future<void> Function() _callRefreshMcpServers;
  final PluginItem? Function(McpServerItem) _findPluginForMcpServer;
  final PluginItem? Function(String) _findPluginByKey;
  final List<PluginAuthProviderInfo> Function(String)
  _callPluginAuthProvidersFor;
  final Future<List<PluginAuthProviderInfo>> Function(String)
  _callRefreshPluginAuthProviders;
  final Future<String?> Function({
    required String plugin,
    required String provider,
    String? accountId,
    bool addAccount,
  })
  _callStartPluginAuthSignIn;

  List<McpServerItem> _mcpServers = const [];
  final Map<String, List<McpResourceItem>> _resourcesByServer = {};
  final Set<String> _togglingServers = {};
  final Set<String> _reloadingServers = {};
  final Set<String> _signingInServers = {};
  int _mcpRefreshSeq = 0;
  bool _mcpLoading = false;

  List<McpServerItem> get mcpServers => _mcpServers;

  List<McpResourceItem> mcpResourcesFor(String serverName) =>
      _resourcesByServer[serverName] ?? const [];

  Future<List<McpResourceItem>> listMcpResources({
    String? serverName,
    String query = '',
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) {
      return const [];
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc('ListMcpResources', {
        if (serverName != null && serverName.isNotEmpty)
          'serverName': serverName,
        if (query.isNotEmpty) 'query': query,
      });
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final raw = resp['resources'] as List<dynamic>? ?? const [];
      final items = List<McpResourceItem>.unmodifiable(
        raw.whereType<Map<String, dynamic>>().map(McpResourceItem.fromJson),
      );
      if (serverName != null && serverName.isNotEmpty) {
        _resourcesByServer[serverName] = items;
        _notify({ChangeSlice.extensions});
      }
      return items;
    } catch (e) {
      _reportCaught('MCP_RESOURCES', e, null, 'DEBUG');
      return const [];
    }
  }

  Future<McpPromptResult?> getMcpPrompt({
    required String serverName,
    required String name,
    Map<String, String> arguments = const {},
  }) async {
    if (_session.disposed ||
        serverName.isEmpty ||
        name.isEmpty ||
        !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('GetMcpPrompt', {
        'serverName': serverName,
        'name': name,
        'arguments': arguments,
      });
      return McpPromptResult.fromJson(resp);
    } catch (e) {
      _reportCaught('MCP_PROMPT', e, null, 'DEBUG');
      return null;
    }
  }

  bool get mcpLoading =>
      _mcpLoading &&
      (_session.serverStatus.isStarting || _session.serverStatus.isRunning);

  List<McpServerItem> get mcpServersNeedingAuth =>
      _mcpServers.where((m) => m.needsAuth).toList();

  McpServerItem _serverOrStub(String serverName) =>
      _mcpServers.where((m) => m.name == serverName).firstOrNull ??
      McpServerItem(name: serverName, status: '');

  bool _isPluginServer(McpServerItem server) =>
      server.pluginName.isNotEmpty || _findPluginForMcpServer(server) != null;

  bool isPluginMcpServer(String serverName) =>
      _isPluginServer(_serverOrStub(serverName));

  bool isMcpServerToggling(String serverName) =>
      _togglingServers.contains(serverName);

  bool isMcpServerReloading(String serverName) =>
      _reloadingServers.contains(serverName.trim());

  bool get isReloadingAllMcpServers => _reloadingServers.contains('');

  bool isMcpServerSigningIn(String serverName) =>
      _signingInServers.contains(serverName);

  List<McpServerItem> get userMcpServers =>
      _mcpServers.where((m) => !_isPluginServer(m)).toList();

  List<McpServerItem> get pluginMcpServers =>
      _mcpServers.where(_isPluginServer).toList();

  Future<void> refreshMcpServers() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final request = ++_mcpRefreshSeq;
    try {
      final resp = await _rpc('GetMcpServerStates');
      if (_session.disposed ||
          context != _session.serverContext ||
          request != _mcpRefreshSeq) {
        return;
      }
      final states = resp['states'] as List<dynamic>? ?? const [];
      _mcpServers = states
          .whereType<Map<String, dynamic>>()
          .map(McpServerItem.fromJson)
          .toList();
      _mcpLoading = false;
      _notify({ChangeSlice.extensions});
    } catch (e) {
      _reportCaught('MCP', e);
      if (!_session.disposed &&
          context == _session.serverContext &&
          request == _mcpRefreshSeq) {
        _mcpLoading = false;
        _notify({ChangeSlice.extensions});
      }
    }
  }

  Future<void> reloadMcpServers({String? serverName}) async {
    if (!_session.serverStatus.isRunning) return;
    final target = serverName?.trim() ?? '';
    final context = _session.serverContext;
    if (!_reloadingServers.add(target)) return;
    _notify({ChangeSlice.extensions});
    try {
      if (target.isNotEmpty) {
        await _rpc('RefreshMcpServers', {'serverName': target});
      } else {
        await _rpc('RefreshMcpServers');
      }
      if (_session.disposed || context != _session.serverContext) return;
      await _callRefreshMcpServers();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({ChangeSlice.extensions}, shellVisible: true);
    } finally {
      if (context == _session.serverContext) {
        final removed = _reloadingServers.remove(target);
        if (removed && !_session.disposed) {
          _notify({ChangeSlice.extensions});
        }
      }
    }
  }

  Future<void> _startPluginBackedMcpSignIn(
    McpServerItem server,
    int context,
  ) async {
    final owner =
        _findPluginForMcpServer(server) ??
        (server.pluginName.contains(':')
            ? _findPluginByKey(server.pluginName)
            : null);
    if (owner == null) {
      _desktop.setInAppNotice(
        'Sign in to the owning plugin in the Plugins tab to authenticate "${server.name}".',
      );
      return;
    }
    final entry =
        owner.mcpServers
            .where((m) => m.serverName.isNotEmpty && m.serverName == server.name)
            .firstOrNull ??
        owner.mcpServers
            .where(
              (m) =>
                  m.originalServerName.isNotEmpty &&
                  (server.name == m.originalServerName ||
                      (owner.name.isNotEmpty &&
                          server.name ==
                              '${owner.name}_${m.originalServerName}') ||
                      (owner.effectiveDirName.isNotEmpty &&
                          server.name ==
                              '${owner.effectiveDirName}_${m.originalServerName}') ||
                      (owner.id.isNotEmpty &&
                          server.name ==
                              '${owner.id}_${m.originalServerName}')),
            )
            .firstOrNull;
    var provider = entry?.pluginAuthProvider.trim() ?? '';
    final ownerKey = owner.pluginKey.encode();
    var providers = _callPluginAuthProvidersFor(ownerKey);
    if (providers.isEmpty) {
      providers = await _callRefreshPluginAuthProviders(ownerKey);
      if (_session.disposed || context != _session.serverContext) return;
    }
    PluginAuthProviderInfo? picked;
    if (provider.isNotEmpty) {
      picked = providers.where((p) => p.provider == provider).firstOrNull;
    } else {
      picked =
          providers.where((p) => p.needsAuth).firstOrNull ??
          providers.where((p) => !p.connected).firstOrNull ??
          providers.firstOrNull;
      provider = picked?.provider.trim() ?? '';
    }
    if (provider.isEmpty) {
      _desktop.setInAppNotice(
        'Open "${owner.effectiveDisplayName}" in the Plugins tab to sign in.',
      );
      return;
    }
    if (picked != null && picked.isApiKeyOrSecret) {
      _desktop.setInAppNotice(
        'Open "${owner.effectiveDisplayName}" in the Plugins tab to enter credentials for "${picked.provider}".',
      );
      return;
    }
    final reauthAccount = picked?.accounts
        .where((a) => a.needsAuth && a.accountId.trim().isNotEmpty)
        .firstOrNull;
    await _callStartPluginAuthSignIn(
      plugin: ownerKey,
      provider: provider,
      accountId: reauthAccount?.accountId.trim(),
    );
  }

  Future<void> startMcpOAuthSignIn(McpServerItem server) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    if (!_signingInServers.add(server.name)) return;
    _notify({ChangeSlice.extensions});
    try {
      if (server.needsPluginSignIn) {
        await _startPluginBackedMcpSignIn(server, context);
        return;
      }
      if (server.authUrl.isNotEmpty) {
        await _desktop.launchExternalUrl(server.authUrl);
        return;
      }
      final resp = await _rpc('StartMcpOAuthSignIn', {
        'serverName': server.name,
      });
      if (_session.disposed || context != _session.serverContext) return;
      final url = (resp['authUrl'] ?? resp['url'] ?? '').toString().trim();
      if (url.isNotEmpty) {
        await _desktop.launchExternalUrl(url);
        if (_session.disposed || context != _session.serverContext) return;
      }
      await _callRefreshMcpServers();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({ChangeSlice.extensions}, shellVisible: true);
    } finally {
      if (context == _session.serverContext) {
        final removed = _signingInServers.remove(server.name);
        if (removed && !_session.disposed) {
          _notify({ChangeSlice.extensions});
        }
      }
    }
  }

  Future<bool> completeMcpOAuth(
    String serverName,
    String authorizationCode,
  ) async {
    final name = serverName.trim();
    final code = authorizationCode.trim();
    if (name.isEmpty || code.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    final context = _session.serverContext;
    try {
      await _rpc('CompleteMcpOAuth', {
        'serverName': name,
        'authorizationCode': code,
      });
      if (_session.disposed || context != _session.serverContext) return false;
      await _callRefreshMcpServers();
      return true;
    } catch (e) {
      _reportCaught('MCP_OAUTH_COMPLETE', e);
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = e.toString();
        _notify({ChangeSlice.extensions}, shellVisible: true);
      }
      return false;
    }
  }

  Future<bool> disconnectMcpOAuth(String serverName, {String? account}) async {
    final name = serverName.trim();
    if (name.isEmpty || !_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    final trimmedAccount = account?.trim();
    try {
      await _rpc('DisconnectMcpOAuth', {
        'serverName': name,
        if (trimmedAccount != null && trimmedAccount.isNotEmpty)
          'account': trimmedAccount,
      });
      if (_session.disposed || context != _session.serverContext) return false;
      await _callRefreshMcpServers();
      return true;
    } catch (e) {
      _reportCaught('MCP_OAUTH_DISCONNECT', e);
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = e.toString();
        _notify({ChangeSlice.extensions}, shellVisible: true);
      }
      return false;
    }
  }

  Future<void> toggleMcpServer(String serverName, bool enable) async {
    if (!_session.serverStatus.isRunning) return;
    final server = _serverOrStub(serverName);
    final owner = _findPluginForMcpServer(server);
    if (owner != null || server.pluginName.isNotEmpty) {
      _desktop.setInAppNotice(
        owner != null
            ? 'MCP server "$serverName" is managed by plugin "${owner.effectiveDisplayName}". Enable or disable the plugin instead.'
            : 'MCP server "$serverName" is managed by a plugin and cannot be toggled individually.',
      );
      return;
    }
    final context = _session.serverContext;
    if (!_togglingServers.add(serverName)) return;
    _notify({ChangeSlice.extensions});
    try {
      await _rpc('ToggleMcpServer', {
        'serverName': serverName,
        'enable': enable,
      });
      if (_session.disposed || context != _session.serverContext) return;
      await _callRefreshMcpServers();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      final lower = e.toString().toLowerCase();
      if (lower.contains('not found in config')) {
        _desktop.setInAppNotice(
          'MCP server "$serverName" is not in user mcp_config.json. If it belongs to a plugin, manage it from the Plugins tab.',
        );
      } else {
        _session.lastError = e.toString();
      }
      _notify({ChangeSlice.extensions}, shellVisible: true);
    } finally {
      if (context == _session.serverContext) {
        final removed = _togglingServers.remove(serverName);
        if (removed && !_session.disposed) {
          _notify({ChangeSlice.extensions});
        }
      }
    }
  }

  Future<({String html, String mimeType, String metaJson})?>
  fetchMcpAppResource(String serverName, String uri) async {
    final context = _session.serverContext;
    final resp = await _extensionRpc('GetMcpAppResource', {
      'serverName': serverName,
      'uri': uri,
    });
    if (_session.disposed ||
        context != _session.serverContext ||
        resp == null) {
      return null;
    }
    return (
      html: resp['html']?.toString() ?? '',
      mimeType: resp['mimeType']?.toString() ?? '',
      metaJson: resp['metaJson']?.toString() ?? '',
    );
  }

  Future<Map<String, dynamic>?> launchMcpApp(
    String serverName,
    String toolName, {
    String argumentsJson = '{}',
    String? cascadeId,
  }) => _extensionRpc('LaunchMcpApp', {
    'serverName': serverName,
    'toolName': toolName,
    'argumentsJson': argumentsJson,
    'cascadeId': ?cascadeId,
  });

  Future<Map<String, dynamic>?> callMcpAppTool(
    String serverName,
    String toolName,
    String argumentsJson, {
    String? appResourceUri,
    String? cascadeId,
  }) => _extensionRpc('CallMcpAppTool', {
    'serverName': serverName,
    'toolName': toolName,
    'argumentsJson': argumentsJson,
    'appResourceUri': ?appResourceUri,
    'cascadeId': ?cascadeId,
  });

  void applyStates(Map<String, dynamic> payload, Set<ChangeSlice> slices) {
    final states = payload['states'] as List<dynamic>?;
    if (states != null) {
      _mcpRefreshSeq++;
      _mcpServers = states
          .whereType<Map<String, dynamic>>()
          .map(McpServerItem.fromJson)
          .toList();
      _mcpLoading = false;
      slices.add(ChangeSlice.extensions);
    }
  }

  void markLoading() {
    _mcpLoading = true;
  }

  void reset() {
    _mcpRefreshSeq++;
    _mcpServers = const [];
    _resourcesByServer.clear();
    _togglingServers.clear();
    _reloadingServers.clear();
    _signingInServers.clear();
    _mcpLoading = false;
  }
}
