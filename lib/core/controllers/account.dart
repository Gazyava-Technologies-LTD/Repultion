import 'dart:async';
import 'dart:collection';
import 'dart:io';

import '../agy_ffi.dart';
import '../models.dart';

import '../session.dart';
import '../services/quota.dart';
import '../cluster/workers.dart';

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
    required this._notifyDraftChanged,
    required this._readProAccounts,
    required this._callSwitchAccount,
    required this._callAddAccount,
    required this._workers,
    required this._stopPoolWorker,
    required this._draftProjects,
    required this._draftTexts,
    required this._draftAttachments,
    required this._draftRevisions,
    required this._startingConversations,
    required this._removeAccountQueues,
    required this._callRefreshAuthAndProfile,
    required this._callRefreshModels,
    required this._launchExternalUrl,
  });

  final ServerSession _session;
  final List<AccountProfile> Function() _readAccounts;
  final AccountProfile Function() _readActiveAccount;
  final Future<Map<String, dynamic>> Function(
    String, [
    Map<String, dynamic>,
    String,
    Duration,
  ])
  _rpc;
  final QuotaService _quota;
  final void Function(Set<ChangeSlice>, {bool shellVisible}) _notify;
  final Future<void> Function({String? loginHintEmail}) _callStartLogin;
  final Future<void> Function({bool forceRefresh}) _refreshQuota;
  final void Function(String, Object, [StackTrace?, String]) _reportCaught;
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
  final void Function() _notifyDraftChanged;
  final List<AccountProfile> Function() _readProAccounts;
  final Future<void> Function(String) _callSwitchAccount;
  final Future<void> Function({String label}) _callAddAccount;
  final WorkerPool _workers;
  final void Function(String) _stopPoolWorker;
  final Map<String, ProjectItem> _draftProjects;
  final Map<(String, String), String> _draftTexts;
  final Map<(String, String), List<PendingAttachment>> _draftAttachments;
  final Map<(String, String), int> _draftRevisions;
  final Set<(String, String)> _startingConversations;
  final void Function(String) _removeAccountQueues;
  final Future<void> Function() _callRefreshAuthAndProfile;
  final Future<void> Function() _callRefreshModels;
  final Future<void> Function(String) _launchExternalUrl;

  Timer? modelsRetryTimer;

  int modelsRetryAttempts = 0;

  int profileSwitchRequest = 0;

  AuthStatus currentAuthStatus = const AuthStatus();

  bool currentAuthChecked = false;

  String? currentLoginUrl;

  bool currentLoginInProgress = false;

  int loginAttempt = 0;

  String? _autoLoginProfileId;

  String? _loginReturnProfileId;

  List<ModelOption> currentModels = const [];

  List<ModelModeOption> currentModelModes = const [];

  AuthStatus get authStatus => currentAuthStatus;

  bool get authChecked => currentAuthChecked;

  String? get loginUrl => currentLoginUrl;

  bool get loginInProgress => currentLoginInProgress;

  List<AccountProfile> get accounts {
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
        );
      } else if (a.isolated && seenIds.add(a.id)) {
        rawIsolated.add(a);
      }
    }

    defaultProfile ??= AccountProfile(
      id: 'default',
      appDataDir: 'antigravity',
      email: _session.settings.activeAccountId == 'default'
          ? currentAuthStatus.userEmail
          : '',
      userName: _session.settings.activeAccountId == 'default'
          ? currentAuthStatus.userName
          : '',
      planName: _session.settings.activeAccountId == 'default'
          ? currentAuthStatus.planName
          : '',
      isPro: _session.settings.activeAccountId == 'default'
          ? currentAuthStatus.isPro
          : false,
      label: 'Default',
      isolated: false,
    );

    // Deduplicate isolated profiles by email (preferring default or active profile)
    // and drop stale empty non-active isolated profiles.
    final seenEmails = <String>{};
    if (defaultProfile.email.trim().isNotEmpty) {
      seenEmails.add(defaultProfile.email.trim().toLowerCase());
    }

    final isolatedProfiles = <AccountProfile>[];
    for (final a in rawIsolated) {
      final emailKey = a.email.trim().toLowerCase();
      if (a.id == _session.settings.activeAccountId) {
        isolatedProfiles.add(a);
        if (emailKey.isNotEmpty) seenEmails.add(emailKey);
        continue;
      }
      if (emailKey.isEmpty || seenEmails.contains(emailKey)) {
        continue;
      }
      seenEmails.add(emailKey);
      isolatedProfiles.add(a);
    }

    return [defaultProfile, ...isolatedProfiles];
  }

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

  List<ModelOption> get models => currentModels;

  List<ModelModeOption> get modelModes => currentModelModes;

  ModelOption? get selectedModelOption {
    if (currentModels.isEmpty) return null;
    final sel = _session.settings.selectedModel;
    if (sel != null && sel.isNotEmpty) {
      for (final m in currentModels) {
        if (m.id == sel || m.label == sel) return m;
      }
    }
    for (final m in currentModels) {
      if (m.isRecommended && !m.disabled) return m;
    }
    return currentModels.firstWhere(
      (m) => !m.disabled,
      orElse: () => currentModels.first,
    );
  }

  Future<void> refreshAuthAndProfile() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final profileId = _session.serverProfileId;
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

        // `planStatus.planInfo.planName` is often a static legacy "Pro" stub even on
        // Ultra or unlicensed accounts; prefer the real `userTier` / `g1Tier` fields.
        if (tierName.isNotEmpty) {
          plan = tierName;
          final tierLower =
              '${tierName.toLowerCase()} ${tierId.toLowerCase()} ${g1Tier.toLowerCase()}';
          isPro =
              tierLower.contains('ultra') ||
              tierLower.contains('pro') ||
              tierLower.contains('enterprise') ||
              tierLower.contains('team');
        } else if (tierId.isNotEmpty || g1Tier.isNotEmpty) {
          final hint = tierId.isNotEmpty ? tierId : g1Tier;
          final lower = hint.toLowerCase();
          if (lower.contains('ultra')) {
            plan = 'Google AI Ultra';
            isPro = true;
          } else if (lower.contains('pro')) {
            plan = 'Google AI Pro';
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
          isPro =
              us?['pro'] == true ||
              planLower.contains('ultra') ||
              planLower.contains('pro') ||
              planLower.contains('enterprise') ||
              planLower.contains('team');
        }
        final rawModelCfg = us?['cascadeModelConfigData'];
        if (rawModelCfg is Map<String, dynamic>) {
          embeddedModelConfig = rawModelCfg;
        }
      }
      if (!authValid ||
          (email.isNotEmpty && email != _readActiveAccount().email)) {
        _quota.forgetActiveQuota();
      }
      currentAuthChecked = true;
      currentAuthStatus = AuthStatus.fromAuthResult(
        authResp,
        userEmail: email,
        userName: name,
        planName: plan,
        isPro: isPro,
      );
      if (embeddedModelConfig != null && currentModels.isEmpty) {
        if (_applyModelConfigData(embeddedModelConfig)) {
          modelsRetryTimer?.cancel();
          modelsRetryTimer = null;
          modelsRetryAttempts = 0;
          _notify({ChangeSlice.settings});
        }
      }
      _syncActiveAccountProfile(clearStalePlan: gotUserStatus);
      _notify({ChangeSlice.server});

      if (_autoLoginProfileId == _readActiveAccount().id) {
        _autoLoginProfileId = null;
        if (!currentAuthStatus.hasValidAuth && !currentLoginInProgress) {
          unawaited(_callStartLogin());
        }
      }

      // Fetch quota summary asynchronously so network latency never stalls
      // the account pill, plan badge, or bootstrap completion.
      if (authValid) unawaited(_refreshQuota(forceRefresh: false));
    } catch (e) {
      _reportCaught('AUTH_STATUS', e);
    }
  }

  void _syncActiveAccountProfile({bool clearStalePlan = false}) {
    if (!currentAuthStatus.hasValidAuth && currentAuthStatus.userEmail.isEmpty) {
      return;
    }
    final activeId = _session.serverProfileId;
    if (activeId == null || activeId != _readActiveAccount().id) return;
    final list = List<AccountProfile>.from(_session.settings.accounts);
    final idx = list.indexWhere((a) => a.id == activeId);
    final existing = idx < 0 ? _readActiveAccount() : list[idx];
    final resolvedEmail = currentAuthStatus.userEmail.isNotEmpty
        ? currentAuthStatus.userEmail
        : existing.email;
    final resolvedPlan = currentAuthStatus.planName.isNotEmpty
        ? currentAuthStatus.planName
        : (clearStalePlan && !currentAuthStatus.isPro ? '' : existing.planName);
    final updated = existing.copyWith(
      email: resolvedEmail,
      userName: currentAuthStatus.userName.isNotEmpty
          ? currentAuthStatus.userName
          : existing.userName,
      planName: resolvedPlan,
      isPro: currentAuthStatus.isPro,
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
    await _switchProfile(
      _session.settings.copyWith(activeAccountId: target.id),
    );
  }

  Future<void> _switchProfile(ClientSettings next, {String? loginFrom}) async {
    if (_session.disposed) return;
    final request = ++profileSwitchRequest;
    final previousActiveId = _readActiveAccount().id;
    _session.switchingProfile = true;
    _advanceServerContext();
    try {
      _clearPendingRpcs('Switching account');
      final saved = await _saveClientSettings(next, notify: false);
      if (_session.disposed || request != profileSwitchRequest) return;
      final selectedId = _readActiveAccount().id;
      final requestedProfileSaved =
          saved && _session.settings.activeAccountId == next.activeAccountId;
      final settingsError = requestedProfileSaved ? null : _session.lastError;
      if (!requestedProfileSaved && _readPrimaryProfileId() == selectedId) {
        _session.switchingProfile = false;
        _notify({ChangeSlice.extensions});
        if (_session.serverStatus.isRunning) unawaited(_refreshConversations());
        return;
      }
      final loginProfile = requestedProfileSaved ? loginFrom : null;
      _logDiag(
        'INFO',
        'PROFILE',
        'switch to=$selectedId loginFrom=${loginProfile ?? ""}',
      );
      _recordBreadcrumb('switch_profile:$selectedId');
      _loginReturnProfileId = loginProfile;
      _autoLoginProfileId = loginProfile == null ? null : selectedId;

      _resetProfileState(previousActiveId);
      if (_session.disposed || request != profileSwitchRequest) return;
      _startServer(profileSwitchRequest: request);
      if (_session.disposed || request != profileSwitchRequest) return;
      if (_readPrimaryProfileId() != _readActiveAccount().id) _stopServer();
      if (_session.disposed || request != profileSwitchRequest) return;
      _session.lastError ??= settingsError;
      _notifyDraftChanged();
      _notify({
        ChangeSlice.settings,
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
        ChangeSlice.extensions,
      });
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
    final previous = _readActiveAccount().id;
    final nextList = [..._session.settings.accounts, profile];
    await _switchProfile(
      _session.settings.copyWith(activeAccountId: id, accounts: nextList),
      loginFrom: previous,
    );
  }

  Future<void> switchToProAccount() async {
    final otherPro = _readProAccounts()
        .where((a) => a.id != _readActiveAccount().id)
        .firstOrNull;
    if (otherPro != null) {
      await _callSwitchAccount(otherPro.id);
    } else if (!_readActiveAccount().isPro && !currentAuthStatus.isPro) {
      await _callAddAccount(label: 'Pro');
    }
  }

  Future<void> removeAccount(String accountId) async {
    await _removeAccount(accountId);
  }

  Future<void> _removeAccount(String accountId, {String? returnTo}) async {
    if (_session.disposed || accountId == 'default') return;
    if (_workers.poolWorkers.containsKey(accountId)) _stopPoolWorker(accountId);
    final wasActive = _readActiveAccount().id == accountId;
    final nextList = _session.settings.accounts
        .where((a) => a.id != accountId)
        .toList();
    final canReturn = _readAccounts().any(
      (a) => a.id != accountId && a.id == returnTo,
    );
    final nextActive = wasActive
        ? (canReturn ? returnTo! : 'default')
        : _readActiveAccount().id;
    final next = _session.settings.copyWith(
      activeAccountId: nextActive,
      accounts: nextList,
    );
    if (wasActive) {
      await _switchProfile(next);
    } else {
      await _saveClientSettings(next);
    }
    if (_session.disposed ||
        _session.settings.accounts.any((account) => account.id == accountId)) {
      return;
    }
    if (_workers.poolWorkers.containsKey(accountId)) _stopPoolWorker(accountId);
    _removeAccountQueues(accountId);
    _draftProjects.remove(accountId);
    _draftTexts.removeWhere((key, _) => key.$1 == accountId);
    _draftAttachments.removeWhere((key, _) => key.$1 == accountId);
    _draftRevisions.removeWhere((key, _) => key.$1 == accountId);
    _startingConversations.removeWhere((key) => key.$1 == accountId);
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
    if (currentLoginInProgress) {
      try {
        await _rpc('CancelLogin');
      } catch (e) {
        _reportCaught('LOGIN', e, null, 'DEBUG');
      }
      if (!isCurrent()) return;
    }
    currentLoginInProgress = true;
    currentLoginUrl = null;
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
              currentAuthStatus = AuthStatus.fromAuthResult(resp);
              currentLoginInProgress = false;
              currentLoginUrl = null;
              _notify({ChangeSlice.server});
              await Future.wait([
                _callRefreshAuthAndProfile(),
                _callRefreshModels(),
                _refreshConversations(),
              ]);
            })
            .catchError((Object e) {
              if (!isCurrent()) return;
              currentLoginInProgress = false;
              currentLoginUrl = null;
              final msg = e.toString();
              if (!msg.toLowerCase().contains('cancel')) {
                _session.lastError = msg;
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
        if (!currentLoginInProgress || !isCurrent()) break;
        try {
          final sess = await _rpc('GetLoginSession');
          if (!currentLoginInProgress || !isCurrent()) break;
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
            currentLoginUrl = finalUrl;
            _notify({ChangeSlice.server});
            break;
          }
        } catch (e) {
          _reportCaught('LOGIN', e, null, 'DEBUG');
        }
      }
    } catch (e) {
      if (!isCurrent()) return;
      currentLoginInProgress = false;
      _session.lastError = e.toString();
      _notify({ChangeSlice.server});
    }
  }

  Future<void> reopenLoginUrl() async {
    final url = currentLoginUrl;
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
    currentLoginInProgress = false;
    currentLoginUrl = null;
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
        !currentAuthStatus.hasValidAuth) {
      await _removeAccount(active.id, returnTo: returnTo);
    }
  }

  Future<void> submitAuthCode(String code) async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await _rpc('SubmitLoginAuthCode', {'authCode': code.trim()});
      if (_session.disposed || context != _session.serverContext) return;
      await _callRefreshAuthAndProfile();
      if (_session.disposed || context != _session.serverContext) return;
      await _callRefreshModels();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> logout() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      await _rpc('AuthLogout');
      if (_session.disposed || context != _session.serverContext) return;
      _quota.forgetActiveQuota();
      currentAuthStatus = const AuthStatus();
      _notify({ChangeSlice.server});
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  bool _applyModelConfigData(Map<String, dynamic> payload) {
    final list = payload['clientModelConfigs'] as List<dynamic>? ?? const [];
    final parsed = list
        .whereType<Map<String, dynamic>>()
        .map(ModelOption.fromJson)
        .toList();
    if (parsed.isEmpty) return false;
    currentModels = parsed;
    final modes = payload['modelModes'] as List<dynamic>? ?? const [];
    if (modes.isNotEmpty || currentModelModes.isEmpty) {
      currentModelModes = modes
          .whereType<Map<String, dynamic>>()
          .map(ModelModeOption.fromJson)
          .toList();
    }
    return true;
  }

  void _scheduleModelsRetry(int context) {
    const delaysMs = [400, 1000, 2000, 4000];
    if (modelsRetryAttempts >= delaysMs.length) return;
    if (modelsRetryTimer?.isActive ?? false) return;
    final delay = Duration(milliseconds: delaysMs[modelsRetryAttempts++]);
    modelsRetryTimer = Timer(delay, () {
      modelsRetryTimer = null;
      if (_session.disposed ||
          context != _session.serverContext ||
          !_session.serverStatus.isRunning) {
        return;
      }
      if (currentModels.isNotEmpty) return;
      unawaited(_callRefreshModels());
    });
  }

  Future<void> refreshModels() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    var loaded = false;
    try {
      final resp = await _rpc('GetCascadeModelConfigData');
      if (_session.disposed || context != _session.serverContext) return;
      loaded = _applyModelConfigData(resp);
      if (loaded) _notify({ChangeSlice.settings});
    } catch (_) {
      if (_session.disposed || context != _session.serverContext) return;
      try {
        final fallback = await _rpc('GetCascadeModelConfigs');
        if (_session.disposed || context != _session.serverContext) return;
        loaded = _applyModelConfigData(fallback);
        if (loaded) _notify({ChangeSlice.settings});
      } catch (e) {
        _reportCaught('MODELS', e);
      }
    }

    if (!loaded && !_session.disposed && context == _session.serverContext) {
      try {
        final userResp = await _rpc('GetUserStatus');
        if (_session.disposed || context != _session.serverContext) return;
        final us = userResp['userStatus'] as Map<String, dynamic>?;
        final embedded = us?['cascadeModelConfigData'];
        if (embedded is Map<String, dynamic>) {
          loaded = _applyModelConfigData(embedded);
          if (loaded) _notify({ChangeSlice.settings});
        }
      } catch (e) {
        _reportCaught('MODELS', e);
      }
    }

    if (_session.disposed || context != _session.serverContext) return;
    if (loaded || currentModels.isNotEmpty) {
      modelsRetryTimer?.cancel();
      modelsRetryTimer = null;
      modelsRetryAttempts = 0;
    } else if (_session.serverStatus.isRunning &&
        currentAuthStatus.failureSummary == null) {
      _scheduleModelsRetry(context);
    }
  }
}
