import 'dart:async';
import 'dart:collection';

import '../account_harness.dart';
import '../agy_ffi.dart';
import '../models.dart';
import '../session.dart';

class WorkerPool {
  WorkerPool({
    required this._readPrimaryProfileId,
    required this._session,
    required this._clearPendingRpcs,
    required this._scheduleQuotaRefreshTimer,
    required this._cancelWorkerQuota,
    required this._readAccounts,
    required this._readCanScheduleQuotaAutoRefresh,
    required this._cancelQuotaRefreshTimer,
    required this._readActiveAccount,
    required this._callPoolWorkerStatusFor,
    required this._startServer,
    required this._backend,
    required this._reportCaught,
    required this.harness,
    required this._closeCustomStreamsForProfile,
    this._acquireBackendLease,
    this._releaseWorkerBackendLease,
  });

  final String Function() _readPrimaryProfileId;
  final ServerSession _session;
  final void Function(String, {String? workerId}) _clearPendingRpcs;
  final void Function({bool reset}) _scheduleQuotaRefreshTimer;
  final void Function(String) _cancelWorkerQuota;
  final List<AccountProfile> Function() _readAccounts;
  final bool Function() _readCanScheduleQuotaAutoRefresh;
  final void Function() _cancelQuotaRefreshTimer;
  final AccountProfile Function() _readActiveAccount;
  final ServerStatus Function(String) _callPoolWorkerStatusFor;
  final void Function({String? binaryPath}) _startServer;
  final AgyCoreBackend _backend;
  final ReportCaught _reportCaught;
  final AccountHarnessOrchestrator harness;
  final void Function(String? profileId, String reason)
  _closeCustomStreamsForProfile;
  final bool Function(String? binaryPath, {String? workerId})?
  _acquireBackendLease;
  final void Function(String profileId)? _releaseWorkerBackendLease;

  bool acquireBackendLease(String? binaryPath, {String? workerId}) =>
      _acquireBackendLease?.call(binaryPath, workerId: workerId) ?? true;
  final Set<String> quotaProbeWorkers = <String>{};
  final Map<String, Completer<ServerStatus>> poolWorkerReadyWaiters = {};
  final Map<String, ({ServerStatus status, String? email})> poolWorkers = {};

  Map<String, ServerStatus> get poolWorkerStatuses => Map.unmodifiable(
    poolWorkers.map((id, worker) => MapEntry(id, worker.status)),
  );

  ServerStatus poolWorkerStatusFor(String profileId) {
    final trimmed = profileId.trim();
    if (trimmed.isEmpty || trimmed == _readPrimaryProfileId()) {
      return _session.serverStatus;
    }
    return poolWorkers[trimmed]?.status ?? const ServerStatus();
  }

  bool isQuotaProbeWorker(String profileId) =>
      quotaProbeWorkers.contains(profileId.trim());

  void removePoolWorker(String id) {
    quotaProbeWorkers.remove(id);
    final waiter = poolWorkerReadyWaiters.remove(id);
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(const ServerStatus(state: 'stopped'));
    }
    if (poolWorkers.remove(id) != null && id != _session.serverProfileId) {
      _cancelWorkerQuota(id);
    }
    _clearPendingRpcs('Worker stopped', workerId: id);
    _releaseWorkerBackendLease?.call(id);
    _scheduleQuotaRefreshTimer();
  }

  void updatePoolWorker(
    String id,
    ServerStatus status, {
    bool isProbe = false,
  }) {
    if (status.state == 'stopped') {
      removePoolWorker(id);
      return;
    }
    // A profile may be signed in with a different email in another window.
    // Keep the worker bound to the identity it was started with.
    final previous = poolWorkers[id];
    final sameSession =
        previous != null &&
        (previous.status.isStarting ||
            previous.status.sameRunningProcess(status));
    if (!sameSession && previous != null) {
      if (id != _readPrimaryProfileId()) {
        _closeCustomStreamsForProfile(id, 'Server restarted');
      }
      removePoolWorker(id);
      if (isProbe) quotaProbeWorkers.add(id);
    }
    final email = sameSession
        ? previous.email
        : _readAccounts()
              .where((account) => account.id == id)
              .firstOrNull
              ?.email;
    poolWorkers[id] = (status: status, email: email);
    if (!status.isStarting) {
      final waiter = poolWorkerReadyWaiters.remove(id);
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete(status);
      }
    }
    if (status.isRunning && !quotaProbeWorkers.contains(id)) {
      _scheduleQuotaRefreshTimer();
    } else if (!_readCanScheduleQuotaAutoRefresh()) {
      _cancelQuotaRefreshTimer();
    }
  }

  ServerStatus startPoolWorker(String profileId) {
    if (_session.disposed) return const ServerStatus(state: 'stopped');
    final trimmed = profileId.trim();
    if (trimmed.isEmpty) {
      return const ServerStatus(state: 'error', lastError: 'Empty profileId');
    }
    if (!_readAccounts().any((account) => account.id == trimmed)) {
      return const ServerStatus(
        state: 'error',
        lastError: 'Account profile is unavailable',
      );
    }
    if (_session.switchingProfile && trimmed == _readActiveAccount().id) {
      return _callPoolWorkerStatusFor(trimmed);
    }
    if (trimmed == _readPrimaryProfileId()) {
      if (!_session.serverStatus.isRunning &&
          !_session.serverStatus.isStarting) {
        _startServer();
      }
      return _session.serverStatus;
    }
    // Replace any sidecar-less ephemeral quota probe with a full worker so
    // Cluster runs get sidecars and the probe's finally block cannot stop it.
    if (quotaProbeWorkers.remove(trimmed)) {
      try {
        _backend.poolStopWorker(trimmed);
      } catch (e) {
        _reportCaught('POOL_PROMOTE_PROBE', e);
      }
      removePoolWorker(trimmed);
    }
    final effectiveBinary =
        _session.settings.languageServerPath ?? _session.discoveredBinaryPath;
    if (!acquireBackendLease(effectiveBinary, workerId: trimmed)) {
      return ServerStatus(
        state: 'error',
        lastError:
            _session.lastError ??
            'Backend binary is currently locked by another window.',
      );
    }
    final status = _backend.poolStartWorkerAsync(
      profileId: trimmed,
      binaryPath: _session.settings.languageServerPath,
      appDataDir: 'antigravity',
      isolated: trimmed != 'default',
    );
    updatePoolWorker(trimmed, status);
    harness.onWorkerStatusChanged();
    return status;
  }

  void stopPoolWorker(String profileId) {
    final trimmed = profileId.trim();
    if (_session.disposed ||
        trimmed.isEmpty ||
        trimmed == _readPrimaryProfileId()) {
      return;
    }
    _backend.poolStopWorker(trimmed);
    removePoolWorker(trimmed);
    _closeCustomStreamsForProfile(trimmed, 'Server stopped');
    harness.onWorkerStatusChanged();
  }

  void stopAllPoolWorkers() {
    if (_session.disposed) return;
    _backend.poolStopAll();
    final primary = _readPrimaryProfileId();
    for (final id in poolWorkers.keys.toList()) {
      removePoolWorker(id);
      if (id != primary) {
        _closeCustomStreamsForProfile(id, 'Server stopped');
      }
    }
    harness.onWorkerStatusChanged();
  }

  void dispose() {
    quotaProbeWorkers.clear();
    for (final waiter in poolWorkerReadyWaiters.values) {
      if (!waiter.isCompleted) {
        waiter.complete(const ServerStatus(state: 'stopped'));
      }
    }
    poolWorkerReadyWaiters.clear();
  }
}
