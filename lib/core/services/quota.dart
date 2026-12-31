import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../account_harness.dart';
import '../agy_ffi.dart';
import '../cluster/workers.dart';
import '../models.dart';
import '../session.dart';
import 'quota_usage_history.dart';

export 'quota_usage_history.dart';

typedef QuotaKey = ({String id, String email});

class QuotaService {
  QuotaService({
    required this._session,
    required this._quotaNow,
    required this._workers,
    required this._readInTray,
    required this._quotaRefreshInterval,
    required this._backend,
    required this._readLoginInProgress,
    required this.harness,
    required this._poolRpc,
    required this._readActiveAccount,
    required this._readAccounts,
    required this._notify,
    required this._reportCaught,
    required this._poolWorkerStatusFor,
    required this._readAuthStatus,
    required this._readPrimaryProfileId,
    required this._scheduleNextPoll,
    required this._callQuotaForAccount,
    this._resolveCacheFile,
    this._readSharedQuotaSubscription,
    this._readHasActiveLocalRun,
  });

  final ServerSession _session;
  final DateTime Function() _quotaNow;
  final WorkerPool _workers;
  final bool Function() _readInTray;
  final Duration _quotaRefreshInterval;
  final AgyCoreBackend _backend;
  final bool Function() _readLoginInProgress;
  final AccountHarnessOrchestrator harness;
  final Future<Map<String, dynamic>> Function(
    String,
    String, [
    Map<String, dynamic>,
    String,
    Duration,
  ])
  _poolRpc;
  final AccountProfile Function() _readActiveAccount;
  final List<AccountProfile> Function() _readAccounts;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final ServerStatus Function(String) _poolWorkerStatusFor;
  final AuthStatus Function() _readAuthStatus;
  final String Function() _readPrimaryProfileId;
  final void Function({bool onlyIfFaster}) _scheduleNextPoll;
  final AccountQuotaSnapshot? Function(AccountProfile) _callQuotaForAccount;
  final File? Function()? _resolveCacheFile;
  final bool Function(String profileId)? _readSharedQuotaSubscription;
  final bool Function(String profileId)? _readHasActiveLocalRun;

  static const Duration _localActivityGraceWindow = Duration(seconds: 90);

  static const int _quotaProbeConcurrency = 2;
  static int _atomicWriteSeq = 0;
  static const Duration _quotaProbeStartTimeout = Duration(seconds: 25);
  static const int _cacheSchemaVersion = 1;
  static const int _maxCacheFileBytes = 1024 * 1024;
  static const Duration _failedAutoProbeCooldown = Duration(minutes: 5);
  static const Duration _persistDebounce = Duration(milliseconds: 250);

  Timer? _quotaRefreshTimer;
  Timer? _persistTimer;
  bool _persistPending = false;

  DateTime? _lastQuotaRefreshAt;

  int _activeQuotaRefreshCount = 0;

  Future<void>? _activeSleepingProbe;

  Map<String, dynamic> _quotaRaw = const {};
  List<QuotaSummaryGroup> _quotaGroups = const [];

  final Map<QuotaKey, ({AccountQuotaSnapshot snapshot, bool retry})>
  _accountQuotas = {};

  final Set<QuotaKey> _dirtyAccounts = {};
  final Map<QuotaKey, DateTime> _lastLocalActivityAt = {};
  final Map<QuotaKey, DateTime> _failedAutoProbeAt = {};

  final Map<QuotaKey, ({Object token, bool forced})> _quotaRequests = {};
  final QuotaUsageHistory _usageHistory = QuotaUsageHistory();

  Map<String, dynamic> get quotaRaw => _quotaRaw;
  List<QuotaSummaryGroup> get quotaGroups => _quotaGroups;
  QuotaUsageHistory get usageHistory => _usageHistory;
  DateTime? get lastQuotaRefreshAt => _lastQuotaRefreshAt;
  DateTime get currentQuotaTime => _quotaNow();

  bool get _hasPersistedCache => _resolveCacheFile?.call() != null;

  bool get refreshingQuota =>
      _quotaRequests.keys.any((key) => key.id == _session.serverProfileId);

  bool get refreshingAccountQuotas =>
      _activeQuotaRefreshCount > 0 || _quotaRequests.isNotEmpty;

  AccountQuotaSnapshot? quotaForAccount(AccountProfile account) =>
      _accountQuotas[(id: account.id, email: account.email)]?.snapshot;

  void markAccountQuotaDirty(AccountProfile account) {
    final key = (id: account.id, email: account.email);
    _failedAutoProbeAt.remove(key);
    _lastLocalActivityAt[key] = _quotaNow();
    if (_dirtyAccounts.add(key)) {
      _schedulePersistQuotas();
    }
  }

  void markAccountQuotaDirtyById(String profileId) {
    final trimmed = profileId.trim();
    if (trimmed.isEmpty) return;
    final account = _readAccounts()
        .where((a) => a.id == trimmed)
        .firstOrNull;
    if (account != null) {
      markAccountQuotaDirty(account);
    }
  }

  void loadPersistedQuotas() {
    final file = _resolveCacheFile?.call();
    if (file == null) return;
    try {
      if (!file.existsSync()) return;
      if (file.lengthSync() > _maxCacheFileBytes) return;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, dynamic> ||
          decoded['version'] != _cacheSchemaVersion) {
        return;
      }
      final entries = decoded['accounts'];
      if (entries is! List) return;
      final validProfiles = {
        for (final a in _readAccounts()) (id: a.id, email: a.email),
      };
      final now = _quotaNow();
      DateTime? latestFetched;
      for (final rawEntry in entries) {
        if (rawEntry is! Map<String, dynamic>) continue;
        final id = rawEntry['id']?.toString() ?? '';
        final email = rawEntry['email']?.toString() ?? '';
        final key = (id: id, email: email);
        if (!validProfiles.contains(key)) continue;
        final snapshot = AccountQuotaSnapshot.tryFromCacheJson(rawEntry);
        if (snapshot == null) continue;
        final existing = _accountQuotas[key];
        if (existing != null &&
            !snapshot.fetchedAt.isAfter(existing.snapshot.fetchedAt)) {
          continue;
        }
        _accountQuotas[key] = (snapshot: snapshot, retry: false);
        if (rawEntry['dirty'] == true) {
          _dirtyAccounts.add(key);
        }
        if (!snapshot.fetchedAt.isAfter(now) &&
            (latestFetched == null || snapshot.fetchedAt.isAfter(latestFetched))) {
          latestFetched = snapshot.fetchedAt;
        }
      }
      if (latestFetched != null &&
          (_lastQuotaRefreshAt == null ||
              latestFetched.isAfter(_lastQuotaRefreshAt!))) {
        _lastQuotaRefreshAt = latestFetched;
      }
      final active = _readActiveAccount();
      final activeSnapshot = _accountQuotas[(id: active.id, email: active.email)]
          ?.snapshot;
      if (activeSnapshot != null && _quotaGroups.isEmpty) {
        _quotaGroups = activeSnapshot.currentGroups(now);
      }
      final rawHistory = decoded['usageHistory'];
      if (rawHistory is List) {
        _usageHistory.loadFromJsonList(rawHistory, now);
        _usageHistory.retainProfiles(validProfiles);
      }
    } catch (e) {
      _reportCaught('QUOTA_CACHE_LOAD', e, null, 'DEBUG');
    }
  }

  void _schedulePersistQuotas() {
    if (_session.disposed || !_hasPersistedCache) return;
    _persistPending = true;
    _persistTimer?.cancel();
    _persistTimer = Timer(_persistDebounce, () {
      _persistTimer = null;
      if (!_persistPending) return;
      _persistPending = false;
      _writeCacheFileSync();
    });
  }

  void flushPersistedQuotasSync() {
    _persistTimer?.cancel();
    _persistTimer = null;
    if (!_persistPending) return;
    _persistPending = false;
    _writeCacheFileSync();
  }

  void _writeCacheFileSync() {
    final file = _resolveCacheFile?.call();
    if (file == null) return;
    try {
      final payload = jsonEncode({
        'version': _cacheSchemaVersion,
        'accounts': [
          for (final entry in _accountQuotas.entries)
            {
              'id': entry.key.id,
              'email': entry.key.email,
              if (_dirtyAccounts.contains(entry.key)) 'dirty': true,
              ...entry.value.snapshot.toJson(),
            },
        ],
        if (!_usageHistory.isEmpty) 'usageHistory': _usageHistory.toJsonList(),
      });
      final parent = file.parent;
      if (!parent.existsSync()) {
        parent.createSync(recursive: true);
      }
      final tmp = File('${file.path}.tmp.${pid}_${++_atomicWriteSeq}');
      try {
        tmp.writeAsStringSync(payload, flush: true);
        tmp.renameSync(file.path);
      } catch (_) {
        file.writeAsStringSync(payload, flush: true);
      } finally {
        try {
          if (tmp.existsSync()) tmp.deleteSync();
        } catch (cleanupError) {
          _reportCaught('QUOTA_CACHE_TMP_CLEANUP', cleanupError, null, 'DEBUG');
        }
      }
    } catch (e) {
      _reportCaught('QUOTA_CACHE_SAVE', e, null, 'DEBUG');
    }
  }

  AccountQuotaSnapshot? _cacheQuota(QuotaKey key, Map<String, dynamic> raw) {
    final snapshot = AccountQuotaSnapshot.fromJson(raw, fetchedAt: _quotaNow());
    if (!snapshot.groups.any((g) => g.buckets.isNotEmpty)) {
      // An empty reply should neither erase a balance nor delay the next read.
      final previous = _accountQuotas[key];
      if (previous != null) {
        _accountQuotas[key] = (snapshot: previous.snapshot, retry: true);
      }
      return null;
    }
    final previousSnapshot = _accountQuotas[key]?.snapshot;
    final sharedSub = _readSharedQuotaSubscription?.call(key.id) ?? false;
    final activeNow = _readHasActiveLocalRun?.call(key.id) ?? false;
    if (activeNow) {
      _lastLocalActivityAt[key] = snapshot.fetchedAt;
    }
    final lastAct = _lastLocalActivityAt[key];
    final hadLocalActivity =
        _dirtyAccounts.contains(key) ||
        activeNow ||
        (lastAct != null &&
            previousSnapshot != null &&
            !lastAct.isBefore(
              previousSnapshot.fetchedAt.subtract(_localActivityGraceWindow),
            ));
    _accountQuotas[key] = (snapshot: snapshot, retry: false);
    _usageHistory.recordTransition(
      accountId: key.id,
      accountEmail: key.email,
      previous: previousSnapshot,
      current: snapshot,
      sharedSubscription: sharedSub,
      hadLocalActivity: hadLocalActivity,
    );
    _dirtyAccounts.remove(key);
    _failedAutoProbeAt.remove(key);
    _lastQuotaRefreshAt = snapshot.fetchedAt;
    _schedulePersistQuotas();
    return snapshot;
  }

  bool get _hasNonProbeRunningPoolWorker => _workers.poolWorkers.entries.any(
    (entry) =>
        entry.value.status.isRunning &&
        !_workers.quotaProbeWorkers.contains(entry.key),
  );

  bool get canScheduleQuotaAutoRefresh =>
      !_session.disposed &&
      !_readInTray() &&
      _quotaRefreshInterval > Duration.zero &&
      (_session.serverStatus.isRunning || _hasNonProbeRunningPoolWorker);

  bool get _canProbeSleepingAccounts =>
      !_session.disposed &&
      _backend.isNativeLoaded &&
      !_session.switchingProfile &&
      !_readLoginInProgress() &&
      !harness.isRunning &&
      !_readInTray();

  void cancelQuotaRefreshTimer() {
    _quotaRefreshTimer?.cancel();
    _quotaRefreshTimer = null;
  }

  void resumeAutoRefresh() {
    final lastQuota = _lastQuotaRefreshAt;
    if (canScheduleQuotaAutoRefresh &&
        !_quotaAutoRefreshBlocked &&
        lastQuota != null &&
        _quotaNow().difference(lastQuota) >= _quotaRefreshInterval) {
      unawaited(
        _refreshAccountQuotas(
          force: true,
          probeSleeping: true,
          smartSleeping: true,
        ),
      );
    } else {
      scheduleQuotaRefreshTimer();
    }
  }

  void scheduleQuotaRefreshTimer({bool reset = false}) {
    if (!canScheduleQuotaAutoRefresh) {
      cancelQuotaRefreshTimer();
      return;
    }
    if (!reset && _quotaRefreshTimer?.isActive == true) return;
    cancelQuotaRefreshTimer();
    _quotaRefreshTimer = Timer(_quotaRefreshInterval, _onQuotaRefreshTimer);
  }

  bool get _quotaAutoRefreshBlocked =>
      _session.switchingProfile ||
      _readLoginInProgress() ||
      harness.isRunning ||
      _activeQuotaRefreshCount > 0 ||
      _activeSleepingProbe != null;

  void _onQuotaRefreshTimer() {
    _quotaRefreshTimer = null;
    if (!canScheduleQuotaAutoRefresh) return;
    if (_quotaAutoRefreshBlocked) {
      scheduleQuotaRefreshTimer(reset: true);
      return;
    }
    unawaited(
      _refreshAccountQuotas(
        force: true,
        probeSleeping: true,
        smartSleeping: true,
      ),
    );
  }

  /// Reuse the cluster's existing read even if the worker goes to sleep before
  /// the account menu opens. Preflight still gets the original RPC response.
  Future<Map<String, dynamic>> readPreflightQuota(String id) async {
    final worker = _workers.poolWorkers[id];
    final started = _quotaNow();
    final raw = await _poolRpc(
      id,
      'RetrieveUserQuotaSummary',
      const {},
      kLanguageServerService,
      const Duration(seconds: 6),
    );
    final email = worker?.email;
    final current = _workers.poolWorkers[id];
    if (_session.disposed ||
        worker == null ||
        email == null ||
        current?.email != email ||
        !worker.status.sameRunningProcess(current?.status) ||
        id == _readActiveAccount().id) {
      return raw;
    }

    final key = (id: id, email: email);
    if (!_quotaRequests.containsKey(key) &&
        !(_accountQuotas[key]?.snapshot.fetchedAt.isAfter(started) ?? false) &&
        _readAccounts().any((a) => a.id == id && a.email == email)) {
      try {
        if (_cacheQuota(key, raw) != null) _notify({ChangeSlice.server});
      } catch (e) {
        _reportCaught('QUOTA', e);
      }
    }
    return raw;
  }

  bool _sleepingAccountNeedsProbe(
    AccountProfile account,
    DateTime now, {
    required bool includeIntervalFallback,
  }) {
    final key = (id: account.id, email: account.email);
    final failedAt = _failedAutoProbeAt[key];
    if (failedAt != null &&
        now.difference(failedAt) < _failedAutoProbeCooldown) {
      return false;
    }
    final cached = _accountQuotas[key];
    if (cached == null || cached.retry) return true;
    if (_dirtyAccounts.contains(key)) return true;
    final snapshot = cached.snapshot;
    if (snapshot.hasExpiredBucket(now)) return true;
    if (includeIntervalFallback &&
        snapshot.hasUnfilledBucketWithoutReset &&
        now.difference(snapshot.fetchedAt) >= _quotaRefreshInterval) {
      return true;
    }
    return false;
  }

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
  }) => _refreshAccountQuotas(
    force: force,
    probeSleeping: probeSleeping,
    smartSleeping: false,
  );

  Future<void> _refreshAccountQuotas({
    required bool force,
    required bool probeSleeping,
    required bool smartSleeping,
  }) async {
    if (_session.disposed) return;

    // A primary restart can discard a worker's queued "running" event.
    // Reconcile only workers that we already know are starting.
    if (_workers.poolWorkers.values.any((worker) => worker.status.isStarting)) {
      try {
        final statuses = _backend.poolStatuses();
        final activeId = _readActiveAccount().id;
        var changed = false;
        for (final entry in statuses.entries) {
          if (entry.key == activeId ||
              entry.value.isStarting ||
              _workers.poolWorkers[entry.key]?.status.isStarting != true) {
            continue;
          }
          _workers.updatePoolWorker(entry.key, entry.value);
          changed = true;
        }
        if (changed) harness.onWorkerStatusChanged();
      } catch (e) {
        _reportCaught('QUOTA_WORKER_STATUS', e);
      }
    }

    final now = _quotaNow();
    bool needsRunningUpdate(AccountProfile account) {
      if (force) return true;
      final key = (id: account.id, email: account.email);
      final cached = _accountQuotas[key];
      if (cached == null || cached.retry) return true;
      if (_dirtyAccounts.contains(key)) return true;
      final snapshot = cached.snapshot;
      if (now.difference(snapshot.fetchedAt) >= const Duration(minutes: 1)) {
        return true;
      }
      return snapshot.hasExpiredBucket(now);
    }

    final allAccounts = _readAccounts();
    final runningTargets = [
      for (final account in allAccounts)
        if (needsRunningUpdate(account)) account,
    ];
    final autoProbeChangedSleeping =
        !probeSleeping && !force && _hasPersistedCache;
    final canProbeSleeping =
        (probeSleeping || autoProbeChangedSleeping) &&
        _canProbeSleepingAccounts;
    final forceAllSleeping = probeSleeping && force && !smartSleeping;
    if (forceAllSleeping) {
      _failedAutoProbeAt.clear();
    }
    final hasRunningTargets = runningTargets.any((account) {
      final id = account.id;
      final active = id == _readActiveAccount().id;
      final server = _poolWorkerStatusFor(id);
      if (!server.isRunning) return false;
      if (active) {
        return _session.serverProfileId == id &&
            _readAuthStatus().hasValidAuth &&
            (_readAuthStatus().userEmail.isEmpty ||
                _readAuthStatus().userEmail == account.email);
      }
      return _workers.poolWorkers[id]?.email == account.email;
    });
    final sleepingTargets = canProbeSleeping
        ? allAccounts
              .where(
                (account) =>
                    _isEligibleForSleepingProbe(account) &&
                    (forceAllSleeping ||
                        _sleepingAccountNeedsProbe(
                          account,
                          now,
                          includeIntervalFallback: smartSleeping,
                        )),
              )
              .toList()
        : const <AccountProfile>[];
    final hasWork =
        hasRunningTargets ||
        sleepingTargets.isNotEmpty ||
        (canProbeSleeping && _activeSleepingProbe != null);

    if (!hasWork) {
      if (force || probeSleeping) {
        _lastQuotaRefreshAt = _quotaNow();
        scheduleQuotaRefreshTimer(reset: true);
      } else {
        scheduleQuotaRefreshTimer();
      }
      return;
    }

    _activeQuotaRefreshCount++;
    if (_activeQuotaRefreshCount == 1) _notify({ChangeSlice.server});
    try {
      final runningWork = Future.wait([
        for (final account in runningTargets)
          fetchAccountQuota(account, forceRefresh: true),
      ]);
      final probeWork = canProbeSleeping
          ? _probeSleepingAccounts(
              sleepingTargets,
              isAutoProbe: !forceAllSleeping,
            )
          : Future<void>.value();
      await Future.wait([runningWork, probeWork]);
    } finally {
      _activeQuotaRefreshCount--;
      _lastQuotaRefreshAt = _quotaNow();
      scheduleQuotaRefreshTimer(reset: true);
      if (!_session.disposed && _activeQuotaRefreshCount == 0) {
        _notify({ChangeSlice.server});
      }
    }
  }

  bool _isEligibleForSleepingProbe(AccountProfile account) {
    final id = account.id;
    if (id == _readActiveAccount().id || id == _readPrimaryProfileId()) {
      return false;
    }
    if (id != 'default' && account.email.trim().isEmpty) return false;
    final status = _poolWorkerStatusFor(id);
    return !status.isRunning && !status.isStarting;
  }

  Future<void> _probeSleepingAccounts(
    List<AccountProfile> candidates, {
    required bool isAutoProbe,
  }) {
    final existing = _activeSleepingProbe;
    if (existing != null) return existing;
    if (candidates.isEmpty) return Future<void>.value();
    final future = _runSleepingAccountProbes(
      candidates,
      isAutoProbe: isAutoProbe,
    );
    _activeSleepingProbe = future;
    return future.whenComplete(() {
      if (identical(_activeSleepingProbe, future)) {
        _activeSleepingProbe = null;
      }
    });
  }

  Future<void> _runSleepingAccountProbes(
    List<AccountProfile> candidates, {
    required bool isAutoProbe,
  }) async {
    final queue = Queue<AccountProfile>.from(
      candidates.where(_isEligibleForSleepingProbe),
    );
    if (queue.isEmpty) return;
    final workerCount = min(_quotaProbeConcurrency, queue.length);
    await Future.wait([
      for (var i = 0; i < workerCount; i++)
        () async {
          while (queue.isNotEmpty) {
            if (!_canProbeSleepingAccounts) break;
            final account = queue.removeFirst();
            await _probeSingleSleepingAccount(
              account,
              isAutoProbe: isAutoProbe,
            );
          }
        }(),
    ]);
  }

  Future<void> _probeSingleSleepingAccount(
    AccountProfile account, {
    required bool isAutoProbe,
  }) async {
    final id = account.id;
    final key = (id: id, email: account.email);
    if (!_canProbeSleepingAccounts || !_isEligibleForSleepingProbe(account)) {
      return;
    }
    if (!_readAccounts().any((a) => a.id == id && a.email == account.email)) {
      return;
    }

    final previousFetchedAt = _accountQuotas[key]?.snapshot.fetchedAt;
    if (_workers.poolWorkers.containsKey(id)) _workers.removePoolWorker(id);
    final effectiveBinary =
        _session.settings.languageServerPath ?? _session.discoveredBinaryPath;
    if (!_workers.acquireBackendLease(effectiveBinary)) {
      return;
    }
    _workers.quotaProbeWorkers.add(id);
    try {
      final initial = _backend.poolStartProbeWorkerAsync(
        profileId: id,
        binaryPath: _session.settings.languageServerPath,
        appDataDir: 'antigravity',
        isolated: id != 'default',
      );
      if (_session.disposed) return;
      _workers.updatePoolWorker(id, initial, isProbe: true);
      harness.onWorkerStatusChanged();

      var ready = initial;
      if (initial.isStarting) {
        _scheduleNextPoll(onlyIfFaster: true);
        final previousWaiter = _workers.poolWorkerReadyWaiters.remove(id);
        if (previousWaiter != null && !previousWaiter.isCompleted) {
          previousWaiter.complete(const ServerStatus(state: 'stopped'));
        }
        final waiter = _workers.poolWorkerReadyWaiters[id] =
            Completer<ServerStatus>();
        ready = await waiter.future.timeout(
          _quotaProbeStartTimeout,
          onTimeout: () {
            if (identical(_workers.poolWorkerReadyWaiters[id], waiter)) {
              _workers.poolWorkerReadyWaiters.remove(id);
            }
            return const ServerStatus(
              state: 'error',
              lastError: 'Quota probe worker startup timed out',
            );
          },
        );
      }

      if (_session.disposed ||
          !ready.isRunning ||
          id == _readActiveAccount().id ||
          id == _readPrimaryProfileId() ||
          !_readAccounts().any((a) => a.id == id && a.email == account.email)) {
        return;
      }

      final verified = await _verifyProbeWorkerIdentity(account, ready);
      if (!verified || _session.disposed) return;

      await fetchAccountQuota(
        account,
        forceRefresh: true,
        poolTimeout: const Duration(seconds: 15),
      );
    } catch (e) {
      _reportCaught('QUOTA_PROBE', e);
    } finally {
      final updatedFetchedAt = _accountQuotas[key]?.snapshot.fetchedAt;
      final refreshed =
          updatedFetchedAt != null && updatedFetchedAt != previousFetchedAt;
      if (isAutoProbe && !refreshed && !_session.disposed) {
        _failedAutoProbeAt[key] = _quotaNow();
      }
      if (_workers.quotaProbeWorkers.remove(id) &&
          !_session.disposed &&
          id != _readPrimaryProfileId() &&
          id != _readActiveAccount().id) {
        try {
          _backend.poolStopWorker(id);
        } catch (e) {
          _reportCaught('QUOTA_PROBE_STOP', e);
        }
        _workers.removePoolWorker(id);
        harness.onWorkerStatusChanged();
      }
    }
  }

  Future<bool> _verifyProbeWorkerIdentity(
    AccountProfile account,
    ServerStatus startedServer,
  ) async {
    final id = account.id;
    try {
      final authFuture = _poolRpc(
        id,
        'GetAuthStatus',
        const {},
        kLanguageServerService,
        const Duration(seconds: 8),
      );
      final userFuture =
          _poolRpc(
            id,
            'GetUserStatus',
            const {},
            kLanguageServerService,
            const Duration(seconds: 8),
          ).then<Map<String, dynamic>?>(
            (v) => v,
            onError: (Object e) {
              _reportCaught('QUOTA_PROBE_USER', e, null, 'DEBUG');
              return null;
            },
          );
      final authResp = await authFuture;
      final userResp = await userFuture;
      if (_session.disposed ||
          id == _readActiveAccount().id ||
          id == _readPrimaryProfileId() ||
          !startedServer.sameRunningProcess(_poolWorkerStatusFor(id))) {
        return false;
      }
      final authRaw =
          (authResp['authResult'] as Map<String, dynamic>?) ?? authResp;
      if (authRaw['hasValidAuth'] != true) return false;
      final expectedEmail = account.email.trim().toLowerCase();
      if (expectedEmail.isNotEmpty) {
        final userStatus = userResp?['userStatus'] as Map<String, dynamic>?;
        final resolvedEmail =
            userStatus?['email']?.toString().trim().toLowerCase() ?? '';
        if (resolvedEmail != expectedEmail) return false;
      }
      return true;
    } catch (e) {
      _reportCaught('QUOTA_PROBE_AUTH', e);
      return false;
    }
  }

  Future<void> fetchAccountQuota(
    AccountProfile account, {
    required bool forceRefresh,
    Duration poolTimeout = const Duration(seconds: 6),
  }) async {
    final id = account.id;
    final active = id == _readActiveAccount().id;
    final server = _poolWorkerStatusFor(id);
    final key = (id: id, email: account.email);
    if (!active && _workers.poolWorkers[id]?.email != account.email) return;
    final pending = _quotaRequests[key];
    // An explicit refresh can supersede an older read from the server cache.
    if (!server.isRunning ||
        (pending != null && (!forceRefresh || pending.forced))) {
      return;
    }
    if (active &&
        (_session.serverProfileId != id ||
            !_readAuthStatus().hasValidAuth ||
            (_readAuthStatus().userEmail.isNotEmpty &&
                _readAuthStatus().userEmail != account.email))) {
      return;
    }
    final request = _quotaRequests[key] = (
      token: Object(),
      forced: forceRefresh,
    );
    if (active) _notify({ChangeSlice.server});
    try {
      final quota = await _poolRpc(
        id,
        'RetrieveUserQuotaSummary',
        {if (forceRefresh) 'forceRefresh': true},
        kLanguageServerService,
        active ? const Duration(seconds: 60) : poolTimeout,
      );
      if (_session.disposed || _quotaRequests[key] != request) return;
      final current = _poolWorkerStatusFor(id);
      if (!server.sameRunningProcess(current) ||
          (!active &&
              (_workers.poolWorkers[id]?.email != account.email ||
                  id == _readActiveAccount().id)) ||
          !_readAccounts().any((a) => a.id == id && a.email == account.email)) {
        return;
      }
      final snapshot = _cacheQuota(key, quota);
      if (snapshot != null &&
          active &&
          id == _readActiveAccount().id &&
          _session.serverProfileId == id) {
        _quotaRaw = quota;
        _quotaGroups = snapshot.groups;
      }
    } catch (e) {
      if (_quotaRequests[key] == request) _reportCaught('QUOTA', e);
    } finally {
      if (_quotaRequests[key] == request) {
        _quotaRequests.remove(key);
        _notify({ChangeSlice.server});
      }
    }
  }

  void forgetActiveQuota() {
    final id = _readActiveAccount().id;
    _quotaRequests.removeWhere((key, _) => key.id == id);
    final removedQuota = _accountQuotas.keys.any((key) => key.id == id);
    final removedDirty = _dirtyAccounts.any((key) => key.id == id);
    _accountQuotas.removeWhere((key, _) => key.id == id);
    _dirtyAccounts.removeWhere((key) => key.id == id);
    _failedAutoProbeAt.removeWhere((key, _) => key.id == id);
    final removedHistory = _usageHistory.removeAccount(id);
    _quotaRaw = const {};
    _quotaGroups = const [];
    if (removedQuota || removedDirty || removedHistory) {
      _schedulePersistQuotas();
    }
  }

  void syncQuotaProfiles(AccountProfile previous) {
    var pruned = false;
    final profiles = {
      for (final a in _readAccounts()) (id: a.id, email: a.email),
    };
    if (_accountQuotas.isNotEmpty ||
        _quotaRequests.isNotEmpty ||
        _dirtyAccounts.isNotEmpty ||
        _failedAutoProbeAt.isNotEmpty) {
      final beforeQuotas = _accountQuotas.length;
      final beforeDirty = _dirtyAccounts.length;
      _accountQuotas.removeWhere((key, _) => !profiles.contains(key));
      _dirtyAccounts.removeWhere((key) => !profiles.contains(key));
      _failedAutoProbeAt.removeWhere((key, _) => !profiles.contains(key));
      _quotaRequests.removeWhere((key, _) => !profiles.contains(key));
      pruned =
          _accountQuotas.length != beforeQuotas ||
          _dirtyAccounts.length != beforeDirty;
    }
    if (!_usageHistory.isEmpty && _usageHistory.retainProfiles(profiles)) {
      pruned = true;
    }
    if (pruned) _schedulePersistQuotas();
    final active = _readActiveAccount();
    if (previous.id != active.id || previous.email != active.email) {
      _quotaRaw = const {};
      _quotaGroups =
          _callQuotaForAccount(active)?.currentGroups(_quotaNow()) ?? const [];
    }
  }

  void cancelWorkerQuota(String id) {
    _quotaRequests.removeWhere((key, _) => key.id == id);
  }
}
