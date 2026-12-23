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
  });

  final ServerSession _session;
  final RpcCall _rpc;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final DesktopService _desktop;
  final ExtensionRpc _extensionRpc;
  final Future<void> Function() _callRefreshMcpServers;
  final PluginItem? Function(McpServerItem) _findPluginForMcpServer;

  List<McpServerItem> _mcpServers = const [];
  final Set<String> _togglingServers = {};
  int _mcpRefreshSeq = 0;
  bool _mcpLoading = false;

  List<McpServerItem> get mcpServers => _mcpServers;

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

  Future<void> reloadMcpServers() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await _rpc('RefreshMcpServers');
      if (_session.disposed || context != _session.serverContext) return;
      await _callRefreshMcpServers();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> startMcpOAuthSignIn(McpServerItem server) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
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
      _notify({});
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
      final removed = _togglingServers.remove(serverName);
      if (removed && !_session.disposed && context == _session.serverContext) {
        _notify({ChangeSlice.extensions});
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
    _togglingServers.clear();
    _mcpLoading = false;
  }
}
