import 'dart:async';

import '../agy_ffi.dart';
import '../models.dart';
import '../session.dart';

class RpcDispatcher {
  RpcDispatcher({
    required this._session,
    required this._readActiveAccount,
    required this._backend,
    required this._scheduleNextPoll,
    required this._reportCaught,
    this._onQuotaConsumingRpc,
  });

  static const Set<String> _quotaConsumingMethods = {
    'SendUserCascadeMessage',
    'HandleCascadeUserInteraction',
    'GenerateCommitMessage',
  };

  final ServerSession _session;
  final AccountProfile Function() _readActiveAccount;
  final AgyCoreBackend _backend;
  final void Function({bool onlyIfFaster}) _scheduleNextPoll;
  final ReportCaught _reportCaught;
  final void Function(String profileId)? _onQuotaConsumingRpc;
  int _rpcSeq = 0;

  final Map<
    String,
    ({
      Completer<Map<String, dynamic>> completer,
      Timer timer,
      ({String profileId, int? serverContext}) owner,
    })
  >
  pendingRpcs = {};

  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) {
    return _submitRpc(method, body, service, timeout);
  }

  String get primaryProfileId =>
      _session.serverProfileId ??
      _session.startingProfileId ??
      _readActiveAccount().id;

  Future<Map<String, dynamic>> _submitRpc(
    String method,
    Map<String, dynamic> body,
    String service,
    Duration timeout, {
    String? workerId,
  }) {
    if (_session.disposed) {
      return Future.error(StateError('Controller disposed'));
    }
    if (workerId == null &&
        (_session.switchingProfile ||
            primaryProfileId != _readActiveAccount().id)) {
      return Future.error(StateError('Switching account'));
    }
    final rid = '${workerId == null ? 'req' : 'pool_req'}_${++_rpcSeq}';
    final completer = Completer<Map<String, dynamic>>();
    final timer = Timer(timeout, () {
      final pending = pendingRpcs.remove(rid);
      if (pending != null && !pending.completer.isCompleted) {
        _cancelBackendRpc(rid);
        pending.completer.completeError(
          TimeoutException('RPC $method timed out', timeout),
        );
      }
    });
    final ownerProfileId = workerId ?? primaryProfileId;
    pendingRpcs[rid] = (
      completer: completer,
      timer: timer,
      owner: (
        profileId: ownerProfileId,
        serverContext: workerId == null ? _session.serverContext : null,
      ),
    );

    try {
      if (workerId == null) {
        final effectiveService = _session.resolveServiceForRpc(service, method);
        _backend.rpcAsync(rid, effectiveService, method, body);
      } else {
        _backend.poolRpcAsync(rid, workerId, service, method, body);
      }
      if (_quotaConsumingMethods.contains(method)) {
        _onQuotaConsumingRpc?.call(ownerProfileId);
      }
      if (pendingRpcs.length == 1 && !_backend.supportsEventWakeup) {
        _scheduleNextPoll(onlyIfFaster: true);
      }
    } catch (e) {
      pendingRpcs.remove(rid);
      timer.cancel();
      completer.completeError(e);
    }

    return completer.future;
  }

  void _cancelBackendRpc(String requestId) {
    try {
      _backend.cancelRpc(requestId);
    } catch (e) {
      _reportCaught('CANCEL_RPC', e);
    }
  }

  Future<Map<String, dynamic>> poolRpc(
    String profileId,
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) {
    final trimmed = profileId.trim();
    return _submitRpc(
      method,
      body,
      service,
      timeout,
      workerId: trimmed.isEmpty || trimmed == primaryProfileId ? null : trimmed,
    );
  }

  void clearPendingRpcs(String reason, {String? workerId}) {
    pendingRpcs.removeWhere((requestId, pending) {
      final owner = pending.owner;
      final matches = workerId == null
          ? owner.serverContext != null
          : owner.serverContext == null && owner.profileId == workerId;
      if (!_session.disposed && !matches) return false;
      pending.timer.cancel();
      _cancelBackendRpc(requestId);
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(StateError(reason));
      }
      return true;
    });
  }

  void completeRpc(CoreEvent ev) {
    final rid = ev.raw['requestId']?.toString() ?? '';
    final pending = pendingRpcs.remove(rid);
    if (pending != null) {
      pending.timer.cancel();
      final completer = pending.completer;
      if (!completer.isCompleted) {
        final owner = pending.owner;
        if (owner.serverContext != null &&
            (owner.serverContext != _session.serverContext ||
                owner.profileId != primaryProfileId)) {
          completer.completeError(StateError('Server changed during RPC'));
        } else if (ev.raw['ok'] == true) {
          final data = ev.raw['data'];
          completer.complete(
            data is Map<String, dynamic>
                ? data
                : <String, dynamic>{'value': data},
          );
        } else {
          completer.completeError(
            StateError(ev.raw['error']?.toString() ?? 'RPC failed'),
          );
        }
      }
    }
  }
}
