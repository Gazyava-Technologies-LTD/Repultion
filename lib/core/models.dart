import 'dart:convert';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import 'diag_reporter.dart';

typedef _Base64CacheKey = ({
  int length,
  int hash1,
  int hash2,
  int first,
  int middle,
  int last,
});

final _base64DecodeCache = <_Base64CacheKey, Uint8List>{};
const _base64CacheMaxEntries = 64;
const _base64CacheMaxBytes = 8 * 1024 * 1024;
const _base64CacheMaxPayload = 3 * 1024 * 1024;
var _base64CacheBytes = 0;

_Base64CacheKey _base64CacheKey(String data) {
  // Hash code units directly so the cache never owns a copy of the input.
  var hash1 = 0xcbf29ce484222325;
  var hash2 = 0x9e3779b97f4a7c15;
  for (var i = 0; i < data.length; i++) {
    final unit = data.codeUnitAt(i);
    hash1 = (hash1 ^ unit) * 0x100000001b3;
    hash2 = (hash2 + unit) * 0xc6a4a7935bd1e995;
    hash2 ^= hash2 >>> 47;
  }
  return (
    length: data.length,
    hash1: hash1,
    hash2: hash2,
    first: data.codeUnitAt(0),
    middle: data.codeUnitAt(data.length ~/ 2),
    last: data.codeUnitAt(data.length - 1),
  );
}

void clearBase64DecodeCache() {
  _base64DecodeCache.clear();
  _base64CacheBytes = 0;
}

@visibleForTesting
int get base64DecodeCacheEntryCount => _base64DecodeCache.length;

@visibleForTesting
int get base64DecodeCacheBytes => _base64CacheBytes;

@visibleForTesting
Iterable<Object> get base64DecodeCacheKeys => _base64DecodeCache.keys;

int? boundedImageCachePxForDpr(
  double logicalPx,
  double devicePixelRatio, {
  int maxPx = 1920,
}) {
  if (!logicalPx.isFinite ||
      logicalPx <= 0 ||
      !devicePixelRatio.isFinite ||
      devicePixelRatio <= 0 ||
      maxPx <= 0) {
    return null;
  }
  return (logicalPx * devicePixelRatio).clamp(1.0, maxPx.toDouble()).ceil();
}

/// Decodes a base64 image payload with a bounded LRU cache so Flutter builds
/// never re-decode large PNG/JPEG attachments on every frame or keystroke.
Uint8List? decodeBase64Cached(String b64) {
  if (b64.isEmpty) return null;
  final key = _base64CacheKey(b64);
  final hit = _base64DecodeCache.remove(key);
  if (hit != null) {
    _base64DecodeCache[key] = hit;
    return hit;
  }
  try {
    final decoded = base64Decode(b64);
    final bytes = decoded.buffer.lengthInBytes;
    if (bytes <= _base64CacheMaxPayload) {
      while (_base64DecodeCache.length >= _base64CacheMaxEntries ||
          _base64CacheBytes + bytes > _base64CacheMaxBytes) {
        final oldest = _base64DecodeCache.remove(_base64DecodeCache.keys.first)!;
        _base64CacheBytes -= oldest.buffer.lengthInBytes;
      }
      _base64DecodeCache[key] = decoded;
      _base64CacheBytes += bytes;
    }
    return decoded;
  } catch (_) {
    return null;
  }
}

class ServerStatus {
  const ServerStatus({
    this.state = 'stopped',
    this.port = 0,
    this.pid,
    this.binaryPath,
    this.baseUrl,
    this.lastError,
  });

  final String state; // stopped | starting | running | error
  final int port;
  final int? pid;
  final String? binaryPath;
  final String? baseUrl;
  final String? lastError;

  bool get isRunning => state == 'running' && port > 0;
  bool get isStarting => state == 'starting';
  bool get isError => state == 'error';

  bool sameRunningProcess(ServerStatus? other) =>
      isRunning && other != null && other.isRunning && pid == other.pid && port == other.port;

  factory ServerStatus.fromJson(Map<String, dynamic> json) => ServerStatus(
        state: json['state'] as String? ?? 'stopped',
        port: (json['port'] as num?)?.toInt() ?? 0,
        pid: (json['pid'] as num?)?.toInt(),
        binaryPath: json['binaryPath'] as String?,
        baseUrl: json['baseUrl'] as String?,
        lastError: json['lastError'] as String?,
      );
}

class AccountProfile {
  const AccountProfile({
    required this.id,
    required this.appDataDir,
    this.email = '',
    this.userName = '',
    this.planName = '',
    this.isPro = false,
    this.label = '',
    this.isolated = false,
  });

  final String id;
  final String appDataDir;
  final String email;
  final String userName;
  final String planName;
  final bool isPro;
  final String label;
  final bool isolated;

  String get displayTitle {
    if (email.isNotEmpty) return email;
    if (userName.isNotEmpty) return userName;
    if (label.isNotEmpty) return label;
    return id == 'default' ? 'Default account' : id;
  }

  String get planBadge {
    final lower = planName.toLowerCase();
    if (lower.contains('ultra')) return 'ULTRA';
    if (lower.contains('free') || lower.contains('standard')) return '';
    if (isPro || lower.contains('pro')) return 'PRO';
    if (lower.contains('enterprise')) return 'ENT';
    if (lower.contains('team')) return 'TEAM';
    if (planName.isNotEmpty) return planName;
    return '';
  }

  AccountProfile copyWith({
    String? email,
    String? userName,
    String? planName,
    bool? isPro,
    String? label,
    bool? isolated,
  }) =>
      AccountProfile(
        id: id,
        appDataDir: appDataDir,
        email: email ?? this.email,
        userName: userName ?? this.userName,
        planName: planName ?? this.planName,
        isPro: isPro ?? this.isPro,
        label: label ?? this.label,
        isolated: isolated ?? this.isolated,
      );

  factory AccountProfile.fromJson(Map<String, dynamic> json) => AccountProfile(
        id: json['id'] as String? ?? 'default',
        appDataDir: json['appDataDir'] as String? ?? 'antigravity',
        email: json['email'] as String? ?? '',
        userName: json['userName'] as String? ?? '',
        planName: json['planName'] as String? ?? '',
        isPro: json['isPro'] as bool? ?? false,
        label: json['label'] as String? ?? '',
        isolated: json['isolated'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'appDataDir': appDataDir,
        'email': email,
        'userName': userName,
        'planName': planName,
        'isPro': isPro,
        'label': label,
        'isolated': isolated,
      };
}

class ClientSettings {
  const ClientSettings({
    this.languageServerPath,
    this.managedBackendsDir,
    this.themeMode = 'system',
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
  });

  final String? languageServerPath;
  final String? managedBackendsDir;
  final String themeMode; // system | light | dark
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

  double get conversationMaxWidth => switch (conversationWidth) {
        'compact' => 700.0,
        'wide' => 1040.0,
        'full' => double.infinity,
        _ => 820.0,
      };

  ClientSettings copyWith({
    String? languageServerPath,
    bool clearLanguageServerPath = false,
    String? managedBackendsDir,
    bool clearManagedBackendsDir = false,
    String? themeMode,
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
  }) {
    return ClientSettings(
      languageServerPath: clearLanguageServerPath
          ? null
          : (languageServerPath ?? this.languageServerPath),
      managedBackendsDir: clearManagedBackendsDir
          ? null
          : (managedBackendsDir ?? this.managedBackendsDir),
      themeMode: themeMode ?? this.themeMode,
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
    );
  }

  factory ClientSettings.fromJson(Map<String, dynamic> json) => ClientSettings(
        languageServerPath: json['languageServerPath'] as String?,
        managedBackendsDir: json['managedBackendsDir'] as String?,
        themeMode: json['themeMode'] as String? ?? 'system',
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
      );

  Map<String, dynamic> toJson() => {
        'languageServerPath': languageServerPath,
        'managedBackendsDir': managedBackendsDir,
        'themeMode': themeMode,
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
      };
}

class HubReleaseInfo {
  const HubReleaseInfo({
    required this.version,
    this.date = '',
    this.description = '',
    this.executionId = '',
    this.changelogUrl = '',
    this.improvementsCount = 0,
    this.fixesCount = 0,
    this.patchesCount = 0,
    this.summary = '',
    this.improvements = const [],
    this.fixes = const [],
    this.patches = const [],
  });

  final String version;
  final String date;
  final String description;
  final String executionId;
  final String changelogUrl;
  final int improvementsCount;
  final int fixesCount;
  final int patchesCount;
  final String summary;
  final List<String> improvements;
  final List<String> fixes;
  final List<String> patches;

  bool get canDirectInstall => executionId.isNotEmpty;
  bool get hasDetailedNotes =>
      summary.isNotEmpty ||
      improvements.isNotEmpty ||
      fixes.isNotEmpty ||
      patches.isNotEmpty;

  String get changesSummaryLabel {
    final parts = <String>[];
    final imp = improvements.isNotEmpty ? improvements.length : improvementsCount;
    final fix = fixes.isNotEmpty ? fixes.length : fixesCount;
    final pat = patches.isNotEmpty ? patches.length : patchesCount;
    if (imp > 0) parts.add('$imp improvement${imp == 1 ? '' : 's'}');
    if (fix > 0) parts.add('$fix fix${fix == 1 ? '' : 'es'}');
    if (pat > 0) parts.add('$pat patch${pat == 1 ? '' : 'es'}');
    return parts.join(' · ');
  }
}

class InstalledBackendVersion {
  const InstalledBackendVersion({
    required this.version,
    required this.binaryPath,
    required this.source, // managed | system | custom
  });

  final String version;
  final String binaryPath;
  final String source;
}

class BackendUpdateStatus {
  const BackendUpdateStatus({
    this.currentVersion = '',
    this.latestVersion = '',
    this.releaseDate = '',
    this.changelogUrl = '',
    this.downloadUrl = '',
    this.updateAvailable = false,
    this.checked = false,
    this.hasError = false,
    this.message = '',
    this.releases = const [],
    this.installedBackends = const [],
  });

  final String currentVersion;
  final String latestVersion;
  final String releaseDate;
  final String changelogUrl;
  final String downloadUrl;
  final bool updateAvailable;
  final bool checked;
  final bool hasError;
  final String message;
  final List<HubReleaseInfo> releases;
  final List<InstalledBackendVersion> installedBackends;

  bool get isUpToDate =>
      checked && !hasError && !updateAvailable && currentVersion.isNotEmpty;

  HubReleaseInfo? releaseByVersion(String version) {
    final v = version.trim();
    if (v.isEmpty) return null;
    for (final r in releases) {
      if (r.version == v) return r;
    }
    return null;
  }

  InstalledBackendVersion? installedByVersion(String version) {
    final v = version.trim();
    if (v.isEmpty) return null;
    for (final b in installedBackends) {
      if (b.version == v) return b;
    }
    return null;
  }

  BackendUpdateStatus copyWith({
    String? currentVersion,
    String? latestVersion,
    String? releaseDate,
    String? changelogUrl,
    String? downloadUrl,
    bool? updateAvailable,
    bool? checked,
    bool? hasError,
    String? message,
    List<HubReleaseInfo>? releases,
    List<InstalledBackendVersion>? installedBackends,
  }) =>
      BackendUpdateStatus(
        currentVersion: currentVersion ?? this.currentVersion,
        latestVersion: latestVersion ?? this.latestVersion,
        releaseDate: releaseDate ?? this.releaseDate,
        changelogUrl: changelogUrl ?? this.changelogUrl,
        downloadUrl: downloadUrl ?? this.downloadUrl,
        updateAvailable: updateAvailable ?? this.updateAvailable,
        checked: checked ?? this.checked,
        hasError: hasError ?? this.hasError,
        message: message ?? this.message,
        releases: releases ?? this.releases,
        installedBackends: installedBackends ?? this.installedBackends,
      );

  factory BackendUpdateStatus.fromJson(Map<String, dynamic> json) {
    final st = (json['status'] as Map<String, dynamic>?) ?? json;
    final current = st['currentVersion']?.toString().trim() ?? '';
    final latest = st['latestVersion']?.toString().trim() ?? '';
    final available = st['updateAvailable'] == true;
    final hasData = current.isNotEmpty || latest.isNotEmpty || available;
    return BackendUpdateStatus(
      currentVersion: current,
      latestVersion: latest,
      releaseDate: st['releaseDate']?.toString().trim() ?? '',
      changelogUrl: st['changelogUrl']?.toString().trim() ?? '',
      downloadUrl: st['downloadUrl']?.toString().trim() ?? '',
      updateAvailable: available,
      checked: hasData,
    );
  }
}

/// Persisted `userSettings` section inside `~/.gemini/config/config.json`,
/// read directly by `language_server` (Antigravity 2.0 standalone).
class GeminiUserSettings {
  const GeminiUserSettings({
    this.remoteControlEnabled = false,
    this.remoteControlHostname = '',
    this.enableSoundsForSpecialEvents = false,
    this.enableTerminalSandbox = false,
    this.nonWorkspaceFileAccessPolicy = 'AGENT_SETTING_POLICY_ASK',
    this.internetAccessPolicy = 'AGENT_SETTING_POLICY_ASK',
    this.autoExecutionPolicy = 'CASCADE_COMMANDS_AUTO_EXECUTION_AUTO',
    this.useAiCredits = false,
    this.commandAllowlist = const [],
    this.commandDenylist = const [],
  });

  final bool remoteControlEnabled;
  final String remoteControlHostname;
  final bool enableSoundsForSpecialEvents;
  final bool enableTerminalSandbox;
  final String nonWorkspaceFileAccessPolicy;
  final String internetAccessPolicy;
  final String autoExecutionPolicy;
  final bool useAiCredits;
  final List<String> commandAllowlist;
  final List<String> commandDenylist;

  GeminiUserSettings copyWith({
    bool? remoteControlEnabled,
    String? remoteControlHostname,
    bool? enableSoundsForSpecialEvents,
    bool? enableTerminalSandbox,
    String? nonWorkspaceFileAccessPolicy,
    String? internetAccessPolicy,
    String? autoExecutionPolicy,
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
        enableTerminalSandbox:
            enableTerminalSandbox ?? this.enableTerminalSandbox,
        nonWorkspaceFileAccessPolicy:
            nonWorkspaceFileAccessPolicy ?? this.nonWorkspaceFileAccessPolicy,
        internetAccessPolicy: internetAccessPolicy ?? this.internetAccessPolicy,
        autoExecutionPolicy: autoExecutionPolicy ?? this.autoExecutionPolicy,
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
        enableTerminalSandbox: json['enableTerminalSandbox'] as bool? ?? false,
        nonWorkspaceFileAccessPolicy:
            json['nonWorkspaceFileAccessPolicy'] as String? ??
                'AGENT_SETTING_POLICY_ASK',
        internetAccessPolicy: json['internetAccessPolicy'] as String? ??
            'AGENT_SETTING_POLICY_ASK',
        autoExecutionPolicy: json['autoExecutionPolicy'] as String? ??
            'CASCADE_COMMANDS_AUTO_EXECUTION_AUTO',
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
        'enableTerminalSandbox': enableTerminalSandbox,
        'nonWorkspaceFileAccessPolicy': nonWorkspaceFileAccessPolicy,
        'internetAccessPolicy': internetAccessPolicy,
        'autoExecutionPolicy': autoExecutionPolicy,
        'useAiCredits': useAiCredits,
        'commandAllowlist': commandAllowlist,
        'commandDenylist': commandDenylist,
      };
}

class RemoteControlInfo {
  const RemoteControlInfo({
    this.enabled = false,
    this.instanceId = '',
    this.companionOrigin = '',
  });

  final bool enabled;
  final String instanceId;
  final String companionOrigin;

  String get companionLink {
    if (companionOrigin.isEmpty) return '';
    if (instanceId.isEmpty) return companionOrigin;
    final base = companionOrigin.endsWith('/')
        ? companionOrigin.substring(0, companionOrigin.length - 1)
        : companionOrigin;
    return '$base/?instance=$instanceId';
  }

  factory RemoteControlInfo.fromJson(Map<String, dynamic> json) =>
      RemoteControlInfo(
        enabled: json['enabled'] as bool? ?? false,
        instanceId: json['instanceId'] as String? ?? '',
        companionOrigin: json['companionOrigin'] as String? ?? '',
      );
}

class CloudEnvironmentInfo {
  const CloudEnvironmentInfo({
    required this.capsuleId,
    this.isDefault = false,
    this.connectionState = '',
  });

  final String capsuleId;
  final bool isDefault;
  final String connectionState;

  factory CloudEnvironmentInfo.fromJson(Map<String, dynamic> json) {
    final cap = json['capsule'] as Map<String, dynamic>?;
    return CloudEnvironmentInfo(
      capsuleId: cap?['capsuleId']?.toString() ?? '',
      isDefault: json['isDefault'] as bool? ?? false,
      connectionState: json['connectionState']?.toString() ?? '',
    );
  }
}

class AuthStatus {
  const AuthStatus({
    this.hasValidAuth = false,
    this.uiMessage = '',
    this.projectId = '',
    this.organizationName = '',
    this.userEmail = '',
    this.userName = '',
    this.planName = '',
    this.isPro = false,
    this.failureSummary,
  });

  final bool hasValidAuth;
  final String uiMessage;
  final String projectId;
  final String organizationName;
  final String userEmail;
  final String userName;
  final String planName;
  final bool isPro;
  final String? failureSummary;

  String get planBadge {
    final lower = planName.toLowerCase();
    if (lower.contains('ultra')) return 'ULTRA';
    if (lower.contains('free') || lower.contains('standard')) return '';
    if (isPro || lower.contains('pro')) return 'PRO';
    if (lower.contains('enterprise')) return 'ENT';
    if (lower.contains('team')) return 'TEAM';
    return '';
  }

  factory AuthStatus.fromAuthResult(
    Map<String, dynamic> raw, {
    String userEmail = '',
    String userName = '',
    String planName = '',
    bool isPro = false,
  }) {
    final ar = (raw['authResult'] as Map<String, dynamic>?) ?? raw;
    final valid = ar['hasValidAuth'] == true;
    String? failure;
    if (!valid) {
      if (ar['generalError'] is Map && (ar['generalError'] as Map).isNotEmpty) {
        failure = (ar['generalError']['message'] ?? ar['generalError']).toString();
      } else if (ar['ineligible'] is Map && (ar['ineligible'] as Map).isNotEmpty) {
        failure = (ar['ineligible']['message'] ?? 'Account ineligible').toString();
      } else if (ar['tosViolation'] is Map && (ar['tosViolation'] as Map).isNotEmpty) {
        failure = (ar['tosViolation']['message'] ?? 'Terms of Service required').toString();
      } else if (ar['verificationRequired'] is Map &&
          (ar['verificationRequired'] as Map).isNotEmpty) {
        failure = 'Account verification required';
      } else if (ar['licenseRequired'] is Map) {
        final msg = (ar['licenseRequired'] as Map)['message']?.toString().trim() ?? '';
        failure = msg.isNotEmpty ? msg : 'License required for this account';
      }
    }
    return AuthStatus(
      hasValidAuth: valid,
      uiMessage: ar['uiMessage']?.toString() ?? '',
      projectId: ar['projectId']?.toString() ?? '',
      organizationName: ar['organizationName']?.toString() ?? '',
      userEmail: userEmail,
      userName: userName,
      planName: planName,
      isPro: isPro,
      failureSummary: failure,
    );
  }
}

class ModelOption {
  const ModelOption({
    required this.label,
    required this.id,
    this.modelEnum,
    this.alias,
    this.provider = '',
    this.description = '',
    this.tagTitle = '',
    this.isRecommended = false,
    this.isBeta = false,
    this.isPremium = false,
    this.disabled = false,
    this.supportsImages = false,
    this.quotaRemainingFraction,
    this.quotaResetTime,
  });

  final String label;
  final String id;
  final Object? modelEnum;
  final Object? alias;
  final String provider;
  final String description;
  final String tagTitle;
  final bool isRecommended;
  final bool isBeta;
  final bool isPremium;
  final bool disabled;
  final bool supportsImages;
  final double? quotaRemainingFraction;
  final String? quotaResetTime;

  /// Splits e.g. `"Gemini 4 Neon (High)"` into `("Gemini 4 Neon", "High")`.
  (String family, String variant) get familyAndVariant {
    final m = RegExp(r'^(.+?)\s*\(([^)]+)\)\s*$').firstMatch(label.trim());
    if (m != null) {
      return (m.group(1)!.trim(), m.group(2)!.trim());
    }
    return (label.trim(), '');
  }

  String get familyName => familyAndVariant.$1;
  String get variantLabel => familyAndVariant.$2;

  Map<String, dynamic> toModelOrAliasJson() {
    if (modelEnum != null) {
      return {'model': modelEnum};
    }
    if (alias != null) {
      return {'alias': alias};
    }
    return {'model': id};
  }

  factory ModelOption.fromJson(Map<String, dynamic> json) {
    final moa = json['modelOrAlias'] as Map<String, dynamic>?;
    final modelEnum = moa?['model'];
    final alias = moa?['alias'];
    final modelId = (json['modelId'] as String?)?.isNotEmpty == true
        ? json['modelId'] as String
        : (modelEnum?.toString() ?? alias?.toString() ?? json['label']?.toString() ?? '');
    final quota = json['quotaInfo'] as Map<String, dynamic>?;
    return ModelOption(
      label: json['label']?.toString() ?? modelId,
      id: modelId,
      modelEnum: modelEnum,
      alias: alias,
      provider: json['provider']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      tagTitle: json['tagTitle']?.toString() ?? '',
      isRecommended: json['isRecommended'] == true,
      isBeta: json['isBeta'] == true,
      isPremium: json['isPremium'] == true,
      disabled: json['disabled'] == true,
      supportsImages: json['supportsImages'] == true,
      quotaRemainingFraction: (quota?['remainingFraction'] as num?)?.toDouble(),
      quotaResetTime: quota?['resetTime']?.toString(),
    );
  }
}

class ModelFamilyGroup {
  const ModelFamilyGroup({
    required this.familyName,
    required this.provider,
    required this.variants,
    this.tagTitle = '',
    this.description = '',
    this.quotaRemainingFraction,
    this.quotaResetTime,
  });

  final String familyName;
  final String provider;
  final List<ModelOption> variants;
  final String tagTitle;
  final String description;
  final double? quotaRemainingFraction;
  final String? quotaResetTime;

  ModelOption get defaultVariant {
    for (final v in variants) {
      if (v.isRecommended && !v.disabled) return v;
    }
    for (final v in variants) {
      if (v.variantLabel.toLowerCase() == 'medium' && !v.disabled) return v;
    }
    for (final v in variants) {
      if (v.variantLabel.toLowerCase() == 'high' && !v.disabled) return v;
    }
    return variants.first;
  }

  static List<ModelFamilyGroup> fromModels(List<ModelOption> models) {
    final map = <String, List<ModelOption>>{};
    final order = <String>[];
    for (final m in models) {
      final fam = m.familyName;
      if (!map.containsKey(fam)) {
        order.add(fam);
        map[fam] = [];
      }
      map[fam]!.add(m);
    }

    const tierRank = {'low': 0, 'medium': 1, 'high': 2, 'xhigh': 3};
    return [
      for (final fam in order)
        () {
          final list = List<ModelOption>.from(map[fam]!);
          list.sort((a, b) {
            final ra = tierRank[a.variantLabel.toLowerCase()] ?? 99;
            final rb = tierRank[b.variantLabel.toLowerCase()] ?? 99;
            return ra.compareTo(rb);
          });
          final first = list.first;
          final tag = list
              .map((v) => v.tagTitle)
              .firstWhere((t) => t.isNotEmpty, orElse: () => '');
          final desc = list
              .map((v) => v.description)
              .firstWhere((d) => d.isNotEmpty, orElse: () => '');
          final quota = list
              .map((v) => v.quotaRemainingFraction)
              .firstWhere((q) => q != null, orElse: () => null);
          final reset = list
              .map((v) => v.quotaResetTime)
              .firstWhere((r) => r != null && r.isNotEmpty, orElse: () => null);
          return ModelFamilyGroup(
            familyName: fam,
            provider: first.provider,
            variants: list,
            tagTitle: tag,
            description: desc,
            quotaRemainingFraction: quota,
            quotaResetTime: reset,
          );
        }(),
    ];
  }
}

/// Returns true if [pathOrName] refers to an internal Antigravity/plugin/sidecar
/// directory or synthetic workspace that should never appear as a user project
/// or conversation in the sidebar.
bool isInternalAntigravityPath(String pathOrName) {
  final norm = safeDecodeUri(pathOrName).replaceAll('\\', '/').toLowerCase().trim();
  if (norm.isEmpty) return false;
  if (norm.contains('/.gemini/config/plugins/') ||
      norm.contains('/.gemini/antigravity/builtin/') ||
      norm.contains('/.gemini/antigravity/brain/') ||
      norm.contains('/.gemini/antigravity/scratch/') ||
      norm.contains('android-cli-plugin/device-hub') ||
      norm.contains('android-cli-plugin/compose-preview') ||
      norm.contains('swarm/swarm_board') ||
      norm == 'swarm_board' ||
      norm.contains('antigravity-plugins-')) {
    return true;
  }
  return false;
}

class ProjectItem {
  const ProjectItem({
    required this.id,
    required this.name,
    this.conversationIds = const [],
    this.workspaceUris = const [],
    this.archived = false,
    this.isCloud = false,
    this.updatedAt,
  });

  final String id;
  final String name;
  final List<String> conversationIds;
  final List<String> workspaceUris;
  final bool archived;
  final bool isCloud;
  final DateTime? updatedAt;

  /// True for synthetic or internal plugin/sidecar projects (e.g. `outside-of-project`,
  /// `android-cli-plugin/device-hub`, `swarm/swarm_board`) hidden from the sidebar.
  bool get isInternalProject {
    if (archived) return true;
    if (id == 'outside-of-project' || name.toLowerCase() == 'outside of project') {
      return true;
    }
    if (isInternalAntigravityPath(id) || isInternalAntigravityPath(name)) {
      return true;
    }
    return workspaceUris.any(isInternalAntigravityPath);
  }

  factory ProjectItem.fromJson(Map<String, dynamic> json) {
    final convs = <String>[];
    final pc = json['projectConversations'] as Map<String, dynamic>?;
    final rawConvs = pc?['conversations'] as List<dynamic>? ?? const [];
    for (final c in rawConvs) {
      if (c is Map<String, dynamic>) {
        final cid = c['conversationId']?.toString() ?? '';
        if (cid.isNotEmpty) convs.add(cid);
      }
    }

    final ws = <String>[];
    final resources = json['projectResources'] as Map<String, dynamic>?;
    if (resources != null) {
      _collectUris(resources, ws);
    }

    final rawName = json['name']?.toString().trim() ?? '';
    final id = json['id']?.toString() ?? '';
    final displayName = rawName.isNotEmpty
        ? rawName
        : (ws.isNotEmpty
            ? _shortFileName(ws.first)
            : (id == 'outside-of-project' ? 'General' : id));

    final bt = json['backendType'];
    final btStr = bt?.toString() ?? '';
    final isCloud = bt == 2 ||
        bt == 3 ||
        btStr == 'BACKEND_TYPE_REMOTE_AICODE' ||
        btStr == 'BACKEND_TYPE_REMOTE_ENTERPRISE';

    return ProjectItem(
      id: id,
      name: displayName,
      conversationIds: convs,
      workspaceUris: ws,
      archived: json['archived'] == true,
      isCloud: isCloud,
      updatedAt: _parseTimestamp(json['updatedAt']),
    );
  }
}

void _collectUris(Object node, List<String> out) {
  if (node is Map) {
    for (final entry in node.entries) {
      final k = entry.key.toString().toLowerCase();
      final v = entry.value;
      if (v is String && (k.contains('uri') || k.contains('path')) && v.isNotEmpty) {
        final uri = v.startsWith('file://') ? v : pathToFileUri(v);
        if (!out.contains(uri)) out.add(uri);
      } else if (v != null) {
        _collectUris(v, out);
      }
    }
  } else if (node is List) {
    for (final item in node) {
      if (item != null) _collectUris(item, out);
    }
  }
}

class ModelModeOption {
  const ModelModeOption({
    required this.id,
    required this.displayName,
    this.description = '',
    this.defaultModelId = '',
  });

  final String id;
  final String displayName;
  final String description;
  final String defaultModelId;

  factory ModelModeOption.fromJson(Map<String, dynamic> json) => ModelModeOption(
        id: json['id']?.toString() ?? '',
        displayName: json['displayName']?.toString() ?? json['id']?.toString() ?? '',
        description: json['description']?.toString() ?? '',
        defaultModelId: json['defaultModelId']?.toString() ?? '',
      );
}

class SlashCommandItem {
  const SlashCommandItem({
    required this.name,
    this.title = '',
    this.description = '',
    this.category = 'server', // builtin | mcp | skill | workflow | server
  });

  final String name;
  final String title;
  final String description;
  final String category;

  String get displayName => name.startsWith('/') ? name.substring(1) : name;

  factory SlashCommandItem.fromJson(Map<String, dynamic> json) {
    final info = json['info'] as Map<String, dynamic>?;
    final rawName = info?['name']?.toString() ??
        json['name']?.toString() ??
        json['title']?.toString() ??
        '';
    return SlashCommandItem(
      name: rawName.startsWith('/') ? rawName : '/$rawName',
      title: json['title']?.toString() ?? rawName,
      description: json['description']?.toString() ?? info?['description']?.toString() ?? '',
      category: rawName.startsWith('mcp:') ? 'mcp' : 'server',
    );
  }
}

class PendingAttachment {
  const PendingAttachment({
    required this.name,
    required this.mimeType,
    required this.base64Data,
    this.filePath,
  });

  final String name;
  final String mimeType;
  final String base64Data;
  final String? filePath;

  bool get isImage => mimeType.startsWith('image/');

  Map<String, dynamic> toMediaJson() => {
        'mimeType': mimeType,
        'inlineData': base64Data,
        if (name.isNotEmpty) 'description': name,
      };
}

String formatTokenCount(int n) {
  if (n >= 1000000) {
    return '${(n / 1000000).toStringAsFixed(1)}M';
  }
  if (n >= 1000) {
    final k = n / 1000;
    return k >= 100 ? '${k.round()}k' : '${k.toStringAsFixed(1)}k';
  }
  return '$n';
}

int _parseInt64(dynamic value) {
  if (value is num && value.isFinite) return value.toInt();
  if (value is String) return int.tryParse(value) ?? 0;
  return 0;
}

class ContextUsage {
  const ContextUsage({
    this.estimatedTokensUsed = 0,
    this.maxContextTokens = 0,
    this.estimatedAfterCompaction = false,
  });

  final int estimatedTokensUsed;
  final int maxContextTokens;
  final bool estimatedAfterCompaction;

  int get remainingTokens => maxContextTokens <= 0
      ? 0
      : (maxContextTokens - estimatedTokensUsed).clamp(0, maxContextTokens);

  double get fraction => maxContextTokens > 0
      ? (estimatedTokensUsed / maxContextTokens).clamp(0.0, 1.0)
      : 0.0;

  factory ContextUsage.fromJson(Map<String, dynamic> json) => ContextUsage(
        estimatedTokensUsed: _parseInt64(json['estimatedTokensUsed']),
        maxContextTokens: _parseInt64(json['maxContextTokens']),
        estimatedAfterCompaction: json['estimatedAfterCompaction'] == true,
      );
}

class StepTokenUsage {
  const StepTokenUsage({
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.thinkingOutputTokens = 0,
    this.responseOutputTokens = 0,
    this.cacheReadTokens = 0,
    this.cacheWriteTokens = 0,
    this.llmCalls = 1,
  });

  final int inputTokens;
  final int outputTokens;
  final int thinkingOutputTokens;
  final int responseOutputTokens;
  final int cacheReadTokens;
  final int cacheWriteTokens;
  final int llmCalls;

  int get totalInputTokens => inputTokens + cacheReadTokens;
  int get effectiveOutputTokens {
    final splitSum = thinkingOutputTokens + responseOutputTokens;
    return outputTokens >= splitSum ? outputTokens : splitSum;
  }

  int get totalTokens => totalInputTokens + effectiveOutputTokens;
  bool get hasData =>
      inputTokens > 0 ||
      effectiveOutputTokens > 0 ||
      cacheReadTokens > 0;

  StepTokenUsage operator +(StepTokenUsage other) => StepTokenUsage(
        inputTokens: inputTokens + other.inputTokens,
        outputTokens: outputTokens + other.outputTokens,
        thinkingOutputTokens: thinkingOutputTokens + other.thinkingOutputTokens,
        responseOutputTokens: responseOutputTokens + other.responseOutputTokens,
        cacheReadTokens: cacheReadTokens + other.cacheReadTokens,
        cacheWriteTokens: cacheWriteTokens + other.cacheWriteTokens,
        llmCalls: llmCalls + other.llmCalls,
      );

  String get compactLabel {
    final parts = <String>[
      if (totalInputTokens > 0) '${formatTokenCount(totalInputTokens)} in',
      if (effectiveOutputTokens > 0) '${formatTokenCount(effectiveOutputTokens)} out',
    ];
    final base = parts.join(' · ');
    if (llmCalls > 1 && base.isNotEmpty) {
      return '$base · $llmCalls calls';
    }
    return base;
  }

  String get tooltipText {
    final lines = <String>[
      if (llmCalls > 1) 'Full turn ($llmCalls LLM calls):' else 'LLM call:',
      'Input (new): ${formatTokenCount(inputTokens)} ($inputTokens)',
      if (cacheReadTokens > 0)
        'Input (cached): ${formatTokenCount(cacheReadTokens)} ($cacheReadTokens)',
      if (cacheWriteTokens > 0)
        'Cache write: ${formatTokenCount(cacheWriteTokens)} ($cacheWriteTokens)',
      'Output: ${formatTokenCount(effectiveOutputTokens)} ($effectiveOutputTokens)',
      if (thinkingOutputTokens > 0)
        'Thinking: ${formatTokenCount(thinkingOutputTokens)} ($thinkingOutputTokens)',
      if (responseOutputTokens > 0 && responseOutputTokens != effectiveOutputTokens)
        'Response: ${formatTokenCount(responseOutputTokens)} ($responseOutputTokens)',
      'Total (in + cached + out): ${formatTokenCount(totalTokens)} ($totalTokens)',
    ];
    return lines.join('\n');
  }

  factory StepTokenUsage.fromUsageJson(Map<String, dynamic> json) =>
      StepTokenUsage(
        inputTokens: _parseInt64(json['inputTokens']),
        outputTokens: _parseInt64(json['outputTokens']),
        thinkingOutputTokens: _parseInt64(json['thinkingOutputTokens']),
        responseOutputTokens: _parseInt64(json['responseOutputTokens']),
        cacheReadTokens: _parseInt64(json['cacheReadTokens']),
        cacheWriteTokens: _parseInt64(json['cacheWriteTokens']),
      );
}

class QuotaBucketInfo {
  const QuotaBucketInfo({
    required this.bucketId,
    required this.window,
    required this.displayName,
    required this.remainingFraction,
    this.resetTime,
    this.description = '',
  });

  final String bucketId;
  final String window; // "weekly" | "5h"
  final String displayName;
  final double remainingFraction;
  final DateTime? resetTime;
  final String description;

  String get shortWindowLabel => switch (window.toLowerCase()) {
        'weekly' => 'Weekly limit',
        '5h' => '5h limit',
        _ => displayName.isNotEmpty ? displayName : window,
      };

  String get resetRelativeLabel {
    final rt = resetTime;
    if (rt == null) return '';
    final diff = rt.toUtc().difference(DateTime.now().toUtc());
    if (diff.isNegative) return 'Resets soon';
    final days = diff.inDays;
    final hours = diff.inHours % 24;
    final mins = diff.inMinutes % 60;
    if (days > 0) return 'Resets in ${days}d ${hours}h';
    if (hours > 0) return 'Resets in ${hours}h ${mins}m';
    if (mins == 0) return 'Resets in <1m';
    return 'Resets in ${mins}m';
  }

  factory QuotaBucketInfo.fromJson(Map<String, dynamic> json) => QuotaBucketInfo(
        bucketId: json['bucketId']?.toString() ?? '',
        window: json['window']?.toString() ?? '',
        displayName: json['displayName']?.toString() ?? '',
        remainingFraction: (json['remainingFraction'] as num?)?.toDouble() ?? 0.0,
        resetTime: _parseTimestamp(json['resetTime']),
        description: json['description']?.toString() ?? '',
      );
}

class QuotaSummaryGroup {
  const QuotaSummaryGroup({
    required this.displayName,
    required this.buckets,
    this.description = '',
  });

  final String displayName;
  final List<QuotaBucketInfo> buckets;
  final String description;

  factory QuotaSummaryGroup.fromJson(
    Map<String, dynamic> json, {
    bool requireFraction = false,
  }) => QuotaSummaryGroup(
        displayName: json['displayName']?.toString() ?? 'Models',
        description: json['description']?.toString() ?? '',
        buckets: (json['buckets'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .where((bucket) {
              // Missing data in the switcher must not look like a zero balance.
              final value = bucket['remainingFraction'];
              return !requireFraction || (value is num && value.isFinite);
            })
            .map(QuotaBucketInfo.fromJson)
            .toList(),
      );
}

/// Last successful quota read for one profile, held only for this session.
class AccountQuotaSnapshot {
  const AccountQuotaSnapshot({required this.groups, required this.fetchedAt});

  final List<QuotaSummaryGroup> groups;
  final DateTime fetchedAt;

  /// A cached group can have a new five-hour window but a valid weekly one.
  List<QuotaSummaryGroup> currentGroups(DateTime now) {
    final current = <QuotaSummaryGroup>[];
    for (final group in groups) {
      final buckets = group.buckets.where((b) => b.resetTime?.isAfter(now) ?? true).toList();
      if (buckets.isEmpty) continue;
      current.add(buckets.length == group.buckets.length
          ? group
          : QuotaSummaryGroup(
              displayName: group.displayName,
              description: group.description,
              buckets: buckets,
            ));
    }
    return current;
  }

  factory AccountQuotaSnapshot.fromJson(Map<String, dynamic> json, {DateTime? fetchedAt}) {
    final response = (json['response'] as Map<String, dynamic>?) ?? json;
    final groups = response['groups'] as List? ?? const [];
    return AccountQuotaSnapshot(
      groups: [
        for (final group in groups.whereType<Map<String, dynamic>>())
          QuotaSummaryGroup.fromJson(group, requireFraction: true),
      ],
      fetchedAt: fetchedAt ?? DateTime.now(),
    );
  }
}

class ConversationSummary {
  const ConversationSummary({
    required this.cascadeId,
    required this.trajectoryId,
    required this.title,
    this.snippet = '',
    this.workspaceName = '',
    this.stepCount = 0,
    this.status = '',
    this.lastModifiedTime,
    this.createdTime,
    this.workspaceUris = const [],
    this.notFullyIdle = false,
    this.waitingStepCount = 0,
    this.backgroundTaskCount = 0,
    this.hasRunningSubagents = false,
    this.pinned = false,
    this.starred = false,
    this.archived = false,
    this.isCloud = false,
    this.projectId = '',
    this.parentConversationId = '',
    this.isSubagent = false,
    this.trajectoryType = '',
  });

  final String cascadeId;
  final String trajectoryId;
  final String title;
  final String snippet;
  final String workspaceName;
  final int stepCount;
  final String status;
  final DateTime? lastModifiedTime;
  final DateTime? createdTime;
  final List<String> workspaceUris;
  final bool notFullyIdle;
  final int waitingStepCount;
  final int backgroundTaskCount;
  final bool hasRunningSubagents;
  final bool pinned;
  final bool starred;
  final bool archived;
  final bool isCloud;
  final String projectId;
  final String parentConversationId;
  final bool isSubagent;
  final String trajectoryType;

  /// True for child subagent trajectories (`image-generator`, `research`,
  /// `browser`, `swarm`) and internal helper trajectories (`/btw`, commit msg,
  /// brain update) that Antigravity 2.0 hides from the sidebar.
  bool get isHiddenFromSidebar {
    if (archived || isSubagent || parentConversationId.isNotEmpty) return true;
    final t = trajectoryType.toUpperCase();
    if (t.isNotEmpty &&
        !t.contains('CASCADE') &&
        !t.contains('UNSPECIFIED') &&
        !t.contains('USER_MAINLINE')) {
      return true;
    }
    if (isInternalAntigravityPath(workspaceName) ||
        isInternalAntigravityPath(projectId) ||
        workspaceUris.any(isInternalAntigravityPath)) {
      return true;
    }
    return false;
  }

  bool get isRunning =>
      status.contains('RUNNING') || notFullyIdle || hasRunningSubagents;

  bool get isWaitingForUser =>
      status.contains('WAITING') || waitingStepCount > 0;

  String get shortAgeLabel {
    final dt = lastModifiedTime ?? createdTime;
    if (dt == null) return '';
    final diff = DateTime.now().toUtc().difference(dt.toUtc());
    if (diff.isNegative || diff.inMinutes < 1) return 'now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m';
    if (diff.inHours < 24) return '${diff.inHours}h';
    if (diff.inDays < 30) return '${diff.inDays}d';
    final months = (diff.inDays / 30).floor().clamp(1, 99);
    return '${months}mo';
  }

  factory ConversationSummary.fromSearchResult(Map<String, dynamic> json) {
    final id = json['cascadeId']?.toString() ?? '';
    final rawTitle = (json['title'] as String?)?.trim() ?? '';
    final snippet = (json['snippet'] as String?)?.trim() ?? '';
    return ConversationSummary(
      cascadeId: id,
      trajectoryId: id,
      title: rawTitle.isNotEmpty
          ? rawTitle
          : (snippet.isNotEmpty ? snippet : 'Conversation'),
      snippet: snippet,
      workspaceName: (json['workspaceName'] as String?)?.trim() ?? '',
      lastModifiedTime: _parseTimestamp(json['lastModifiedTime']),
      isCloud: json['cloud'] == true ||
          json['isCloud'] == true ||
          json['remoteControlDetails'] != null,
      projectId: json['projectId']?.toString() ?? '',
    );
  }

  factory ConversationSummary.fromMapEntry(String id, Map<String, dynamic> json) {
    final workspaces = <String>[];
    final rawWs = json['workspaces'] as List<dynamic>? ?? const [];
    for (final w in rawWs) {
      if (w is Map<String, dynamic>) {
        final uri = w['workspaceFolderAbsoluteUri'] ??
            w['uri'] ??
            w['gitRootAbsoluteUri'];
        if (uri != null && uri.toString().isNotEmpty) {
          workspaces.add(uri.toString());
        }
      }
    }
    final ann = json['annotations'] as Map<String, dynamic>?;
    final annTitle = (ann?['title'] as String?)?.trim() ?? '';
    final summary = (json['summary'] as String?)?.trim() ?? '';
    final effectiveTitle = annTitle.isNotEmpty
        ? annTitle
        : (summary.isNotEmpty ? summary : 'New Conversation');
    final wsName = workspaces.isNotEmpty ? _shortFileName(workspaces.first) : '';
    final trajMeta = json['trajectoryMetadata'] as Map<String, dynamic>?;
    final projId = trajMeta?['projectId']?.toString() ??
        json['projectId']?.toString() ??
        '';
    final parentConvId = trajMeta?['parentConversationId']?.toString().trim() ??
        json['parentConversationId']?.toString().trim() ??
        '';
    final isSubagent = parentConvId.isNotEmpty ||
        trajMeta?['subagentSpec'] != null ||
        json['subagentSpec'] != null;
    final trajType = json['trajectoryType']?.toString().trim() ?? '';
    final isCloud = json['cloud'] == true ||
        json['cloudOptions'] != null ||
        json['remoteControlDetails'] != null ||
        json['isCloud'] == true;
    return ConversationSummary(
      cascadeId: id,
      trajectoryId: json['trajectoryId']?.toString() ?? id,
      title: effectiveTitle,
      workspaceName: wsName,
      stepCount: (json['stepCount'] as num?)?.toInt() ?? 0,
      status: json['status']?.toString() ?? '',
      lastModifiedTime: _parseTimestamp(json['lastModifiedTime']),
      createdTime: _parseTimestamp(json['createdTime']),
      workspaceUris: workspaces,
      notFullyIdle: json['notFullyIdle'] == true,
      waitingStepCount: (json['waitingSteps'] as List<dynamic>? ?? const []).length,
      backgroundTaskCount: (json['backgroundTaskCount'] as num?)?.toInt() ?? 0,
      hasRunningSubagents: json['hasRunningSubagents'] == true,
      pinned: ann?['pinned'] == true,
      starred: ann?['starred'] == true,
      archived: ann?['archived'] == true,
      isCloud: isCloud,
      projectId: projId,
      parentConversationId: parentConvId,
      isSubagent: isSubagent,
      trajectoryType: trajType,
    );
  }
}

enum ChatStepKind {
  userInput,
  plannerResponse,
  runCommand,
  viewFile,
  codeAction,
  search,
  mcpTool,
  notifyUser,
  taskBoundary,
  updateSteps,
  updateFocus,
  error,
  other,
}

class AgentChecklistItem {
  const AgentChecklistItem({
    required this.title,
    required this.status,
  });

  final String title;
  final String status; // pending | in_progress | done | skipped | failed
}

class ChatStep {
  const ChatStep({
    required this.index,
    required this.kind,
    required this.rawType,
    required this.status,
    this.text = '',
    this.thinking = '',
    this.thinkingDuration,
    this.startedAt,
    this.completedAt,
    this.messageId = '',
    this.modelLabel = '',
    this.title = '',
    this.subtitle = '',
    this.codeOrOutput = '',
    this.fileUri,
    this.exitCode,
    this.isArtifact = false,
    this.waitingForInteraction = false,
    this.requestedInteraction,
    this.mediaBase64 = const [],
    this.checklistItems = const [],
    this.mcpAppView,
    this.mcpServerName = '',
    this.mcpToolName = '',
    this.mcpToolArgsJson = '',
    this.mcpProgressMessage = '',
    this.mcpProgress,
    this.mcpProgressTotal,
    this.raw = const {},
  });

  final int index;
  final ChatStepKind kind;
  final String rawType;
  final String status;
  final String text;
  final String thinking;
  final Duration? thinkingDuration;
  final DateTime? startedAt;
  final DateTime? completedAt;
  final String messageId;
  final String modelLabel;
  final String title;
  final String subtitle;
  final String codeOrOutput;
  final String? fileUri;
  final int? exitCode;
  final bool isArtifact;
  final bool waitingForInteraction;
  final Map<String, dynamic>? requestedInteraction;
  final List<PendingAttachment> mediaBase64;
  final List<AgentChecklistItem> checklistItems;
  final McpAppViewInfo? mcpAppView;
  final String mcpServerName;
  final String mcpToolName;
  final String mcpToolArgsJson;
  final String mcpProgressMessage;
  final double? mcpProgress;
  final double? mcpProgressTotal;
  final Map<String, dynamic> raw;

  bool get isRunning =>
      status.contains('RUNNING') ||
      status.contains('GENERATING') ||
      status.contains('PENDING');

  /// Internal protocol/bookkeeping steps that Antigravity 2.0 hides from the
  /// user-facing timeline (e.g. `SYSTEM_MESSAGE`, `GENERIC`, `CHECKPOINT`).
  bool get isInternalStep {
    if (waitingForInteraction) return false;
    if (kind == ChatStepKind.updateSteps || kind == ChatStepKind.updateFocus) {
      return false;
    }
    final t = rawType.toUpperCase();
    if (t.contains('SYSTEM_MESSAGE') ||
        t.contains('EPHEMERAL') ||
        t.contains('CHECKPOINT') ||
        t.contains('CONVERSATION_HISTORY') ||
        t.contains('USER_STATUS') ||
        t.contains('KNOWLEDGE_ARTIFACTS') ||
        t.contains('FINISH') ||
        t.endsWith('_GENERIC') ||
        t == 'GENERIC') {
      return true;
    }
    if (kind == ChatStepKind.other &&
        text.trim().isEmpty &&
        codeOrOutput.trim().isEmpty &&
        (fileUri == null || fileUri!.isEmpty)) {
      return true;
    }
    return false;
  }

  /// True for intermediate agent work steps that belong inside a collapsible
  /// `Worked for Xs` group (matching Antigravity 2.0).
  bool get isWorkStep {
    if (waitingForInteraction) return false;
    if (kind == ChatStepKind.plannerResponse) {
      // Thinking-only planner steps (tool-call turns with no visible response)
      // belong inside the `Worked for Xs` group.
      return text.trim().isEmpty && mediaBase64.isEmpty;
    }
    return kind == ChatStepKind.viewFile ||
        kind == ChatStepKind.runCommand ||
        kind == ChatStepKind.codeAction ||
        kind == ChatStepKind.search ||
        kind == ChatStepKind.mcpTool ||
        kind == ChatStepKind.other;
  }

  /// Best available duration for thinking/step execution.
  Duration? get effectiveThinkingDuration {
    if (thinkingDuration != null) return thinkingDuration;
    if (startedAt != null && completedAt != null) {
      final diff = completedAt!.difference(startedAt!);
      if (!diff.isNegative) return diff;
    }
    return null;
  }

  factory ChatStep.fromJson(int index, Map<String, dynamic> json) {
    final rawType = json['type']?.toString() ?? '';
    final status = json['status']?.toString() ?? '';
    final reqInteraction = json.object('requestedInteraction');
    final waiting =
        status.contains('WAITING') || (reqInteraction != null && reqInteraction.isNotEmpty);

    final meta = json.object('metadata');
    final startedAt = _parseTimestamp(meta?['startedAt']) ??
        _parseTimestamp(meta?['createdAt']);
    final completedAt = _parseTimestamp(meta?['finishedGeneratingAt']) ??
        _parseTimestamp(meta?['completedAt']);
    final toolCall = meta?.object('toolCall');
    final toolCallName = toolCall?['name']?.toString() ?? '';
    Map<String, dynamic>? toolCallArgs;
    final rawArgsJson = toolCall?['argumentsJson']?.toString() ?? '';
    if (rawArgsJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawArgsJson);
        if (decoded is Map<String, dynamic>) {
          toolCallArgs = decoded;
        }
      } catch (e) {
        reportCaughtError('STEP_ARGS', e, null, 'DEBUG');
      }
    }
    final toolSummary = (meta?['toolSummary']?.toString() ?? '').trim().isNotEmpty
        ? meta!['toolSummary'].toString().trim()
        : (toolCallArgs?['toolSummary']?.toString() ?? '').trim();
    final modelInfo = meta?.object('modelInfo');
    final modelLabel = modelInfo?['displayName']?.toString() ??
        modelInfo?['label']?.toString() ??
        '';

    // Antigravity 2.0 live checklist (`update_steps`) & live focus (`update_focus`)
    // emitted via CortexStepGeneric + metadata.toolCall.
    final genericMap = json.object('generic');
    final genericArgs = genericMap?.object('args');
    if (toolCallName == 'update_steps' ||
        rawType.toUpperCase().contains('UPDATE_STEPS') ||
        (genericArgs != null && genericArgs.containsKey('steps'))) {
      Object? rawSteps = toolCallArgs?['steps'] ?? genericArgs?['steps'];
      if (rawSteps is String && rawSteps.trim().isNotEmpty) {
        try {
          rawSteps = jsonDecode(rawSteps);
        } catch (e) {
          reportCaughtError('STEP_CHECKLIST', e, null, 'DEBUG');
        }
      }
      final items = <AgentChecklistItem>[];
      if (rawSteps is List) {
        for (final it in rawSteps) {
          if (it is Map) {
            final title = it['title']?.toString().trim() ?? '';
            final st = it['status']?.toString().trim().toLowerCase() ?? 'pending';
            if (title.isNotEmpty) {
              items.add(AgentChecklistItem(title: title, status: st));
            }
          }
        }
      }
      if (items.isNotEmpty) {
        return ChatStep(
          index: index,
          kind: ChatStepKind.updateSteps,
          rawType: rawType,
          status: status,
          title: 'Steps',
          startedAt: startedAt,
          completedAt: completedAt,
          checklistItems: items,
          raw: json,
        );
      }
    }

    if (toolCallName == 'update_focus' ||
        rawType.toUpperCase().contains('UPDATE_FOCUS') ||
        (genericArgs != null && genericArgs.containsKey('focus'))) {
      final focus = (toolCallArgs?['focus'] ?? genericArgs?['focus'])
              ?.toString()
              .trim() ??
          '';
      if (focus.isNotEmpty) {
        return ChatStep(
          index: index,
          kind: ChatStepKind.updateFocus,
          rawType: rawType,
          status: status,
          title: 'Focus',
          text: focus,
          startedAt: startedAt,
          completedAt: completedAt,
          raw: json,
        );
      }
    }

    List<PendingAttachment> parseMedia(Object? rawList, [Object? rawImages]) {
      final out = <PendingAttachment>[];
      void collect(Object? list) {
        if (list is! List) return;
        for (final m in list) {
          if (m is Map<String, dynamic>) {
            final mime = m['mimeType']?.toString() ?? 'image/png';
            final data = m['inlineData']?.toString() ??
                m['base64Data']?.toString() ??
                m['data']?.toString() ??
                '';
            final uri = m['uri']?.toString() ?? '';
            final desc = m['description']?.toString() ??
                m['caption']?.toString() ??
                (uri.isNotEmpty ? _shortFileName(uri) : 'attachment');
            if (data.isNotEmpty || uri.isNotEmpty) {
              out.add(PendingAttachment(
                name: desc,
                mimeType: mime,
                base64Data: data,
                filePath: uri.isNotEmpty ? fileUriToPath(uri) : null,
              ));
            }
          }
        }
      }

      collect(rawList);
      collect(rawImages);
      return out;
    }

    if (json['userInput'] is Map<String, dynamic>) {
      final ui = json['userInput'] as Map<String, dynamic>;
      final items = ui['items'] as List<dynamic>? ?? const [];
      final buf = StringBuffer();
      for (final item in items) {
        if (item is Map<String, dynamic> && item['text'] != null) {
          buf.write(item['text']);
        }
      }
      final text = buf.isNotEmpty
          ? buf.toString()
          : (ui['userResponse']?.toString() ?? ui['query']?.toString() ?? '');
      return ChatStep(
        index: index,
        kind: ChatStepKind.userInput,
        rawType: rawType,
        status: status,
        text: text,
        startedAt: startedAt,
        completedAt: completedAt,
        title: 'You',
        mediaBase64: parseMedia(ui['media'], ui['images']),
        raw: json,
      );
    }

    if (json['plannerResponse'] is Map<String, dynamic>) {
      final pr = json['plannerResponse'] as Map<String, dynamic>;
      final resp = (pr['modifiedResponse'] as String?)?.isNotEmpty == true
          ? pr['modifiedResponse'] as String
          : (pr['response']?.toString() ?? '');
      final thinking = pr['thinking']?.toString() ?? pr['rawThinking']?.toString() ?? '';
      final thinkDur = _parseProtoDuration(pr['thinkingDuration']);
      return ChatStep(
        index: index,
        kind: ChatStepKind.plannerResponse,
        rawType: rawType,
        status: status,
        text: resp,
        thinking: thinking,
        thinkingDuration: thinkDur,
        startedAt: startedAt,
        completedAt: completedAt,
        messageId: pr['messageId']?.toString() ?? '',
        modelLabel: modelLabel,
        title: 'Assistant',
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        mediaBase64: parseMedia(pr['media']),
        raw: json,
      );
    }

    if (json['notifyUser'] is Map<String, dynamic>) {
      final nu = json['notifyUser'] as Map<String, dynamic>;
      final uris = (nu['reviewAbsoluteUris'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList();
      return ChatStep(
        index: index,
        kind: ChatStepKind.notifyUser,
        rawType: rawType,
        status: status,
        text: nu['notificationContent']?.toString() ?? '',
        startedAt: startedAt,
        completedAt: completedAt,
        title: 'Update',
        subtitle: uris.isNotEmpty ? uris.join(', ') : '',
        fileUri: uris.isNotEmpty ? uris.first : null,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['runCommand'] is Map<String, dynamic>) {
      final rc = json['runCommand'] as Map<String, dynamic>;
      final cmd = rc['commandLine']?.toString() ??
          rc['proposedCommandLine']?.toString() ??
          rc['command']?.toString() ??
          '';
      final cwd = rc['cwd']?.toString() ?? '';
      final combined = rc['combinedOutput'] is Map
          ? (rc['combinedOutput']['full'] ?? rc['combinedOutput']['text'] ?? '').toString()
          : '';
      final out = combined.isNotEmpty
          ? combined
          : [rc['stdout']?.toString() ?? '', rc['stderr']?.toString() ?? '']
              .where((s) => s.isNotEmpty)
              .join('\n');
      final rcSummary = (rc['toolSummary']?.toString() ?? '').trim();
      final effectiveSummary = rcSummary.isNotEmpty ? rcSummary : toolSummary;
      return ChatStep(
        index: index,
        kind: ChatStepKind.runCommand,
        rawType: rawType,
        status: status,
        title: effectiveSummary.isNotEmpty ? effectiveSummary : 'Run Command',
        subtitle: cwd,
        text: cmd,
        codeOrOutput: out,
        startedAt: startedAt,
        completedAt: completedAt,
        exitCode: (rc['exitCode'] as num?)?.toInt(),
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['viewFile'] is Map<String, dynamic>) {
      final vf = json['viewFile'] as Map<String, dynamic>;
      final uri = vf['absolutePathUri']?.toString() ?? '';
      final start = (vf['startLine'] as num?)?.toInt();
      final end = (vf['endLine'] as num?)?.toInt();
      final range = (start != null && end != null && end > 0) ? 'L$start–$end' : '';
      return ChatStep(
        index: index,
        kind: ChatStepKind.viewFile,
        rawType: rawType,
        status: status,
        title: 'Read File',
        subtitle: range,
        fileUri: uri,
        text: _shortFileName(uri),
        codeOrOutput: vf['content']?.toString() ?? '',
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['codeAction'] is Map<String, dynamic>) {
      final ca = json['codeAction'] as Map<String, dynamic>;
      final spec = ca['actionSpec'] as Map<String, dynamic>?;
      final cmdSpec = spec?['command'] as Map<String, dynamic>?;
      final createSpec = spec?['createFile'] as Map<String, dynamic>?;
      final deleteSpec = spec?['deleteFile'] as Map<String, dynamic>?;
      final sedSpec = spec?['sed'] as Map<String, dynamic>?;
      final actionRes = ca['actionResult'] as Map<String, dynamic>?;
      final editRes = actionRes?['edit'] as Map<String, dynamic>?;

      String extractPathScopeUri(Object? scope) {
        if (scope is! Map<String, dynamic>) return '';
        final u = scope['absoluteUri']?.toString() ??
            scope['absolutePathMigrateMeToUri']?.toString() ??
            '';
        if (u.isNotEmpty) return u;
        final relMap = scope['workspaceUrisToRelativePaths'];
        if (relMap is Map && relMap.isNotEmpty) {
          return relMap.values.first?.toString() ?? '';
        }
        return '';
      }

      String uri = spec?['targetFileUri']?.toString() ?? '';
      if (uri.isEmpty) uri = extractPathScopeUri(cmdSpec?['file']);
      if (uri.isEmpty) {
        final cci = cmdSpec?['codeContext'] as Map<String, dynamic>?;
        uri = cci?['absoluteUri']?.toString() ?? '';
      }
      if (uri.isEmpty) uri = extractPathScopeUri(createSpec?['path']);
      if (uri.isEmpty) uri = extractPathScopeUri(deleteSpec?['path']);
      if (uri.isEmpty) uri = extractPathScopeUri(sedSpec?['path']);
      if (uri.isEmpty) {
        uri = editRes?['absoluteUri']?.toString() ??
            editRes?['absolutePathMigrateMeToUri']?.toString() ??
            '';
      }

      // Build unified diff & +/- counts from actionResult.edit.diff or replacementChunks.
      int added = 0;
      int removed = 0;
      final diffBuf = StringBuffer();

      final diffBlock = editRes?['diff'] as Map<String, dynamic>?;
      final unifiedDiff = diffBlock?['unifiedDiff'] as Map<String, dynamic>?;
      final diffLines = unifiedDiff?['lines'] as List<dynamic>? ?? const [];
      if (diffLines.isNotEmpty) {
        for (final rawLine in diffLines) {
          if (rawLine is! Map<String, dynamic>) continue;
          final lineText = rawLine['text']?.toString() ?? '';
          final lineType = rawLine['type']?.toString().toUpperCase() ?? '';
          if (lineType.contains('INSERT') || lineType.contains('ADD')) {
            added++;
            diffBuf.writeln('+ $lineText');
          } else if (lineType.contains('DELETE') || lineType.contains('REMOVE')) {
            removed++;
            diffBuf.writeln('- $lineText');
          } else {
            diffBuf.writeln('  $lineText');
          }
        }
      } else {
        final chunks = cmdSpec?['replacementChunks'] as List<dynamic>? ?? const [];
        for (final rawChunk in chunks) {
          if (rawChunk is! Map<String, dynamic>) continue;
          final target = rawChunk['targetContent']?.toString() ?? '';
          final repl = rawChunk['replacementContent']?.toString() ?? '';
          if (target.isNotEmpty) {
            for (final l in const LineSplitter().convert(target)) {
              removed++;
              diffBuf.writeln('- $l');
            }
          }
          if (repl.isNotEmpty) {
            for (final l in const LineSplitter().convert(repl)) {
              added++;
              diffBuf.writeln('+ $l');
            }
          }
          if (chunks.length > 1) diffBuf.writeln('---');
        }
      }

      final stats = ca['diffStats'] as Map<String, dynamic>?;
      if (added == 0 && removed == 0 && stats != null) {
        added = (stats['linesAdded'] as num?)?.toInt() ?? 0;
        removed = (stats['linesRemoved'] as num?)?.toInt() ?? 0;
      }
      final statStr = (added > 0 || removed > 0) ? '+$added -$removed' : '';

      final String actionTitle;
      if (ca['isArtifactFile'] == true) {
        actionTitle = 'Artifact';
      } else if (createSpec != null) {
        actionTitle = 'Created';
      } else if (deleteSpec != null) {
        actionTitle = 'Deleted';
      } else {
        actionTitle = 'Edited';
      }

      final fileName = _shortFileName(uri);
      final desc = ca['description']?.toString() ??
          ca['codeInstruction']?.toString() ??
          cmdSpec?['instruction']?.toString() ??
          createSpec?['instruction']?.toString() ??
          '';
      final displayText = fileName.isNotEmpty ? fileName : desc;

      return ChatStep(
        index: index,
        kind: ChatStepKind.codeAction,
        rawType: rawType,
        status: status,
        title: actionTitle,
        subtitle: statStr,
        text: displayText,
        codeOrOutput: diffBuf.toString().trimRight(),
        fileUri: uri.isNotEmpty ? uri : null,
        isArtifact: ca['isArtifactFile'] == true,
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['writeToFile'] is Map<String, dynamic>) {
      final wf = json['writeToFile'] as Map<String, dynamic>;
      final uri = wf['targetFileUri']?.toString() ?? '';
      return ChatStep(
        index: index,
        kind: ChatStepKind.codeAction,
        rawType: rawType,
        status: status,
        title: wf['fileCreated'] == true ? 'Create File' : 'Write File',
        text: _shortFileName(uri),
        fileUri: uri.isNotEmpty ? uri : null,
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['listDirectory'] is Map<String, dynamic>) {
      final ld = json['listDirectory'] as Map<String, dynamic>;
      final uri = ld['directoryPathUri']?.toString() ?? '';
      final count = (ld['results'] as List<dynamic>? ?? ld['children'] as List<dynamic>? ?? const [])
          .length;
      return ChatStep(
        index: index,
        kind: ChatStepKind.search,
        rawType: rawType,
        status: status,
        title: 'List Directory',
        text: _shortFileName(uri),
        subtitle: '$count items',
        startedAt: startedAt,
        completedAt: completedAt,
        raw: json,
      );
    }

    final mt = json.object('mcpTool');
    if (mt != null) {
      final mcpCall = mt.object('toolCall');
      final serverInfoName = mt.object('serverInfo')?.string('name') ?? '';
      final serverName = mt.string(
        'serverName',
        mcpCall?.string('serverName', serverInfoName) ?? serverInfoName,
      );
      final fallbackToolName = mt.string('toolName');
      final toolName =
          mcpCall?.string('name', fallbackToolName) ?? fallbackToolName;
      final appViewJson = mt.object('appView');
      final appView = appViewJson == null
          ? null
          : McpAppViewInfo.fromJson(appViewJson);
      final tool = mcpCall != null
          ? '${mcpCall.value('serverName') ?? ''}:${mcpCall.value('name') ?? ''}'
          : (mt.value('toolName')?.toString() ?? 'MCP Tool');
      return ChatStep(
        index: index,
        kind: ChatStepKind.mcpTool,
        rawType: rawType,
        status: status,
        title: toolSummary.isNotEmpty ? toolSummary : 'MCP Tool',
        text: tool,
        codeOrOutput: mt.value('resultString')?.toString() ?? '',
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        mediaBase64: parseMedia(mt.value('media'), mt.value('images')),
        mcpAppView: appView != null && appView.resourceUri.trim().isNotEmpty
            ? appView
            : null,
        mcpServerName: serverName,
        mcpToolName: toolName,
        mcpToolArgsJson: _jsonString(mcpCall?.value('argumentsJson')),
        mcpProgressMessage: mt.string('progressMessage'),
        mcpProgress: _finiteDouble(mt.value('progress')),
        mcpProgressTotal: _finiteDouble(mt.value('progressTotal')),
        raw: json,
      );
    }

    if (json['taskBoundary'] is Map<String, dynamic>) {
      final tb = json['taskBoundary'] as Map<String, dynamic>;
      return ChatStep(
        index: index,
        kind: ChatStepKind.taskBoundary,
        rawType: rawType,
        status: status,
        title: tb['taskName']?.toString() ?? 'Task',
        subtitle: tb['taskStatus']?.toString() ?? '',
        text: tb['taskSummary']?.toString() ?? '',
        startedAt: startedAt,
        completedAt: completedAt,
        raw: json,
      );
    }

    final errMsgRaw = json['errorMessage'];
    final errMsgMap = errMsgRaw is Map ? errMsgRaw : null;
    final topErrRaw = json['error'];
    final topErrMap = topErrRaw is Map ? topErrRaw : null;
    if (errMsgMap != null ||
        topErrMap != null ||
        (errMsgRaw is String && errMsgRaw.trim().isNotEmpty) ||
        (rawType.toUpperCase().contains('ERROR') && topErrRaw != null)) {
      final rawErr = errMsgMap != null
          ? (errMsgMap['error'] ?? topErrRaw)
          : (errMsgRaw is String && errMsgRaw.trim().isNotEmpty
              ? errMsgRaw
              : topErrRaw);
      final err = rawErr is Map ? rawErr : null;
      final userMsg = err?['userErrorMessage']?.toString() ??
          errMsgMap?['userErrorMessage']?.toString() ??
          '';
      final shortErr = err?['shortError']?.toString() ??
          errMsgMap?['shortError']?.toString() ??
          '';
      final fullErr = err?['fullError']?.toString() ??
          errMsgMap?['fullError']?.toString() ??
          '';
      final details = err?['details']?.toString() ??
          errMsgMap?['details']?.toString() ??
          '';
      final errId = err?['errorId']?.toString() ??
          errMsgMap?['errorId']?.toString() ??
          '';
      final fallbackStr =
          err == null && rawErr != null ? rawErr.toString().trim() : '';
      final msg = userMsg.isNotEmpty
          ? userMsg
          : (shortErr.isNotEmpty
              ? shortErr
              : (fullErr.isNotEmpty
                  ? fullErr
                  : (fallbackStr.isNotEmpty ? fallbackStr : 'Error')));
      final extraParts = <String>[
        if (shortErr.isNotEmpty && shortErr != msg) shortErr,
        if (fullErr.isNotEmpty && fullErr != msg && fullErr != shortErr) fullErr,
        if (details.isNotEmpty && details != msg) details,
        if (fallbackStr.isNotEmpty && fallbackStr != msg) fallbackStr,
        if (errId.isNotEmpty) 'Error ID: $errId',
      ];
      return ChatStep(
        index: index,
        kind: ChatStepKind.error,
        rawType: rawType,
        status: status,
        title: 'Error',
        text: msg,
        codeOrOutput: extraParts.join('\n'),
        startedAt: startedAt,
        completedAt: completedAt,
        raw: json,
      );
    }

    if (json['grepSearch'] is Map<String, dynamic> ||
        json['find'] is Map<String, dynamic> ||
        json['codeSearch'] is Map<String, dynamic> ||
        json['searchWeb'] is Map<String, dynamic>) {
      final payload = (json['grepSearch'] ??
          json['find'] ??
          json['codeSearch'] ??
          json['searchWeb']) as Map<String, dynamic>;
      final query = payload['query']?.toString() ??
          payload['pattern']?.toString() ??
          payload['searchPathUri']?.toString() ??
          '';
      return ChatStep(
        index: index,
        kind: ChatStepKind.search,
        rawType: rawType,
        status: status,
        title: toolSummary.isNotEmpty ? toolSummary : _prettyStepType(rawType),
        text: query,
        startedAt: startedAt,
        completedAt: completedAt,
        raw: json,
      );
    }

    return ChatStep(
      index: index,
      kind: ChatStepKind.other,
      rawType: rawType,
      status: status,
      title: toolSummary.isNotEmpty ? toolSummary : _prettyStepType(rawType),
      startedAt: startedAt,
      completedAt: completedAt,
      waitingForInteraction: waiting,
      requestedInteraction: reqInteraction,
      raw: json,
    );
  }
}

class FileDiffItem {
  const FileDiffItem({
    required this.uri,
    this.originalContent = '',
    this.modifiedContent = '',
    this.isArtifactFile = false,
    this.isNewFile = false,
    this.isNoop = false,
    this.hasModelEdited = false,
  });

  final String uri;
  final String originalContent;
  final String modifiedContent;
  final bool isArtifactFile;
  // Empty originalContent alone cannot distinguish creation from an empty file.
  final bool isNewFile;
  final bool isNoop;
  final bool hasModelEdited;

  String get displayName => _shortFileName(uri);

  factory FileDiffItem.fromJson(Map<String, dynamic> json) => FileDiffItem(
        uri: json['uri']?.toString() ?? '',
        originalContent: json['originalContent']?.toString() ?? '',
        modifiedContent: json['modifiedContent']?.toString() ?? '',
        isArtifactFile: json['isArtifactFile'] == true,
        isNewFile: json['isNewFile'] == true,
        isNoop: json['isNoop'] == true,
        hasModelEdited: json['hasModelEdited'] == true,
      );
}

class WorkspaceEntry {
  const WorkspaceEntry({
    required this.uri,
    required this.name,
    required this.isDirectory,
  });

  final String uri;
  final String name;
  final bool isDirectory;

  factory WorkspaceEntry.fromJson(Map<String, dynamic> json) {
    final uri = json['uri']?.toString() ?? '';
    final ft = json['fileType']?.toString() ?? '';
    final isDir = ft.contains('DIRECTORY') || ft == '2';
    return WorkspaceEntry(
      uri: uri,
      name: _shortFileName(uri),
      isDirectory: isDir,
    );
  }
}

class VcsChangeItem {
  const VcsChangeItem({
    required this.path,
    required this.status,
    this.staged = false,
  });

  final String path;
  final String status;
  final bool staged;

  factory VcsChangeItem.fromJson(Map<String, dynamic> json, {bool staged = false}) =>
      VcsChangeItem(
        path: json['path']?.toString() ??
            json['uri']?.toString() ??
            json['relativePath']?.toString() ??
            '',
        status: json['status']?.toString() ?? json['changeType']?.toString() ?? 'M',
        staged: staged,
      );
}

class VcsState {
  const VcsState({
    this.vcsType = '',
    this.currentRef = '',
    this.repoPath = '',
    this.commitsAhead = 0,
    this.commitsBehind = 0,
    this.stagedChanges = const [],
    this.workingChanges = const [],
  });

  final String vcsType;
  final String currentRef;
  final String repoPath;
  final int commitsAhead;
  final int commitsBehind;
  final List<VcsChangeItem> stagedChanges;
  final List<VcsChangeItem> workingChanges;

  factory VcsState.fromJson(Map<String, dynamic> json) {
    final st = (json['state'] as Map<String, dynamic>?) ?? json;
    final staged = (st['stagedChanges'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map((e) => VcsChangeItem.fromJson(e, staged: true))
        .toList();
    final working = (st['workingDirectoryChanges'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map((e) => VcsChangeItem.fromJson(e))
        .toList();
    return VcsState(
      vcsType: st['vcsType']?.toString() ?? '',
      currentRef: st['currentRef']?.toString() ?? '',
      repoPath: st['repoPath']?.toString() ?? '',
      commitsAhead: (st['commitsAhead'] as num?)?.toInt() ?? 0,
      commitsBehind: (st['commitsBehind'] as num?)?.toInt() ?? 0,
      stagedChanges: staged,
      workingChanges: working,
    );
  }
}

class TerminalSession {
  const TerminalSession({
    required this.terminalId,
    this.pid,
    this.title = 'Terminal',
    this.cwd = '',
    this.workspaceUri = '',
    this.output = '',
    this.exitCode,
  });

  final String terminalId;
  final int? pid;
  final String title;
  final String cwd;
  final String workspaceUri;
  final String output;
  final int? exitCode;

  TerminalSession copyWith({
    String? title,
    String? cwd,
    String? output,
    int? exitCode,
  }) =>
      TerminalSession(
        terminalId: terminalId,
        pid: pid,
        title: title ?? this.title,
        cwd: cwd ?? this.cwd,
        workspaceUri: workspaceUri,
        output: output ?? this.output,
        exitCode: exitCode ?? this.exitCode,
      );

  factory TerminalSession.fromJson(Map<String, dynamic> json) => TerminalSession(
        terminalId: json['terminalId']?.toString() ?? '',
        pid: (json['pid'] as num?)?.toInt(),
        title: (json['title'] as String?)?.isNotEmpty == true
            ? json['title'] as String
            : 'Terminal',
        cwd: json['cwd']?.toString() ?? '',
        workspaceUri: json['workspaceUri']?.toString() ?? '',
      );
}

class McpPromptItem {
  const McpPromptItem({
    required this.name,
    this.description = '',
  });

  final String name;
  final String description;
}

class McpServerItem {
  const McpServerItem({
    required this.name,
    required this.status,
    this.error = '',
    this.tools = const [],
    this.prompts = const [],
    this.authUrl = '',
    this.hasAuthToken = false,
    this.needsPluginSignIn = false,
    this.disabled = false,
  });

  final String name;
  final String status;
  final String error;
  final List<String> tools;
  final List<McpPromptItem> prompts;
  final String authUrl;
  final bool hasAuthToken;
  final bool needsPluginSignIn;
  final bool disabled;

  bool get needsAuth =>
      !disabled &&
      (needsPluginSignIn ||
          authUrl.isNotEmpty ||
          status.toUpperCase().contains('AUTH') ||
          status.toUpperCase().contains('SIGN_IN'));

  factory McpServerItem.fromJson(Map<String, dynamic> json) {
    final spec = json['spec'] as Map<String, dynamic>? ?? const {};
    final info = json['serverInfo'] as Map<String, dynamic>? ?? const {};
    final rawTools = json['tools'] as List<dynamic>? ?? const [];
    final toolNames = rawTools
        .whereType<Map<String, dynamic>>()
        .map((t) => t['name']?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toList();
    final rawPrompts = json['prompts'] as List<dynamic>? ?? const [];
    final promptItems = rawPrompts
        .whereType<Map<String, dynamic>>()
        .map((p) => McpPromptItem(
              name: p['name']?.toString() ?? '',
              description: p['description']?.toString() ?? '',
            ))
        .where((p) => p.name.isNotEmpty)
        .toList();
    return McpServerItem(
      name: spec['serverName']?.toString() ??
          info['name']?.toString() ??
          spec['name']?.toString() ??
          'MCP Server',
      status: json['status']?.toString() ?? 'UNKNOWN',
      error: json['error']?.toString() ?? '',
      tools: toolNames,
      prompts: promptItems,
      authUrl: json['authUrl']?.toString() ?? '',
      hasAuthToken: json['hasAuthToken'] == true,
      needsPluginSignIn: json['needsPluginSignIn'] == true,
      disabled: spec['disabled'] == true,
    );
  }
}

class CustomizationItem {
  const CustomizationItem({
    required this.kind,
    required this.name,
    this.description = '',
    this.path = '',
    this.scope = '',
    this.content = '',
    this.isBuiltin = false,
  });

  final String kind; // skill | rule | workflow
  final String name;
  final String description;
  final String path;
  final String scope;
  final String content;
  final bool isBuiltin;

  factory CustomizationItem.fromWorkflowSpec(String kind, Map<String, dynamic> json) =>
      CustomizationItem(
        kind: kind,
        name: (json['displayName'] as String?)?.isNotEmpty == true
            ? json['displayName'] as String
            : (json['name']?.toString() ?? 'Unnamed'),
        description: json['description']?.toString() ?? '',
        path: json['path']?.toString() ?? '',
        scope: json['scope']?.toString() ?? '',
        content: json['content']?.toString() ?? '',
        isBuiltin: json['isBuiltin'] == true,
      );

  factory CustomizationItem.fromRule(Map<String, dynamic> json) => CustomizationItem(
        kind: 'rule',
        name: json['title']?.toString() ?? json['memoryId']?.toString() ?? 'Rule',
        path: json['absolutePath']?.toString() ?? '',
        scope: json['scope']?.toString() ?? '',
        content: json['textMemory']?['content']?.toString() ?? '',
      );
}

String formatCommaInt(int n) {
  final neg = n < 0;
  final s = n.abs().toString();
  final buf = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
    buf.write(s[i]);
  }
  return neg ? '-$buf' : buf.toString();
}

int _parseTokenInt(dynamic v) {
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? 0;
  return 0;
}

class TokenGroupItem {
  const TokenGroupItem({
    required this.name,
    required this.source,
    required this.numTokens,
    this.scope = '',
    this.children = const [],
  });

  final String name;
  final String source;
  final int numTokens;
  final String scope;
  final List<TokenGroupItem> children;

  String get normalizedKind {
    final key = '${source}_$name'.toUpperCase();
    if (key.contains('RULE') || key.contains('MEMOR')) return 'rules';
    if (key.contains('SKILL')) return 'skills';
    if (key.contains('MCP')) return 'mcp';
    if (key.contains('WORKFLOW')) return 'workflows';
    return 'other';
  }

  factory TokenGroupItem.fromJson(Map<String, dynamic> json) {
    final rawChildren = json['children'] as List<dynamic>? ?? const [];
    final source = (json['source'] ?? json['type'] ?? '').toString();
    final name = (json['name'] as String?)?.isNotEmpty == true
        ? json['name'] as String
        : source;
    return TokenGroupItem(
      name: name,
      source: source,
      numTokens: _parseTokenInt(json['numTokens'] ?? json['num_tokens']),
      scope: (json['customizationScope'] ?? json['customization_scope'] ?? '')
          .toString(),
      children: rawChildren
          .whereType<Map<String, dynamic>>()
          .map(TokenGroupItem.fromJson)
          .toList(),
    );
  }
}

class CustomizationTokenBase {
  const CustomizationTokenBase({
    this.groups = const [],
    this.totalTokens = 0,
    this.rulesBudget = 20000,
    this.customizationBudget = 20000,
    this.remainingRulesBudget = 20000,
    this.remainingBudget = 20000,
  });

  final List<TokenGroupItem> groups;
  final int totalTokens;
  final int rulesBudget;
  final int customizationBudget;
  final int remainingRulesBudget;
  final int remainingBudget;

  bool get hasData => groups.isNotEmpty || totalTokens > 0;

  List<TokenGroupItem> groupsForKind(String kind) =>
      groups.where((g) => g.normalizedKind == kind).toList();

  int tokensForKind(String kind) =>
      groupsForKind(kind).fold<int>(0, (sum, g) => sum + g.numTokens);

  List<TokenGroupItem> childrenForKind(String kind) =>
      groupsForKind(kind).expand((g) => g.children.isNotEmpty ? g.children : [g]).toList();

  int get rulesTokens => tokensForKind('rules');
  int get skillsTokens => tokensForKind('skills');
  int get mcpTokens => tokensForKind('mcp');
  int get otherCustomizationsTokens => groups
      .where((g) => g.normalizedKind != 'rules')
      .fold<int>(0, (sum, g) => sum + g.numTokens);

  factory CustomizationTokenBase.fromJson(Map<String, dynamic> json) {
    final breakdown = (json['customizationTokenBase'] ??
            json['customization_token_base'] ??
            json['truncatedCustomizationTokenBase'] ??
            json['truncated_customization_token_base'])
        as Map<String, dynamic>?;
    final rawGroups = breakdown?['groups'] as List<dynamic>? ?? const [];
    final rulesBudget = _parseTokenInt(json['rulesBudget'] ?? json['rules_budget']);
    final customizationBudget = _parseTokenInt(
      json['customizationBudget'] ?? json['customization_budget'],
    );
    return CustomizationTokenBase(
      groups: rawGroups
          .whereType<Map<String, dynamic>>()
          .map(TokenGroupItem.fromJson)
          .toList(),
      totalTokens: _parseTokenInt(
        breakdown?['totalTokens'] ?? breakdown?['total_tokens'],
      ),
      rulesBudget: rulesBudget > 0 ? rulesBudget : 20000,
      customizationBudget: customizationBudget > 0 ? customizationBudget : 20000,
      remainingRulesBudget: _parseTokenInt(
        json['remainingRulesBudget'] ?? json['remaining_rules_budget'],
      ),
      remainingBudget: _parseTokenInt(
        json['remainingBudget'] ?? json['remaining_budget'],
      ),
    );
  }
}

String formatInstallCount(int count) {
  if (count <= 0) return '';
  if (count < 1000) return '$count';
  final millions = count >= 1000000;
  final scaled = count / (millions ? 1000000 : 1000);
  final amount = scaled.toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '');
  return '$amount${millions ? 'M' : 'k'}';
}

int? parseHexColorArgb(String raw) {
  var hex = raw.trim();
  if (hex.startsWith('#')) hex = hex.substring(1);
  if (!RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex)) return null;
  if (hex.length == 3) {
    hex = hex.split('').map((digit) => '$digit$digit').join();
  }
  if (hex.length == 6) hex = 'FF$hex';
  return hex.length == 8 ? int.tryParse(hex, radix: 16) : null;
}

Map<String, dynamic>? _jsonObject(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is! Map) return null;
  return {
    for (final entry in value.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}

List<Object?> _jsonList(Object? value) => value is List ? value : const [];

String _jsonText(Object? value) => value is String ? value : '';

String _jsonString(Object? value) {
  if (value is String) return value;
  if (value is! Map) return '';
  try {
    return jsonEncode(value);
  } on JsonUnsupportedObjectError catch (error) {
    reportCaughtError('PLUGIN_JSON', error, null, 'DEBUG');
    return '';
  }
}

double? _finiteDouble(Object? value) {
  final number = switch (value) {
    num n => n.toDouble(),
    String s => double.tryParse(s),
    _ => null,
  };
  return number != null && number.isFinite ? number : null;
}

String _repositoryUrl(Object? value) =>
    value is String ? value : _jsonObject(value)?.string('url') ?? '';

final _protoUppercase = RegExp(r'[A-Z]');

extension _PluginJson on Map<String, dynamic> {
  Object? value(String key) =>
      this[key] ??
      this[key.replaceAllMapped(
        _protoUppercase,
        (m) => '_${m[0]!.toLowerCase()}',
      )];

  String string(String key, [String fallback = '']) {
    final text = _jsonText(value(key));
    return text.isNotEmpty ? text : fallback;
  }

  bool? boolean(String key) {
    final raw = value(key);
    return raw is bool ? raw : null;
  }

  bool flag(String key) => boolean(key) ?? false;

  Map<String, dynamic>? object(String key) => _jsonObject(value(key));

  List<String> strings(String key) =>
      _jsonList(value(key)).whereType<String>().toList();

  List<T> objects<T>(String key, T Function(Map<String, dynamic>) fromJson) => [
    for (final value in _jsonList(this.value(key)))
      if (_jsonObject(value) case final object?) fromJson(object),
  ];
}

class PluginAuthorInfo {
  const PluginAuthorInfo({this.name = '', this.url = ''});

  final String name;
  final String url;

  bool get hasUrl => url.isNotEmpty;

  factory PluginAuthorInfo.fromJson(Object? json) {
    if (json is String) return PluginAuthorInfo(name: json);
    final author = _jsonObject(json);
    return PluginAuthorInfo(
      name: author?.string('name') ?? '',
      url: author?.string('url') ?? '',
    );
  }
}

class MarketplaceInstallInfo {
  const MarketplaceInstallInfo({
    this.marketplace = '',
    this.id = '',
    this.version = '',
    this.bundleIds = const [],
  });

  final String marketplace;
  final String id;
  final String version;
  final List<String> bundleIds;

  factory MarketplaceInstallInfo.fromJson(Map<String, dynamic> json) =>
      MarketplaceInstallInfo(
        marketplace: json.string('marketplace'),
        id: json.string('id'),
        version: json.string('version'),
        bundleIds: json.strings('bundleIds'),
      );
}

class PluginMcpVariable {
  const PluginMcpVariable({
    this.name = '',
    this.title = '',
    this.description = '',
    this.link = '',
    this.secret = false,
  });

  final String name;
  final String title;
  final String description;
  final String link;
  final bool secret;

  String get effectiveTitle => title.isNotEmpty ? title : name;

  factory PluginMcpVariable.fromJson(Map<String, dynamic> json) =>
      PluginMcpVariable(
        name: json.string('name'),
        title: json.string('title'),
        description: json.string('description'),
        link: json.string('link'),
        secret: json.flag('secret'),
      );
}

class PluginMcpServerInfo {
  const PluginMcpServerInfo({
    this.serverName = '',
    this.originalServerName = '',
    this.command = '',
    this.serverUrl = '',
    this.disabled = false,
    this.pluginAuthProvider = '',
    this.variables = const [],
  });

  final String serverName;
  final String originalServerName;
  final String command;
  final String serverUrl;
  final bool disabled;
  final String pluginAuthProvider;
  final List<PluginMcpVariable> variables;

  String get effectiveName =>
      serverName.isNotEmpty ? serverName : originalServerName;

  factory PluginMcpServerInfo.fromJson(Map<String, dynamic> json) =>
      PluginMcpServerInfo(
        serverName: json.string('serverName'),
        originalServerName: json.string('originalServerName'),
        command: json.string('command'),
        serverUrl: json.string('serverUrl', json.string('url')),
        disabled: json.flag('disabled'),
        pluginAuthProvider: json.string('pluginAuthProvider'),
        variables: json.objects('variables', PluginMcpVariable.fromJson),
      );
}

class PluginSkillInfo {
  const PluginSkillInfo({
    this.name = '',
    this.displayName = '',
    this.description = '',
    this.path = '',
    this.disableSlashCommand = false,
    this.content = '',
  });

  final String name;
  final String displayName;
  final String description;
  final String path;
  final bool disableSlashCommand;
  final String content;

  String get effectiveDisplayName =>
      displayName.isNotEmpty ? displayName : name;

  factory PluginSkillInfo.fromJson(Map<String, dynamic> json) =>
      PluginSkillInfo(
        name: json.string('name'),
        displayName: json.string('displayName'),
        description: json.string('description'),
        path: json.string('path'),
        disableSlashCommand: json.flag('disableSlashCommand'),
        content: json.string('content'),
      );
}

class PluginAgentInfo {
  const PluginAgentInfo({
    this.name = '',
    this.description = '',
    this.path = '',
  });

  final String name;
  final String description;
  final String path;

  factory PluginAgentInfo.fromJson(Map<String, dynamic> json) {
    final agent = json.object('agent') ?? const <String, dynamic>{};
    return PluginAgentInfo(
      name: agent.string('name', json.string('name')),
      description: agent.string('description', json.string('description')),
      path: json.string('path', agent.string('path')),
    );
  }
}

class PluginRuleInfo {
  const PluginRuleInfo({this.title = '', this.path = '', this.content = ''});

  final String title;
  final String path;
  final String content;

  factory PluginRuleInfo.fromJson(Map<String, dynamic> json) => PluginRuleInfo(
    title: json.string('title'),
    path: json.string('absolutePath', json.string('path')),
    content:
        json.object('textMemory')?.string('content', json.string('content')) ??
        json.string('content'),
  );
}

class SidecarUiViewInfo {
  const SidecarUiViewInfo({
    this.entrypoint = '',
    this.path = '',
    this.title = '',
    this.url = '',
    this.fileExtensions = const [],
    this.showInToolbar = false,
    this.hideFloatingComposer = false,
  });

  final String entrypoint;
  final String path;
  final String title;
  final String url;
  final List<String> fileExtensions;
  final bool showInToolbar;
  final bool hideFloatingComposer;

  bool get isAuxPane =>
      entrypoint.contains('AUX_PANE') || entrypoint == 'aux_pane';
  bool get isFullPane =>
      entrypoint.contains('FULL_PANE') || entrypoint == 'full_pane';
  bool get isSidebar =>
      entrypoint.contains('SIDEBAR') || entrypoint == 'sidebar';

  factory SidecarUiViewInfo.fromJson(Map<String, dynamic> json) =>
      SidecarUiViewInfo(
        entrypoint: json.string('entrypoint'),
        path: json.string('path'),
        title: json.string('title'),
        url: json.string('url'),
        fileExtensions: json.strings('fileExtensions'),
        showInToolbar: json.flag('showInToolbar'),
        hideFloatingComposer: json.flag('hideFloatingComposer'),
      );
}

class PluginSidecarInfo {
  const PluginSidecarInfo({
    this.sidecarId = '',
    this.displayName = '',
    this.description = '',
    this.hasWebUi = false,
    this.disabled = false,
    this.views = const [],
  });

  final String sidecarId;
  final String displayName;
  final String description;
  final bool hasWebUi;
  final bool disabled;
  final List<SidecarUiViewInfo> views;

  String get effectiveDisplayName =>
      displayName.isNotEmpty ? displayName : sidecarId;

  factory PluginSidecarInfo.fromJson(Map<String, dynamic> json) {
    final config = json.object('config') ?? json;
    final uiConfig =
        config.object('uiConfig') ?? json.object('uiConfig') ?? config;
    return PluginSidecarInfo(
      sidecarId: json.string('sidecarId'),
      displayName: config.string('displayName', uiConfig.string('displayName')),
      description: config.string('description'),
      hasWebUi: config.flag('hasWebUi'),
      disabled: config.flag('disabled'),
      views: uiConfig.objects('views', SidecarUiViewInfo.fromJson),
    );
  }
}

class PluginThemeInfo {
  const PluginThemeInfo({
    this.id = '',
    this.label = '',
    this.mode = '',
    this.primaryHex = '',
    this.backgroundHex = '',
    this.foregroundHex = '',
    this.sidebarHex = '',
    this.cardHex = '',
    this.primaryForegroundHex = '',
    this.codeForegroundHex = '',
    this.linkHex = '',
    this.successHex = '',
    this.warningHex = '',
    this.errorHex = '',
  });

  final String id;
  final String label;
  final String mode;
  final String primaryHex;
  final String backgroundHex;
  final String foregroundHex;
  final String sidebarHex;
  final String cardHex;
  final String primaryForegroundHex;
  final String codeForegroundHex;
  final String linkHex;
  final String successHex;
  final String warningHex;
  final String errorHex;

  int? get primaryArgb => parseHexColorArgb(primaryHex);
  int? get backgroundArgb => parseHexColorArgb(backgroundHex);
  int? get foregroundArgb => parseHexColorArgb(foregroundHex);
  int? get sidebarArgb => parseHexColorArgb(sidebarHex);
  int? get cardArgb => parseHexColorArgb(cardHex);
  int? get primaryForegroundArgb => parseHexColorArgb(primaryForegroundHex);
  int? get errorArgb => parseHexColorArgb(errorHex);

  factory PluginThemeInfo.fromJson(Map<String, dynamic> json) {
    final seeds = json.object('seeds') ?? const <String, dynamic>{};
    return PluginThemeInfo(
      id: json.string('id'),
      label: json.string('label'),
      mode: json.string('mode'),
      primaryHex: seeds.string('primary'),
      backgroundHex: seeds.string('background'),
      foregroundHex: seeds.string('foreground'),
      sidebarHex: seeds.string('sidebar'),
      cardHex: seeds.string('card'),
      primaryForegroundHex: seeds.string('primaryForeground'),
      codeForegroundHex: seeds.string('codeForeground'),
      linkHex: seeds.string('link'),
      successHex: seeds.string('success'),
      warningHex: seeds.string('warning'),
      errorHex: seeds.string('error'),
    );
  }
}

class PluginAccountInfo {
  const PluginAccountInfo({
    this.account = '',
    this.isAuthenticated = false,
    this.isDefault = false,
  });

  final String account;
  final bool isAuthenticated;
  final bool isDefault;

  factory PluginAccountInfo.fromJson(Map<String, dynamic> json) =>
      PluginAccountInfo(
        account: json.string('account'),
        isAuthenticated: json.flag('isAuthenticated'),
        isDefault: json.flag('isDefault'),
      );
}

class PluginItem {
  const PluginItem({
    this.id = '',
    this.name = '',
    this.description = '',
    this.version = '',
    this.enabled = true,
    this.homepage = '',
    this.accountsCount = 0,
    this.dirName = '',
    this.displayName = '',
    this.runtimeVersion = '',
    this.path = '',
    this.readme = '',
    this.logo = '',
    this.isBuiltin = false,
    this.isGlobal = false,
    this.forceDisabled = false,
    this.disabledReason = '',
    this.customizationScope = '',
    this.author = const PluginAuthorInfo(),
    this.repository = '',
    this.suggestedPrompts = const [],
    this.skills = const [],
    this.agents = const [],
    this.rules = const [],
    this.mcpServers = const [],
    this.hasHooks = false,
    this.hooksJson = '',
    this.workflows = const [],
    this.sidecars = const [],
    this.themes = const [],
    this.authRequired = false,
    this.isAuthenticated = false,
    this.authorizeUri = '',
    this.connectUri = '',
    this.accounts = const [],
    this.installedFrom,
    this.bundleMembers = const [],
    this.userConfig = const {},
  });

  final String id;
  final String name;
  final String description;
  final String version;
  final bool enabled;
  final String homepage;
  final int accountsCount;
  final String dirName;
  final String displayName;
  final String runtimeVersion;
  final String path;
  final String readme;
  final String logo;
  final bool isBuiltin;
  final bool isGlobal;
  final bool forceDisabled;
  final String disabledReason;
  final String customizationScope;
  final PluginAuthorInfo author;
  final String repository;
  final List<String> suggestedPrompts;
  final List<PluginSkillInfo> skills;
  final List<PluginAgentInfo> agents;
  final List<PluginRuleInfo> rules;
  final List<PluginMcpServerInfo> mcpServers;
  final bool hasHooks;
  final String hooksJson;
  final List<String> workflows;
  final List<PluginSidecarInfo> sidecars;
  final List<PluginThemeInfo> themes;
  final bool authRequired;
  final bool isAuthenticated;
  final String authorizeUri;
  final String connectUri;
  final List<PluginAccountInfo> accounts;
  final MarketplaceInstallInfo? installedFrom;
  final List<String> bundleMembers;
  final Map<String, dynamic> userConfig;

  String get effectiveDirName =>
      dirName.isNotEmpty ? dirName : (id.isNotEmpty ? id : name);
  String get effectiveDisplayName =>
      displayName.isNotEmpty ? displayName : name;
  String get effectiveVersion => version.isNotEmpty ? version : runtimeVersion;
  String get catalogId => installedFrom?.id ?? '';
  int get effectiveAccountsCount =>
      accounts.isNotEmpty ? accounts.length : accountsCount;
  bool get isBundle => bundleMembers.isNotEmpty;
  bool get needsAuth => authRequired && !isAuthenticated;
  bool get hasMcpVariables =>
      mcpServers.any((server) => server.variables.isNotEmpty);

  String? get resolvedLogoFilePath {
    final relative = logo.replaceAll('\\', '/');
    if (path.trim().isEmpty ||
        relative.isEmpty ||
        relative.startsWith('/') ||
        relative.contains('://') ||
        RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:|[\x00-\x1f]').hasMatch(relative) ||
        !const {
          '.png',
          '.svg',
          '.jpg',
          '.jpeg',
          '.webp',
        }.contains(p.posix.extension(relative).toLowerCase())) {
      return null;
    }

    final root = path.replaceAll('\\', '/');
    final windows =
        RegExp(r'^[A-Za-z]:|^//').hasMatch(root) || path.contains('\\');
    if (windows &&
        relative
            .split('/')
            .any(
              (part) =>
                  part != '.' &&
                  part != '..' &&
                  (part.endsWith('.') ||
                      part.endsWith(' ') ||
                      part.contains(':')),
            )) {
      return null;
    }
    final normalizedRelative = p.posix.normalize(relative);
    if (normalizedRelative == '..' || normalizedRelative.startsWith('../')) {
      return null;
    }
    final context = windows ? p.windows : p.posix;
    final base = context.normalize(windows ? root.replaceAll('/', '\\') : root);
    final candidate = context.normalize(context.join(base, normalizedRelative));
    return context.isWithin(base, candidate)
        ? candidate.replaceAll('\\', '/')
        : null;
  }

  String get componentSummary => [
    if (skills.isNotEmpty)
      '${skills.length} ${skills.length == 1 ? 'skill' : 'skills'}',
    if (agents.isNotEmpty)
      '${agents.length} ${agents.length == 1 ? 'agent' : 'agents'}',
    if (rules.isNotEmpty)
      '${rules.length} ${rules.length == 1 ? 'rule' : 'rules'}',
    if (mcpServers.isNotEmpty) '${mcpServers.length} MCP',
    if (hasHooks) 'hooks',
    if (workflows.isNotEmpty)
      '${workflows.length} ${workflows.length == 1 ? 'workflow' : 'workflows'}',
    if (sidecars.isNotEmpty)
      '${sidecars.length} ${sidecars.length == 1 ? 'panel' : 'panels'}',
    if (themes.isNotEmpty)
      '${themes.length} ${themes.length == 1 ? 'theme' : 'themes'}',
  ].join(' · ');

  PluginItem copyWith({
    bool? enabled,
    bool? isAuthenticated,
    List<PluginAccountInfo>? accounts,
    Map<String, dynamic>? userConfig,
  }) => PluginItem(
    id: id,
    name: name,
    description: description,
    version: version,
    enabled: enabled ?? this.enabled,
    homepage: homepage,
    accountsCount: accounts?.length ?? accountsCount,
    dirName: dirName,
    displayName: displayName,
    runtimeVersion: runtimeVersion,
    path: path,
    readme: readme,
    logo: logo,
    isBuiltin: isBuiltin,
    isGlobal: isGlobal,
    forceDisabled: forceDisabled,
    disabledReason: disabledReason,
    customizationScope: customizationScope,
    author: author,
    repository: repository,
    suggestedPrompts: suggestedPrompts,
    skills: skills,
    agents: agents,
    rules: rules,
    mcpServers: mcpServers,
    hasHooks: hasHooks,
    hooksJson: hooksJson,
    workflows: workflows,
    sidecars: sidecars,
    themes: themes,
    authRequired: authRequired,
    isAuthenticated: isAuthenticated ?? this.isAuthenticated,
    authorizeUri: authorizeUri,
    connectUri: connectUri,
    accounts: accounts ?? this.accounts,
    installedFrom: installedFrom,
    bundleMembers: bundleMembers,
    userConfig: userConfig ?? this.userConfig,
  );

  factory PluginItem.fromJson(Map<String, dynamic> json) {
    final path = json.string('path');
    final segments = path
        .split(RegExp(r'[/\\]'))
        .where((part) => part.isNotEmpty);
    final dirName =
        segments.lastOrNull ?? json.string('id', json.string('name'));
    final hooksJson = json.string('hooksJson');
    final accounts = json.objects('accounts', PluginAccountInfo.fromJson);
    final installedFrom = json.object('installedFrom');
    final disabled = json.boolean('disabled');
    return PluginItem(
      id: json.string('id', dirName),
      name: json.string(
        'name',
        json.string('displayName', dirName.isEmpty ? 'Plugin' : dirName),
      ),
      description: json.string('description'),
      version: json.string('version'),
      enabled: disabled != null ? !disabled : (json.boolean('enabled') ?? true),
      homepage: json.string('homepage'),
      accountsCount: accounts.isNotEmpty
          ? accounts.length
          : _parseInt64(json.value('accountsCount')),
      dirName: dirName,
      displayName: json.string('displayName'),
      runtimeVersion: json.string('runtimeVersion'),
      path: path,
      readme: json.string('readme'),
      logo: json.string('logo'),
      isBuiltin: json.flag('isBuiltin'),
      isGlobal: json.flag('isGlobal'),
      forceDisabled: json.flag('forceDisabled'),
      disabledReason: json.string('disabledReason'),
      customizationScope: json.string('customizationScope'),
      author: PluginAuthorInfo.fromJson(json.value('author')),
      repository: _repositoryUrl(json.value('repository')),
      suggestedPrompts: json
          .strings('suggestedPrompts')
          .map((prompt) => prompt.trim())
          .where((prompt) => prompt.isNotEmpty)
          .take(3)
          .toList(),
      skills: json.objects('skills', PluginSkillInfo.fromJson),
      agents: json.objects('agents', PluginAgentInfo.fromJson),
      rules: json.objects('rules', PluginRuleInfo.fromJson),
      mcpServers: json.objects('mcpServers', PluginMcpServerInfo.fromJson),
      hasHooks: json.flag('hasHooks') || hooksJson.trim().isNotEmpty,
      hooksJson: hooksJson,
      workflows: _jsonList(json.value('workflows'))
          .map((workflow) {
            final object = _jsonObject(workflow);
            return (object == null
                    ? _jsonText(workflow)
                    : object.string('name', object.string('displayName')))
                .trim();
          })
          .where((workflow) => workflow.isNotEmpty)
          .toList(),
      sidecars: json.objects('sidecars', PluginSidecarInfo.fromJson),
      themes: json.objects('themes', PluginThemeInfo.fromJson),
      authRequired: json.flag('authRequired'),
      isAuthenticated: json.flag('isAuthenticated'),
      authorizeUri: json.string('authorizeUri'),
      connectUri: json.string('connectUri'),
      accounts: accounts,
      installedFrom: installedFrom == null
          ? null
          : MarketplaceInstallInfo.fromJson(installedFrom),
      bundleMembers: json.strings('bundleMembers'),
      userConfig: json.object('userConfig') ?? const {},
    );
  }
}

class MarketplaceItem {
  const MarketplaceItem({
    this.id = '',
    this.marketplace = '',
    this.displayName = '',
    this.description = '',
    this.kind = 'plugin',
    this.logo = '',
    this.version = '',
    this.author = const PluginAuthorInfo(),
    this.homepage = '',
    this.repository = '',
    this.shelf = '',
    this.installCount = 0,
    this.userCount = 0,
    this.hasHooks = false,
    this.forceDisabled = false,
    this.disabledReason = '',
    this.memberIds = const [],
    this.bundleId = '',
  });

  final String id;
  final String marketplace;
  final String displayName;
  final String description;
  final String kind;
  final String logo;
  final String version;
  final PluginAuthorInfo author;
  final String homepage;
  final String repository;
  final String shelf;
  final int installCount;
  final int userCount;
  final bool hasHooks;
  final bool forceDisabled;
  final String disabledReason;
  final List<String> memberIds;
  final String bundleId;

  String get effectiveLogoUrl =>
      logo.startsWith('https://') || logo.startsWith('http://') ? logo : '';
  String get effectiveDocsUrl => homepage.isNotEmpty ? homepage : repository;

  factory MarketplaceItem.fromJson(Map<String, dynamic> json) {
    final id = json.string('id', json.string('catalogId', json.string('name')));
    final memberIds = json.strings('memberIds');
    final kind = json.string('kind');
    return MarketplaceItem(
      id: id,
      marketplace: json.string('marketplace'),
      displayName: json.string('displayName', json.string('name', id)),
      description: json.string('description'),
      kind: memberIds.isNotEmpty || kind == 'bundle'
          ? 'bundle'
          : json.object('skill') != null || kind == 'skill'
          ? 'skill'
          : 'plugin',
      logo: json.string('logo'),
      version: json.string('version'),
      author: PluginAuthorInfo.fromJson(json.value('author')),
      homepage: json.string('homepage'),
      repository: _repositoryUrl(json.value('repository')),
      shelf: json.string('shelf'),
      installCount: _parseInt64(json.value('installCount')),
      userCount: _parseInt64(json.value('userCount')),
      hasHooks: json.object('plugin')?.flag('hasHooks') ?? false,
      forceDisabled: json.flag('forceDisabled'),
      disabledReason: json.string('disabledReason'),
      memberIds: memberIds,
      bundleId: json.string('bundleId'),
    );
  }
}

class MarketplaceFeaturedCard {
  const MarketplaceFeaturedCard({
    this.id = '',
    this.eyebrow = '',
    this.displayName = '',
    this.description = '',
    this.memberIds = const [],
  });

  final String id;
  final String eyebrow;
  final String displayName;
  final String description;
  final List<String> memberIds;

  factory MarketplaceFeaturedCard.fromJson(Map<String, dynamic> json) =>
      MarketplaceFeaturedCard(
        id: json.string('id'),
        eyebrow: json.string('eyebrow'),
        displayName: json.string('displayName'),
        description: json.string('description'),
        memberIds: json.value('memberIds') is List
            ? json.strings('memberIds')
            : json.strings('customizationIds'),
      );
}

class MarketplaceShelfGroup {
  const MarketplaceShelfGroup({
    this.id = '',
    this.displayName = '',
    this.description = '',
    this.memberIds = const [],
    this.nextPageToken = '',
  });

  final String id;
  final String displayName;
  final String description;
  final List<String> memberIds;
  final String nextPageToken;

  factory MarketplaceShelfGroup.fromJson(Map<String, dynamic> json) =>
      MarketplaceShelfGroup(
        id: json.string('id'),
        displayName: json.string('displayName'),
        description: json.string('description'),
        memberIds: json.value('memberIds') is List
            ? json.strings('memberIds')
            : json.strings('customizationIds'),
        nextPageToken: json.string('nextPageToken'),
      );
}

class MarketplaceBundleInfo {
  const MarketplaceBundleInfo({
    this.marketplace = '',
    this.id = '',
    this.displayName = '',
    this.description = '',
    this.logo = '',
    this.repository = '',
    this.memberIds = const [],
    this.memberCount = 0,
  });

  final String marketplace;
  final String id;
  final String displayName;
  final String description;
  final String logo;
  final String repository;
  final List<String> memberIds;
  final int memberCount;

  factory MarketplaceBundleInfo.fromJson(Map<String, dynamic> json) =>
      MarketplaceBundleInfo(
        marketplace: json.string('marketplace'),
        id: json.string('id'),
        displayName: json.string('displayName'),
        description: json.string('description'),
        logo: json.string('logo'),
        repository: _repositoryUrl(json.value('repository')),
        memberIds: json.strings('memberIds'),
        memberCount: _parseInt64(json.value('memberCount')),
      );
}

class MarketplacePluginUpdateInfo {
  const MarketplacePluginUpdateInfo({
    this.pluginId = '',
    this.installedVersion = '',
    this.customization,
    this.owningBundleNames = const [],
    this.addedMemberNames = const [],
    this.removedMemberNames = const [],
  });

  final String pluginId;
  final String installedVersion;
  final MarketplaceItem? customization;
  final List<String> owningBundleNames;
  final List<String> addedMemberNames;
  final List<String> removedMemberNames;

  String get latestVersion => customization?.version ?? '';
  String get displayName => customization?.displayName ?? pluginId;

  factory MarketplacePluginUpdateInfo.fromJson(Map<String, dynamic> json) {
    final customization = json.object('customization');
    return MarketplacePluginUpdateInfo(
      pluginId: json.string('pluginId'),
      installedVersion: json.string('installedVersion'),
      customization: customization == null
          ? null
          : MarketplaceItem.fromJson(customization),
      owningBundleNames: json.strings('owningBundleNames'),
      addedMemberNames: json.strings('addedMemberNames'),
      removedMemberNames: json.strings('removedMemberNames'),
    );
  }
}

class PluginAuthAccountInfo {
  const PluginAuthAccountInfo({
    this.accountId = '',
    this.alias = '',
    this.identity = '',
    this.needsAuth = false,
    this.needsAuthReason = '',
    this.isDefault = false,
    this.label = '',
    this.source = '',
    this.cannotBeDefault = false,
  });

  final String accountId;
  final String alias;
  final String identity;
  final bool needsAuth;
  final String needsAuthReason;
  final bool isDefault;
  final String label;
  final String source;
  final bool cannotBeDefault;

  String get displayLabel {
    if (label.isNotEmpty) return label;
    if (identity.isNotEmpty) return identity;
    return alias.isNotEmpty ? alias : accountId;
  }

  factory PluginAuthAccountInfo.fromJson(Map<String, dynamic> json) =>
      PluginAuthAccountInfo(
        accountId: json.string('accountId'),
        alias: json.string('alias'),
        identity: json.string('identity'),
        needsAuth: json.flag('needsAuth'),
        needsAuthReason: json.string('needsAuthReason'),
        isDefault: json.flag('isDefault'),
        label: json.string('label'),
        source: json.string('source'),
        cannotBeDefault: json.flag('cannotBeDefault'),
      );
}

class PluginAuthProviderInfo {
  const PluginAuthProviderInfo({
    this.plugin = '',
    this.provider = '',
    this.type = '',
    this.domains = const [],
    this.scopes = const [],
    this.storageKey = '',
    this.connected = false,
    this.identity = '',
    this.needsAuth = false,
    this.needsAuthReason = '',
    this.accounts = const [],
    this.signInPending = false,
    this.clis = const [],
    this.lastSignInError = '',
    this.optional = false,
    this.description = '',
    this.setupInstructions = '',
    this.setupUrl = '',
    this.keptOnServer = false,
    this.remotePluginId = '',
  });

  final String plugin;
  final String provider;
  final String type;
  final List<String> domains;
  final List<String> scopes;
  final String storageKey;
  final bool connected;
  final String identity;
  final bool needsAuth;
  final String needsAuthReason;
  final List<PluginAuthAccountInfo> accounts;
  final bool signInPending;
  final List<String> clis;
  final String lastSignInError;
  final bool optional;
  final String description;
  final String setupInstructions;
  final String setupUrl;
  final bool keptOnServer;
  final String remotePluginId;

  bool get isApiKeyOrSecret {
    final normalized = type.toLowerCase();
    return const [
      'api',
      'key',
      'secret',
      'token',
      'bearer',
    ].any(normalized.contains);
  }

  factory PluginAuthProviderInfo.fromJson(Map<String, dynamic> json) =>
      PluginAuthProviderInfo(
        plugin: json.string('plugin'),
        provider: json.string('provider'),
        type: json.string('type'),
        domains: json.strings('domains'),
        scopes: json.strings('scopes'),
        storageKey: json.string('storageKey'),
        connected: json.flag('connected'),
        identity: json.string('identity'),
        needsAuth: json.flag('needsAuth'),
        needsAuthReason: json.string('needsAuthReason'),
        accounts: json.objects('accounts', PluginAuthAccountInfo.fromJson),
        signInPending: json.flag('signInPending'),
        clis: json.strings('clis'),
        lastSignInError: json.string('lastSignInError'),
        optional: json.flag('optional'),
        description: json.string('description'),
        setupInstructions: json.string('setupInstructions'),
        setupUrl: json.string('setupUrl'),
        keptOnServer: json.flag('keptOnServer'),
        remotePluginId: json.string('remotePluginId'),
      );
}

class PluginPermissionGrantInfo {
  const PluginPermissionGrantInfo({
    this.grant = '',
    this.pluginId = '',
    this.plugin = '',
    this.description = '',
    this.action = '',
    this.actionLabel = '',
    this.resourceName = '',
    this.anyResource = false,
    this.scope = '',
    this.projectId = '',
    this.projectName = '',
  });

  final String grant;
  final String pluginId;
  final String plugin;
  final String description;
  final String action;
  final String actionLabel;
  final String resourceName;
  final bool anyResource;
  final String scope;
  final String projectId;
  final String projectName;

  String get shortScope => switch (scope) {
    'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL' || 'GLOBAL' => 'Global',
    'PLUGIN_PERMISSION_GRANT_SCOPE_PROJECT' || 'PROJECT' => 'Project',
    'PLUGIN_PERMISSION_GRANT_SCOPE_DEFAULT' || 'DEFAULT' => 'Default',
    _ => scope,
  };

  factory PluginPermissionGrantInfo.fromJson(Map<String, dynamic> json) =>
      PluginPermissionGrantInfo(
        grant: json.string('grant'),
        pluginId: json.string('pluginId'),
        plugin: json.string('plugin'),
        description: json.string('description'),
        action: json.string('action'),
        actionLabel: json.string('actionLabel'),
        resourceName: json.string('resourceName'),
        anyResource: json.flag('anyResource'),
        scope: json.string('scope'),
        projectId: json.string('projectId'),
        projectName: json.string('projectName'),
      );
}

class SidecarStatusItem {
  const SidecarStatusItem({
    this.sidecarId = '',
    this.displayName = '',
    this.description = '',
    this.status = '',
    this.lastError = '',
    this.startTimeMs = 0,
    this.webPort = 0,
    this.baseUrl = '',
    this.hasWebUi = false,
    this.enabled = false,
    this.isBundled = false,
    this.pluginPath = '',
    this.views = const [],
  });

  final String sidecarId;
  final String displayName;
  final String description;
  final String status;
  final String lastError;
  final int startTimeMs;
  final int webPort;
  final String baseUrl;
  final bool hasWebUi;
  final bool enabled;
  final bool isBundled;
  final String pluginPath;
  final List<SidecarUiViewInfo> views;

  String get effectiveDisplayName =>
      displayName.isNotEmpty ? displayName : sidecarId;
  bool get isRunning => status.toUpperCase().contains('RUNNING');
  bool get isErrored => status.toUpperCase().contains('ERROR');
  String get shortStatus {
    final cleaned = status.replaceFirst(
      RegExp(r'^SIDECAR_STATUS_', caseSensitive: false),
      '',
    );
    return switch (cleaned.toUpperCase()) {
      'RUNNING' => 'Running',
      'STOPPED' => 'Stopped',
      'STARTING' => 'Starting',
      'ERRORED' => 'Errored',
      'BACKOFF' => 'Backoff',
      _ => cleaned.replaceAll('_', ' '),
    };
  }

  bool get hasAuxPaneView => views.any((view) => view.isAuxPane);

  String? resolvedViewUrl([String viewPath = '/']) {
    var base = Uri.tryParse(baseUrl);
    if (base == null ||
        !{'http', 'https'}.contains(base.scheme) ||
        base.host.isEmpty) {
      base = webPort > 0 ? Uri.tryParse('http://127.0.0.1:$webPort') : null;
    }
    if (base == null) return null;
    final view = Uri.tryParse(viewPath);
    if (view == null || view.hasAuthority || view.hasScheme) return null;
    final path = '${base.path}/${view.path}'.replaceAll(RegExp(r'/+'), '/');
    return base
        .replace(
          path: path,
          query: view.hasQuery ? view.query : null,
          fragment: view.hasFragment ? view.fragment : null,
        )
        .toString();
  }

  factory SidecarStatusItem.fromJson(Map<String, dynamic> json) {
    final config = json.object('config') ?? json;
    final uiConfig =
        json.object('uiConfig') ?? config.object('uiConfig') ?? json;
    final userConfig = json.object('userConfig');
    return SidecarStatusItem(
      sidecarId: json.string('sidecarId'),
      displayName: config.string(
        'displayName',
        uiConfig.string('displayName', json.string('displayName')),
      ),
      description: config.string('description', json.string('description')),
      status: json.string('status'),
      lastError: json.string('lastError'),
      startTimeMs: _parseInt64(json.value('startTimeMs')),
      webPort: _parseInt64(json.value('webPort')),
      baseUrl: json.string('baseUrl'),
      hasWebUi: config.boolean('hasWebUi') ?? json.flag('hasWebUi'),
      enabled:
          userConfig?.boolean('enabled') ??
          json.boolean('enabled') ??
          !config.flag('disabled'),
      isBundled: json.flag('isBundled'),
      pluginPath: json.string('pluginPath'),
      views: uiConfig.objects('views', SidecarUiViewInfo.fromJson),
    );
  }
}

class McpAppEntrypointInfo {
  const McpAppEntrypointInfo({
    this.type = '',
    this.title = '',
    this.fileExtensions = const [],
    this.hideFloatingComposer = false,
  });

  final String type;
  final String title;
  final List<String> fileExtensions;
  final bool hideFloatingComposer;

  bool get isAuxPane =>
      type.contains('AUX_PANE') || type.toLowerCase() == 'aux_pane';
  bool get isGlobal =>
      type.contains('GLOBAL') || type.toLowerCase() == 'global';

  factory McpAppEntrypointInfo.fromJson(Map<String, dynamic> json) =>
      McpAppEntrypointInfo(
        type: json.string('type'),
        title: json.string('title'),
        fileExtensions: json.strings('fileExtensions'),
        hideFloatingComposer: json.flag('hideFloatingComposer'),
      );
}

class McpAppViewInfo {
  const McpAppViewInfo({
    this.resourceUri = '',
    this.callToolResultJson = '',
    this.entrypoints = const [],
  });

  final String resourceUri;
  final String callToolResultJson;
  final List<McpAppEntrypointInfo> entrypoints;

  bool get hasAuxPaneEntrypoint => entrypoints.any((entry) => entry.isAuxPane);
  String get auxPaneTitle =>
      entrypoints.where((entry) => entry.isAuxPane).firstOrNull?.title ?? '';

  Map<String, dynamic>? get parsedResult {
    if (callToolResultJson.trim().isEmpty) return null;
    try {
      return _jsonObject(jsonDecode(callToolResultJson));
    } on FormatException catch (error) {
      reportCaughtError('MCP_APP_RESULT', error.message, null, 'DEBUG');
      return null;
    }
  }

  Map<String, dynamic>? get structuredContent =>
      parsedResult?.object('structuredContent');

  String get textContent =>
      _jsonList(parsedResult?['content'])
          .map((item) => _jsonObject(item)?.string('text') ?? '')
          .where((text) => text.isNotEmpty)
          .join('\n');

  factory McpAppViewInfo.fromJson(Map<String, dynamic> json) => McpAppViewInfo(
    resourceUri: json.string('resourceUri'),
    callToolResultJson: _jsonString(json.value('callToolResultJson')),
    entrypoints: json.objects('entrypoints', McpAppEntrypointInfo.fromJson),
  );
}

class CoreEvent {
  const CoreEvent({required this.type, required this.raw});

  final String type;
  final Map<String, dynamic> raw;

  factory CoreEvent.fromJson(Map<String, dynamic> json) => CoreEvent(
        type: json['type']?.toString() ?? 'unknown',
        raw: json,
      );
}

DateTime? _parseTimestamp(Object? value) {
  if (value == null) return null;
  if (value is String && value.isNotEmpty) {
    return DateTime.tryParse(value);
  }
  if (value is Map<String, dynamic>) {
    final secs = int.tryParse(value['seconds']?.toString() ?? '');
    if (secs != null) {
      return DateTime.fromMillisecondsSinceEpoch(secs * 1000, isUtc: true);
    }
  }
  return null;
}

/// Parses ProtoJSON `google.protobuf.Duration` (e.g. `"2.415s"`, `"12s"`,
/// or `{"seconds": "3", "nanos": 500000000}`).
Duration? _parseProtoDuration(Object? value) {
  if (value == null) return null;
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.endsWith('s')) {
      final secs = double.tryParse(trimmed.substring(0, trimmed.length - 1));
      if (secs != null && secs >= 0) {
        return Duration(milliseconds: (secs * 1000).round());
      }
    }
  }
  if (value is Map<String, dynamic>) {
    final secs = int.tryParse(value['seconds']?.toString() ?? '0') ?? 0;
    final nanos = (value['nanos'] as num?)?.toInt() ?? 0;
    if (secs >= 0) {
      return Duration(seconds: secs, microseconds: nanos ~/ 1000);
    }
  }
  return null;
}

String formatThoughtDuration(Duration d) {
  final totalSeconds = d.inSeconds;
  if (d.inMilliseconds < 1000) return '<1s';
  if (totalSeconds < 60) return '${totalSeconds}s';
  final mins = totalSeconds ~/ 60;
  final remSecs = totalSeconds % 60;
  return remSecs == 0 ? '${mins}m' : '${mins}m ${remSecs}s';
}

/// Decodes percent-encoded URI segments while preserving literal `%` sequences
/// (e.g. `/tmp/100%done/a.dart`) and falling back to [raw] on invalid input.
String safeDecodeUri(String raw) {
  if (!raw.contains('%')) return raw;
  final escaped = raw.replaceAllMapped(
    RegExp(r'%(?![0-9A-Fa-f]{2})'),
    (_) => '%25',
  );
  try {
    return Uri.decodeFull(escaped);
  } catch (_) {
    return raw;
  }
}

String _shortFileName(String uri) {
  if (uri.isEmpty) return '';
  final decoded = safeDecodeUri(uri);
  final normalized = decoded.replaceAll('\\', '/');
  final parts = normalized.split('/').where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? uri : parts.last;
}

String _prettyStepType(String raw) {
  final cleaned = raw
      .replaceFirst('CORTEX_STEP_TYPE_', '')
      .replaceAll('_', ' ')
      .toLowerCase();
  if (cleaned.isEmpty) return 'Step';
  return cleaned
      .split(' ')
      .map((w) => w.isEmpty ? '' : '${w[0].toUpperCase()}${w.substring(1)}')
      .join(' ');
}

String decodeBase64Utf8(String b64) {
  try {
    return utf8.decode(base64Decode(b64), allowMalformed: true);
  } catch (_) {
    return b64;
  }
}

String pathToFileUri(String fsPath) {
  if (fsPath.startsWith('file://')) return fsPath;
  return Uri.file(fsPath).toString();
}

String fileUriToPath(String uri) {
  if (!uri.startsWith('file://')) return uri;
  try {
    return Uri.parse(uri).toFilePath();
  } catch (_) {
    return uri;
  }
}
