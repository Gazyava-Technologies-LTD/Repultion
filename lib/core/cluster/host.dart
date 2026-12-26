import 'dart:async';

import '../agy_ffi.dart';
import '../models.dart';

abstract interface class ClusterHost {
  List<AccountProfile> get accounts;
  AccountProfile get activeAccount;
  List<FileDiffItem> get activeDiffs;
  List<WorkspaceEntry> get dirEntries;
  String get effectivePermissionPreset;
  bool isQuotaProbeWorker(String profileId);
  void logDiag(String level, String tag, String message);
  String? get logFilePath;
  String? get openedFileUri;
  String get plannerMode;
  Future<Map<String, dynamic>> poolRpc(
    String profileId,
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]);
  void Function() pinPoolRoute(String profileId);
  ServerStatus poolWorkerStatusFor(String profileId);
  Map<String, ServerStatus> get poolWorkerStatuses;

  /// Reuse the cluster's existing read even if the worker goes to sleep before
  /// the account menu opens. Preflight still gets the original RPC response.
  Future<Map<String, dynamic>> readPreflightQuota(String id);
  Future<void> refreshActiveDiffs();
  List<ModelOption> get models;
  ModelOption? get selectedModelOption;
  ClientSettings get settings;
  void startPoolStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
    void Function(Map<String, dynamic> payload) onMessage, {
    void Function(String? error)? onClose,
  });
  ServerStatus startPoolWorker(String profileId);
  void stopAllPoolWorkers();
  void stopPoolStream(String streamId);
  void stopPoolWorker(String profileId);
  VcsState get vcsState;
}
