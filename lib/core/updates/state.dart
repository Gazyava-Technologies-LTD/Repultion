import 'version.dart' show compareSemver;

import 'releases.dart';

/// Allowed values for automatic update prompt interval in days (`0` = never).
const List<int> kAppUpdatePromptIntervals = [1, 3, 7, 0];

/// Default automatic update prompt interval in days (matches KeqDroid).
const int kDefaultAppUpdatePromptIntervalDays = 1;

/// Lifecycle phase of the in-app OTA update state machine.
enum AppUpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  verifying,
  applying,
  error,
}

/// Immutable UI-facing snapshot exposed by the app updater.
class AppUpdateState {
  const AppUpdateState({
    this.phase = AppUpdatePhase.idle,
    this.currentVersion = kRepultionAppVersion,
    this.result,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.stageMessage = '',
    this.errorMessage,
    this.skippedVersion,
    this.lastCheckedAt,
    this.bannerDismissed = false,
    this.promptIntervalDays = kDefaultAppUpdatePromptIntervalDays,
    this.lastAutoPromptedAt,
  });

  final AppUpdatePhase phase;
  final String currentVersion;
  final AppUpdateCheckResult? result;
  final int receivedBytes;
  final int totalBytes;
  final String stageMessage;
  final String? errorMessage;
  final String? skippedVersion;
  final DateTime? lastCheckedAt;
  final bool bannerDismissed;
  final int promptIntervalDays;
  final DateTime? lastAutoPromptedAt;

  bool get isChecking => phase == AppUpdatePhase.checking;
  bool get isDownloading => phase == AppUpdatePhase.downloading;
  bool get isVerifying => phase == AppUpdatePhase.verifying;
  bool get isApplying => phase == AppUpdatePhase.applying;
  bool get isBusy => isDownloading || isVerifying || isApplying;
  bool get hasUpdate => result != null && result!.updateAvailable;

  bool get isSkipped =>
      hasUpdate &&
      skippedVersion != null &&
      skippedVersion!.isNotEmpty &&
      compareSemver(skippedVersion!, result!.latestVersion) == 0;

  bool get showBanner => hasUpdate && !bannerDismissed && !isSkipped && !isBusy;

  bool get showErrorBanner =>
      phase == AppUpdatePhase.error &&
      !bannerDismissed &&
      (errorMessage?.trim().isNotEmpty ?? false);

  double? get progress =>
      totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.0, 1.0) : null;

  AppUpdateState copyWith({
    AppUpdatePhase? phase,
    String? currentVersion,
    AppUpdateCheckResult? result,
    bool clearResult = false,
    int? receivedBytes,
    int? totalBytes,
    String? stageMessage,
    String? errorMessage,
    bool clearError = false,
    String? skippedVersion,
    bool clearSkippedVersion = false,
    DateTime? lastCheckedAt,
    bool? bannerDismissed,
    int? promptIntervalDays,
    DateTime? lastAutoPromptedAt,
    bool clearLastAutoPromptedAt = false,
  }) => AppUpdateState(
    phase: phase ?? this.phase,
    currentVersion: currentVersion ?? this.currentVersion,
    result: clearResult ? null : (result ?? this.result),
    receivedBytes: receivedBytes ?? this.receivedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    stageMessage: stageMessage ?? this.stageMessage,
    errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    skippedVersion: clearSkippedVersion
        ? null
        : (skippedVersion ?? this.skippedVersion),
    lastCheckedAt: lastCheckedAt ?? this.lastCheckedAt,
    bannerDismissed: bannerDismissed ?? this.bannerDismissed,
    promptIntervalDays: promptIntervalDays ?? this.promptIntervalDays,
    lastAutoPromptedAt: clearLastAutoPromptedAt
        ? null
        : (lastAutoPromptedAt ?? this.lastAutoPromptedAt),
  );
}
