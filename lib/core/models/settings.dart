import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show TargetPlatform;

import 'account.dart';

class ClientSettings {
  const ClientSettings({
    this.languageServerPath,
    this.managedBackendsDir,
    this.uiLanguage = 'en',
    this.themeMode = 'system',
    this.windowTitleBarStyle = 'auto',
    this.seedColorArgb = 0xFF1A73E8,
    this.useDynamicColor = true,
    this.activePluginThemeId,
    this.activeWorkspaceUri,
    this.recentWorkspaces = const [],
    this.selectedModel,
    this.codeFontSize = 13.0,
    this.showThinking = true,
    this.showToolSteps = true,
    this.autoStartServer = true,
    this.activeAccountId = 'default',
    this.accounts = const [],
    this.interfaceLayout = 'engineering',
    this.queuedMessageDelivery = 'queue',
    this.sendKeyMode = 'enter',
    this.preventSleep = false,
    this.notifyTaskComplete = true,
    this.notifyPermissionPrompt = true,
    this.notifySound = false,
    this.executionMode = 'local',
    this.plannerMode = 'planning',
    this.killOnExitJob = true,
    this.alphaChannelOverride = false,
    this.conversationWidth = 'standard',
    this.showContextWindow = true,
    this.loadRemoteImages = false,
    this.sharedQuotaSubscription = false,
    this.voiceEngine = 'antigravity',
    this.voiceModelId = 'giga-am-v4-ru-en',
    this.voiceLanguage = 'auto',
    this.voiceInputDevice,
    this.voiceRuntimePath,
    this.voiceApiUrl = 'https://api.groq.com/openai/v1/audio/transcriptions',
    this.voiceApiModel = 'whisper-large-v3-turbo',
    this.voiceApiKey = '',
    this.voiceModeVoice = '',
    this.voiceModeSpeed = 1.0,
    this.memrovaEnabled = false,
    this.memrovaUrl = 'http://127.0.0.1:4190',
    this.memrovaToken = '',
    this.memrovaDeviceId = '',
    this.memrovaProjectId = '',
    this.memrovaProjectBindings = const {},
    this.memrovaAutoSync = true,
    this.memrovaSwarmAutoHandoff = true,
    this.memrovaCliPath = '',
    this.memrovaHomePath = '',
  });

  final String? languageServerPath;
  final String? managedBackendsDir;
  final String uiLanguage;
  final String themeMode; // system | light | dark
  final String windowTitleBarStyle; // auto | flutter | native
  final int seedColorArgb;
  final bool useDynamicColor;
  final String? activePluginThemeId;
  final String? activeWorkspaceUri;
  final List<String> recentWorkspaces;
  final String? selectedModel;
  final double codeFontSize;
  final bool showThinking;
  final bool showToolSteps;
  final bool autoStartServer;
  final String activeAccountId;
  final List<AccountProfile> accounts;
  final String interfaceLayout; // engineering | knowledge
  final String queuedMessageDelivery; // queue | immediate
  final String sendKeyMode; // enter | ctrl_enter
  final bool preventSleep;
  final bool notifyTaskComplete;
  final bool notifyPermissionPrompt;
  final bool notifySound;
  final String executionMode; // local | cloud
  final String plannerMode; // planning | fast
  final bool killOnExitJob;
  final bool alphaChannelOverride;
  final String conversationWidth; // compact | standard | wide | full
  final bool showContextWindow;
  final bool loadRemoteImages;
  final bool sharedQuotaSubscription;
  final String voiceEngine; // local | openai_compatible
  final String voiceModelId;
  final String voiceLanguage; // auto | ru | en | ...
  final String? voiceInputDevice;
  final String? voiceRuntimePath;
  final String voiceApiUrl;
  final String voiceApiModel;
  final String voiceApiKey;
  final String voiceModeVoice;
  final double voiceModeSpeed;
  final bool memrovaEnabled;
  final String memrovaUrl;
  final String memrovaToken;
  final String memrovaDeviceId;
  final String memrovaProjectId;
  final Map<String, String> memrovaProjectBindings;
  final bool memrovaAutoSync;
  final bool memrovaSwarmAutoHandoff;
  final String memrovaCliPath;
  final String memrovaHomePath;

  double get conversationMaxWidth => switch (conversationWidth) {
        'compact' => 700.0,
        'wide' => 1040.0,
        'full' => double.infinity,
        _ => 820.0,
      };

  static bool isLinuxTilingWmEnv([Map<String, String>? env]) {
    final map = env ?? Platform.environment;
    if ((map['HYPRLAND_INSTANCE_SIGNATURE'] ?? '').isNotEmpty ||
        (map['SWAYSOCK'] ?? '').isNotEmpty ||
        (map['NIRI_SOCKET'] ?? '').isNotEmpty ||
        (map['I3SOCK'] ?? '').isNotEmpty) {
      return true;
    }
    final desktop =
        '${map['XDG_CURRENT_DESKTOP'] ?? ''} ${map['XDG_SESSION_DESKTOP'] ?? ''}'
            .toLowerCase();
    for (final wm in const ['hyprland', 'sway', 'niri', 'river', 'i3', 'bspwm']) {
      if (desktop.contains(wm)) return true;
    }
    return false;
  }

  /// Resolves whether the custom Flutter titlebar should be shown instead of
  /// the OS-native titlebar/GTK headerbar.
  bool useFlutterTitleBarFor(
    TargetPlatform platform, {
    Map<String, String>? env,
  }) {
    if (windowTitleBarStyle == 'flutter') return true;
    if (windowTitleBarStyle == 'native') return false;
    if (platform == TargetPlatform.windows) return true;
    if (platform == TargetPlatform.linux) {
      return isLinuxTilingWmEnv(env);
    }
    return false;
  }

  ClientSettings copyWith({
    String? languageServerPath,
    bool clearLanguageServerPath = false,
    String? managedBackendsDir,
    bool clearManagedBackendsDir = false,
    String? uiLanguage,
    String? themeMode,
    String? windowTitleBarStyle,
    int? seedColorArgb,
    bool? useDynamicColor,
    String? activePluginThemeId,
    bool clearActivePluginThemeId = false,
    String? activeWorkspaceUri,
    bool clearActiveWorkspaceUri = false,
    List<String>? recentWorkspaces,
    String? selectedModel,
    double? codeFontSize,
    bool? showThinking,
    bool? showToolSteps,
    bool? autoStartServer,
    String? activeAccountId,
    List<AccountProfile>? accounts,
    String? interfaceLayout,
    String? queuedMessageDelivery,
    String? sendKeyMode,
    bool? preventSleep,
    bool? notifyTaskComplete,
    bool? notifyPermissionPrompt,
    bool? notifySound,
    String? executionMode,
    String? plannerMode,
    bool? killOnExitJob,
    bool? alphaChannelOverride,
    String? conversationWidth,
    bool? showContextWindow,
    bool? loadRemoteImages,
    bool? sharedQuotaSubscription,
    String? voiceEngine,
    String? voiceModelId,
    String? voiceLanguage,
    String? voiceInputDevice,
    bool clearVoiceInputDevice = false,
    String? voiceRuntimePath,
    bool clearVoiceRuntimePath = false,
    String? voiceApiUrl,
    String? voiceApiModel,
    String? voiceApiKey,
    String? voiceModeVoice,
    double? voiceModeSpeed,
    bool? memrovaEnabled,
    String? memrovaUrl,
    String? memrovaToken,
    String? memrovaDeviceId,
    String? memrovaProjectId,
    Map<String, String>? memrovaProjectBindings,
    bool? memrovaAutoSync,
    bool? memrovaSwarmAutoHandoff,
    String? memrovaCliPath,
    String? memrovaHomePath,
  }) {
    return ClientSettings(
      languageServerPath: clearLanguageServerPath
          ? null
          : (languageServerPath ?? this.languageServerPath),
      managedBackendsDir: clearManagedBackendsDir
          ? null
          : (managedBackendsDir ?? this.managedBackendsDir),
      uiLanguage: uiLanguage ?? this.uiLanguage,
      themeMode: themeMode ?? this.themeMode,
      windowTitleBarStyle: windowTitleBarStyle ?? this.windowTitleBarStyle,
      seedColorArgb: seedColorArgb ?? this.seedColorArgb,
      useDynamicColor: useDynamicColor ?? this.useDynamicColor,
      activePluginThemeId: clearActivePluginThemeId
          ? null
          : (activePluginThemeId ?? this.activePluginThemeId),
      activeWorkspaceUri: clearActiveWorkspaceUri
          ? null
          : (activeWorkspaceUri ?? this.activeWorkspaceUri),
      recentWorkspaces: recentWorkspaces ?? this.recentWorkspaces,
      selectedModel: selectedModel ?? this.selectedModel,
      codeFontSize: codeFontSize ?? this.codeFontSize,
      showThinking: showThinking ?? this.showThinking,
      showToolSteps: showToolSteps ?? this.showToolSteps,
      autoStartServer: autoStartServer ?? this.autoStartServer,
      activeAccountId: activeAccountId ?? this.activeAccountId,
      accounts: accounts ?? this.accounts,
      interfaceLayout: interfaceLayout ?? this.interfaceLayout,
      queuedMessageDelivery:
          queuedMessageDelivery ?? this.queuedMessageDelivery,
      sendKeyMode: sendKeyMode ?? this.sendKeyMode,
      preventSleep: preventSleep ?? this.preventSleep,
      notifyTaskComplete: notifyTaskComplete ?? this.notifyTaskComplete,
      notifyPermissionPrompt:
          notifyPermissionPrompt ?? this.notifyPermissionPrompt,
      notifySound: notifySound ?? this.notifySound,
      executionMode: executionMode ?? this.executionMode,
      plannerMode: plannerMode ?? this.plannerMode,
      killOnExitJob: killOnExitJob ?? this.killOnExitJob,
      alphaChannelOverride: alphaChannelOverride ?? this.alphaChannelOverride,
      conversationWidth: conversationWidth ?? this.conversationWidth,
      showContextWindow: showContextWindow ?? this.showContextWindow,
      loadRemoteImages: loadRemoteImages ?? this.loadRemoteImages,
      sharedQuotaSubscription:
          sharedQuotaSubscription ?? this.sharedQuotaSubscription,
      voiceEngine: voiceEngine ?? this.voiceEngine,
      voiceModelId: voiceModelId ?? this.voiceModelId,
      voiceLanguage: voiceLanguage ?? this.voiceLanguage,
      voiceInputDevice: clearVoiceInputDevice
          ? null
          : (voiceInputDevice ?? this.voiceInputDevice),
      voiceRuntimePath: clearVoiceRuntimePath
          ? null
          : (voiceRuntimePath ?? this.voiceRuntimePath),
      voiceApiUrl: voiceApiUrl ?? this.voiceApiUrl,
      voiceApiModel: voiceApiModel ?? this.voiceApiModel,
      voiceApiKey: voiceApiKey ?? this.voiceApiKey,
      voiceModeVoice: voiceModeVoice ?? this.voiceModeVoice,
      voiceModeSpeed: voiceModeSpeed ?? this.voiceModeSpeed,
      memrovaEnabled: memrovaEnabled ?? this.memrovaEnabled,
      memrovaUrl: memrovaUrl ?? this.memrovaUrl,
      memrovaToken: memrovaToken ?? this.memrovaToken,
      memrovaDeviceId: memrovaDeviceId ?? this.memrovaDeviceId,
      memrovaProjectId: memrovaProjectId ?? this.memrovaProjectId,
      memrovaProjectBindings:
          memrovaProjectBindings ?? this.memrovaProjectBindings,
      memrovaAutoSync: memrovaAutoSync ?? this.memrovaAutoSync,
      memrovaSwarmAutoHandoff:
          memrovaSwarmAutoHandoff ?? this.memrovaSwarmAutoHandoff,
      memrovaCliPath: memrovaCliPath ?? this.memrovaCliPath,
      memrovaHomePath: memrovaHomePath ?? this.memrovaHomePath,
    );
  }

  factory ClientSettings.fromJson(Map<String, dynamic> json) => ClientSettings(
        languageServerPath: json['languageServerPath'] as String?,
        managedBackendsDir: json['managedBackendsDir'] as String?,
        uiLanguage: switch (json['uiLanguage']) {
          'lv' => 'lv',
          'ru' => 'ru',
          _ => 'en',
        },
        themeMode: json['themeMode'] as String? ?? 'system',
        windowTitleBarStyle: switch (json['windowTitleBarStyle']) {
          'flutter' => 'flutter',
          'native' => 'native',
          _ => 'auto',
        },
        seedColorArgb: (json['seedColorArgb'] as num?)?.toInt() ?? 0xFF1A73E8,
        useDynamicColor: json['useDynamicColor'] as bool? ?? true,
        activePluginThemeId: json['activePluginThemeId'] is String
            ? json['activePluginThemeId'] as String
            : null,
        activeWorkspaceUri: json['activeWorkspaceUri'] as String?,
        recentWorkspaces: (json['recentWorkspaces'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(),
        selectedModel: json['selectedModel'] as String?,
        codeFontSize: (json['codeFontSize'] as num?)?.toDouble() ?? 13.0,
        showThinking: json['showThinking'] as bool? ?? true,
        showToolSteps: json['showToolSteps'] as bool? ?? true,
        autoStartServer: json['autoStartServer'] as bool? ?? true,
        activeAccountId: json['activeAccountId'] as String? ?? 'default',
        accounts: (json['accounts'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(AccountProfile.fromJson)
            .toList(),
        interfaceLayout: json['interfaceLayout'] as String? ?? 'engineering',
        queuedMessageDelivery:
            json['queuedMessageDelivery'] as String? ?? 'queue',
        sendKeyMode: json['sendKeyMode'] as String? ?? 'enter',
        preventSleep: json['preventSleep'] as bool? ?? false,
        notifyTaskComplete: json['notifyTaskComplete'] as bool? ?? true,
        notifyPermissionPrompt: json['notifyPermissionPrompt'] as bool? ?? true,
        notifySound: json['notifySound'] as bool? ?? false,
        executionMode: json['executionMode'] as String? ?? 'local',
        plannerMode: json['plannerMode'] == 'fast' ? 'fast' : 'planning',
        killOnExitJob: json['killOnExitJob'] as bool? ?? true,
        alphaChannelOverride: json['alphaChannelOverride'] as bool? ?? false,
        conversationWidth: json['conversationWidth'] as String? ?? 'standard',
        showContextWindow: json['showContextWindow'] as bool? ?? true,
        loadRemoteImages: json['loadRemoteImages'] == true,
        sharedQuotaSubscription: json['sharedQuotaSubscription'] == true,
        voiceEngine: 'antigravity',
        voiceModelId: json['voiceModelId'] as String? ?? 'giga-am-v4-ru-en',
        voiceLanguage: json['voiceLanguage'] as String? ?? 'auto',
        voiceInputDevice: json['voiceInputDevice'] as String?,
        voiceRuntimePath: json['voiceRuntimePath'] as String?,
        voiceApiUrl: json['voiceApiUrl'] as String? ??
            'https://api.groq.com/openai/v1/audio/transcriptions',
        voiceApiModel:
            json['voiceApiModel'] as String? ?? 'whisper-large-v3-turbo',
        voiceApiKey: json['voiceApiKey'] as String? ?? '',
        voiceModeVoice: json['voiceModeVoice'] as String? ?? '',
        voiceModeSpeed:
            ((json['voiceModeSpeed'] as num?)?.toDouble() ?? 1.0)
                .clamp(0.5, 2.5),
        memrovaEnabled: json['memrovaEnabled'] == true,
        memrovaUrl:
            (json['memrovaUrl'] as String?)?.trim().isNotEmpty == true
                ? (json['memrovaUrl'] as String).trim()
                : 'http://127.0.0.1:4190',
        memrovaToken: json['memrovaToken'] as String? ?? '',
        memrovaDeviceId: json['memrovaDeviceId'] as String? ?? '',
        memrovaProjectId: json['memrovaProjectId'] as String? ?? '',
        memrovaProjectBindings: {
          for (final entry
              in (json['memrovaProjectBindings'] as Map<dynamic, dynamic>? ??
                      const {})
                  .entries)
            if (entry.key is String && entry.value is String)
              entry.key as String: entry.value as String,
        },
        memrovaAutoSync: json['memrovaAutoSync'] as bool? ?? true,
        memrovaSwarmAutoHandoff:
            json['memrovaSwarmAutoHandoff'] as bool? ?? true,
        memrovaCliPath: json['memrovaCliPath'] as String? ?? '',
        memrovaHomePath: json['memrovaHomePath'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
        'languageServerPath': languageServerPath,
        'managedBackendsDir': managedBackendsDir,
        'uiLanguage': uiLanguage,
        'themeMode': themeMode,
        'windowTitleBarStyle': windowTitleBarStyle,
        'seedColorArgb': seedColorArgb,
        'useDynamicColor': useDynamicColor,
        'activePluginThemeId': activePluginThemeId,
        'activeWorkspaceUri': activeWorkspaceUri,
        'recentWorkspaces': recentWorkspaces,
        'selectedModel': selectedModel,
        'codeFontSize': codeFontSize,
        'showThinking': showThinking,
        'showToolSteps': showToolSteps,
        'autoStartServer': autoStartServer,
        'activeAccountId': activeAccountId,
        'accounts': [for (final a in accounts) a.toJson()],
        'interfaceLayout': interfaceLayout,
        'queuedMessageDelivery': queuedMessageDelivery,
        'sendKeyMode': sendKeyMode,
        'preventSleep': preventSleep,
        'notifyTaskComplete': notifyTaskComplete,
        'notifyPermissionPrompt': notifyPermissionPrompt,
        'notifySound': notifySound,
        'executionMode': executionMode,
        'plannerMode': plannerMode,
        'killOnExitJob': killOnExitJob,
        'alphaChannelOverride': alphaChannelOverride,
        'conversationWidth': conversationWidth,
        'showContextWindow': showContextWindow,
        'loadRemoteImages': loadRemoteImages,
        'sharedQuotaSubscription': sharedQuotaSubscription,
        'voiceEngine': voiceEngine,
        'voiceModelId': voiceModelId,
        'voiceLanguage': voiceLanguage,
        'voiceInputDevice': voiceInputDevice,
        'voiceRuntimePath': voiceRuntimePath,
        'voiceApiUrl': voiceApiUrl,
        'voiceApiModel': voiceApiModel,
        'voiceApiKey': voiceApiKey,
        'voiceModeVoice': voiceModeVoice,
        'voiceModeSpeed': voiceModeSpeed,
        'memrovaEnabled': memrovaEnabled,
        'memrovaUrl': memrovaUrl,
        'memrovaToken': memrovaToken,
        'memrovaDeviceId': memrovaDeviceId,
        'memrovaProjectId': memrovaProjectId,
        'memrovaProjectBindings': memrovaProjectBindings,
        'memrovaAutoSync': memrovaAutoSync,
        'memrovaSwarmAutoHandoff': memrovaSwarmAutoHandoff,
        'memrovaCliPath': memrovaCliPath,
        'memrovaHomePath': memrovaHomePath,
      };
}

/// Persisted `userSettings` section inside `~/.gemini/config/config.json`,
/// read directly by `language_server` (Antigravity 2.0 standalone).
class GeminiUserSettings {
  const GeminiUserSettings({
    this.remoteControlEnabled = false,
    this.remoteControlHostname = '',
    this.enableSoundsForSpecialEvents = false,
    this.agentSoundVolume = 100,
    this.enableTerminalSandbox = false,
    this.nonWorkspaceFileAccessPolicy = 'AGENT_SETTING_POLICY_ASK',
    this.internetAccessPolicy = 'AGENT_SETTING_POLICY_ASK',
    this.autoExecutionPolicy = 'CASCADE_COMMANDS_AUTO_EXECUTION_AUTO',
    this.permissionPreset = '',
    this.useAiCredits = false,
    this.commandAllowlist = const [],
    this.commandDenylist = const [],
  });

  final bool remoteControlEnabled;
  final String remoteControlHostname;
  final bool enableSoundsForSpecialEvents;
  final int agentSoundVolume;
  final bool enableTerminalSandbox;
  final String nonWorkspaceFileAccessPolicy;
  final String internetAccessPolicy;
  final String autoExecutionPolicy;
  final String permissionPreset;
  final bool useAiCredits;

  /// Effective permission preset stored in `~/.gemini/config/config.json`,
  /// falling back to [autoExecutionPolicy] when `permissionPreset` is absent.
  String get resolvedPermissionPreset {
    if (permissionPreset.isNotEmpty &&
        permissionPreset != 'AGENT_PERMISSION_PRESET_UNSPECIFIED') {
      return permissionPreset;
    }
    return switch (autoExecutionPolicy) {
      'CASCADE_COMMANDS_AUTO_EXECUTION_EAGER' => 'AGENT_PERMISSION_PRESET_TURBO',
      'CASCADE_COMMANDS_AUTO_EXECUTION_OFF' =>
        'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
      _ => '',
    };
  }
  final List<String> commandAllowlist;
  final List<String> commandDenylist;

  GeminiUserSettings copyWith({
    bool? remoteControlEnabled,
    String? remoteControlHostname,
    bool? enableSoundsForSpecialEvents,
    int? agentSoundVolume,
    bool? enableTerminalSandbox,
    String? nonWorkspaceFileAccessPolicy,
    String? internetAccessPolicy,
    String? autoExecutionPolicy,
    String? permissionPreset,
    bool? useAiCredits,
    List<String>? commandAllowlist,
    List<String>? commandDenylist,
  }) =>
      GeminiUserSettings(
        remoteControlEnabled: remoteControlEnabled ?? this.remoteControlEnabled,
        remoteControlHostname:
            remoteControlHostname ?? this.remoteControlHostname,
        enableSoundsForSpecialEvents:
            enableSoundsForSpecialEvents ?? this.enableSoundsForSpecialEvents,
        agentSoundVolume:
            (agentSoundVolume ?? this.agentSoundVolume).clamp(0, 100),
        enableTerminalSandbox:
            enableTerminalSandbox ?? this.enableTerminalSandbox,
        nonWorkspaceFileAccessPolicy:
            nonWorkspaceFileAccessPolicy ?? this.nonWorkspaceFileAccessPolicy,
        internetAccessPolicy: internetAccessPolicy ?? this.internetAccessPolicy,
        autoExecutionPolicy: autoExecutionPolicy ?? this.autoExecutionPolicy,
        permissionPreset: permissionPreset ?? this.permissionPreset,
        useAiCredits: useAiCredits ?? this.useAiCredits,
        commandAllowlist: commandAllowlist ?? this.commandAllowlist,
        commandDenylist: commandDenylist ?? this.commandDenylist,
      );

  factory GeminiUserSettings.fromJson(Map<String, dynamic> json) =>
      GeminiUserSettings(
        remoteControlEnabled: json['remoteControlEnabled'] as bool? ?? false,
        remoteControlHostname: json['remoteControlHostname'] as String? ?? '',
        enableSoundsForSpecialEvents:
            json['enableSoundsForSpecialEvents'] as bool? ?? false,
        agentSoundVolume:
            ((json['agentSoundVolume'] as num?)?.toInt() ?? 100).clamp(0, 100),
        enableTerminalSandbox: json['enableTerminalSandbox'] as bool? ?? false,
        nonWorkspaceFileAccessPolicy:
            json['nonWorkspaceFileAccessPolicy'] as String? ??
                'AGENT_SETTING_POLICY_ASK',
        internetAccessPolicy: json['internetAccessPolicy'] as String? ??
            'AGENT_SETTING_POLICY_ASK',
        autoExecutionPolicy: json['autoExecutionPolicy'] as String? ??
            'CASCADE_COMMANDS_AUTO_EXECUTION_AUTO',
        permissionPreset: json['permissionPreset'] as String? ?? '',
        useAiCredits: json['useAiCredits'] as bool? ?? false,
        commandAllowlist: (json['commandAllowlist'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .where((s) => s.trim().isNotEmpty)
            .toList(),
        commandDenylist: (json['commandDenylist'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .where((s) => s.trim().isNotEmpty)
            .toList(),
      );

  Map<String, dynamic> toJsonPatch() => {
        'remoteControlEnabled': remoteControlEnabled,
        if (remoteControlHostname.isNotEmpty)
          'remoteControlHostname': remoteControlHostname,
        'enableSoundsForSpecialEvents': enableSoundsForSpecialEvents,
        'agentSoundVolume': agentSoundVolume.clamp(0, 100),
        'enableTerminalSandbox': enableTerminalSandbox,
        'nonWorkspaceFileAccessPolicy': nonWorkspaceFileAccessPolicy,
        'internetAccessPolicy': internetAccessPolicy,
        'autoExecutionPolicy': autoExecutionPolicy,
        if (permissionPreset.isNotEmpty) 'permissionPreset': permissionPreset,
        'useAiCredits': useAiCredits,
        'commandAllowlist': commandAllowlist,
        'commandDenylist': commandDenylist,
      };
}
