import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../controllers/preferences.dart';
import '../controllers/remote.dart';
import '../controllers/settings.dart';
import '../models.dart';
import '../services/desktop.dart';
import '../updates/backend.dart';

mixin SettingsApi {
  @protected
  SettingsController get settingsController;

  @protected
  ServerPreferences get serverPreferences;

  @protected
  BackendUpdates get backendUpdates;

  @protected
  DesktopService get desktopService;

  @protected
  RemoteController get remoteController;

  @visibleForTesting
  Stream<FileSystemEvent> Function(Directory)? get debugSettingsWatcher =>
      settingsController.debugSettingsWatcher;

  @visibleForTesting
  set debugSettingsWatcher(
    Stream<FileSystemEvent> Function(Directory)? value,
  ) => settingsController.debugSettingsWatcher = value;

  @visibleForTesting
  Future<ClientSettings> Function(ClientSettings, ClientSettings)?
  get debugPersistClientSettings =>
      settingsController.debugPersistClientSettings;

  @visibleForTesting
  set debugPersistClientSettings(
    Future<ClientSettings> Function(ClientSettings, ClientSettings)? value,
  ) => settingsController.debugPersistClientSettings = value;

  GeminiUserSettings get geminiUserSettings =>
      settingsController.geminiUserSettings;

  Map<String, dynamic> get userSettingsRaw =>
      settingsController.geminiUserSettings.toJsonPatch();

  Future<void> loadGeminiUserSettings() =>
      settingsController.loadGeminiUserSettings();

  Future<void> updateGeminiUserSettings(GeminiUserSettings next) =>
      settingsController.updateGeminiUserSettings(next);

  void updateClientSettings(ClientSettings next) =>
      settingsController.updateClientSettings(next);

  double? get inspectorWidth => settingsController.inspectorWidth;

  void setInspectorWidth(double? width) =>
      settingsController.setInspectorWidth(width);

  int get homeGreetingNext => settingsController.homeGreetingNext;

  int consumeHomeGreetingIndex() =>
      settingsController.consumeHomeGreetingIndex();

  List<CustomModelConfig> get customModels => settingsController.customModels;

  String? get cloudUnavailableReason =>
      serverPreferences.cloudUnavailableReason;

  RemoteControlInfo get remoteControlInfo =>
      serverPreferences.remoteControlInfo;

  RemoteControlPairingSecret? get remoteControlPairing =>
      serverPreferences.remoteControlPairing;

  bool get mintingRemoteControlPairing =>
      serverPreferences.mintingRemoteControlPairing;

  List<RemoteControlSessionItem> get remoteControlSessions =>
      serverPreferences.remoteControlSessions;

  Future<RemoteControlPairingSecret?> mintRemoteControlPairingSecret() =>
      serverPreferences.mintRemoteControlPairingSecret();

  Future<bool> unpairRemoteControlDevice(String clientInstanceId) =>
      serverPreferences.unpairRemoteControlDevice(clientInstanceId);

  String get globalPermissionPreset => serverPreferences.globalPermissionPreset;

  String get effectivePermissionPreset =>
      serverPreferences.effectivePermissionPreset;

  Map<String, dynamic> get permissionSettingsRaw =>
      serverPreferences.permissionSettingsRaw;

  void setPlannerMode(String mode) => serverPreferences.setPlannerMode(mode);

  void setExecutionMode(String mode) =>
      serverPreferences.setExecutionMode(mode);

  Future<void> setPermissionPreset(
    String preset, {
    bool saveAsGlobal = false,
  }) =>
      serverPreferences.setPermissionPreset(preset, saveAsGlobal: saveAsGlobal);

  void selectModel(ModelOption option) => serverPreferences.selectModel(option);

  void selectDefaultModel(ModelOption option) =>
      serverPreferences.selectDefaultModel(option);

  Future<void> refreshCloudEnvironments() =>
      serverPreferences.refreshCloudEnvironments();

  Future<void> refreshServerSettings() =>
      serverPreferences.refreshServerSettings();

  BackendUpdateStatus get backendUpdateStatus =>
      backendUpdates.backendUpdateStatus;

  bool get showBackendUpdateBanner => backendUpdates.showBackendUpdateBanner;

  bool get checkingBackendUpdates => backendUpdates.checkingBackendUpdates;

  bool get applyingBackendUpdate => backendUpdates.applyingBackendUpdate;

  String? get installingBackendVersion =>
      backendUpdates.installingBackendVersion;

  String? get deletingBackendVersion => backendUpdates.deletingBackendVersion;

  bool get isDeletingBackend => backendUpdates.isDeletingBackend;

  bool canDeleteBackendVersion(InstalledBackendVersion installed) =>
      backendUpdates.canDeleteBackendVersion(installed);

  List<InstalledBackendVersion> get deletableManagedBackends =>
      backendUpdates.deletableManagedBackends;

  Future<bool> deleteManagedBackendVersion(String version) =>
      backendUpdates.deleteManagedBackendVersion(version);

  Future<int> deleteUnusedManagedBackends() =>
      backendUpdates.deleteUnusedManagedBackends();

  String get backendInstallStage => backendUpdates.backendInstallStage;

  double? get backendInstallProgress => backendUpdates.backendInstallProgress;

  String get alphaGateState => backendUpdates.alphaGateState;

  bool get alphaGateCanRestore => backendUpdates.alphaGateCanRestore;

  bool get effectiveAlphaOverride => backendUpdates.effectiveAlphaOverride;

  String? get activeBackendBinaryPath => backendUpdates.activeBackendBinaryPath;

  void dismissBackendUpdateBanner() =>
      backendUpdates.dismissBackendUpdateBanner();

  Directory? get managedBackendsOverrideDir =>
      backendUpdates.managedBackendsOverrideDir;

  String get effectiveBackendsFolderPath =>
      backendUpdates.effectiveBackendsFolderPath;

  Future<void> refreshAlphaGateState() => backendUpdates.refreshAlphaGateState();

  void setAlphaChannelOverride(bool next) =>
      backendUpdates.setAlphaChannelOverride(next);

  Future<void> checkBackendUpdates({bool silent = false}) =>
      backendUpdates.checkBackendUpdates(silent: silent);

  Future<void> switchBackendBinary(String binaryPath) =>
      backendUpdates.switchBackendBinary(binaryPath);

  Future<void> installAndSwitchBackendVersion(HubReleaseInfo release) =>
      backendUpdates.installAndSwitchBackendVersion(release);

  bool backendNeedsReinstall(InstalledBackendVersion installed) =>
      backendUpdates.backendNeedsReinstall(installed);

  Future<void> reinstallBackendVersion(String version) =>
      backendUpdates.reinstallBackendVersion(version);

  @visibleForTesting
  set debugVerifyInstalledBackend(Future<void> Function(String path)? verify) =>
      backendUpdates.debugVerifyInstalledBackend = verify;

  Future<void> applyBackendUpdate() => backendUpdates.applyBackendUpdate();

  Future<void> openBackendChangelog() => backendUpdates.openBackendChangelog();

  List<String> get wslDistros => desktopService.wslDistros;

  String? get inAppNotice => desktopService.inAppNotice;

  Future<Map<String, dynamic>> readClipboardMedia() =>
      desktopService.readClipboardMedia();

  void setLastError(String message) => desktopService.setLastError(message);

  void setInAppNotice(String message) => desktopService.setInAppNotice(message);

  void clearInAppNotice() => desktopService.clearInAppNotice();

  void triggerTestNotification() => desktopService.triggerTestNotification();

  Future<void> refreshWslDistros() => desktopService.refreshWslDistros();

  Future<void> openWslTerminal(String distro) =>
      desktopService.openWslTerminal(distro);

  Future<void> openWslFiles(String distro) =>
      desktopService.openWslFiles(distro);

  Future<void> openSystemNotificationSettings() =>
      desktopService.openSystemNotificationSettings();

  /// Launches a new Repultion window, optionally opening [workspaceUri].
  /// The new window must use another account profile; an account already open
  /// in this window is refused on startup.
  Future<void> openNewWindow({String? workspaceUri}) =>
      desktopService.openNewWindow(workspaceUri: workspaceUri);

  List<RemoteHostDescriptor> get availableRemotes =>
      remoteController.availableRemotes;

  Map<String, RemoteHostDescriptor> get connectedRemotes =>
      remoteController.connectedRemotes;

  String? get activeRemoteId => remoteController.activeRemoteId;

  RemoteHostDescriptor? get activeRemote => remoteController.activeRemote;

  bool get isSshRemoteActive => remoteController.isSshRemoteActive;

  bool get loadingRemotes => remoteController.loadingRemotes;

  String? get connectingRemoteHop => remoteController.connectingRemoteHop;

  bool get isConnectingRemote => remoteController.isConnectingRemote;

  RemoteConnectionPrompt? get pendingRemotePrompt =>
      remoteController.pendingPrompt;

  String? get remoteConnectError => remoteController.connectError;

  String? connectedRemoteIdForHop(String remoteMultiHop) =>
      remoteController.connectedRemoteIdForHop(remoteMultiHop);

  Future<void> refreshRemotes() => remoteController.refreshRemotes();

  Future<({bool ok, String? remoteId, String? error})> connectRemote(
    String hostOrMultiHop, {
    String? name,
    String? identityFile,
    bool clearIdentityFile = false,
    bool save = false,
  }) => remoteController.connectRemote(
    hostOrMultiHop,
    name: name,
    identityFile: identityFile,
    clearIdentityFile: clearIdentityFile,
    save: save,
  );

  Future<bool> saveRemoteHost(
    String hostOrMultiHop, {
    String? name,
    String? identityFile,
    bool clearIdentityFile = false,
  }) => remoteController.saveRemoteHost(
    hostOrMultiHop,
    name: name,
    identityFile: identityFile,
    clearIdentityFile: clearIdentityFile,
  );

  Future<bool> respondToRemotePrompt(String response) =>
      remoteController.respondToPrompt(response);

  void cancelRemoteConnect() => remoteController.cancelConnect();

  Future<bool> disconnectRemote(String remoteId) =>
      remoteController.disconnectRemote(remoteId);

  Future<void> selectRemoteHost(String? remoteId) =>
      remoteController.selectRemoteHost(remoteId);
}
