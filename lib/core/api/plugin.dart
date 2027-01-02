import 'dart:async';

import 'package:flutter/foundation.dart';

import '../controllers/plugin.dart';
import '../models.dart';

mixin PluginApi {
  @protected
  PluginController get pluginController;

  List<SlashCommandItem> get slashCommands => pluginController.slashCommands;

  List<McpServerItem> get mcpServers => pluginController.mcp.mcpServers;

  bool get mcpLoading => pluginController.mcp.mcpLoading;

  List<McpServerItem> get userMcpServers => pluginController.mcp.userMcpServers;

  List<McpServerItem> get pluginMcpServers =>
      pluginController.mcp.pluginMcpServers;

  bool isPluginMcpServer(String serverName) =>
      pluginController.mcp.isPluginMcpServer(serverName);

  bool isMcpServerToggling(String serverName) =>
      pluginController.mcp.isMcpServerToggling(serverName);

  bool isMcpServerReloading(String serverName) =>
      pluginController.mcp.isMcpServerReloading(serverName);

  bool get isReloadingAllMcpServers =>
      pluginController.mcp.isReloadingAllMcpServers;

  bool isMcpServerSigningIn(String serverName) =>
      pluginController.mcp.isMcpServerSigningIn(serverName);

  bool isPluginToggling(PluginItem plugin) =>
      pluginController.isPluginToggling(plugin);

  bool isPluginUninstalling(PluginItem plugin) =>
      pluginController.isPluginUninstalling(plugin);

  bool isSidecarBusy(String sidecarId) =>
      pluginController.isSidecarBusy(sidecarId);

  bool isPluginAuthSigningIn(String plugin, String provider) =>
      pluginController.access.isPluginAuthSigningIn(plugin, provider);

  bool isPluginAuthAccountBusy(
    String plugin,
    String provider,
    String accountId,
  ) => pluginController.access.isPluginAuthAccountBusy(
    plugin,
    provider,
    accountId,
  );

  bool isPluginPermissionGrantRevoking(PluginPermissionGrantInfo grant) =>
      pluginController.access.isPluginPermissionGrantRevoking(grant);

  bool get isUpdatingAllPlugins =>
      pluginController.marketplace.isUpdatingAllPlugins;

  List<McpServerItem> get mcpServersNeedingAuth =>
      pluginController.mcp.mcpServersNeedingAuth;

  List<CustomizationItem> get skills => pluginController.skills;

  List<CustomizationItem> get rules => pluginController.rules;

  List<CustomizationItem> get workflows => pluginController.workflows;

  List<CustomizationStateItem> get customizationStates =>
      pluginController.customizationStates;

  List<ContextProviderInfo> get contextProviders =>
      pluginController.contextProviders;

  List<CustomMarketplaceItem> get customMarketplaces =>
      pluginController.marketplace.customMarketplaces;

  bool get customMarketplacesLoading =>
      pluginController.marketplace.customMarketplacesLoading;

  List<McpResourceItem> mcpResourcesFor(String serverName) =>
      pluginController.mcp.mcpResourcesFor(serverName);

  CustomizationTokenBase get customizationTokenBase =>
      pluginController.customizationTokenBase;

  List<PluginItem> get plugins => pluginController.plugins;

  bool get pluginsLoading => pluginController.pluginsLoading;

  List<Map<String, dynamic>> get triggers => pluginController.triggers;

  List<Map<String, dynamic>> get sidecars => pluginController.sidecars;

  List<SidecarStatusItem> get sidecarItems => pluginController.sidecarItems;

  String? sidecarLogsErrorFor(String sidecarId) =>
      pluginController.sidecarLogsErrorFor(sidecarId);

  List<MarketplaceFeaturedCard> get marketplaceFeaturedCards =>
      pluginController.marketplace.marketplaceFeaturedCards;

  List<MarketplaceItem> get marketplaceItems =>
      pluginController.marketplace.marketplaceItems;

  List<MarketplaceShelfGroup> get marketplaceShelves =>
      pluginController.marketplace.marketplaceShelves;

  List<MarketplaceBundleInfo> get marketplaceBundles =>
      pluginController.marketplace.marketplaceBundles;

  bool get marketplaceLoading =>
      pluginController.marketplace.marketplaceLoading;

  String? get marketplaceError => pluginController.marketplace.marketplaceError;

  List<MarketplacePluginUpdateInfo> get pluginUpdates =>
      pluginController.marketplace.pluginUpdates;

  Set<String> get installingCatalogIds =>
      pluginController.marketplace.installingCatalogIds;

  bool isInstallingCatalogId(String catalogId) =>
      pluginController.marketplace.isInstallingCatalogId(catalogId);

  List<PluginAuthProviderInfo> pluginAuthProvidersFor(String pluginName) =>
      pluginController.access.pluginAuthProvidersFor(pluginName);

  List<PluginPermissionGrantInfo> pluginPermissionGrantsFor(
    String pluginName,
  ) => pluginController.access.pluginPermissionGrantsFor(pluginName);

  Future<void> refreshSlashCommands({
    bool force = false,
    bool clearOnError = false,
  }) => pluginController.refreshSlashCommands(
    force: force,
    clearOnError: clearOnError,
  );

  Future<void> refreshMcpServers() => pluginController.mcp.refreshMcpServers();

  Future<void> reloadMcpServers({String? serverName}) =>
      pluginController.mcp.reloadMcpServers(serverName: serverName);

  Future<void> startMcpOAuthSignIn(McpServerItem server) =>
      pluginController.mcp.startMcpOAuthSignIn(server);

  Future<bool> completeMcpOAuth(
    String serverName,
    String authorizationCode,
  ) => pluginController.mcp.completeMcpOAuth(serverName, authorizationCode);

  Future<bool> disconnectMcpOAuth(String serverName, {String? account}) =>
      pluginController.mcp.disconnectMcpOAuth(serverName, account: account);

  Future<void> toggleMcpServer(String serverName, bool enable) =>
      pluginController.mcp.toggleMcpServer(serverName, enable);

  Future<List<McpResourceItem>> listMcpResources({
    String? serverName,
    String query = '',
  }) => pluginController.mcp.listMcpResources(
    serverName: serverName,
    query: query,
  );

  Future<McpPromptResult?> getMcpPrompt({
    required String serverName,
    required String name,
    Map<String, String> arguments = const {},
  }) => pluginController.mcp.getMcpPrompt(
    serverName: serverName,
    name: name,
    arguments: arguments,
  );

  Future<List<CustomMarketplaceItem>> refreshCustomMarketplaces() =>
      pluginController.marketplace.refreshCustomMarketplaces();

  Future<bool> addCustomMarketplace({
    required String source,
    String gitRef = '',
    List<String> sparsePaths = const [],
    bool autoSync = false,
    bool validateOnly = false,
  }) => pluginController.marketplace.addCustomMarketplace(
    source: source,
    gitRef: gitRef,
    sparsePaths: sparsePaths,
    autoSync: autoSync,
    validateOnly: validateOnly,
  );

  Future<bool> syncCustomMarketplace(String name) =>
      pluginController.marketplace.syncCustomMarketplace(name);

  Future<bool> removeCustomMarketplace(String name) =>
      pluginController.marketplace.removeCustomMarketplace(name);

  Future<List<CustomizationStateItem>> refreshCustomizationStates({
    List<String>? workspaceUris,
  }) => pluginController.refreshCustomizationStates(
    workspaceUris: workspaceUris,
  );

  Future<bool> updateCustomization({
    required String path,
    required String operation,
    Map<String, dynamic>? agent,
    Map<String, dynamic>? plugin,
  }) => pluginController.updateCustomization(
    path: path,
    operation: operation,
    agent: agent,
    plugin: plugin,
  );

  Future<bool> deleteSkill(String skillId) =>
      pluginController.deleteSkill(skillId);

  Future<ExternalAgentMigrationsResult?> detectExternalAgentMigrations() =>
      pluginController.detectExternalAgentMigrations();

  Future<bool> importExternalAgentMigrations({
    List<String> selectedItemIds = const [],
    List<String> selectedSessionIds = const [],
  }) => pluginController.importExternalAgentMigrations(
    selectedItemIds: selectedItemIds,
    selectedSessionIds: selectedSessionIds,
  );

  Future<List<ContextProviderInfo>> refreshContextProviders() =>
      pluginController.refreshContextProviders();

  Future<ContextSearchResult?> searchContext({
    required String providerId,
    String query = '',
    String pageToken = '',
  }) => pluginController.searchContext(
    providerId: providerId,
    query: query,
    pageToken: pageToken,
  );

  Future<ContextProviderItem?> resolveContextUri({
    required String providerId,
    required String uri,
  }) => pluginController.resolveContextUri(providerId: providerId, uri: uri);

  NativeMemoriesResult? get nativeMemories => pluginController.nativeMemories;

  Future<NativeMemoriesResult?> refreshNativeMemories({
    String scope = '',
    bool includeContent = true,
  }) => pluginController.refreshNativeMemories(
    scope: scope,
    includeContent: includeContent,
  );

  Future<List<CustomizationPathsFile>> listCustomizationPathsByFile({
    String type = 'CUSTOMIZATION_TYPE_RULE',
    bool isGlobal = true,
  }) => pluginController.listCustomizationPathsByFile(
    type: type,
    isGlobal: isGlobal,
  );

  Future<bool> updateCustomizationPathsFile({
    required String filePath,
    required List<String> paths,
    String operation = 'UPDATE',
  }) => pluginController.updateCustomizationPathsFile(
    filePath: filePath,
    paths: paths,
    operation: operation,
  );

  Future<List<PluginItem>> getAvailableCascadePlugins({String? cascadeId}) =>
      pluginController.getAvailableCascadePlugins(cascadeId: cascadeId);

  Future<CommandPluginResolution?> resolveCommandPlugin({
    required String commandLine,
    String? cascadeId,
    String shellName = '',
  }) => pluginController.resolveCommandPlugin(
    commandLine: commandLine,
    cascadeId: cascadeId,
    shellName: shellName,
  );

  Future<bool> includeBundleMember({
    required String bundleId,
    required String memberId,
  }) => pluginController.marketplace.includeBundleMember(
    bundleId: bundleId,
    memberId: memberId,
  );

  Future<List<BuildWithGooglePluginInfo>> getBuildWithGooglePlugins() =>
      pluginController.marketplace.getBuildWithGooglePlugins();

  Future<bool> downloadBuildWithGooglePlugin(String pluginId) =>
      pluginController.marketplace.downloadBuildWithGooglePlugin(pluginId);

  OnboardingPersonasResult? get onboardingPersonas =>
      pluginController.onboardingPersonas;

  Future<OnboardingPersonasResult?> refreshOnboardingPersonas() =>
      pluginController.refreshOnboardingPersonas();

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
      pluginController.marketplace.refreshPluginUpdates();

  Future<void> dismissPluginUpdates(List<String> ids) =>
      pluginController.marketplace.dismissPluginUpdates(ids);

  Future<void> loadMarketplace({
    String query = '',
    String groupId = '',
    String sort = 'MARKETPLACE_SORT_MOST_INSTALLED',
    bool force = false,
  }) => pluginController.marketplace.loadMarketplace(
    query: query,
    groupId: groupId,
    sort: sort,
    force: force,
  );

  Future<({MarketplaceItem? item, PluginItem? previewPlugin})>
  lookupMarketplaceCustomization(
    String catalogId, {
    bool includePreview = false,
  }) => pluginController.marketplace.lookupMarketplaceCustomization(
    catalogId,
    includePreview: includePreview,
  );

  Future<bool> installMarketplaceCustomization(
    String catalogId, {
    String? bundleId,
    bool isUpgrade = false,
  }) => pluginController.marketplace.installMarketplaceCustomization(
    catalogId,
    bundleId: bundleId,
    isUpgrade: isUpgrade,
  );

  Future<int> updateAllPlugins({bool? serverRunning}) =>
      pluginController.marketplace.updateAllPlugins(
        pluginUpdates,
        serverRunning: serverRunning,
        installOne: (cid) =>
            installMarketplaceCustomization(cid, isUpgrade: true),
      );

  Future<List<PluginAuthProviderInfo>> refreshPluginAuthProviders(
    String pluginName,
  ) => pluginController.access.refreshPluginAuthProviders(pluginName);

  Future<String?> startPluginAuthSignIn({
    required String plugin,
    required String provider,
    String? accountId,
    bool addAccount = false,
  }) => pluginController.access.startPluginAuthSignIn(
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
  }) => pluginController.access.signInPluginAuthWithSecret(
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
  }) => pluginController.access.signOutPluginAuthProvider(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
  );

  Future<bool> setDefaultPluginAuthAccount({
    required String plugin,
    required String provider,
    required String accountId,
  }) => pluginController.access.setDefaultPluginAuthAccount(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
  );

  Future<bool> setPluginAuthAccountLabel({
    required String plugin,
    required String provider,
    required String accountId,
    required String label,
  }) => pluginController.access.setPluginAuthAccountLabel(
    plugin: plugin,
    provider: provider,
    accountId: accountId,
    label: label,
  );

  Future<List<PluginPermissionGrantInfo>> refreshPluginPermissionGrants(
    String pluginName,
  ) => pluginController.access.refreshPluginPermissionGrants(pluginName);

  Future<bool> revokePluginPermissionGrant(PluginPermissionGrantInfo grant) =>
      pluginController.access.revokePluginPermissionGrant(grant);

  Future<bool> manageSidecar(String sidecarId, String action) =>
      pluginController.manageSidecar(sidecarId, action);

  Future<String> fetchSidecarLogs(String sidecarId, {int tailLines = 200}) =>
      pluginController.fetchSidecarLogs(sidecarId, tailLines: tailLines);

  Future<({String html, String mimeType, String metaJson})?>
  fetchMcpAppResource(String serverName, String uri) =>
      pluginController.mcp.fetchMcpAppResource(serverName, uri);

  Future<Map<String, dynamic>?> launchMcpApp(
    String serverName,
    String toolName, {
    String argumentsJson = '{}',
    String? cascadeId,
  }) => pluginController.mcp.launchMcpApp(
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
  }) => pluginController.mcp.callMcpAppTool(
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

  PluginItem? installedPluginForMarketplace(
    String catalogId, {
    String marketplace = '',
  }) => pluginController.installedPluginForMarketplace(
    catalogId,
    marketplace: marketplace,
  );

  MarketplacePluginUpdateInfo? pluginUpdateFor(PluginItem plugin) =>
      pluginController.marketplace.pluginUpdateFor(plugin);

  PluginItem? findPluginForMcpServer(McpServerItem server) =>
      pluginController.findPluginForMcpServer(server);

  McpServerItem? findLiveMcpServerForPlugin(
    PluginItem plugin,
    PluginMcpServerInfo server,
  ) => pluginController.findLiveMcpServerForPlugin(plugin, server);

  PluginThemeInfo? get activePluginTheme => pluginController.activePluginTheme;

  Future<void> setActivePluginTheme(String? themeId) =>
      pluginController.setActivePluginTheme(themeId);

  Future<void> openExternalPluginUrl(String url) =>
      pluginController.openExternalPluginUrl(url);
}
