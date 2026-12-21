import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../agy_ffi.dart';
import '../models.dart';
import '../services/desktop.dart';
import '../session.dart';
import 'settings.dart';

class PluginController {
  PluginController({
    required this._session,
    required this._rpc,
    required this._notify,
    required this._reportCaught,
    required this._callRefreshMcpServers,
    required this._desktop,
    required this._watch,
    required this._readActivePluginTheme,
    required this._callSetActivePluginTheme,
    required this._settings,
    required this._callRefreshPlugins,
    required this._callRefreshCustomizations,
    required this._callRefreshTriggersAndSidecars,
    required this._refreshSlashCommands,
    required this._callRefreshPluginUpdates,
    required this._callInstalledPluginForCatalogId,
    required this._callPluginAuthProvidersFor,
    required this._callRefreshPluginAuthProviders,
    required this._callPluginPermissionGrantsFor,
    required this._callRefreshPluginPermissionGrants,
    required this._updateClientSettings,
  });

  final ServerSession _session;
  final RpcCall _rpc;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final Future<void> Function() _callRefreshMcpServers;
  final DesktopService _desktop;
  final void Function(String, String, String, Map<String, dynamic>) _watch;
  final PluginThemeInfo? Function() _readActivePluginTheme;
  final Future<void> Function(String?) _callSetActivePluginTheme;
  final SettingsController _settings;
  final Future<void> Function() _callRefreshPlugins;
  final Future<void> Function() _callRefreshCustomizations;
  final Future<void> Function() _callRefreshTriggersAndSidecars;
  final Future<void> Function() _refreshSlashCommands;
  final Future<void> Function() _callRefreshPluginUpdates;
  final PluginItem? Function(String) _callInstalledPluginForCatalogId;
  final List<PluginAuthProviderInfo> Function(String)
  _callPluginAuthProvidersFor;
  final Future<List<PluginAuthProviderInfo>> Function(String)
  _callRefreshPluginAuthProviders;
  final List<PluginPermissionGrantInfo> Function(String)
  _callPluginPermissionGrantsFor;
  final Future<List<PluginPermissionGrantInfo>> Function(String)
  _callRefreshPluginPermissionGrants;
  final void Function(ClientSettings) _updateClientSettings;
  List<McpServerItem> _mcpServers = const [];
  List<CustomizationItem> _skills = const [];
  List<CustomizationItem> _rules = const [];
  List<CustomizationItem> _workflows = const [];

  CustomizationTokenBase _customizationTokenBase =
      const CustomizationTokenBase();

  List<PluginItem> _plugins = const [];
  List<Map<String, dynamic>> _triggers = const [];
  List<Map<String, dynamic>> _sidecars = const [];
  List<SidecarStatusItem> _sidecarItems = const [];
  List<MarketplaceFeaturedCard> _marketplaceFeaturedCards = const [];
  List<MarketplaceItem> _marketplaceItems = const [];
  List<MarketplaceShelfGroup> _marketplaceShelves = const [];
  List<MarketplaceBundleInfo> _marketplaceBundles = const [];
  bool _marketplaceLoading = false;
  String? _marketplaceError;
  int _marketplaceRequestSeq = 0;

  ({String query, String groupId, String sort})? _marketplaceRequest;

  int _pluginRefreshSeq = 0;
  int _sidecarRefreshSeq = 0;
  int _pluginUpdatesRequestSeq = 0;
  List<MarketplacePluginUpdateInfo> _pluginUpdates = const [];
  final Set<String> _installingCatalogIds = {};

  final LinkedHashMap<
    String,
    ({MarketplaceItem? item, PluginItem? previewPlugin})
  >
  marketplaceItemCache = LinkedHashMap();

  final Map<String, List<PluginAuthProviderInfo>> _pluginAuthProviders = {};

  final Map<String, List<PluginPermissionGrantInfo>> _pluginPermissionGrants =
      {};

  final Map<String, int> _authProviderSeq = {};
  final Map<String, int> _permissionGrantSeq = {};
  final Map<String, Timer> _authPollTimers = {};
  List<McpServerItem> get mcpServers => _mcpServers;

  List<McpServerItem> get mcpServersNeedingAuth =>
      _mcpServers.where((m) => m.needsAuth).toList();

  List<CustomizationItem> get skills => _skills;
  List<CustomizationItem> get rules => _rules;
  List<CustomizationItem> get workflows => _workflows;

  CustomizationTokenBase get customizationTokenBase => _customizationTokenBase;

  List<PluginItem> get plugins => _plugins;
  List<Map<String, dynamic>> get triggers => _triggers;
  List<Map<String, dynamic>> get sidecars => _sidecars;
  List<SidecarStatusItem> get sidecarItems => _sidecarItems;

  List<MarketplaceFeaturedCard> get marketplaceFeaturedCards =>
      _marketplaceFeaturedCards;

  List<MarketplaceItem> get marketplaceItems => _marketplaceItems;
  List<MarketplaceShelfGroup> get marketplaceShelves => _marketplaceShelves;
  List<MarketplaceBundleInfo> get marketplaceBundles => _marketplaceBundles;

  bool get marketplaceLoading => _marketplaceLoading;

  String? get marketplaceError => _marketplaceError;
  List<MarketplacePluginUpdateInfo> get pluginUpdates => _pluginUpdates;

  Set<String> get installingCatalogIds =>
      Set.unmodifiable(_installingCatalogIds);

  bool isInstallingCatalogId(String catalogId) =>
      _installingCatalogIds.contains(catalogId.trim().toLowerCase());

  List<PluginAuthProviderInfo> pluginAuthProvidersFor(String pluginName) =>
      _pluginAuthProviders[pluginName] ?? const [];

  List<PluginPermissionGrantInfo> pluginPermissionGrantsFor(
    String pluginName,
  ) => _pluginPermissionGrants[pluginName] ?? const [];

  Future<void> refreshMcpServers() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GetMcpServerStates');
      if (_session.disposed || context != _session.serverContext) return;
      final states = resp['states'] as List<dynamic>? ?? const [];
      _mcpServers = states
          .whereType<Map<String, dynamic>>()
          .map(McpServerItem.fromJson)
          .toList();
      _notify({ChangeSlice.extensions});
    } catch (e) {
      _reportCaught('MCP', e);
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
    final context = _session.serverContext;
    try {
      await _rpc('ToggleMcpServer', {
        'serverName': serverName,
        'enable': enable,
      });
      if (_session.disposed || context != _session.serverContext) return;
      await _callRefreshMcpServers();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> refreshCustomizations() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final sResp = await _rpc('GetAllSkills');
      if (_session.disposed || context != _session.serverContext) return;
      _skills = (sResp['skills'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map((e) => CustomizationItem.fromWorkflowSpec('skill', e))
          .toList();
    } catch (e) {
      _reportCaught('CUSTOMIZATIONS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    try {
      final rResp = await _rpc('GetAllRules');
      if (_session.disposed || context != _session.serverContext) return;
      _rules = (rResp['memories'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(CustomizationItem.fromRule)
          .toList();
    } catch (e) {
      _reportCaught('CUSTOMIZATIONS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    try {
      final wResp = await _rpc('GetAllWorkflows');
      if (_session.disposed || context != _session.serverContext) return;
      _workflows = (wResp['workflows'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map((e) => CustomizationItem.fromWorkflowSpec('workflow', e))
          .toList();
    } catch (e) {
      _reportCaught('CUSTOMIZATIONS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    try {
      final tResp = await _rpc('GetTokenBase', const <String, dynamic>{});
      if (_session.disposed || context != _session.serverContext) return;
      _customizationTokenBase = CustomizationTokenBase.fromJson(tResp);
    } catch (e) {
      _reportCaught('CUSTOMIZATIONS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    _notify({ChangeSlice.extensions});
  }

  static List<T> rpcItems<T>(
    Object? value,
    T Function(Map<String, dynamic>) fromJson,
  ) => List.unmodifiable(
    (value is List ? value : const []).whereType<Map>().map(
      (item) => fromJson(item.cast<String, dynamic>()),
    ),
  );

  static Map<String, dynamic> _rpcResponse(Map<String, dynamic> response) =>
      response['response'] is Map
      ? (response['response'] as Map).cast<String, dynamic>()
      : response;

  static void _checkExtensionResponse(
    Map<String, dynamic> response,
    String failureMessage,
  ) {
    if (response['success'] == false) {
      final message = response['message']?.toString() ?? '';
      throw StateError(message.isEmpty ? failureMessage : message);
    }
  }

  List<String> get _activePluginWorkspaceUris {
    final workspace = _session.settings.activeWorkspaceUri?.trim() ?? '';
    return workspace.isNotEmpty ? [workspace] : const [];
  }

  void watchPlugins() {
    _watch('plugins', kLanguageServerService, 'SubscribeToPlugins', {
      'workspaceUris': _activePluginWorkspaceUris,
    });
  }

  void _replacePlugins(List<PluginItem> plugins, Set<ChangeSlice> slices) {
    final previousTheme = _readActivePluginTheme();
    _pluginRefreshSeq++;
    _plugins = plugins;
    slices.add(ChangeSlice.extensions);
    final theme = _readActivePluginTheme();
    if (theme != previousTheme) {
      slices.addAll({ChangeSlice.settings, ChangeSlice.mainConversation});
    }
    if (_session.disposed ||
        previousTheme == null ||
        theme != null ||
        plugins.isEmpty) {
      return;
    }
    // The previous active theme was owned by an installed plugin.
    final themeId = previousTheme.id;
    final owners = plugins.where(
      (plugin) => plugin.themes.any((theme) => theme.id == themeId),
    );
    if (owners.isEmpty ||
        owners.any((plugin) => !plugin.enabled || plugin.forceDisabled)) {
      final context = _session.serverContext;
      scheduleMicrotask(() {
        if (!_session.disposed &&
            context == _session.serverContext &&
            _session.settings.activePluginThemeId == themeId &&
            _readActivePluginTheme() == null) {
          unawaited(_callSetActivePluginTheme(null));
        }
      });
    }
  }

  Future<void> refreshPlugins() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final workspace = _activePluginWorkspaceUris;
    final request = ++_pluginRefreshSeq;
    try {
      final resp = await _rpc('GetAllPlugins', {'workspaceUris': workspace});
      if (_session.disposed ||
          context != _session.serverContext ||
          request != _pluginRefreshSeq ||
          !listEquals(workspace, _activePluginWorkspaceUris)) {
        return;
      }
      final slices = <ChangeSlice>{};
      _replacePlugins(rpcItems(resp['plugins'], PluginItem.fromJson), slices);
      _notify(slices);
    } catch (e) {
      _reportCaught('PLUGINS', e);
    }
  }

  void _replaceSidecars(List<dynamic> sidecars) {
    final raw = rpcItems(sidecars, (item) => item);
    _sidecarItems = List.unmodifiable(raw.map(SidecarStatusItem.fromJson));
    _sidecars = raw;
    _sidecarRefreshSeq++;
  }

  Future<void> refreshTriggersAndSidecars() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final tResp = await _rpc('ListTriggers');
      if (_session.disposed || context != _session.serverContext) return;
      _triggers = (tResp['triggers'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();
    } catch (e) {
      _reportCaught('TRIGGERS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    final request = ++_sidecarRefreshSeq;
    try {
      final sResp = await _rpc('GetSidecars');
      if (_session.disposed || context != _session.serverContext) return;
      if (request == _sidecarRefreshSeq) {
        _replaceSidecars(sResp['sidecars'] as List<dynamic>? ?? const []);
      }
    } catch (e) {
      _reportCaught('SIDECARS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    _notify({ChangeSlice.extensions});
  }

  static void _setExtensionConfigValue(
    Map<String, dynamic> config,
    List<String> path,
    Object value,
  ) {
    assert(path.length >= 3);
    var entry = config;
    for (final key in path.take(path.length - 1)) {
      final child =
          (entry[key] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
      entry[key] = child;
      entry = child;
    }
    entry[path.last] = value;
  }

  static Future<void> _patchGeminiExtensionConfig(
    File file,
    List<String> path,
    Object value,
  ) => Isolate.run(
    () => SettingsController.editGeminiConfig(
      file,
      (root) => _setExtensionConfigValue(root, path, value),
    ),
  );

  Future<bool> _writeExtensionConfig(
    List<String> path,
    Object value,
    int context,
  ) {
    final write = SettingsController.geminiSettingsWrite.then((_) async {
      if (_session.disposed || context != _session.serverContext) return false;
      if (_session.serverStatus.isRunning) {
        const readMethod = 'JetboxReadUserConfig';
        var operation = readMethod;
        try {
          final response = await _rpc(readMethod);
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
          _checkExtensionResponse(
            response,
            'Could not read Gemini user config',
          );
          operation = 'Decode Gemini user config';
          final rawConfig =
              response['userConfig'] ??
              (const [
                    'plugins',
                    'sidecars',
                    'userSettings',
                  ].any(response.containsKey)
                  ? response
                  : null);
          if (rawConfig is! Map) {
            throw const FormatException('Gemini user config must be an object');
          }
          final config =
              jsonDecode(jsonEncode(rawConfig)) as Map<String, dynamic>;
          _setExtensionConfigValue(config, path, value);
          operation = 'JetboxWriteState';
          final written = await _rpc(operation, {'userConfig': config});
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
          if (written['success'] == false) {
            throw StateError('Could not write Gemini user config');
          }
          return true;
        } catch (e, stack) {
          final error = SettingsController.sanitizeConfigError(e);
          if (operation != readMethod ||
              error is FormatException ||
              error is TimeoutException ||
              !_isUnimplementedRpcError(error)) {
            final failure = error is FormatException
                ? error
                : StateError('$operation failed (${error.runtimeType})');
            _reportCaught('PLUGIN_CONFIG', failure, null, 'DEBUG');
            Error.throwWithStackTrace(failure, stack);
          }
          _reportCaught(
            'PLUGIN_CONFIG',
            '$readMethod is unimplemented',
            null,
            'DEBUG',
          );
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
        }
      }
      final file = _settings.geminiConfigFile();
      if (file == null) throw StateError('Gemini config path is unavailable');
      await _patchGeminiExtensionConfig(file, path, value);
      return !_session.disposed && context == _session.serverContext;
    });
    SettingsController.geminiSettingsWrite = write.then<void>(
      (_) {},
      onError: (Object error) {
        _reportCaught(
          'PLUGIN_CONFIG',
          SettingsController.sanitizeConfigError(error),
        );
      },
    );
    return write;
  }

  Future<void> _refreshPluginDependents({bool includeUpdates = false}) async {
    await Future.wait([
      _callRefreshPlugins(),
      _callRefreshMcpServers(),
      _callRefreshCustomizations(),
      _callRefreshTriggersAndSidecars(),
      _refreshSlashCommands(),
      if (includeUpdates) _callRefreshPluginUpdates(),
    ]);
  }

  Future<bool> togglePluginEnabled(PluginItem plugin, bool enabled) async {
    if (_session.disposed) return false;
    if (plugin.forceDisabled) {
      _desktop.setInAppNotice(
        plugin.disabledReason.isNotEmpty
            ? plugin.disabledReason
            : 'This plugin is disabled by policy.',
      );
      return false;
    }
    final context = _session.serverContext;
    final dirKey = plugin.effectiveDirName;
    try {
      final saved = await _writeExtensionConfig(
        ['plugins', dirKey, 'enabled'],
        enabled,
        context,
      );
      if (_session.disposed || context != _session.serverContext || !saved) {
        return false;
      }
      final slices = <ChangeSlice>{};
      final clearTheme =
          !enabled &&
          [plugin, ..._plugins.where((item) => item.effectiveDirName == dirKey)]
              .expand((item) => item.themes)
              .any(
                (theme) => theme.id == _session.settings.activePluginThemeId,
              );
      _replacePlugins(
        List.unmodifiable([
          for (final item in _plugins)
            item.effectiveDirName == dirKey
                ? item.copyWith(enabled: enabled)
                : item,
        ]),
        slices,
      );
      if (clearTheme) {
        await _callSetActivePluginTheme(null);
        if (_session.disposed || context != _session.serverContext) {
          return false;
        }
      }
      _notify(slices);
      if (!_session.disposed &&
          context == _session.serverContext &&
          _session.serverStatus.isRunning) {
        unawaited(_refreshPluginDependents());
      }
      return true;
    } catch (e) {
      _reportCaught('PLUGINS', e);
      if (_session.disposed || context != _session.serverContext) return false;
      _session.lastError =
          'Failed to update plugin ${plugin.effectiveDisplayName}: $e';
      _notify({ChangeSlice.extensions}, shellVisible: true);
      return false;
    }
  }

  Future<bool> savePluginMcpVariables(
    PluginItem plugin,
    String serverName,
    Map<String, String> variables, {
    String? liveServerName,
  }) async {
    final context = _session.serverContext;
    try {
      final saved = await _writeExtensionConfig(
        ['plugins', plugin.effectiveDirName, 'mcp', serverName, 'variables'],
        Map.of(variables),
        context,
      );
      if (_session.disposed || context != _session.serverContext || !saved) {
        return false;
      }
      if (_session.serverStatus.isRunning) {
        final liveName = liveServerName?.trim() ?? '';
        final refreshName = liveName.isNotEmpty
            ? liveName
            : [plugin.name, plugin.effectiveDirName].any(
                (name) => name.isNotEmpty && serverName.startsWith('${name}_'),
              )
            ? serverName
            : '${plugin.name}_$serverName';
        try {
          await _rpc('RefreshMcpServers', {'serverName': refreshName});
        } catch (e) {
          _reportCaught('MCP', e, null, 'DEBUG');
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
          await _rpc('RefreshMcpServers');
        }
        if (_session.disposed || context != _session.serverContext) {
          return false;
        }
        await _callRefreshMcpServers();
      }
      return !_session.disposed && context == _session.serverContext;
    } catch (e) {
      _reportCaught('MCP', e);
      return false;
    }
  }

  Future<bool> uninstallPlugin(PluginItem plugin) async {
    if (_session.disposed) return false;
    if (plugin.isBuiltin) {
      _desktop.setInAppNotice(
        'Built-in plugins cannot be uninstalled; disable it instead.',
      );
      return false;
    }
    if (!_session.serverStatus.isRunning) {
      _desktop.setInAppNotice(
        'Connect to language_server to uninstall plugins.',
      );
      return false;
    }
    final context = _session.serverContext;
    final dirKey = plugin.effectiveDirName;
    try {
      final resp = await _rpc('DeletePlugin', {'pluginId': dirKey});
      if (_session.disposed || context != _session.serverContext) return false;
      _checkExtensionResponse(resp, 'Could not uninstall plugin.');
      final slices = <ChangeSlice>{};
      final installed = _plugins.where(
        (item) => item.effectiveDirName == dirKey,
      );
      final clearTheme = [plugin, ...installed]
          .expand((item) => item.themes)
          .any((theme) => theme.id == _session.settings.activePluginThemeId);
      marketplaceItemCache.remove(plugin.catalogId.trim().toLowerCase());
      _replacePlugins(
        List.unmodifiable(
          _plugins.where((item) => item.effectiveDirName != dirKey),
        ),
        slices,
      );
      if (clearTheme) {
        await _callSetActivePluginTheme(null);
        if (_session.disposed || context != _session.serverContext) {
          return false;
        }
      }
      _notify(slices);
      if (_session.disposed || context != _session.serverContext) return false;
      await _refreshPluginDependents(includeUpdates: true);
      if (_session.disposed || context != _session.serverContext) return false;
      _desktop.setInAppNotice('Uninstalled ${plugin.effectiveDisplayName}.');
      return true;
    } catch (e) {
      _reportCaught('PLUGINS', e);
      if (_session.disposed || context != _session.serverContext) return false;
      _desktop.setInAppNotice(
        'Failed to uninstall ${plugin.effectiveDisplayName}: $e',
      );
      return false;
    }
  }

  Future<PluginItem?> fetchPluginDetails(String pluginId) async {
    final context = _session.serverContext;
    try {
      final resp = await _extensionRpc('GetPlugin', {'pluginId': pluginId});
      if (_session.disposed || context != _session.serverContext) return null;
      final plugin = resp?['plugin'];
      return plugin is Map
          ? PluginItem.fromJson(plugin.cast<String, dynamic>())
          : null;
    } catch (e) {
      _reportCaught('PLUGINS', e);
      return null;
    }
  }

  Future<Map<String, dynamic>?> _extensionRpc(
    String method,
    Map<String, dynamic> body,
  ) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await _rpc(method, body);
      if (_session.disposed || context != _session.serverContext) return null;
      return _rpcResponse(resp);
    } catch (e) {
      _reportCaught(method, e, null, 'DEBUG');
      return null;
    }
  }

  Future<void> refreshPluginUpdates() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final request = ++_pluginUpdatesRequestSeq;
    try {
      final resp = _rpcResponse(await _rpc('GetMarketplacePluginUpdates'));
      if (_session.disposed ||
          context != _session.serverContext ||
          request != _pluginUpdatesRequestSeq) {
        return;
      }
      _pluginUpdates = rpcItems(
        resp['updates'],
        MarketplacePluginUpdateInfo.fromJson,
      );
      _notify({ChangeSlice.extensions});
    } catch (e) {
      _reportCaught('PLUGIN_UPDATES', e, null, 'DEBUG');
    }
  }

  Future<void> dismissPluginUpdates(List<String> ids) async {
    if (_session.disposed || ids.isEmpty || !_session.serverStatus.isRunning) {
      return;
    }
    final context = _session.serverContext;
    final dismissed = ids.toSet();
    try {
      final resp = await _rpc('DismissMarketplacePluginUpdates', {
        'ids': dismissed.toList(),
      });
      if (_session.disposed || context != _session.serverContext) return;
      _checkExtensionResponse(
        _rpcResponse(resp),
        'Could not dismiss plugin updates.',
      );
      _pluginUpdatesRequestSeq++;
      _pluginUpdates = List.unmodifiable(
        _pluginUpdates.where(
          (update) =>
              !dismissed.contains(update.pluginId) &&
              !dismissed.contains(update.customization?.id),
        ),
      );
      _notify({ChangeSlice.extensions});
    } catch (e) {
      _reportCaught('PLUGIN_UPDATES', e, null, 'DEBUG');
    }
  }

  void _cacheMarketplaceItem(
    String key,
    ({MarketplaceItem? item, PluginItem? previewPlugin}) entry,
  ) {
    if (key.isEmpty || (entry.item == null && entry.previewPlugin == null)) {
      return;
    }
    final previous = marketplaceItemCache.remove(key);
    marketplaceItemCache[key] = (
      item: entry.item ?? previous?.item,
      previewPlugin: entry.previewPlugin ?? previous?.previewPlugin,
    );
    if (marketplaceItemCache.length > 128) {
      marketplaceItemCache.remove(marketplaceItemCache.keys.first);
    }
    assert(marketplaceItemCache.length <= 128);
  }

  void _adoptMarketplaceResults(
    Map<String, dynamic> response, {
    Map<String, dynamic> featured = const {},
    String filterQuery = '',
  }) {
    final items = <String, MarketplaceItem>{};
    for (final source in [
      response['customizations'] ?? response['items'],
      response['plugins'],
      featured['customizations'] ?? featured['items'],
    ]) {
      for (final item in rpcItems(source, MarketplaceItem.fromJson)) {
        final key = item.id.trim().toLowerCase();
        if (key.isNotEmpty) items.putIfAbsent(key, () => item);
      }
    }
    _marketplaceItems = List.unmodifiable(
      items.values.where(
        (item) =>
            filterQuery.isEmpty ||
            [
              item.id,
              item.displayName,
              item.description,
            ].any((text) => text.toLowerCase().contains(filterQuery)),
      ),
    );
    _marketplaceShelves = rpcItems(
      response['shelves'] ??
          response['shelfGroups'] ??
          response['groups'] ??
          featured['shelves'] ??
          featured['shelfGroups'],
      MarketplaceShelfGroup.fromJson,
    );
    _marketplaceBundles = rpcItems(
      response['bundles'] ?? featured['bundles'],
      MarketplaceBundleInfo.fromJson,
    );
    _marketplaceFeaturedCards = rpcItems(
      featured['featuredCards'] ??
          featured['cards'] ??
          response['featuredCards'],
      MarketplaceFeaturedCard.fromJson,
    );
    for (final item in items.entries) {
      _cacheMarketplaceItem(item.key, (item: item.value, previewPlugin: null));
    }
  }

  Future<void> loadMarketplace({
    String query = '',
    String groupId = '',
    String sort = 'MARKETPLACE_SORT_MOST_INSTALLED',
    bool force = false,
  }) async {
    final request = (query: query, groupId: groupId, sort: sort);
    if (_session.disposed ||
        (!force && _marketplaceLoading && _marketplaceRequest == request)) {
      return;
    }
    final context = _session.serverContext;
    final requestSeq = ++_marketplaceRequestSeq;
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        requestSeq == _marketplaceRequestSeq;
    if (_marketplaceRequest != request) {
      _marketplaceItems = const [];
      if (_marketplaceRequest?.query != query ||
          _marketplaceRequest?.groupId != groupId) {
        _marketplaceShelves = const [];
        _marketplaceFeaturedCards = const [];
      }
    }
    _marketplaceRequest = request;
    _marketplaceLoading = true;
    _marketplaceError = null;
    _notify({ChangeSlice.extensions});
    HttpClient? client;
    try {
      if (!isCurrent()) return;
      if (_session.serverStatus.isRunning) {
        try {
          final response = _rpcResponse(
            await _rpc('SearchMarketplace', {
              'query': query,
              'groupId': groupId,
              'sort': sort,
            }),
          );
          if (!isCurrent()) return;
          _checkExtensionResponse(response, 'Marketplace search failed.');
          var featured = const <String, dynamic>{};
          if (query.trim().isEmpty && groupId.trim().isEmpty) {
            try {
              featured = _rpcResponse(await _rpc('GetMarketplaceFeatured'));
            } catch (e) {
              _reportCaught('MARKETPLACE_FEATURED', e, null, 'DEBUG');
            }
            if (!isCurrent()) return;
          }
          _adoptMarketplaceResults(response, featured: featured);
          return;
        } catch (e) {
          _reportCaught('MARKETPLACE', e, null, 'DEBUG');
          if (!isCurrent()) return;
        }
      }
      const timeout = Duration(seconds: 12);
      client = HttpClient();
      client.connectionTimeout = timeout;
      final req = await client
          .getUrl(Uri.parse('https://antigravity.google/api/marketplace'))
          .timeout(timeout);
      if (!isCurrent()) return;
      req.headers.set(HttpHeaders.userAgentHeader, 'AgyClient');
      final resp = await req.close().timeout(timeout);
      if (!isCurrent()) return;
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final body = await resp.transform(utf8.decoder).join().timeout(timeout);
      if (!isCurrent()) return;
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      _adoptMarketplaceResults(
        decoded,
        filterQuery: query.trim().toLowerCase(),
      );
    } catch (e) {
      _reportCaught('MARKETPLACE', e, null, 'DEBUG');
      if (isCurrent()) {
        _marketplaceError = e.toString();
      }
    } finally {
      try {
        client?.close(force: true);
      } catch (e) {
        _reportCaught('MARKETPLACE', e, null, 'DEBUG');
      }
      if (isCurrent()) {
        _marketplaceLoading = false;
        _notify({ChangeSlice.extensions});
      }
    }
  }

  Future<({MarketplaceItem? item, PluginItem? previewPlugin})>
  lookupMarketplaceCustomization(
    String catalogId, {
    bool includePreview = false,
  }) async {
    catalogId = catalogId.trim();
    const empty = (item: null, previewPlugin: null);
    if (_session.disposed || catalogId.isEmpty) return empty;
    final key = catalogId.toLowerCase();
    final hit = marketplaceItemCache.remove(key);
    if (hit != null) {
      marketplaceItemCache[key] = hit;
      if (!includePreview || hit.previewPlugin != null) return hit;
    }
    final context = _session.serverContext;
    try {
      final resp = await _extensionRpc('GetMarketplaceCustomization', {
        'id': catalogId,
        'includePreview': includePreview,
      });
      if (_session.disposed || context != _session.serverContext) return empty;
      final customization = resp?['customization'];
      final plugin = resp?['plugin'];
      final item = customization is Map && customization.isNotEmpty
          ? MarketplaceItem.fromJson(customization.cast<String, dynamic>())
          : null;
      final preview = plugin is Map && plugin.isNotEmpty
          ? PluginItem.fromJson(plugin.cast<String, dynamic>())
          : null;
      if (item != null || preview != null) {
        _cacheMarketplaceItem(key, (item: item, previewPlugin: preview));
        return marketplaceItemCache[key]!;
      }
    } catch (e) {
      _reportCaught('MARKETPLACE', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return empty;
    return (
      item:
          hit?.item ??
          _marketplaceItems
              .where((item) => item.id.trim().toLowerCase() == key)
              .firstOrNull,
      previewPlugin: _callInstalledPluginForCatalogId(catalogId),
    );
  }

  Future<bool> installMarketplaceCustomization(
    String catalogId, {
    String? bundleId,
    bool isUpgrade = false,
  }) async {
    catalogId = catalogId.trim();
    final key = catalogId.toLowerCase();
    if (_session.disposed ||
        catalogId.isEmpty ||
        _installingCatalogIds.contains(key)) {
      return false;
    }
    if (!_session.serverStatus.isRunning) {
      _desktop.setInAppNotice('Connect to language_server to install plugins.');
      return false;
    }
    final context = _session.serverContext;
    _installingCatalogIds.add(key);
    _notify({ChangeSlice.extensions});
    try {
      if (_session.disposed || context != _session.serverContext) return false;
      final bundle = bundleId?.trim() ?? '';
      final resp = _rpcResponse(
        await _rpc('InstallCustomization', {
          'id': catalogId,
          if (bundle.isNotEmpty) 'bundleId': bundle,
          if (isUpgrade) 'isUpgrade': true,
        }),
      );
      if (_session.disposed || context != _session.serverContext) return false;
      _checkExtensionResponse(resp, 'Could not install plugin.');
      marketplaceItemCache.remove(key);
      await _refreshPluginDependents(includeUpdates: true);
      if (_session.disposed || context != _session.serverContext) return false;
      _desktop.setInAppNotice(
        isUpgrade ? 'Updated plugin.' : 'Installed plugin.',
      );
      return true;
    } catch (e) {
      _reportCaught('MARKETPLACE', e);
      if (_session.disposed || context != _session.serverContext) return false;
      _desktop.setInAppNotice('Failed to install plugin: $e');
      return false;
    } finally {
      if (!_session.disposed && context == _session.serverContext) {
        _installingCatalogIds.remove(key);
        _notify({ChangeSlice.extensions});
      }
    }
  }

  Future<List<PluginAuthProviderInfo>> refreshPluginAuthProviders(
    String pluginName,
  ) async {
    final context = _session.serverContext;
    final seq = (_authProviderSeq[pluginName] ?? 0) + 1;
    _authProviderSeq[pluginName] = seq;
    try {
      final resp = await _extensionRpc('ListPluginAuthProviders', {
        'plugin': pluginName,
        'syncRemoteSignIns': true,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          seq != _authProviderSeq[pluginName] ||
          resp == null) {
        return _callPluginAuthProvidersFor(pluginName);
      }
      _checkExtensionResponse(resp, 'Could not list plugin auth providers.');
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
    final context = _session.serverContext;
    try {
      final resp = await _extensionRpc('StartPluginAuthSignIn', {
        'plugin': plugin,
        'provider': provider,
        'accountId': ?accountId,
        if (addAccount) 'addAccount': true,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          resp == null) {
        return null;
      }
      _checkExtensionResponse(resp, 'Could not start plugin sign-in.');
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
      _reportCaught('PLUGIN_AUTH', e);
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
    if (_session.disposed || !_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    try {
      final resp = _rpcResponse(
        await _rpc('SignInPluginAuthProvider', {
          'plugin': plugin,
          'provider': provider,
          'secret': secret,
          'accountId': ?accountId,
          if (addAccount) 'addAccount': true,
        }),
      );
      if (_session.disposed || context != _session.serverContext) return false;
      _checkExtensionResponse(resp, 'Could not sign in to plugin.');
      await Future.wait([
        _callRefreshPluginAuthProviders(plugin),
        _callRefreshMcpServers(),
      ]);
      return !_session.disposed &&
          context == _session.serverContext &&
          resp['connected'] == true;
    } catch (e) {
      _reportCaught(
        'PLUGIN_AUTH',
        'SignInPluginAuthProvider failed (${e.runtimeType})',
      );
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
    final context = _session.serverContext;
    final resp = await _extensionRpc(method, {
      'plugin': plugin,
      'provider': provider,
      'accountId': accountId,
      'label': ?label,
    });
    if (_session.disposed ||
        context != _session.serverContext ||
        resp == null) {
      return false;
    }
    if (resp['success'] == false) {
      _reportCaught(method, resp['message'] ?? 'Plugin account update failed.');
      return false;
    }
    await _callRefreshPluginAuthProviders(plugin);
    return !_session.disposed && context == _session.serverContext;
  }

  Future<List<PluginPermissionGrantInfo>> refreshPluginPermissionGrants(
    String pluginName,
  ) async {
    final context = _session.serverContext;
    final seq = (_permissionGrantSeq[pluginName] ?? 0) + 1;
    _permissionGrantSeq[pluginName] = seq;
    try {
      final resp = await _extensionRpc('ListPluginPermissionGrants', {
        'plugin': pluginName,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          seq != _permissionGrantSeq[pluginName] ||
          resp == null) {
        return _callPluginPermissionGrantsFor(pluginName);
      }
      _checkExtensionResponse(resp, 'Could not list plugin permission grants.');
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

  Future<bool> revokePluginPermissionGrant(
    PluginPermissionGrantInfo grant,
  ) async {
    final context = _session.serverContext;
    final resp = await _extensionRpc('RevokePluginPermissionGrant', {
      'grant': grant.grant,
      'scope': grant.scope,
      if (grant.projectId.isNotEmpty) 'projectId': grant.projectId,
    });
    if (_session.disposed ||
        context != _session.serverContext ||
        resp == null) {
      return false;
    }
    if (resp['success'] == false) {
      _reportCaught(
        'PLUGIN_PERMISSIONS',
        resp['message'] ?? 'Could not revoke grant.',
      );
      return false;
    }
    await _callRefreshPluginPermissionGrants(
      grant.plugin.isNotEmpty ? grant.plugin : grant.pluginId,
    );
    return !_session.disposed && context == _session.serverContext;
  }

  static bool _isUnimplementedRpcError(Object error) => const [
    'unimplemented',
    'not implemented',
    'unknown method',
    'unknown rpc',
    'unknown service',
    'method not found',
    'rpc error (404)',
    'rpc error (unknown)',
  ].any(error.toString().toLowerCase().contains);

  Future<bool> manageSidecar(String sidecarId, String action) async {
    if (_session.disposed) return false;
    const prefix = 'SIDECAR_ACTION_';
    final upper = action.trim().toUpperCase();
    final normalizedAction = upper.startsWith(prefix) ? upper : '$prefix$upper';
    final enabled = switch (normalizedAction) {
      'SIDECAR_ACTION_ENABLE' => true,
      'SIDECAR_ACTION_DISABLE' => false,
      _ => null,
    };
    final context = _session.serverContext;
    try {
      var managed = false;
      if (_session.serverStatus.isRunning) {
        try {
          final resp = await _rpc('ManageSidecar', {
            'sidecarId': sidecarId,
            'action': normalizedAction,
          });
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
          _checkExtensionResponse(
            _rpcResponse(resp),
            'Could not manage sidecar.',
          );
          managed = true;
        } catch (e) {
          if (enabled == null || !_isUnimplementedRpcError(e)) {
            rethrow;
          }
          _reportCaught('SIDECARS', e, null, 'DEBUG');
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
        }
      }
      if (!managed) {
        if (enabled == null) return false;
        final saved = await _writeExtensionConfig(
          ['sidecars', sidecarId, 'enabled'],
          enabled,
          context,
        );
        if (_session.disposed || context != _session.serverContext || !saved) {
          return false;
        }
      }
      await _callRefreshTriggersAndSidecars();
      return !_session.disposed && context == _session.serverContext;
    } catch (e) {
      _reportCaught('SIDECARS', e);
      return false;
    }
  }

  Future<String> fetchSidecarLogs(
    String sidecarId, {
    int tailLines = 200,
  }) async {
    final context = _session.serverContext;
    final resp = await _extensionRpc('GetSidecarLogs', {
      'sidecarId': sidecarId,
      'tailLines': tailLines,
    });
    if (_session.disposed || context != _session.serverContext) return '';
    return resp?['logs']?.toString() ?? '';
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

  PluginItem? _findPlugin(
    String key,
    List<List<String> Function(PluginItem)> keyTiers,
  ) {
    final normalized = key.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    for (final keysFor in keyTiers) {
      final match =
          _plugins
              .where((plugin) => keysFor(plugin).contains(key))
              .firstOrNull ??
          _plugins
              .where(
                (plugin) => keysFor(plugin)
                    .any((value) => value.trim().toLowerCase() == normalized),
              )
              .firstOrNull;
      if (match != null) return match;
    }
    return null;
  }

  PluginItem? findPluginByKey(String key) => _findPlugin(key, [
    (plugin) => [plugin.effectiveDirName],
    (plugin) => [
      plugin.catalogId,
      plugin.id,
      plugin.name,
      plugin.effectiveDisplayName,
    ],
  ]);

  PluginItem? installedPluginForCatalogId(String catalogId) =>
      _findPlugin(catalogId, [
        (plugin) => [plugin.catalogId],
        (plugin) => [plugin.effectiveDirName],
        (plugin) => [plugin.id],
      ]);

  MarketplacePluginUpdateInfo? pluginUpdateFor(PluginItem plugin) =>
      _pluginUpdates
          .where(
            (update) =>
                [
                  plugin.effectiveDirName,
                  plugin.id,
                  plugin.name,
                ].any((id) => id.isNotEmpty && id == update.pluginId) ||
                (plugin.catalogId.isNotEmpty &&
                    update.customization?.id == plugin.catalogId),
          )
          .firstOrNull;

  PluginItem? findPluginForMcpServer(String serverName) {
    if (serverName.isEmpty) return null;
    return _plugins
            .where(
              (plugin) => plugin.mcpServers.any(
                (server) =>
                    server.effectiveName == serverName ||
                    server.originalServerName == serverName,
              ),
            )
            .firstOrNull ??
        _plugins
            .where(
              (plugin) => [plugin.name, plugin.effectiveDirName].any(
                (name) => name.isNotEmpty && serverName.startsWith('${name}_'),
              ),
            )
            .firstOrNull;
  }

  PluginThemeInfo? get activePluginTheme {
    final id = _session.settings.activePluginThemeId;
    if (id == null || id.isEmpty) return null;
    return _plugins
        .where((plugin) => plugin.enabled && !plugin.forceDisabled)
        .expand((plugin) => plugin.themes)
        .where((theme) => theme.id == id)
        .firstOrNull;
  }

  Future<void> setActivePluginTheme(String? themeId) async {
    if (_session.disposed) return;
    final id = themeId == null || themeId.isEmpty ? null : themeId;
    if (id == _session.settings.activePluginThemeId) return;
    final context = _session.serverContext;
    _updateClientSettings(
      _session.settings.copyWith(
        activePluginThemeId: id,
        clearActivePluginThemeId: id == null,
      ),
    );
    if (!_session.disposed && context == _session.serverContext) {
      _notify({ChangeSlice.mainConversation});
    }
  }

  Future<void> openExternalPluginUrl(String url) =>
      _desktop.launchExternalUrl(url);

  void applyPluginEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == 'mcp_states') {
      final states = payload['states'] as List<dynamic>?;
      if (states != null) {
        _mcpServers = states
            .whereType<Map<String, dynamic>>()
            .map(McpServerItem.fromJson)
            .toList();
        slices.add(ChangeSlice.extensions);
      }
      return;
    }

    if (streamId == 'plugins') {
      if (payload['plugins'] case final List<dynamic> plugins) {
        _replacePlugins(rpcItems(plugins, PluginItem.fromJson), slices);
      }
      return;
    }

    if (streamId == 'sidecars') {
      if (payload['sidecars'] case final List<dynamic> sidecars) {
        _replaceSidecars(sidecars);
        slices.add(ChangeSlice.extensions);
      }
      return;
    }
  }

  void clearPluginSession() {
    _sidecars = const [];
    _sidecarItems = const [];
    _marketplaceFeaturedCards = const [];
    _marketplaceItems = const [];
    _marketplaceShelves = const [];
    _marketplaceBundles = const [];
    _marketplaceLoading = false;
    _marketplaceError = null;
    _marketplaceRequest = null;
    _pluginUpdates = const [];
    _installingCatalogIds.clear();
    _pluginAuthProviders.clear();
    _pluginPermissionGrants.clear();
    _authProviderSeq.clear();
    _permissionGrantSeq.clear();
    cancelAuthPollTimers();
    marketplaceItemCache.clear();
  }

  List<SlashCommandItem> _slashCommands = const [];
  List<SlashCommandItem> get slashCommands => _slashCommands;

  Future<void> refreshSlashCommands() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final cmds = await _rpc('GetSlashCommands');
      if (_session.disposed || context != _session.serverContext) return;
      _slashCommands = rpcItems(
        cmds['commands'],
        SlashCommandItem.fromJson,
      ).where((command) => command.name.length > 1).toList();
    } catch (e) {
      _reportCaught('SLASH_COMMANDS', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return;
    _notify({ChangeSlice.mainConversation});
  }

  void resetPlugins() {
    _slashCommands = const [];
    _mcpServers = const [];
    _skills = const [];
    _rules = const [];
    _workflows = const [];
    _customizationTokenBase = const CustomizationTokenBase();
    _plugins = const [];
    _triggers = const [];
  }
}
