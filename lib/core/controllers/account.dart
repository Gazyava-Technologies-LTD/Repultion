import 'dart:async';
import 'dart:collection';
import 'dart:io';

import '../agy_ffi.dart';
import '../chat/drafts.dart';
import '../chat/queue.dart';
import '../chat/state.dart';
import '../cluster/workers.dart';
import '../models.dart';
import '../services/quota.dart';
import '../session.dart';

class AccountController {
  AccountController({
    required this._session,
    required this._readAccounts,
    required this._readActiveAccount,
    required this._rpc,
    required this._quota,
    required this._notify,
    required this._callStartLogin,
    required this._refreshQuota,
    required this._reportCaught,
    required this._saveClientSettings,
    required this._advanceServerContext,
    required this._clearPendingRpcs,
    required this._readPrimaryProfileId,
    required this._refreshConversations,
    required this._logDiag,
    required this._recordBreadcrumb,
    required this._resetProfileState,
    required this._startServer,
    required this._stopServer,
    required this._drafts,
    required this._readProAccounts,
    required this._callSwitchAccount,
    required this._callAddAccount,
    required this._workers,
    required this._stopPoolWorker,
    required this._state,
    required this._queue,
    required this._callRefreshAuthAndProfile,
    required this._callRefreshModels,
    required this._refreshSlashCommands,
    required this._launchExternalUrl,
    required this._refreshOnConnect,
    required this._removeProfileDir,
    this._refreshCloudEnvironments,
    this._hasCloudUnavailableReason,
    this._isClusterRunActive,
    List<ModelOption> Function()? readCustomModelOptions,
  }) : _readCustomModelOptions = readCustomModelOptions ?? _emptyCustomModels;

  static List<ModelOption> _emptyCustomModels() => const [];

  final ServerSession _session;
  final List<AccountProfile> Function() _readAccounts;
  final AccountProfile Function() _readActiveAccount;
  final RpcCall _rpc;
  final QuotaService _quota;
  final NotifyChanges _notify;
  final Future<void> Function({String? loginHintEmail}) _callStartLogin;
  final Future<void> Function({bool forceRefresh}) _refreshQuota;
  final ReportCaught _reportCaught;
  final Future<bool> Function(ClientSettings, {bool notify})
  _saveClientSettings;
  final void Function() _advanceServerContext;
  final void Function(String, {String? workerId}) _clearPendingRpcs;
  final String Function() _readPrimaryProfileId;
  final Future<void> Function() _refreshConversations;
  final void Function(String, String, String) _logDiag;
  final void Function(String) _recordBreadcrumb;
  final void Function(String) _resetProfileState;
  final void Function({String? binaryPath, int? profileSwitchRequest})
  _startServer;
  final void Function() _stopServer;
  final ChatDrafts _drafts;
  final List<AccountProfile> Function() _readProAccounts;
  final Future<void> Function(String) _callSwitchAccount;
  final Future<void> Function({String label}) _callAddAccount;
  final WorkerPool _workers;
  final void Function(String) _stopPoolWorker;
  final ConversationState _state;
  final MessageQueue _queue;
  final Future<void> Function() _callRefreshAuthAndProfile;
  final Future<void> Function() _callRefreshModels;
  final Future<void> Function({bool force, bool clearOnError})
  _refreshSlashCommands;
  final Future<void> Function(String) _launchExternalUrl;
  final Future<void> Function() _refreshOnConnect;
  final Future<bool> Function(String) _removeProfileDir;
  final Future<void> Function()? _refreshCloudEnvironments;
  final bool Function()? _hasCloudUnavailableReason;
  final bool Function()? _isClusterRunActive;
  final List<ModelOption> Function() _readCustomModelOptions;
  Timer? _modelsRetryTimer;
  int _modelsRetryAttempts = 0;
  int _modelsRequestSeq = 0;
  int _remoteModelsRequestSeq = 0;
  int profileSwitchRequest = 0;

  AuthStatus authStatus = const AuthStatus();

  bool authChecked = false;
  String? loginUrl;
  bool loginInProgress = false;
  int loginAttempt = 0;
  int? _submittingAuthCodeContext;
  int _submitAuthCodeSeq = 0;
  int? _loggingOutContext;
  int _logoutSeq = 0;
  String? _autoLoginProfileId;
  String? _loginReturnProfileId;

  bool get isSubmittingAuthCode =>
      _submittingAuthCodeContext == _session.serverContext;

  bool get isLoggingOut => _loggingOutContext == _session.serverContext;
  List<ModelOption> models = const [];
  List<ModelOption> remoteModels = const [];
  List<ModelModeOption> modelModes = const [];
  Map<String, String> deprecatedModelReplacements = const {};
  String? _remoteSelectedModelId;
  GeminiApiKeyStatus? geminiApiKeyStatus;
  bool geminiApiKeyBusy = false;
  List<AvailableModelInfo> availableModels = const [];

  List<ModelOption> modelsForScope({required bool isRemote}) =>
      (isRemote && remoteModels.isNotEmpty) ? remoteModels : models;

  void selectRemoteDefaultModel(ModelOption option) {
    _remoteSelectedModelId = option.id;
  }

  ModelOption? selectedModelOptionForScope({required bool isRemote}) {
    final list = modelsForScope(isRemote: isRemote);
    if (list.isEmpty) return null;
    if (isRemote && remoteModels.isNotEmpty) {
      final sel = _remoteSelectedModelId;
      if (sel != null && sel.isNotEmpty) {
        for (final m in list) {
          if ((m.id == sel || m.label == sel) && !m.disabled) return m;
        }
      }
      for (final m in list) {
        if (m.isRecommended && !m.disabled) return m;
      }
      return list.firstWhere((m) => !m.disabled, orElse: () => list.first);
    }
    return selectedModelOption;
  }

  ({List<AccountProfile> visible, List<AccountProfile> abandoned})
  _partitionAccounts() {
    AccountProfile? defaultProfile;
    final rawIsolated = <AccountProfile>[];
    final seenIds = <String>{};

    for (final a in _session.settings.accounts) {
      if (a.id == 'default' || !a.isolated) {
        defaultProfile ??= AccountProfile(
          id: 'default',
          appDataDir: 'antigravity',
          email: a.email,
          userName: a.userName,
          planName: a.planName,
          isPro: a.isPro,
          label: a.label.isNotEmpty ? a.label : 'Default',
          isolated: false,
          sharedQuotaSubscription: a.sharedQuotaSubscription,
        );
      } else if (a.isolated && seenIds.add(a.id)) {
        rawIsolated.add(a);
      }
    }

    defaultProfile ??= AccountProfile(
      id: 'default',
      appDataDir: 'antigravity',
      email: _session.settings.activeAccountId == 'default'
          ? authStatus.userEmail
          : '',
      userName: _session.settings.activeAccountId == 'default'
          ? authStatus.userName
          : '',
      planName: _session.settings.activeAccountId == 'default'
          ? authStatus.planName
          : '',
      isPro: _session.settings.activeAccountId == 'default'
          ? authStatus.isPro
          : false,
      label: 'Default',
      isolated: false,
    );

    // Deduplicate isolated profiles by email (preferring default or active profile)
    // and collect stale empty or duplicate non-active isolated profiles for cleanup.
    final seenEmails = <String>{};
    if (defaultProfile.email.trim().isNotEmpty) {
      seenEmails.add(defaultProfile.email.trim().toLowerCase());
    }

    final isolatedProfiles = <AccountProfile>[];
    final abandoned = <AccountProfile>[];
    for (final a in rawIsolated) {
      final emailKey = a.email.trim().toLowerCase();
      if (a.id == _session.settings.activeAccountId) {
        isolatedProfiles.add(a);
        if (emailKey.isNotEmpty) seenEmails.add(emailKey);
        continue;
      }
      if (emailKey.isEmpty || seenEmails.contains(emailKey)) {
        abandoned.add(a);
        continue;
      }
      seenEmails.add(emailKey);
      isolatedProfiles.add(a);
    }

    return (
      visible: [defaultProfile, ...isolatedProfiles],
      abandoned: abandoned,
    );
  }

  List<AccountProfile> get accounts => _partitionAccounts().visible;

  List<AccountProfile> get abandonedProfiles => _partitionAccounts().abandoned;

  AccountProfile get activeAccount {
    final list = _readAccounts();
    for (final a in list) {
      if (a.id == _session.settings.activeAccountId) return a;
    }
    return list.first;
  }

  List<AccountProfile> get sortedAccounts {
    final copy = List<AccountProfile>.from(_readAccounts());
    final activeId = _readActiveAccount().id;
    copy.sort((a, b) {
      if (a.isPro != b.isPro) return a.isPro ? -1 : 1;
      if (a.id == activeId) return -1;
      if (b.id == activeId) return 1;
      return a.displayTitle.toLowerCase().compareTo(
        b.displayTitle.toLowerCase(),
      );
    });
    return copy;
  }

  List<AccountProfile> get proAccounts =>
      _readAccounts().where((a) => a.isPro).toList();

  bool isSharedQuotaSubscriptionFor(AccountProfile account) =>
      account.sharedQuotaSubscription ||
      _session.settings.sharedQuotaSubscription;

  bool isSharedQuotaSubscriptionForId(String accountId) {
    final target = _readAccounts().where((a) => a.id == accountId).firstOrNull;
    if (target != null) return isSharedQuotaSubscriptionFor(target);
    return _session.settings.sharedQuotaSubscription;
  }

  Future<bool> setAccountSharedQuotaSubscription(
    String accountId,
    bool enabled,
  ) {
    final visible = _readAccounts();
    final target = visible.where((a) => a.id == accountId).firstOrNull;
    if (target == null) return Future.value(false);

    final legacyGlobal = _session.settings.sharedQuotaSubscription;
    final list = List<AccountProfile>.from(_session.settings.accounts);

    // Ensure every visible account exists in persisted settings when migrating
    // off the legacy global flag so disabling one account keeps others intact.
    if (legacyGlobal) {
      for (final acc in visible) {
        final idx = list.indexWhere((a) => a.id == acc.id);
        if (idx < 0) {
          list.add(acc.copyWith(sharedQuotaSubscription: true));
        } else if (!list[idx].sharedQuotaSubscription) {
          list[idx] = list[idx].copyWith(sharedQuotaSubscription: true);
        }
      }
    }

    final idx = list.indexWhere((a) => a.id == target.id);
    if (idx < 0) {
      list.add(target.copyWith(sharedQuotaSubscription: enabled));
    } else {
      list[idx] = list[idx].copyWith(sharedQuotaSubscription: enabled);
    }

    return _saveClientSettings(
      _session.settings.copyWith(
        accounts: list,
        sharedQuotaSubscription: false,
      ),
    );
  }

  ModelOption? get selectedModelOption {
    final available = [...models, ..._readCustomModelOptions()];
    if (available.isEmpty) return null;
    final rawSel = _session.settings.selectedModel;
    final sel = (rawSel != null && rawSel.isNotEmpty)
        ? (deprecatedModelReplacements[rawSel] ?? rawSel)
        : rawSel;
    if (sel != null && sel.isNotEmpty) {
      for (final m in available) {
        if ((m.id == sel || m.label == sel) && !m.disabled) return m;
      }
    }
    for (final m in models) {
      if (m.isRecommended && !m.disabled) return m;
    }
    return available.firstWhere(
      (m) => !m.disabled,
      orElse: () => available.first,
    );
  }

  Future<void> refreshAuthAndProfile() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final profileId = _session.serverProfileId;
    final modelsSeq = _modelsRequestSeq;
    final remoteSeq = ++_remoteModelsRequestSeq;
    if (profileId == null) return;
    try {
      // Query auth and user status in parallel so the UI updates immediately without
      // waiting for the slower network RetrieveUserQuotaSummary call.
      final authFuture = _rpc('GetAuthStatus');
      final userFuture = _rpc('GetUserStatus')
          .then<Map<String, dynamic>?>((v) => v, onError: (_) => null);
      final authResp = await authFuture;
      final userResp = await userFuture;
      if (_session.disposed ||
          context != _session.serverContext ||
          profileId != _session.serverProfileId) {
        return;
      }
      final authRaw =
          (authResp['authResult'] as Map<String, dynamic>?) ?? authResp;
      final authValid = authRaw['hasValidAuth'] == true;
      String email = '';
      String name = '';
      String plan = '';
      bool isPro = false;
      bool gotUserStatus = false;
      Map<String, dynamic>? embeddedModelConfig;
      Map<String, dynamic>? remoteModelConfig;
      if (userResp != null) {
        final us = userResp['userStatus'] as Map<String, dynamic>?;
        gotUserStatus = us != null;
        email = us?['email']?.toString() ?? '';
        name = us?['name']?.toString() ?? '';
        final planInfo =
            (us?['planStatus']?['planInfo'] as Map<String, dynamic>?) ??
            (us?['planInfo'] as Map<String, dynamic>?) ??
            (userResp['planInfo'] as Map<String, dynamic>?);
        final tier = us?['userTier'] as Map<String, dynamic>?;
        final tierName = tier?['name']?.toString().trim() ?? '';
        final tierId = tier?['id']?.toString().trim() ?? '';
        final g1Tier = us?['g1Tier']?.toString().trim() ?? '';
        final planInfoName = planInfo?['planName']?.toString().trim() ?? '';

        bool isPaidHint(String lower) =>
            lower.contains('ultra') ||
            lower.contains('pro') ||
            lower.contains('plus') ||
            lower.contains('enterprise') ||
            lower.contains('team');

        // `planStatus.planInfo.planName` is often a static legacy "Pro" stub even on
        // Ultra or unlicensed accounts; prefer the real `userTier` / `g1Tier` fields.
        if (tierName.isNotEmpty) {
          plan = tierName;
          final tierLower =
              '${tierName.toLowerCase()} ${tierId.toLowerCase()} ${g1Tier.toLowerCase()}';
          isPro = isPaidHint(tierLower);
        } else if (tierId.isNotEmpty || g1Tier.isNotEmpty) {
          final lower = '${tierId.toLowerCase()} ${g1Tier.toLowerCase()}';
          if (lower.contains('ultra')) {
            plan = 'Google AI Ultra';
            isPro = true;
          } else if (lower.contains('pro')) {
            plan = 'Google AI Pro';
            isPro = true;
          } else if (lower.contains('plus')) {
            plan = 'Google AI Plus';
            isPro = true;
          } else if (lower.contains('enterprise')) {
            plan = 'Enterprise';
            isPro = true;
          } else if (lower.contains('team')) {
            plan = 'Team';
            isPro = true;
          }
        } else if (authValid || us?['pro'] == true) {
          plan = planInfoName;
          final planLower = plan.toLowerCase();
          isPro = us?['pro'] == true || isPaidHint(planLower);
        }
        final rawModelCfg = us?['cascadeModelConfigData'];
        if (rawModelCfg is Map<String, dynamic>) {
          embeddedModelConfig = rawModelCfg;
        }
        final rawRemoteModelCfg = us?['remoteCascadeModelConfigOverride'];
        if (rawRemoteModelCfg is Map<String, dynamic>) {
          remoteModelConfig = rawRemoteModelCfg;
        }
      }
      final wasAuthValid = authStatus.hasValidAuth;
      final isSshRemote =
          _session.activeRemoteId != null &&
          _session.activeRemoteId!.isNotEmpty;
      if (!isSshRemote &&
          (!authValid ||
              (email.isNotEmpty && email != _readActiveAccount().email))) {
        _quota.forgetActiveQuota();
      }
      authChecked = true;
      authStatus = AuthStatus.fromAuthResult(
        authResp,
        userEmail: email,
        userName: name,
        planName: plan,
        isPro: isPro,
      );
      if (gotUserStatus && remoteSeq == _remoteModelsRequestSeq) {
        if (remoteModelConfig != null) {
          if (_applyRemoteModelConfigData(remoteModelConfig)) {
            _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
          }
        } else if (remoteModels.isNotEmpty || _remoteSelectedModelId != null) {
          remoteModels = const [];
          _remoteSelectedModelId = null;
          _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
        }
      }
      if (embeddedModelConfig != null &&
          models.isEmpty &&
          modelsSeq == _modelsRequestSeq) {
        if (_applyModelConfigData(embeddedModelConfig)) {
          cancelModelsRetry();
          _notify({ChangeSlice.settings});
          unawaited(_refreshSlashCommands());
        }
      }
      if (!isSshRemote) {
        _syncActiveAccountProfile(clearStalePlan: gotUserStatus);
      }
      _notify({ChangeSlice.server});

      if (!isSshRemote && _autoLoginProfileId == _readActiveAccount().id) {
        _autoLoginProfileId = null;
        if (!authStatus.hasValidAuth && !loginInProgress) {
          unawaited(_callStartLogin());
        }
      }

      // Fetch quota summary asynchronously so network latency never stalls
      // the account pill, plan badge, or bootstrap completion.
      if (authValid && !isSshRemote) {
        unawaited(_refreshQuota(forceRefresh: false));
        if (!wasAuthValid || (_hasCloudUnavailableReason?.call() ?? false)) {
          final refreshCloud = _refreshCloudEnvironments;
          if (refreshCloud != null) {
            unawaited(refreshCloud());
          }
        }
      }
    } catch (e) {
      _reportCaught('AUTH_STATUS', e);
    }
  }

  void _syncActiveAccountProfile({bool clearStalePlan = false}) {
    if (!authStatus.hasValidAuth && authStatus.userEmail.isEmpty) {
      return;
    }
    final activeId = _session.serverProfileId;
    if (activeId == null || activeId != _readActiveAccount().id) return;
    final list = List<AccountProfile>.from(_session.settings.accounts);
    final idx = list.indexWhere((a) => a.id == activeId);
    final existing = idx < 0 ? _readActiveAccount() : list[idx];
    final resolvedEmail = authStatus.userEmail.isNotEmpty
        ? authStatus.userEmail
        : existing.email;
    final resolvedPlan = authStatus.planName.isNotEmpty
        ? authStatus.planName
        : (clearStalePlan && !authStatus.isPro ? '' : existing.planName);
    final updated = existing.copyWith(
      email: resolvedEmail,
      userName: authStatus.userName.isNotEmpty
          ? authStatus.userName
          : existing.userName,
      planName: resolvedPlan,
      isPro: authStatus.isPro,
    );
    if (idx < 0) {
      list.add(updated);
    } else {
      list[idx] = updated;
    }

    final changed =
        idx < 0 ||
        updated.email != existing.email ||
        updated.userName != existing.userName ||
        updated.planName != existing.planName ||
        updated.isPro != existing.isPro;

    if (changed) {
      unawaited(
        _saveClientSettings(_session.settings.copyWith(accounts: list)),
      );
    }
  }

  bool _blockSwitchForActiveCluster() {
    if (_isClusterRunActive?.call() != true) return false;
    _session.lastError =
        'Cannot switch accounts while a cluster run is active or awaiting plan approval. Stop or cancel the run first.';
    _notify({ChangeSlice.server});
    return true;
  }

  /// Locally switches to a saved account profile without reopening the browser
  /// (each non-default profile stores its own isolated OAuth token file via
  /// `--gemini_dir` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`).
  Future<void> switchAccount(String accountId) async {
    final target = _readAccounts().where((a) => a.id == accountId).firstOrNull;
    if (target == null) return;
    if (!_session.switchingProfile &&
        target.id == _readActiveAccount().id &&
        ((_session.serverStatus.isRunning &&
                target.id == _session.serverProfileId) ||
            (_session.serverStatus.isStarting &&
                target.id == _session.startingProfileId))) {
      return;
    }
    if (_blockSwitchForActiveCluster()) return;
    await _switchProfile(
      _session.settings.copyWith(activeAccountId: target.id),
    );
  }

  static ClientSettings? _revertAccountDelta(
    ClientSettings current,
    ClientSettings attempted,
    ClientSettings revertSettings, {
    bool revertActiveId = true,
  }) {
    final attemptedIds = {for (final a in attempted.accounts) a.id};
    final revertIds = {for (final a in revertSettings.accounts) a.id};
    final addedIds = attemptedIds.difference(revertIds);
    final removedIds = revertIds.difference(attemptedIds);

    final nextAccounts = List<AccountProfile>.from(current.accounts)
      ..removeWhere((a) => addedIds.contains(a.id));
    var accountsChanged = nextAccounts.length != current.accounts.length;

    for (var i = 0; i < revertSettings.accounts.length; i++) {
      final prev = revertSettings.accounts[i];
      if (!removedIds.contains(prev.id)) continue;
      if (nextAccounts.any((a) => a.id == prev.id)) continue;
      nextAccounts.insert(i.clamp(0, nextAccounts.length), prev);
      accountsChanged = true;
    }

    final activeChanged =
        revertActiveId &&
        current.activeAccountId != revertSettings.activeAccountId;
    if (!activeChanged && !accountsChanged) return null;
    return current.copyWith(
      activeAccountId: revertActiveId
          ? revertSettings.activeAccountId
          : current.activeAccountId,
      accounts: accountsChanged ? nextAccounts : current.accounts,
    );
  }

  Future<bool> _switchProfile(
    ClientSettings next, {
    String? loginFrom,
    ClientSettings? revertSettings,
  }) async {
    if (_session.disposed) return false;
    if (_blockSwitchForActiveCluster()) return false;
    final request = ++profileSwitchRequest;
    final previousActiveId = _readActiveAccount().id;
    _session.switchingProfile = true;
    try {
      final saved = await _saveClientSettings(next, notify: false);
      if (_session.disposed || request != profileSwitchRequest) return false;
      final selectedId = _readActiveAccount().id;
      final requestedProfileSaved =
          saved && _session.settings.activeAccountId == next.activeAccountId;
      final settingsError = requestedProfileSaved ? null : _session.lastError;
      if (_isClusterRunActive?.call() == true) {
        final ClientSettings? revertTarget;
        if (revertSettings != null) {
          revertTarget = _revertAccountDelta(
            _session.settings,
            next,
            revertSettings,
          );
        } else if (requestedProfileSaved &&
            _session.settings.activeAccountId != previousActiveId) {
          revertTarget = _session.settings.copyWith(
            activeAccountId: previousActiveId,
          );
        } else {
          revertTarget = null;
        }
        if (revertTarget != null) {
          final reverted = await _saveClientSettings(
            revertTarget,
            notify: true,
          );
          if (!reverted) {
            _reportCaught(
              'PROFILE_SWITCH_REVERT',
              _session.lastError ?? 'Failed to revert profile switch settings',
            );
          }
          if (_session.disposed || request != profileSwitchRequest) {
            return false;
          }
        }
        _blockSwitchForActiveCluster();
        return false;
      }
      if (!requestedProfileSaved && _readPrimaryProfileId() == selectedId) {
        _session.switchingProfile = false;
        _notify({ChangeSlice.extensions, ChangeSlice.settings});
        if (_session.serverStatus.isRunning) unawaited(_refreshOnConnect());
        return false;
      }
      final alreadyActive =
          (_session.serverStatus.isRunning &&
              selectedId == _session.serverProfileId) ||
          (_session.serverStatus.isStarting &&
              selectedId == _session.startingProfileId);
      if (alreadyActive) {
        _session.switchingProfile = false;
        _session.lastError ??= settingsError;
        _notify({ChangeSlice.settings, ChangeSlice.extensions});
        if (_session.serverStatus.isRunning) unawaited(_refreshOnConnect());
        return requestedProfileSaved;
      }
      final loginProfile = requestedProfileSaved ? loginFrom : null;
      _advanceServerContext();
      _clearPendingRpcs('Switching account');
      _logDiag(
        'INFO',
        'PROFILE',
        'switch to=$selectedId loginFrom=${loginProfile ?? ""}',
      );
      _recordBreadcrumb('switch_profile:$selectedId');
      _loginReturnProfileId = loginProfile;
      _autoLoginProfileId = loginProfile == null ? null : selectedId;

      _resetProfileState(previousActiveId);
      if (_session.disposed || request != profileSwitchRequest) return false;
      _startServer(profileSwitchRequest: request);
      if (_session.disposed || request != profileSwitchRequest) return false;
      if (_readPrimaryProfileId() != _readActiveAccount().id) _stopServer();
      if (_session.disposed || request != profileSwitchRequest) return false;
      _session.lastError ??= settingsError;
      _drafts.notifyDraftChanged();
      _notify({
        ChangeSlice.settings,
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
        ChangeSlice.extensions,
      });
      return requestedProfileSaved;
    } finally {
      if (request == profileSwitchRequest) _session.switchingProfile = false;
    }
  }

  /// Creates a new isolated local account profile and opens Google OAuth once
  /// so future switches to/from this account happen locally in 1 click.
  Future<void> addAccount({String label = ''}) async {
    final id = 'profile_${DateTime.now().microsecondsSinceEpoch}_$pid';
    final profile = AccountProfile(
      id: id,
      appDataDir: 'antigravity',
      label: label.isNotEmpty ? label : 'Account ${_readAccounts().length + 1}',
      isolated: true,
    );
    final previousSettings = _session.settings;
    final previous = _readActiveAccount().id;
    final nextList = [...previousSettings.accounts, profile];
    await _switchProfile(
      previousSettings.copyWith(activeAccountId: id, accounts: nextList),
      loginFrom: previous,
      revertSettings: previousSettings,
    );
  }

  Future<void> switchToProAccount() async {
    final otherPro = _readProAccounts()
        .where((a) => a.id != _readActiveAccount().id)
        .firstOrNull;
    if (otherPro != null) {
      await _callSwitchAccount(otherPro.id);
    } else if (!_readActiveAccount().isPro && !authStatus.isPro) {
      await _callAddAccount(label: 'Pro');
    }
  }

  Future<void> removeAccount(String accountId) async {
    await _removeAccount(accountId);
  }

  Future<void> _removeAccount(String accountId, {String? returnTo}) async {
    if (_session.disposed || accountId == 'default') return;
    if (_blockSwitchForActiveCluster()) return;
    final wasActive = _readActiveAccount().id == accountId;
    if (wasActive &&
        _session.serverStatus.isRunning &&
        _session.serverProfileId == accountId) {
      final context = _session.serverContext;
      try {
        await _rpc('AuthLogout');
      } catch (e, st) {
        _reportCaught('ACCOUNT_REMOVE_LOGOUT', e, st);
      }
      if (_session.disposed ||
          context != _session.serverContext ||
          _session.switchingProfile ||
          _readActiveAccount().id != accountId) {
        return;
      }
      if (_blockSwitchForActiveCluster()) return;
    }
    if (_workers.poolWorkers.containsKey(accountId)) _stopPoolWorker(accountId);
    final previousSettings = _session.settings;
    final nextList = previousSettings.accounts
        .where((a) => a.id != accountId)
        .toList();
    final canReturn = _readAccounts().any(
      (a) => a.id != accountId && a.id == returnTo,
    );
    final nextActive = wasActive
        ? (canReturn ? returnTo! : 'default')
        : _readActiveAccount().id;
    final next = previousSettings.copyWith(
      activeAccountId: nextActive,
      accounts: nextList,
    );
    if (wasActive) {
      final switched = await _switchProfile(
        next,
        revertSettings: previousSettings,
      );
      if (!switched) return;
    } else {
      final saved = await _saveClientSettings(next);
      if (_session.disposed || !saved) return;
      if (_isClusterRunActive?.call() == true) {
        final revertTarget = _revertAccountDelta(
          _session.settings,
          next,
          previousSettings,
          revertActiveId: false,
        );
        final reverted = revertTarget == null
            ? true
            : await _saveClientSettings(revertTarget);
        if (!reverted) {
          _reportCaught(
            'PROFILE_REMOVE_REVERT',
            _session.lastError ?? 'Failed to revert removed account',
          );
        }
        _blockSwitchForActiveCluster();
        return;
      }
    }
    if (_session.disposed ||
        _session.settings.accounts.any((account) => account.id == accountId)) {
      return;
    }
    if (_workers.poolWorkers.containsKey(accountId)) _stopPoolWorker(accountId);
    _queue.removeAccountQueues(accountId);
    _state.draftProjects.remove(accountId);
    _drafts.removeProfile(accountId);
    _state.startingConversations.removeWhere((key) => key.$1 == accountId);
    try {
      await _removeProfileDir(accountId);
    } catch (e, st) {
      _reportCaught('PROFILE_REMOVE_DIR', e, st);
    }
  }

  Future<void> startLogin({String? loginHintEmail}) async {
    if (!_session.serverStatus.isRunning) {
      _session.lastError = 'Start language_server first before signing in.';
      _notify({});
      return;
    }
    final attempt = ++loginAttempt;
    final context = _session.serverContext;
    bool isCurrent() =>
        !_session.disposed &&
        attempt == loginAttempt &&
        context == _session.serverContext;
    if (loginInProgress) {
      try {
        await _rpc('CancelLogin');
      } catch (e) {
        _reportCaught('LOGIN', e, null, 'DEBUG');
      }
      if (!isCurrent()) return;
    }
    loginInProgress = true;
    loginUrl = null;
    _session.lastError = null;
    _notify({ChangeSlice.server});

    try {
      unawaited(
        _rpc(
              'Login',
              const {},
              kLanguageServerService,
              const Duration(minutes: 10),
            )
            .then((resp) async {
              if (!isCurrent()) return;
              authStatus = AuthStatus.fromAuthResult(resp);
              loginInProgress = false;
              loginUrl = null;
              _notify({ChangeSlice.server});
              await Future.wait([
                _callRefreshAuthAndProfile(),
                _callRefreshModels(),
                _refreshConversations(),
              ]);
            })
            .catchError((Object e) {
              if (!isCurrent()) return;
              loginInProgress = false;
              loginUrl = null;
              if (!isCancelledError(e)) {
                _session.lastError = userMessage(e);
              }
              unawaited(_callRefreshAuthAndProfile());
              _notify({ChangeSlice.server});
            }),
      );

      // Poll GetLoginSession to store the loopback OAuth URL for manual reopen/copy.
      // Standalone language_server already opens the system browser via `open_start`,
      // so launching it again here would open a duplicate browser window.
      for (var i = 0; i < 25; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        if (!loginInProgress || !isCurrent()) break;
        try {
          final sess = await _rpc('GetLoginSession');
          if (!loginInProgress || !isCurrent()) break;
          final rawUrl = sess['authUrl']?.toString() ?? '';
          if (rawUrl.isNotEmpty) {
            var finalUrl = rawUrl;
            final parsed = Uri.tryParse(rawUrl);
            if (parsed != null) {
              final nextParams = Map<String, String>.from(
                parsed.queryParameters,
              );
              if (loginHintEmail != null && loginHintEmail.trim().isNotEmpty) {
                nextParams['login_hint'] = loginHintEmail.trim();
              } else {
                nextParams['prompt'] = 'select_account consent';
              }
              finalUrl = parsed.replace(queryParameters: nextParams).toString();
            }
            loginUrl = finalUrl;
            _notify({ChangeSlice.server});
            // A headless remote SSH language_server cannot open a browser on
            // the local desktop; launch the OAuth URL locally so the user can
            // finish sign-in or copy the authorization code.
            if (_session.activeRemoteId != null &&
                _session.activeRemoteId!.isNotEmpty) {
              unawaited(_launchExternalUrl(finalUrl));
            }
            break;
          }
        } catch (e) {
          _reportCaught('LOGIN', e, null, 'DEBUG');
        }
      }
    } catch (e) {
      if (!isCurrent()) return;
      loginInProgress = false;
      _session.lastError = userMessage(e);
      _notify({ChangeSlice.server});
    }
  }

  Future<void> reopenLoginUrl() async {
    final url = loginUrl;
    if (url != null && url.isNotEmpty) {
      await _launchExternalUrl(url);
    }
  }

  Future<void> cancelLogin() async {
    final attempt = ++loginAttempt;
    final context = _session.serverContext;
    final active = _readActiveAccount();
    final returnTo = _loginReturnProfileId;
    _loginReturnProfileId = null;
    _autoLoginProfileId = null;
    loginInProgress = false;
    loginUrl = null;
    _notify({ChangeSlice.server});
    if (_session.serverStatus.isRunning) {
      try {
        await _rpc('CancelLogin');
      } catch (e) {
        _reportCaught('LOGIN', e, null, 'DEBUG');
      }
    }
    if (_session.disposed ||
        context != _session.serverContext ||
        attempt != loginAttempt ||
        active.id != _readActiveAccount().id) {
      return;
    }
    if (active.isolated &&
        _readActiveAccount().email.isEmpty &&
        !authStatus.hasValidAuth) {
      await _removeAccount(active.id, returnTo: returnTo);
    }
  }

  Future<void> submitAuthCode(String code) async {
    if (!_session.serverStatus.isRunning || isSubmittingAuthCode) return;
    final context = _session.serverContext;
    final seq = ++_submitAuthCodeSeq;
    _submittingAuthCodeContext = context;
    _notify({ChangeSlice.server});
    try {
      await _rpc('SubmitLoginAuthCode', {'authCode': code.trim()});
      if (_session.disposed || context != _session.serverContext) return;
      await _callRefreshAuthAndProfile();
      if (_session.disposed || context != _session.serverContext) return;
      await _callRefreshModels();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = userMessage(e);
      _notify({});
    } finally {
      if (seq == _submitAuthCodeSeq && _submittingAuthCodeContext == context) {
        _submittingAuthCodeContext = null;
        if (!_session.disposed && context == _session.serverContext) {
          _notify({ChangeSlice.server});
        }
      }
    }
  }

  Future<void> logout() async {
    if (!_session.serverStatus.isRunning || isLoggingOut) return;
    final context = _session.serverContext;
    final seq = ++_logoutSeq;
    _loggingOutContext = context;
    _notify({ChangeSlice.server});
    try {
      await _rpc('AuthLogout');
      if (_session.disposed || context != _session.serverContext) return;
      cancelModelsRetry();
      _modelsRequestSeq++;
      _remoteModelsRequestSeq++;
      _quota.forgetActiveQuota();
      authStatus = const AuthStatus();
      models = const [];
      remoteModels = const [];
      _remoteSelectedModelId = null;
      modelModes = const [];
      unawaited(_refreshSlashCommands(clearOnError: true));
      final activeId = _session.serverProfileId ?? _readActiveAccount().id;
      final list = List<AccountProfile>.from(_session.settings.accounts);
      final idx = list.indexWhere((a) => a.id == activeId);
      if (idx >= 0 && (list[idx].planName.isNotEmpty || list[idx].isPro)) {
        list[idx] = list[idx].copyWith(planName: '', isPro: false);
        await _saveClientSettings(
          _session.settings.copyWith(accounts: list),
          notify: false,
        );
        if (_session.disposed || context != _session.serverContext) return;
      }
      _notify({ChangeSlice.server, ChangeSlice.settings});
      await _callRefreshAuthAndProfile();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = userMessage(e);
      _notify({});
    } finally {
      if (seq == _logoutSeq && _loggingOutContext == context) {
        _loggingOutContext = null;
        if (!_session.disposed && context == _session.serverContext) {
          _notify({ChangeSlice.server});
        }
      }
    }
  }

  bool _applyModelConfigData(Map<String, dynamic> payload) {
    final list = payload['clientModelConfigs'] as List<dynamic>? ?? const [];
    final parsed = list
        .whereType<Map<String, dynamic>>()
        .map(ModelOption.fromJson)
        .toList();
    if (parsed.isEmpty) return false;
    models = parsed;
    final modes = payload['modelModes'] as List<dynamic>? ?? const [];
    if (modes.isNotEmpty || modelModes.isEmpty) {
      modelModes = modes
          .whereType<Map<String, dynamic>>()
          .map(ModelModeOption.fromJson)
          .where((m) => m.id.isNotEmpty && m.displayName.isNotEmpty)
          .toList();
    }
    final rawDeprecated = payload['deprecatedModelReplacements'];
    if (rawDeprecated is Map) {
      final parsedMap = <String, String>{};
      for (final entry in rawDeprecated.entries) {
        final oldKey = entry.key.toString().trim();
        final value = entry.value;
        if (oldKey.isEmpty || value is! Map) continue;
        final newId =
            (value['newModelId'] ?? value['new_model_id'])?.toString().trim() ??
            '';
        if (newId.isNotEmpty) {
          parsedMap[oldKey] = newId;
        }
      }
      if (parsedMap.isNotEmpty) {
        deprecatedModelReplacements = Map<String, String>.unmodifiable(
          parsedMap,
        );
      }
    }
    return true;
  }

  bool _applyRemoteModelConfigData(Map<String, dynamic> payload) {
    final list = payload['clientModelConfigs'] as List<dynamic>? ?? const [];
    final parsed = list
        .whereType<Map<String, dynamic>>()
        .map(ModelOption.fromJson)
        .toList();
    if (parsed.isEmpty) return false;
    remoteModels = parsed;
    return true;
  }

  void _scheduleModelsRetry(int context) {
    const delaysMs = [400, 1000, 2000, 4000];
    if (_modelsRetryAttempts >= delaysMs.length) return;
    if (_modelsRetryTimer?.isActive ?? false) return;
    final delay = Duration(milliseconds: delaysMs[_modelsRetryAttempts++]);
    _modelsRetryTimer = Timer(delay, () {
      _modelsRetryTimer = null;
      if (_session.disposed ||
          context != _session.serverContext ||
          !_session.serverStatus.isRunning) {
        return;
      }
      if (models.isNotEmpty) return;
      unawaited(_callRefreshModels());
    });
  }

  Future<void> refreshModels() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final request = ++_modelsRequestSeq;
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _modelsRequestSeq;
    var loaded = false;
    try {
      final resp = await _rpc('GetCascadeModelConfigData');
      if (!isCurrent()) return;
      loaded = _applyModelConfigData(resp);
      if (loaded) _notify({ChangeSlice.settings});
    } catch (_) {
      if (!isCurrent()) return;
      try {
        final fallback = await _rpc('GetCascadeModelConfigs');
        if (!isCurrent()) return;
        loaded = _applyModelConfigData(fallback);
        if (loaded) _notify({ChangeSlice.settings});
      } catch (e) {
        _reportCaught('MODELS', e);
      }
    }

    if (!loaded && isCurrent()) {
      final remoteSeq = ++_remoteModelsRequestSeq;
      try {
        final userResp = await _rpc('GetUserStatus');
        if (!isCurrent()) return;
        final us = userResp['userStatus'] as Map<String, dynamic>?;
        final embedded = us?['cascadeModelConfigData'];
        if (embedded is Map<String, dynamic>) {
          loaded = _applyModelConfigData(embedded);
          if (loaded) _notify({ChangeSlice.settings});
        }
        if (us != null && remoteSeq == _remoteModelsRequestSeq) {
          final remoteOverride = us['remoteCascadeModelConfigOverride'];
          if (remoteOverride is Map<String, dynamic>) {
            if (_applyRemoteModelConfigData(remoteOverride)) {
              _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
            }
          } else if (remoteModels.isNotEmpty || _remoteSelectedModelId != null) {
            remoteModels = const [];
            _remoteSelectedModelId = null;
            _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
          }
        }
      } catch (e) {
        _reportCaught('MODELS', e);
      }
    }

    if (!isCurrent()) return;
    if (loaded || models.isNotEmpty) {
      cancelModelsRetry();
      if (selectedModelOption?.id != null) {
        unawaited(_refreshSlashCommands());
      }
    } else if (_session.serverStatus.isRunning &&
        authStatus.failureSummary == null) {
      _scheduleModelsRetry(context);
    }
  }

  void cancelModelsRetry() {
    _modelsRetryAttempts = 0;
    _modelsRetryTimer?.cancel();
    _modelsRetryTimer = null;
  }

  void handleLoginUrl(String url, Set<ChangeSlice> slices) {
    if (!loginInProgress || url.isEmpty || loginUrl != null) return;
    loginUrl = url;
    slices.add(ChangeSlice.server);
  }

  void resetForRemoteSwitch() {
    _modelsRequestSeq++;
    _remoteModelsRequestSeq++;
    _submittingAuthCodeContext = null;
    _submitAuthCodeSeq++;
    _loggingOutContext = null;
    _logoutSeq++;
    loginAttempt++;
    loginInProgress = false;
    loginUrl = null;
    authChecked = false;
    authStatus = const AuthStatus();
    models = const [];
    remoteModels = const [];
    _remoteSelectedModelId = null;
    modelModes = const [];
    deprecatedModelReplacements = const {};
    geminiApiKeyStatus = null;
    geminiApiKeyBusy = false;
    availableModels = const [];
    cancelModelsRetry();
  }

  void resetProfile() {
    _modelsRequestSeq++;
    _remoteModelsRequestSeq++;
    _submittingAuthCodeContext = null;
    _submitAuthCodeSeq++;
    _loggingOutContext = null;
    _logoutSeq++;
    authStatus = const AuthStatus();
    authChecked = false;
    loginUrl = null;
    loginInProgress = false;
    models = const [];
    remoteModels = const [];
    modelModes = const [];
    deprecatedModelReplacements = const {};
    _remoteSelectedModelId = null;
    geminiApiKeyStatus = null;
    geminiApiKeyBusy = false;
    availableModels = const [];
  }

  Future<GeminiApiKeyStatus?> refreshGeminiApiKeyStatus() async {
    if (!_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GetGeminiApiKeyStatus');
      if (_session.disposed || context != _session.serverContext) return null;
      final status = GeminiApiKeyStatus.fromJson(resp);
      geminiApiKeyStatus = status;
      _notify({ChangeSlice.settings, ChangeSlice.server});
      return status;
    } catch (e) {
      _reportCaught('GEMINI_API_KEY_STATUS', e, null, 'DEBUG');
      return null;
    }
  }

  Future<({bool ok, String? error})> setGeminiApiKey(String apiKey) async {
    if (!_session.serverStatus.isRunning || geminiApiKeyBusy) {
      return (ok: false, error: 'Language server is not running.');
    }
    final context = _session.serverContext;
    geminiApiKeyBusy = true;
    _notify({ChangeSlice.settings, ChangeSlice.server});
    try {
      await _rpc('SetGeminiApiKey', {'apiKey': apiKey.trim()});
      if (_session.disposed || context != _session.serverContext) {
        return (ok: false, error: null);
      }
      await refreshGeminiApiKeyStatus();
      unawaited(_callRefreshModels());
      return (ok: true, error: null);
    } catch (e) {
      _reportCaught('SET_GEMINI_API_KEY', e);
      return (ok: false, error: userMessage(e));
    } finally {
      geminiApiKeyBusy = false;
      if (!_session.disposed && context == _session.serverContext) {
        _notify({ChangeSlice.settings, ChangeSlice.server});
      }
    }
  }

  Future<List<AvailableModelInfo>> listAvailableModels({
    String executionIdentity = '',
  }) async {
    if (!_session.serverStatus.isRunning) return const [];
    final context = _session.serverContext;
    try {
      final resp = await _rpc('ListAvailableModels', {
        'backend': 2,
        'executionIdentity': executionIdentity.trim(),
      });
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final rawList = (resp['models'] ??
              resp['availableModels'] ??
              resp['clientModelConfigs'])
          as List<dynamic>? ??
          const [];
      final parsed = rawList
          .whereType<Map<String, dynamic>>()
          .map(AvailableModelInfo.fromJson)
          .where((m) => m.id.isNotEmpty || m.displayName.isNotEmpty)
          .toList();
      availableModels = List<AvailableModelInfo>.unmodifiable(parsed);
      _notify({ChangeSlice.settings});
      return availableModels;
    } catch (e) {
      _reportCaught('LIST_AVAILABLE_MODELS', e, null, 'DEBUG');
      return const [];
    }
  }

  void invalidateLogin() {
    loginAttempt++;
    loginInProgress = false;
    loginUrl = null;
    authChecked = false;
  }
}
