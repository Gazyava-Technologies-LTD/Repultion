import 'dart:convert';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:meta/meta.dart' show visibleForTesting;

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
  if (value is num) return value.toInt();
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
    final reqInteraction = json['requestedInteraction'] as Map<String, dynamic>?;
    final waiting =
        status.contains('WAITING') || (reqInteraction != null && reqInteraction.isNotEmpty);

    final meta = json['metadata'] as Map<String, dynamic>?;
    final startedAt = _parseTimestamp(meta?['startedAt']) ??
        _parseTimestamp(meta?['createdAt']);
    final completedAt = _parseTimestamp(meta?['finishedGeneratingAt']) ??
        _parseTimestamp(meta?['completedAt']);
    final toolCall = meta?['toolCall'] as Map<String, dynamic>?;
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
    final modelInfo = meta?['modelInfo'] as Map<String, dynamic>?;
    final modelLabel = modelInfo?['displayName']?.toString() ??
        modelInfo?['label']?.toString() ??
        '';

    // Antigravity 2.0 live checklist (`update_steps`) & live focus (`update_focus`)
    // emitted via CortexStepGeneric + metadata.toolCall.
    final genericMap = json['generic'] as Map<String, dynamic>?;
    final genericArgs = genericMap?['args'] as Map<String, dynamic>?;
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

    if (json['mcpTool'] is Map<String, dynamic>) {
      final mt = json['mcpTool'] as Map<String, dynamic>;
      final tool = mt['toolCall'] is Map
          ? '${mt['toolCall']['serverName'] ?? ''}:${mt['toolCall']['name'] ?? ''}'
          : (mt['toolName']?.toString() ?? 'MCP Tool');
      return ChatStep(
        index: index,
        kind: ChatStepKind.mcpTool,
        rawType: rawType,
        status: status,
        title: toolSummary.isNotEmpty ? toolSummary : 'MCP Tool',
        text: tool,
        codeOrOutput: mt['resultString']?.toString() ?? '',
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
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

class PluginItem {
  const PluginItem({
    required this.id,
    required this.name,
    this.description = '',
    this.version = '',
    this.enabled = true,
    this.homepage = '',
    this.accountsCount = 0,
  });

  final String id;
  final String name;
  final String description;
  final String version;
  final bool enabled;
  final String homepage;
  final int accountsCount;

  factory PluginItem.fromJson(Map<String, dynamic> json) => PluginItem(
        id: json['id']?.toString() ?? json['name']?.toString() ?? '',
        name: (json['displayName'] as String?)?.isNotEmpty == true
            ? json['displayName'] as String
            : (json['name']?.toString() ?? 'Plugin'),
        description: json['description']?.toString() ?? '',
        version: json['version']?.toString() ?? json['runtimeVersion']?.toString() ?? '',
        enabled: json['disabled'] != true,
        homepage: json['homepage']?.toString() ?? '',
        accountsCount: (json['accounts'] as List<dynamic>? ?? const []).length,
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
