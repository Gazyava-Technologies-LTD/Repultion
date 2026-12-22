import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../controllers/preferences.dart';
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

  String? get cloudUnavailableReason =>
      serverPreferences.cloudUnavailableReason;

  RemoteControlInfo get remoteControlInfo =>
      serverPreferences.remoteControlInfo;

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

  void refreshAlphaGateState() => backendUpdates.refreshAlphaGateState();

  void setAlphaChannelOverride(bool next) =>
      backendUpdates.setAlphaChannelOverride(next);

  Future<void> checkBackendUpdates({bool silent = false}) =>
      backendUpdates.checkBackendUpdates(silent: silent);

  Future<void> switchBackendBinary(String binaryPath) =>
      backendUpdates.switchBackendBinary(binaryPath);

  Future<void> installAndSwitchBackendVersion(HubReleaseInfo release) =>
      backendUpdates.installAndSwitchBackendVersion(release);

  Future<void> applyBackendUpdate() => backendUpdates.applyBackendUpdate();

  Future<void> openBackendChangelog() => backendUpdates.openBackendChangelog();

  List<String> get wslDistros => desktopService.wslDistros;

  String? get inAppNotice => desktopService.inAppNotice;

  Map<String, dynamic> readClipboardMediaSync() =>
      desktopService.readClipboardMediaSync();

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

  /// Launches a new independent AgyClient window, optionally opening [workspaceUri].
  Future<void> openNewWindow({String? workspaceUri}) =>
      desktopService.openNewWindow(workspaceUri: workspaceUri);
}
