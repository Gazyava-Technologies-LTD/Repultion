import 'dart:async';

import 'package:path/path.dart' as p;

import '../agy_ffi.dart';
import '../cluster/workers.dart';
import '../models.dart';
import '../services/desktop.dart';
import '../services/quota.dart';
import '../services/stream.dart';
import '../session.dart';
import '../updates/backend.dart';
import 'account.dart';
import 'terminal.dart';
import 'workspace.dart';

class ServerController {
  ServerController({
    required this._session,
    required this._readActiveAccount,
    required this._backend,
    required this._workers,
    required this._advanceServerContext,
    required this._streams,
    required this._updates,
    required this._account,
    required this._clearTransientRunState,
    required this._clearPendingRpcs,
    required this._terminal,
    required this._scheduleNextPoll,
    required this._notify,
    required this._logDiag,
    required this._recordBreadcrumb,
    required this._workspace,
    required this._readActiveBackendBinaryPath,
    required this._desktop,
    required this._quota,
    required this._bootstrapAfterConnect,
  });

  final ServerSession _session;
  final AccountProfile Function() _readActiveAccount;
  final AgyCoreBackend _backend;
  final WorkerPool _workers;
  final void Function() _advanceServerContext;
  final StreamSubscriptions _streams;
  final BackendUpdates _updates;
  final AccountController _account;
  final void Function() _clearTransientRunState;
  final void Function(String, {String? workerId}) _clearPendingRpcs;
  final TerminalController _terminal;
  final void Function({bool onlyIfFaster}) _scheduleNextPoll;
  final NotifyChanges _notify;
  final void Function(String, String, String) _logDiag;
  final void Function(String) _recordBreadcrumb;
  final WorkspaceController _workspace;
  final String? Function() _readActiveBackendBinaryPath;
  final DesktopService _desktop;
  final QuotaService _quota;
  final Future<void> Function() _bootstrapAfterConnect;

  void startServer({String? binaryPath}) {
    if (_session.disposed || _session.switchingProfile) return;
    startProfileServer(binaryPath: binaryPath);
  }

  void startProfileServer({String? binaryPath, int? profileSwitchRequest}) {
    _session.lastError = null;
    final slices = {ChangeSlice.server};
    final active = _readActiveAccount();
    try {
      _backend.startServerAsync(
        binaryPath: binaryPath ?? _session.settings.languageServerPath,
        appDataDir: 'antigravity',
        profileId: active.id,
        isolated: active.isolated,
      );
      // The native service retires the worker when it becomes the primary.
      _workers.removePoolWorker(active.id);
      _advanceServerContext();
      _streams.clearWatches();
      _account.invalidateLogin();
      _updates.invalidateBackendUpdateCheck();
      _session.startingProfileId = active.id;
      _session.serverProfileId = null;
      if (profileSwitchRequest == _account.profileSwitchRequest) {
        _session.switchingProfile = false;
      }
      _clearTransientRunState();
      _clearPendingRpcs('Server restarted');
      _terminal.resetTerminals();
      slices.addAll({
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
        ChangeSlice.terminal,
        ChangeSlice.extensions,
      });
      applyServerStatus(_backend.getServerStatus(), slices);
      _scheduleNextPoll();
    } catch (e) {
      _updates.switchingBackendPath = null;
      _session.lastError = e.toString();
    }
    _notify(slices);
  }

  void stopServer() {
    if (_session.disposed) return;
    final slices = {ChangeSlice.server};
    try {
      final status = _backend.stopServerAsync();
      _advanceServerContext();
      _streams.clearWatches();
      _account.invalidateLogin();
      _updates.invalidateBackendUpdateCheck();
      _session.startingProfileId = null;
      _session.serverProfileId = null;
      _clearTransientRunState();
      _terminal.resetTerminals();
      _clearPendingRpcs('Server stopped');
      slices.addAll({
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
        ChangeSlice.terminal,
        ChangeSlice.extensions,
      });
      applyServerStatus(status, slices);
      _scheduleNextPoll();
    } catch (e) {
      _session.lastError = e.toString();
    }
    _notify(slices);
  }

  void applyServerStatus(ServerStatus status, Set<ChangeSlice> slices) {
    if (status.state != _session.serverStatus.state ||
        status.port != _session.serverStatus.port ||
        status.lastError != _session.serverStatus.lastError) {
      _logDiag(
        status.state == 'error' ? 'ERROR' : 'INFO',
        'UI_SERVER',
        'state=${status.state} port=${status.port} pid=${status.pid} err=${status.lastError ?? ""}',
      );
      _recordBreadcrumb('server:${status.state}');
    }
    slices.add(ChangeSlice.server);
    final previous = _session.serverStatus;
    final serverChanged =
        previous.isRunning &&
        (!status.isRunning ||
            previous.pid != status.pid ||
            previous.port != status.port);
    final startupFailed = !status.isRunning && previous.isStarting;
    if (serverChanged || startupFailed) {
      _advanceServerContext();
      _account.invalidateLogin();
      _streams.clearWatches();
      _terminal.resetTerminals();
      _workspace.resetWorkspaceWatch();
      _clearTransientRunState();
      slices.addAll({
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
        ChangeSlice.terminal,
        ChangeSlice.extensions,
      });
      _clearPendingRpcs(
        status.lastError?.isNotEmpty == true
            ? status.lastError!
            : (status.isRunning ? 'Server restarted' : 'Server stopped'),
      );
    } else if (!status.isRunning) {
      _clearTransientRunState();
      slices.addAll({
        ChangeSlice.mainConversation,
        ChangeSlice.splitConversation,
        ChangeSlice.sidebar,
        ChangeSlice.workspace,
      });
    }
    final newlyRunning =
        status.isRunning &&
        (!previous.isRunning ||
            serverChanged ||
            _session.serverProfileId == null ||
            previous.binaryPath != status.binaryPath);
    _session.serverStatus = status;
    if (status.isRunning) {
      _session.serverProfileId =
          _session.startingProfileId ?? _session.serverProfileId;
      _session.startingProfileId = null;
    } else {
      _session.serverProfileId = null;
      if (!status.isStarting) _session.startingProfileId = null;
    }
    if (status.lastError?.isNotEmpty == true) {
      _session.lastError = status.lastError;
    }
    if (!status.isStarting &&
        (_updates.switchingBackendPath != null ||
            previous.binaryPath != status.binaryPath ||
            previous.state != status.state)) {
      _updates.invalidateBackendUpdateCheck();
      _updates.refreshLocalBackendsState();
    }
    if (!status.isStarting && _updates.switchingBackendPath != null) {
      final requested = _updates.switchingBackendPath!;
      _updates.switchingBackendPath = null;
      final path = _readActiveBackendBinaryPath();
      if (status.isRunning &&
          path != null &&
          p.equals(p.absolute(requested), p.absolute(path))) {
        _updates.backendUpdateBannerDismissed =
            !_updates.backendUpdateStatus.updateAvailable;
        final version = _updates.backendUpdateStatus.currentVersion;
        _desktop.setInAppNotice(
          version.isEmpty
              ? 'Switched language_server binary.'
              : 'Switched language_server to v$version.',
        );
      }
    }
    if (serverChanged ||
        previous.isRunning != status.isRunning ||
        previous.isStarting != status.isStarting) {
      _scheduleNextPoll();
      _quota.scheduleQuotaRefreshTimer();
    }
    if (newlyRunning) unawaited(_bootstrapAfterConnect());
  }

  /// Fetches fresh model quota limits directly via `RetrieveUserQuotaSummary`.
  /// Passes `forceRefresh: true` so `language_server` bypasses its in-memory cache.
  Future<void> refreshQuota({bool forceRefresh = true}) => _quota
      .fetchAccountQuota(_readActiveAccount(), forceRefresh: forceRefresh);
}
