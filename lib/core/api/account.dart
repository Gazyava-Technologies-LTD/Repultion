import 'dart:async';

import 'package:flutter/foundation.dart';

import '../cluster/workers.dart';
import '../controllers/account.dart';
import '../models.dart';
import '../services/quota.dart';

mixin AccountApi {
  @protected
  AccountController get accountController;

  @protected
  QuotaService get quotaService;

  @protected
  WorkerPool get workerPool;

  AuthStatus get authStatus => accountController.authStatus;

  bool get authChecked => accountController.authChecked;

  String? get loginUrl => accountController.loginUrl;

  bool get loginInProgress => accountController.loginInProgress;

  bool get isLoggingOut => accountController.isLoggingOut;

  bool get isSubmittingAuthCode => accountController.isSubmittingAuthCode;

  List<AccountProfile> get accounts => accountController.accounts;

  List<AccountProfile> get abandonedProfiles =>
      accountController.abandonedProfiles;

  AccountProfile get activeAccount => accountController.activeAccount;

  List<AccountProfile> get sortedAccounts => accountController.sortedAccounts;

  List<AccountProfile> get proAccounts => accountController.proAccounts;

  List<ModelOption> get models => accountController.models;

  List<ModelOption> get remoteModels => accountController.remoteModels;

  List<ModelModeOption> get modelModes => accountController.modelModes;

  /// Global default model used for new drafts and Settings → Models.
  ModelOption? get defaultSelectedModelOption =>
      accountController.selectedModelOption;

  Future<void> refreshAuthAndProfile() =>
      accountController.refreshAuthAndProfile();

  /// Locally switches to a saved account profile without reopening the browser
  /// (each non-default profile stores its own isolated OAuth token file via
  /// `--gemini_dir` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`).
  Future<void> switchAccount(String accountId) =>
      accountController.switchAccount(accountId);

  /// Creates a new isolated local account profile and opens Google OAuth once
  /// so future switches to/from this account happen locally in 1 click.
  Future<void> addAccount({String label = ''}) =>
      accountController.addAccount(label: label);

  Future<void> switchToProAccount() => accountController.switchToProAccount();

  Future<void> removeAccount(String accountId) =>
      accountController.removeAccount(accountId);

  Future<void> startLogin({String? loginHintEmail}) =>
      accountController.startLogin(loginHintEmail: loginHintEmail);

  Future<void> reopenLoginUrl() => accountController.reopenLoginUrl();

  Future<void> cancelLogin() => accountController.cancelLogin();

  Future<void> submitAuthCode(String code) =>
      accountController.submitAuthCode(code);

  Future<void> logout() => accountController.logout();

  Future<void> refreshModels() => accountController.refreshModels();

  GeminiApiKeyStatus? get geminiApiKeyStatus =>
      accountController.geminiApiKeyStatus;

  bool get geminiApiKeyBusy => accountController.geminiApiKeyBusy;

  List<AvailableModelInfo> get availableModels =>
      accountController.availableModels;

  Future<GeminiApiKeyStatus?> refreshGeminiApiKeyStatus() =>
      accountController.refreshGeminiApiKeyStatus();

  Future<({bool ok, String? error})> setGeminiApiKey(String apiKey) =>
      accountController.setGeminiApiKey(apiKey);

  Future<List<AvailableModelInfo>> listAvailableModels({
    String executionIdentity = '',
  }) => accountController.listAvailableModels(
    executionIdentity: executionIdentity,
  );

  Map<String, dynamic> get quotaRaw => quotaService.quotaRaw;

  List<QuotaSummaryGroup> get quotaGroups => quotaService.quotaGroups;

  QuotaUsageHistory get quotaUsageHistory => quotaService.usageHistory;

  DateTime? get lastQuotaRefreshAt => quotaService.lastQuotaRefreshAt;

  DateTime get currentQuotaTime => quotaService.currentQuotaTime;

  bool get refreshingQuota => quotaService.refreshingQuota;

  bool get refreshingAccountQuotas => quotaService.refreshingAccountQuotas;

  AccountQuotaSnapshot? quotaForAccount(AccountProfile account) =>
      quotaService.quotaForAccount(account);

  bool isSharedQuotaSubscriptionFor(AccountProfile account) =>
      accountController.isSharedQuotaSubscriptionFor(account);

  bool isSharedQuotaSubscriptionForId(String accountId) =>
      accountController.isSharedQuotaSubscriptionForId(accountId);

  Future<bool> setAccountSharedQuotaSubscription(
    String accountId,
    bool enabled,
  ) => accountController.setAccountSharedQuotaSubscription(accountId, enabled);

  /// Reuse the cluster's existing read even if the worker goes to sleep before
  /// the account menu opens. Preflight still gets the original RPC response.
  Future<Map<String, dynamic>> readPreflightQuota(String id) =>
      quotaService.readPreflightQuota(id);

  /// Refreshes account quotas.
  ///
  /// By default (`force: false, probeSleeping: false`), queries already-running
  /// servers outside the 1-minute cooldown (or marked dirty / expired) and, when
  /// persistent caching is active, selectively probes only sleeping accounts
  /// whose limits could have changed (missing cache, dirty, or expired reset).
  /// Passing `force: true` bypasses the cooldown; passing `probeSleeping: true`
  /// additionally probes sleeping profiles via ephemeral lightweight pool workers.
  Future<void> refreshAccountQuotas({
    bool force = false,
    bool probeSleeping = false,
  }) => quotaService.refreshAccountQuotas(
    force: force,
    probeSleeping: probeSleeping,
  );

  Map<String, ServerStatus> get poolWorkerStatuses =>
      workerPool.poolWorkerStatuses;

  ServerStatus poolWorkerStatusFor(String profileId) =>
      workerPool.poolWorkerStatusFor(profileId);

  bool isQuotaProbeWorker(String profileId) =>
      workerPool.isQuotaProbeWorker(profileId);

  ServerStatus startPoolWorker(String profileId) =>
      workerPool.startPoolWorker(profileId);

  void stopPoolWorker(String profileId) => workerPool.stopPoolWorker(profileId);

  void stopAllPoolWorkers() => workerPool.stopAllPoolWorkers();
}
