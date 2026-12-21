import 'dart:async';

import 'package:flutter/foundation.dart';

import '../controllers/plugin.dart';
import '../models.dart';

mixin PluginApi {
  @protected
  PluginController get pluginController;

  List<SlashCommandItem> get slashCommands => pluginController.slashCommands;

  List<McpServerItem> get mcpServers => pluginController.mcpServers;

  List<McpServerItem> get mcpServersNeedingAuth =>
      pluginController.mcpServersNeedingAuth;

  List<CustomizationItem> get skills => pluginController.skills;

  List<CustomizationItem> get rules => pluginController.rules;

  List<CustomizationItem> get workflows => pluginController.workflows;

  CustomizationTokenBase get customizationTokenBase =>
      pluginController.customizationTokenBase;

  List<PluginItem> get plugins => pluginController.plugins;

  List<Map<String, dynamic>> get triggers => pluginController.triggers;

  List<Map<String, dynamic>> get sidecars => pluginController.sidecars;

  List<SidecarStatusItem> get sidecarItems => pluginController.sidecarItems;

  List<MarketplaceFeaturedCard> get marketplaceFeaturedCards =>
      pluginController.marketplaceFeaturedCards;

  List<MarketplaceItem> get marketplaceItems =>
      pluginController.marketplaceItems;

  List<MarketplaceShelfGroup> get marketplaceShelves =>
      pluginController.marketplaceShelves;

  List<MarketplaceBundleInfo> get marketplaceBundles =>
      pluginController.marketplaceBundles;

  bool get marketplaceLoading => pluginController.marketplaceLoading;

  String? get marketplaceError => pluginController.marketplaceError;

  List<MarketplacePluginUpdateInfo> get pluginUpdates =>
      pluginController.pluginUpdates;

  Set<String> get installingCatalogIds => pluginController.installingCatalogIds;

  bool isInstallingCatalogId(String catalogId) =>
      pluginController.isInstallingCatalogId(catalogId);

  List<PluginAuthProviderInfo> pluginAuthProvidersFor(String pluginName) =>
      pluginController.pluginAuthProvidersFor(pluginName);

  List<PluginPermissionGrantInfo> pluginPermissionGrantsFor(
    String pluginName,
  ) => pluginController.pluginPermissionGrantsFor(pluginName);

  Future<void> refreshSlashCommands() =>
      pluginController.refreshSlashCommands();

  Future<void> refreshMcpServers() => pluginController.refreshMcpServers();

  Future<void> reloadMcpServers() => pluginController.reloadMcpServers();

  Future<void> startMcpOAuthSignIn(McpServerItem server) =>
      pluginController.startMcpOAuthSignIn(server);

  Future<void> toggleMcpServer(String serverName, bool enable) =>
      pluginController.toggleMcpServer(serverName, enable);

  Future<void> refreshCustomizations() =>
      pluginController.refreshCustomizations();

  Future<void> refreshPlugins() => pluginController.refreshPlugins();

  Future<void> refreshTriggersAndSidecars() =>
      pluginController.refreshTriggersAndSidecars();

  Future<bool> togglePluginEnabled(PluginItem plugin, bool enabled) =>
      pluginController.togglePluginEnabled(plugin, enabled);

  Future<bool> savePluginMcpVariables(
    PluginItem plugin,
    String serverName,
    Map<String, String> variables, {
    String? liveServerName,
  }) => pluginController.savePluginMcpVariables(
    plugin,
    serverName,
    variables,
    liveServerName: liveServerName,
  );

  Future<bool> uninstallPlugin(PluginItem plugin) =>
      pluginController.uninstallPlugin(plugin);

  Future<PluginItem?> fetchPluginDetails(String pluginId) =>
      pluginController.fetchPluginDetails(pluginId);

  Future<void> refreshPluginUpdates() =>
      pluginController.refreshPluginUpdates();

  Future<void> dismissPluginUpdates(List<String> ids) =>
      pluginController.dismissPluginUpdates(ids);

  Future<void> loadMarketplace({
    String query = '',
    String groupId = '',
    String sort = 'MARKETPLACE_SORT_MOST_INSTALLED',
    bool force = false,
  }) => pluginController.loadMarketplace(
    query: query,
    groupId: groupId,
    sort: sort,
    force: force,
  );

  Future<({MarketplaceItem? item, PluginItem? previewPlugin})>
  lookupMarketplaceCustomization(
    String catalogId, {
    bool includePreview = false,
  }) => pluginController.lookupMarketplaceCustomization(
    catalogId,
    includePreview: includePreview,
  );

  Future<bool> installMarketplaceCustomization(
    String catalogId, {
    String? bundleId,
    bool isUpgrade = false,
  }) => pluginController.installMarketplaceCustomization(
    catalogId,
    bundleId: bundleId,
    isUpgrade: isUpgrade,
  );

  Future<List<PluginAuthProviderInfo>> refreshPluginAuthProviders(
    String pluginName,
  ) => pluginController.refreshPluginAuthProviders(pluginName);

  Future<String?> startPluginAuthSignIn({
    required String plugin,
    required String provider,
    String? accountId,
    bool addAccount = false,
  }) => pluginController.startPluginAuthSignIn(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
    addAccount: addAccount,
  );

  Future<bool> signInPluginAuthWithSecret({
    required String plugin,
    required String provider,
    required String secret,
    String? accountId,
    bool addAccount = false,
  }) => pluginController.signInPluginAuthWithSecret(
    plugin: plugin,
    provider: provider,
    secret: secret,
    accountId: accountId,
    addAccount: addAccount,
  );

  Future<bool> signOutPluginAuthProvider({
    required String plugin,
    required String provider,
    required String accountId,
  }) => pluginController.signOutPluginAuthProvider(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
  );

  Future<bool> setDefaultPluginAuthAccount({
    required String plugin,
    required String provider,
    required String accountId,
  }) => pluginController.setDefaultPluginAuthAccount(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
  );

  Future<bool> setPluginAuthAccountLabel({
    required String plugin,
    required String provider,
    required String accountId,
    required String label,
  }) => pluginController.setPluginAuthAccountLabel(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
    label: label,
  );

  Future<List<PluginPermissionGrantInfo>> refreshPluginPermissionGrants(
    String pluginName,
  ) => pluginController.refreshPluginPermissionGrants(pluginName);

  Future<bool> revokePluginPermissionGrant(PluginPermissionGrantInfo grant) =>
      pluginController.revokePluginPermissionGrant(grant);

  Future<bool> manageSidecar(String sidecarId, String action) =>
      pluginController.manageSidecar(sidecarId, action);

  Future<String> fetchSidecarLogs(String sidecarId, {int tailLines = 200}) =>
      pluginController.fetchSidecarLogs(sidecarId, tailLines: tailLines);

  Future<({String html, String mimeType, String metaJson})?>
  fetchMcpAppResource(String serverName, String uri) =>
      pluginController.fetchMcpAppResource(serverName, uri);

  Future<Map<String, dynamic>?> launchMcpApp(
    String serverName,
    String toolName, {
    String argumentsJson = '{}',
    String? cascadeId,
  }) => pluginController.launchMcpApp(
    serverName,
    toolName,
    argumentsJson: argumentsJson,
    cascadeId: cascadeId,
  );

  Future<Map<String, dynamic>?> callMcpAppTool(
    String serverName,
    String toolName,
    String argumentsJson, {
    String? appResourceUri,
    String? cascadeId,
  }) => pluginController.callMcpAppTool(
    serverName,
    toolName,
    argumentsJson,
    appResourceUri: appResourceUri,
    cascadeId: cascadeId,
  );

  PluginItem? findPluginByKey(String key) =>
      pluginController.findPluginByKey(key);

  PluginItem? installedPluginForCatalogId(String catalogId) =>
      pluginController.installedPluginForCatalogId(catalogId);

  MarketplacePluginUpdateInfo? pluginUpdateFor(PluginItem plugin) =>
      pluginController.pluginUpdateFor(plugin);

  PluginItem? findPluginForMcpServer(String serverName) =>
      pluginController.findPluginForMcpServer(serverName);

  PluginThemeInfo? get activePluginTheme => pluginController.activePluginTheme;

  Future<void> setActivePluginTheme(String? themeId) =>
      pluginController.setActivePluginTheme(themeId);

  Future<void> openExternalPluginUrl(String url) =>
      pluginController.openExternalPluginUrl(url);
}
