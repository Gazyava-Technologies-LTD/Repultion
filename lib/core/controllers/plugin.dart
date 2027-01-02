import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../agy_ffi.dart';
import '../models.dart';
import '../plugins/access.dart';
import '../plugins/marketplace.dart';
import '../plugins/mcp.dart';
import '../plugins/responses.dart';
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
    required this._callFindPluginForMcpServer,
    required this._readSelectedModelOption,
    required this._buildSlashCommandRequest,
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
  final Future<void> Function({bool force}) _refreshSlashCommands;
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
  final PluginItem? Function(McpServerItem) _callFindPluginForMcpServer;
  final ModelOption? Function() _readSelectedModelOption;
  final Map<String, dynamic> Function(ModelOption model)
  _buildSlashCommandRequest;

  late final access = PluginAccess(
    session: _session,
    rpc: _rpc,
    notify: _notify,
    reportCaught: _reportCaught,
    desktop: _desktop,
    extensionRpc: _extensionRpc,
    callRefreshMcpServers: _callRefreshMcpServers,
    callPluginAuthProvidersFor: _callPluginAuthProvidersFor,
    callRefreshPluginAuthProviders: _callRefreshPluginAuthProviders,
    callPluginPermissionGrantsFor: _callPluginPermissionGrantsFor,
    callRefreshPluginPermissionGrants: _callRefreshPluginPermissionGrants,
  );

  late final marketplace = PluginMarketplace(
    session: _session,
    rpc: _rpc,
    notify: _notify,
    reportCaught: _reportCaught,
    desktop: _desktop,
    extensionRpc: _extensionRpc,
    callInstalledPluginForCatalogId: _callInstalledPluginForCatalogId,
    refreshPluginDependents: _refreshPluginDependents,
  );

  late final mcp = PluginMcp(
    session: _session,
    rpc: _rpc,
    notify: _notify,
    reportCaught: _reportCaught,
    desktop: _desktop,
    extensionRpc: _extensionRpc,
    callRefreshMcpServers: _callRefreshMcpServers,
    findPluginForMcpServer: _callFindPluginForMcpServer,
    findPluginByKey: findPluginByKey,
    callPluginAuthProvidersFor: _callPluginAuthProvidersFor,
    callRefreshPluginAuthProviders: _callRefreshPluginAuthProviders,
    callStartPluginAuthSignIn:
        ({
          required plugin,
          required provider,
          accountId,
          addAccount = false,
        }) => access.startPluginAuthSignIn(
          plugin: plugin,
          provider: provider,
          accountId: accountId,
          addAccount: addAccount,
        ),
  );

  List<CustomizationItem> _skills = const [];
  List<CustomizationItem> _rules = const [];
  List<CustomizationItem> _workflows = const [];
  List<CustomizationStateItem> _customizationStates = const [];
  List<ContextProviderInfo> _contextProviders = const [];

  CustomizationTokenBase _customizationTokenBase =
      const CustomizationTokenBase();

  List<PluginItem> _plugins = const [];
  bool _pluginsLoading = false;
  List<Map<String, dynamic>> _triggers = const [];
  List<Map<String, dynamic>> _sidecars = const [];
  List<SidecarStatusItem> _sidecarItems = const [];
  final Map<String, String> _sidecarLogsErrors = {};
  final Set<String> _togglingPluginKeys = {};
  final Set<String> _uninstallingPluginKeys = {};
  final Set<String> _managingSidecarIds = {};
  int _pluginRefreshSeq = 0;
  int _sidecarRefreshSeq = 0;
  List<CustomizationItem> get skills => _skills;
  List<CustomizationItem> get rules => _rules;
  List<CustomizationItem> get workflows => _workflows;
  List<CustomizationStateItem> get customizationStates => _customizationStates;
  List<ContextProviderInfo> get contextProviders => _contextProviders;

  Future<ExternalAgentMigrationsResult?> detectExternalAgentMigrations() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return null;
    try {
      final resp = await _rpc('DetectExternalAgentMigrations', const {});
      return ExternalAgentMigrationsResult.fromJson(resp);
    } catch (e) {
      _reportCaught('AGENT_MIGRATIONS', e, null, 'DEBUG');
      return null;
    }
  }

  Future<bool> importExternalAgentMigrations({
    List<String> selectedItemIds = const [],
    List<String> selectedSessionIds = const [],
  }) async {
    if (_session.disposed ||
        !_session.serverStatus.isRunning ||
        (selectedItemIds.isEmpty && selectedSessionIds.isEmpty)) {
      return false;
    }
    final context = _session.serverContext;
    try {
      await _rpc('ImportExternalAgentMigrations', {
        'selectedItemIds': selectedItemIds,
        'selectedSessionIds': selectedSessionIds,
      });
      if (_session.disposed || context != _session.serverContext) return true;
      unawaited(_callRefreshCustomizations());
      unawaited(_callRefreshPlugins());
      return true;
    } catch (e) {
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = 'ImportExternalAgentMigrations failed: $e';
        _notify({ChangeSlice.extensions}, shellVisible: true);
      }
      return false;
    }
  }

  Future<List<ContextProviderInfo>> refreshContextProviders() async {
    if (_session.disposed || !_session.serverStatus.isRunning) {
      return const [];
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc('ListContextProviders', const {});
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      _contextProviders = rpcItems(
        resp['providers'],
        ContextProviderInfo.fromJson,
      );
      _notify({ChangeSlice.extensions});
      return _contextProviders;
    } catch (e) {
      _reportCaught('CONTEXT_PROVIDERS', e, null, 'DEBUG');
      return _contextProviders;
    }
  }

  Future<ContextSearchResult?> searchContext({
    required String providerId,
    String query = '',
    String pageToken = '',
  }) async {
    final pid = providerId.trim();
    if (_session.disposed || pid.isEmpty || !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('SearchContext', {
        'providerId': pid,
        'query': query,
        if (pageToken.isNotEmpty) 'pageToken': pageToken,
      });
      return ContextSearchResult.fromJson(resp);
    } catch (e) {
      _reportCaught('SEARCH_CONTEXT', e, null, 'DEBUG');
      return null;
    }
  }

  Future<ContextProviderItem?> resolveContextUri({
    required String providerId,
    required String uri,
  }) async {
    final pid = providerId.trim();
    final trimmedUri = uri.trim();
    if (_session.disposed ||
        pid.isEmpty ||
        trimmedUri.isEmpty ||
        !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('ResolveContextUri', {
        'providerId': pid,
        'uri': trimmedUri,
      });
      final raw = resp['item'];
      if (raw is Map<String, dynamic>) {
        return ContextProviderItem.fromJson(raw);
      }
      return null;
    } catch (e) {
      _reportCaught('RESOLVE_CONTEXT', e, null, 'DEBUG');
      return null;
    }
  }

  Future<List<CustomizationStateItem>> refreshCustomizationStates({
    List<String>? workspaceUris,
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) {
      return const [];
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc(
        'GetCustomizationStates',
        {'workspaceUris': workspaceUris ?? _activePluginWorkspaceUris},
        kLanguageServerService,
        const Duration(seconds: 15),
      );
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      _customizationStates = rpcItems(
        resp['states'],
        CustomizationStateItem.fromJson,
      );
      _notify({ChangeSlice.extensions});
      return _customizationStates;
    } catch (e) {
      _reportCaught('CUSTOMIZATION_STATES', e, null, 'DEBUG');
      return _customizationStates;
    }
  }

  Future<bool> updateCustomization({
    required String path,
    required String operation,
    Map<String, dynamic>? agent,
    Map<String, dynamic>? plugin,
  }) async {
    if (_session.disposed ||
        path.trim().isEmpty ||
        !_session.serverStatus.isRunning) {
      return false;
    }
    final context = _session.serverContext;
    try {
      await _rpc('UpdateCustomization', {
        'path': path.trim(),
        'operation': operation,
        'agent': ?agent,
        'plugin': ?plugin,
      });
      if (_session.disposed || context != _session.serverContext) return true;
      unawaited(_callRefreshCustomizations());
      unawaited(refreshCustomizationStates());
      return true;
    } catch (e) {
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = 'UpdateCustomization failed: $e';
        _notify({ChangeSlice.extensions}, shellVisible: true);
      }
      return false;
    }
  }

  Future<bool> deleteSkill(String skillId) async {
    final trimmed = skillId.trim();
    if (_session.disposed ||
        trimmed.isEmpty ||
        !_session.serverStatus.isRunning) {
      return false;
    }
    final context = _session.serverContext;
    try {
      await _rpc('DeleteSkill', {'skillId': trimmed});
      if (_session.disposed || context != _session.serverContext) return true;
      _skills = List.unmodifiable(
        _skills.where((s) => s.name != trimmed && s.path != trimmed),
      );
      _notify({ChangeSlice.extensions});
      unawaited(_callRefreshCustomizations());
      return true;
    } catch (e) {
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = 'DeleteSkill failed: $e';
        _notify({ChangeSlice.extensions}, shellVisible: true);
      }
      return false;
    }
  }

  CustomizationTokenBase get customizationTokenBase => _customizationTokenBase;

  List<PluginItem> get plugins => _plugins;
  bool get pluginsLoading =>
      _pluginsLoading &&
      (_session.serverStatus.isStarting || _session.serverStatus.isRunning);
  List<Map<String, dynamic>> get triggers => _triggers;
  List<Map<String, dynamic>> get sidecars => _sidecars;
  List<SidecarStatusItem> get sidecarItems => _sidecarItems;
  String? sidecarLogsErrorFor(String sidecarId) =>
      _sidecarLogsErrors[sidecarId];
  bool isPluginToggling(PluginItem plugin) =>
      _togglingPluginKeys.contains(plugin.pluginKey.encode());
  bool isPluginUninstalling(PluginItem plugin) =>
      _uninstallingPluginKeys.contains(plugin.pluginKey.encode());
  bool isSidecarBusy(String sidecarId) =>
      _managingSidecarIds.contains(sidecarId);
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
    _pluginsLoading = false;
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
    if (owners.isNotEmpty &&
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
      if (!_session.disposed &&
          context == _session.serverContext &&
          request == _pluginRefreshSeq) {
        _pluginsLoading = false;
        _notify({ChangeSlice.extensions});
      }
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
    Object value, {
    bool mergeMap = false,
  }) {
    assert(path.length >= 3);
    var entry = config;
    for (final key in path.take(path.length - 1)) {
      final child =
          (entry[key] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
      entry[key] = child;
      entry = child;
    }
    if (mergeMap && value is Map) {
      final raw = entry[path.last];
      final existing = raw is Map
          ? Map<String, dynamic>.from(raw)
          : <String, dynamic>{};
      entry[path.last] = <String, dynamic>{
        ...existing,
        ...value.cast<String, dynamic>(),
      };
      return;
    }
    entry[path.last] = value;
  }

  static Future<void> _patchGeminiExtensionConfig(
    File file,
    List<String> path,
    Object value, {
    bool mergeMap = false,
    String? homeDir,
  }) => Isolate.run(
    () => SettingsController.editGeminiConfig(
      file,
      (root) =>
          _setExtensionConfigValue(root, path, value, mergeMap: mergeMap),
      homeDir: homeDir,
    ),
  );

  Future<bool> _writeExtensionConfig(
    List<String> path,
    Object value,
    int context, {
    bool mergeMap = false,
  }) {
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
          checkExtensionResponse(response, 'Could not read Gemini user config');
          operation = 'Decode Gemini user config';
          final hasUserConfigKey = response.containsKey('userConfig');
          final rawConfig = hasUserConfigKey
              ? (response['userConfig'] ?? const <String, dynamic>{})
              : (const [
                      'plugins',
                      'sidecars',
                      'userSettings',
                    ].any(response.containsKey)
                    ? response
                    : const <String, dynamic>{});
          if (rawConfig is! Map) {
            throw const FormatException('Gemini user config must be an object');
          }
          final config =
              jsonDecode(jsonEncode(rawConfig)) as Map<String, dynamic>;
          _setExtensionConfigValue(config, path, value, mergeMap: mergeMap);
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
      await _patchGeminiExtensionConfig(
        file,
        path,
        value,
        mergeMap: mergeMap,
        homeDir: _settings.geminiConfigHomeDir(),
      );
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
      _refreshSlashCommands(force: true),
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
    final pluginKey = plugin.pluginKey.encode();
    if (!_togglingPluginKeys.add(pluginKey)) return false;
    _notify({ChangeSlice.extensions});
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
          [plugin, ..._plugins.where((item) => item.sameIdentity(plugin))]
              .expand((item) => item.themes)
              .any(
                (theme) => theme.id == _session.settings.activePluginThemeId,
              );
      _replacePlugins(
        List.unmodifiable([
          for (final item in _plugins)
            item.sameIdentity(plugin)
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
    } finally {
      if (context == _session.serverContext) {
        final removed = _togglingPluginKeys.remove(pluginKey);
        if (removed && !_session.disposed) {
          _notify({ChangeSlice.extensions});
        }
      }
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
        mergeMap: true,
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
          final error = SettingsController.sanitizeConfigError(e);
          _reportCaught('MCP', error);
          if (_session.disposed || context != _session.serverContext) {
            return false;
          }
          _session.lastError =
              'Saved MCP variables for $serverName, but failed to restart $refreshName: $error';
          _notify({ChangeSlice.extensions}, shellVisible: true);
          return false;
        }
        if (_session.disposed || context != _session.serverContext) {
          return false;
        }
        await _callRefreshMcpServers();
      }
      return !_session.disposed && context == _session.serverContext;
    } catch (e) {
      final error = SettingsController.sanitizeConfigError(e);
      _reportCaught('MCP', error);
      if (_session.disposed || context != _session.serverContext) return false;
      _session.lastError =
          'Failed to save MCP variables for $serverName: $error';
      _notify({ChangeSlice.extensions}, shellVisible: true);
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
    final pluginKey = plugin.pluginKey.encode();
    if (!_uninstallingPluginKeys.add(pluginKey)) return false;
    _notify({ChangeSlice.extensions});
    try {
      final resp = await _rpc(
        'DeletePlugin',
        {
          'pluginId': dirKey,
          'scope': plugin.effectiveScope,
          if (plugin.path.isNotEmpty) 'path': plugin.path,
        },
        kLanguageServerService,
        PluginMarketplace.installTimeout,
      );
      if (_session.disposed || context != _session.serverContext) return false;
      checkExtensionResponse(resp, 'Could not uninstall plugin.');
      final slices = <ChangeSlice>{};
      final installed = _plugins.where((item) => item.sameIdentity(plugin));
      final clearTheme = [plugin, ...installed]
          .expand((item) => item.themes)
          .any((theme) => theme.id == _session.settings.activePluginThemeId);
      final remaining = List<PluginItem>.unmodifiable(
        _plugins.where((item) => !item.sameIdentity(plugin)),
      );
      if (plugin.catalogId.isNotEmpty &&
          !remaining.any((item) => item.catalogId == plugin.catalogId)) {
        marketplace.evict(plugin.catalogId);
      }
      _replacePlugins(remaining, slices);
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
    } finally {
      if (context == _session.serverContext) {
        final removed = _uninstallingPluginKeys.remove(pluginKey);
        if (removed && !_session.disposed) {
          _notify({ChangeSlice.extensions});
        }
      }
    }
  }

  Future<PluginItem?> fetchPluginDetails(String pluginId) async {
    final context = _session.serverContext;
    final parsed = PluginKey.parse(pluginId);
    final match = parsed.scope.isNotEmpty ? findPluginByKey(pluginId) : null;
    try {
      final resp = await _extensionRpc('GetPlugin', {
        'pluginId': parsed.dirName,
        if (parsed.scope.isNotEmpty) 'scope': parsed.scope,
        if (match != null && match.path.isNotEmpty) 'path': match.path,
      });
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
      return pluginRpcResponse(resp);
    } catch (e) {
      _reportCaught(method, e, null, 'DEBUG');
      return null;
    }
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
    if (!_managingSidecarIds.add(sidecarId)) return false;
    _notify({ChangeSlice.extensions});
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
          checkExtensionResponse(
            pluginRpcResponse(resp),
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
      final error = SettingsController.sanitizeConfigError(e);
      _reportCaught('SIDECARS', error);
      if (_session.disposed || context != _session.serverContext) return false;
      _session.lastError = 'Failed to manage sidecar $sidecarId: $error';
      _notify({ChangeSlice.extensions}, shellVisible: true);
      return false;
    } finally {
      if (context == _session.serverContext) {
        final removed = _managingSidecarIds.remove(sidecarId);
        if (removed && !_session.disposed) {
          _notify({ChangeSlice.extensions});
        }
      }
    }
  }

  Future<String> fetchSidecarLogs(
    String sidecarId, {
    int tailLines = 200,
  }) async {
    if (_session.disposed) return '';
    if (!_session.serverStatus.isRunning) {
      const message = 'Connect to language_server to view sidecar logs.';
      _sidecarLogsErrors[sidecarId] = message;
      _desktop.setInAppNotice(message);
      return '';
    }
    final context = _session.serverContext;
    try {
      final resp = pluginRpcResponse(
        await _rpc('GetSidecarLogs', {
          'sidecarId': sidecarId,
          'tailLines': tailLines,
        }),
      );
      if (_session.disposed || context != _session.serverContext) return '';
      checkExtensionResponse(resp, 'Could not load sidecar logs.');
      _sidecarLogsErrors.remove(sidecarId);
      return resp['logs']?.toString() ?? '';
    } catch (e) {
      final error = SettingsController.sanitizeConfigError(e);
      _reportCaught('SIDECARS', error);
      if (_session.disposed || context != _session.serverContext) return '';
      final message = 'Failed to load logs for $sidecarId: $error';
      _sidecarLogsErrors[sidecarId] = message;
      _session.lastError = message;
      _notify({ChangeSlice.extensions}, shellVisible: true);
      return '';
    }
  }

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

  PluginItem? findPluginByKey(String key) {
    final parsed = PluginKey.parse(key);
    if (parsed.scope.isNotEmpty) {
      final targetDir = parsed.dirName.trim().toLowerCase();
      if (targetDir.isEmpty) return null;
      return _plugins
              .where((plugin) => plugin.pluginKey == parsed)
              .firstOrNull ??
          _plugins
              .where(
                (plugin) =>
                    plugin.effectiveScope == parsed.scope &&
                    plugin.effectiveDirName.trim().toLowerCase() == targetDir,
              )
              .firstOrNull;
    }
    return _findPlugin(key, [
      (plugin) => [plugin.effectiveDirName],
      (plugin) => [
        plugin.catalogId,
        plugin.id,
        plugin.name,
        plugin.effectiveDisplayName,
      ],
    ]);
  }

  PluginItem? installedPluginForCatalogId(String catalogId) =>
      _findPlugin(catalogId, [
        (plugin) => [plugin.catalogId],
      ]);

  PluginItem? installedPluginForMarketplace(
    String catalogId, {
    String marketplace = '',
  }) {
    final targetId = catalogId.trim().toLowerCase();
    final targetMarket = marketplace.trim().toLowerCase();
    if (targetId.isEmpty) return null;
    return _plugins.where((plugin) {
      final info = plugin.installedFrom;
      if (info == null || info.id.trim().toLowerCase() != targetId) {
        return false;
      }
      if (targetMarket.isEmpty) return true;
      final installedMarket = info.marketplace.trim().toLowerCase();
      return installedMarket.isEmpty || installedMarket == targetMarket;
    }).firstOrNull;
  }

  static PluginItem? _matchPluginBySource(
    List<PluginItem> plugins,
    String source,
  ) {
    if (source.isEmpty) return null;
    return plugins.where((p) => p.id.isNotEmpty && p.id == source).firstOrNull ??
        plugins
            .where(
              (p) =>
                  p.effectiveDirName.isNotEmpty &&
                  p.effectiveDirName == source,
            )
            .firstOrNull ??
        plugins
            .where((p) => p.name.isNotEmpty && p.name == source)
            .firstOrNull;
  }

  static bool _isQualifiedPluginServerName(
    PluginItem plugin,
    PluginMcpServerInfo entry,
    String serverName,
  ) {
    if (entry.serverName.isEmpty ||
        entry.serverName != serverName ||
        entry.originalServerName.isEmpty ||
        entry.serverName == entry.originalServerName) {
      return false;
    }
    return (plugin.name.isNotEmpty &&
            entry.serverName == '${plugin.name}_${entry.originalServerName}') ||
        (plugin.effectiveDirName.isNotEmpty &&
            entry.serverName ==
                '${plugin.effectiveDirName}_${entry.originalServerName}') ||
        (plugin.id.isNotEmpty &&
            entry.serverName == '${plugin.id}_${entry.originalServerName}');
  }

  PluginItem? findPluginForMcpServer(McpServerItem server) {
    final source = server.pluginName.trim();
    if (source.isNotEmpty) {
      return _matchPluginBySource(_plugins, source);
    }
    if (server.name.isEmpty) return null;
    return _plugins
        .where(
          (plugin) => plugin.mcpServers.any(
            (entry) => _isQualifiedPluginServerName(plugin, entry, server.name),
          ),
        )
        .firstOrNull;
  }

  McpServerItem? findLiveMcpServerForPlugin(
    PluginItem plugin,
    PluginMcpServerInfo srv,
  ) {
    for (final live in mcp.mcpServers) {
      final owner = findPluginForMcpServer(live);
      if (owner == null ||
          owner.id != plugin.id ||
          !owner.sameIdentity(plugin)) {
        continue;
      }
      if (srv.serverName.isNotEmpty) {
        if (live.name == srv.serverName) return live;
      } else if (live.pluginName.isNotEmpty &&
          srv.originalServerName.isNotEmpty &&
          (live.name == srv.originalServerName ||
              (plugin.name.isNotEmpty &&
                  live.name == '${plugin.name}_${srv.originalServerName}'))) {
        return live;
      }
    }
    return null;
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
      mcp.applyStates(payload, slices);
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
    _slashCommandsRequest++;
    _pluginRefreshSeq++;
    _sidecarRefreshSeq++;
    _lastSlashConfigKey = null;
    _inFlightSlashConfigKey = null;
    _slashCommands = const [];
    _skills = const [];
    _rules = const [];
    _workflows = const [];
    _customizationTokenBase = const CustomizationTokenBase();
    _triggers = const [];
    _nativeMemories = null;
    _onboardingPersonas = null;
    _plugins = const [];
    _pluginsLoading = true;
    _sidecars = const [];
    _sidecarItems = const [];
    _sidecarLogsErrors.clear();
    _togglingPluginKeys.clear();
    _uninstallingPluginKeys.clear();
    _managingSidecarIds.clear();
    mcp.reset();
    mcp.markLoading();
    marketplace.clearSession();
    access.clearSession();
  }

  List<SlashCommandItem> _slashCommands = const [];
  List<SlashCommandItem> get slashCommands => _slashCommands;
  int _slashCommandsRequest = 0;
  String? _lastSlashConfigKey;
  String? _inFlightSlashConfigKey;

  Future<void> refreshSlashCommands({
    bool force = false,
    bool clearOnError = false,
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final model = _readSelectedModelOption();
    final hasModelSpecifier = model != null && model.hasValidProtocolModel;
    if (!hasModelSpecifier) {
      if (clearOnError) {
        _slashCommandsRequest++;
        _inFlightSlashConfigKey = null;
        _lastSlashConfigKey = null;
        if (_slashCommands.isNotEmpty) {
          _slashCommands = const [];
          _notify({ChangeSlice.mainConversation});
        }
      }
      return;
    }
    final slashRequest = _buildSlashCommandRequest(model);
    final configKey = jsonEncode(slashRequest);
    if (!force &&
        (configKey == _lastSlashConfigKey ||
            configKey == _inFlightSlashConfigKey)) {
      if (configKey == _lastSlashConfigKey &&
          _inFlightSlashConfigKey != null &&
          _inFlightSlashConfigKey != configKey) {
        _slashCommandsRequest++;
        _inFlightSlashConfigKey = null;
      }
      return;
    }
    final context = _session.serverContext;
    final request = ++_slashCommandsRequest;
    _inFlightSlashConfigKey = configKey;
    try {
      final cmds = await _rpc('GetSlashCommands', slashRequest);
      if (_session.disposed ||
          context != _session.serverContext ||
          request != _slashCommandsRequest) {
        return;
      }
      _slashCommands = rpcItems(
        cmds['commands'],
        SlashCommandItem.fromJson,
      ).where((command) => command.name.length > 1).toList();
      _lastSlashConfigKey = configKey;
    } catch (e) {
      _reportCaught('SLASH_COMMANDS', e, null, 'DEBUG');
      if (clearOnError &&
          !_session.disposed &&
          context == _session.serverContext &&
          request == _slashCommandsRequest) {
        _slashCommands = const [];
        _lastSlashConfigKey = null;
      }
    } finally {
      if (request == _slashCommandsRequest) {
        _inFlightSlashConfigKey = null;
      }
    }
    if (_session.disposed ||
        context != _session.serverContext ||
        request != _slashCommandsRequest) {
      return;
    }
    _notify({ChangeSlice.mainConversation});
  }

  void resetPlugins() {
    _slashCommandsRequest++;
    _pluginRefreshSeq++;
    _lastSlashConfigKey = null;
    _inFlightSlashConfigKey = null;
    _slashCommands = const [];
    mcp.reset();
    _skills = const [];
    _rules = const [];
    _workflows = const [];
    _customizationTokenBase = const CustomizationTokenBase();
    _plugins = const [];
    _pluginsLoading = false;
    _triggers = const [];
    _sidecarLogsErrors.clear();
    _togglingPluginKeys.clear();
    _uninstallingPluginKeys.clear();
    _managingSidecarIds.clear();
    _nativeMemories = null;
    _onboardingPersonas = null;
  }

  OnboardingPersonasResult? _onboardingPersonas;
  OnboardingPersonasResult? get onboardingPersonas => _onboardingPersonas;

  Future<OnboardingPersonasResult?> refreshOnboardingPersonas() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GetOnboardingPersonas');
      if (_session.disposed || context != _session.serverContext) return null;
      final parsed = OnboardingPersonasResult.fromJson(resp);
      _onboardingPersonas = parsed;
      _notify({ChangeSlice.extensions, ChangeSlice.settings});
      return parsed;
    } catch (e) {
      _reportCaught('ONBOARDING_PERSONAS', e, null, 'DEBUG');
      return null;
    }
  }

  NativeMemoriesResult? _nativeMemories;
  NativeMemoriesResult? get nativeMemories => _nativeMemories;

  Future<NativeMemoriesResult?> refreshNativeMemories({
    String scope = '',
    bool includeContent = true,
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await _rpc('ListNativeMemories', {
        'scope': scope.trim(),
        'includeContent': includeContent,
      });
      if (_session.disposed || context != _session.serverContext) return null;
      final parsed = NativeMemoriesResult.fromJson(resp);
      _nativeMemories = parsed;
      _notify({ChangeSlice.extensions});
      return parsed;
    } catch (e) {
      _reportCaught('NATIVE_MEMORIES', e, null, 'DEBUG');
      return null;
    }
  }

  Future<List<CustomizationPathsFile>> listCustomizationPathsByFile({
    String type = 'CUSTOMIZATION_TYPE_RULE',
    bool isGlobal = true,
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return const [];
    try {
      final resp = await _rpc('ListCustomizationPathsByFile', {
        'type': type,
        'isGlobal': isGlobal,
      });
      final raw =
          (resp['pathsFiles'] ?? resp['paths_files'] ?? resp['files'])
              as List<dynamic>? ??
          const [];
      return List<CustomizationPathsFile>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(CustomizationPathsFile.fromJson)
            .where((f) => f.filePath.isNotEmpty),
      );
    } catch (e) {
      _reportCaught('CUSTOMIZATION_PATHS_LIST', e, null, 'DEBUG');
      return const [];
    }
  }

  Future<bool> updateCustomizationPathsFile({
    required String filePath,
    required List<String> paths,
    String operation = 'UPDATE',
  }) async {
    final target = filePath.trim();
    if (target.isEmpty || !_session.serverStatus.isRunning) return false;
    try {
      await _rpc('UpdateCustomizationPathsFile', {
        'filePath': target,
        'paths': paths,
        'operation': operation,
      });
      unawaited(_callRefreshCustomizations());
      return true;
    } catch (e) {
      _reportCaught('CUSTOMIZATION_PATHS_UPDATE', e);
      return false;
    }
  }

  Future<List<PluginItem>> getAvailableCascadePlugins({
    String? cascadeId,
  }) async {
    if (_session.disposed || !_session.serverStatus.isRunning) return const [];
    try {
      final resp = await _rpc('GetAvailableCascadePlugins', {
        if (cascadeId != null && cascadeId.trim().isNotEmpty)
          'cascadeId': cascadeId.trim(),
      });
      return List<PluginItem>.unmodifiable(
        rpcItems(resp['plugins'], PluginItem.fromJson),
      );
    } catch (e) {
      _reportCaught('CASCADE_PLUGINS', e, null, 'DEBUG');
      return const [];
    }
  }

  Future<CommandPluginResolution?> resolveCommandPlugin({
    required String commandLine,
    String? cascadeId,
    String shellName = '',
  }) async {
    final cmd = commandLine.trim();
    if (cmd.isEmpty || !_session.serverStatus.isRunning) return null;
    try {
      final resp = await _rpc('ResolveCommandPlugin', {
        'commandLine': cmd,
        if (cascadeId != null && cascadeId.trim().isNotEmpty)
          'cascadeId': cascadeId.trim(),
        if (shellName.trim().isNotEmpty) 'shellName': shellName.trim(),
      });
      final resolved = CommandPluginResolution.fromJson(resp);
      return resolved.hasMatch ? resolved : null;
    } catch (e) {
      _reportCaught('RESOLVE_COMMAND_PLUGIN', e, null, 'DEBUG');
      return null;
    }
  }
}
