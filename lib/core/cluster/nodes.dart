import 'dart:async';

import 'package:flutter/foundation.dart';

import '../agy_ffi.dart';
import '../diag_reporter.dart';
import '../models.dart';

import 'host.dart';

final _metaTokenRe = RegExp(r'[a-z0-9]+');
const _genericQuotaTokens = {
  'model',
  'models',
  'quota',
  'limit',
  'limits',
  'pro',
  'flash',
  'high',
  'low',
  'medium',
  'xhigh',
  'preview',
  'thinking',
  'latest',
  'default',
  'tier',
  'window',
  'weekly',
  'rolling',
  'hourly',
  'cap',
  'for',
  'and',
  'the',
  'with',
  'ai',
};

Set<String> _meaningfulTokens(String text) => _metaTokenRe
    .allMatches(text.toLowerCase())
    .map((m) => m.group(0)!)
    .where((t) => t.length >= 2 && !_genericQuotaTokens.contains(t))
    .toSet();

Set<String> _providerMetadataTokens(String provider) {
  final tokens = _meaningfulTokens(provider);
  final expanded = <String>{...tokens};
  if (tokens.contains('google')) expanded.add('gemini');
  if (tokens.contains('anthropic')) expanded.add('claude');
  if (tokens.contains('openai')) expanded.add('gpt');
  return expanded;
}

List<QuotaSummaryGroup> matchQuotaGroupsForModel(
  List<QuotaSummaryGroup> groups, {
  ModelOption? model,
}) {
  if (groups.isEmpty || model == null) return groups;
  final family = model.familyName.trim().toLowerCase();
  final provider = model.provider.trim().toLowerCase();
  if (family.isNotEmpty) {
    final exact = groups
        .where((g) => g.displayName.trim().toLowerCase() == family)
        .toList();
    if (exact.isNotEmpty) return exact;
  }
  final targetTokens = <String>{
    ..._meaningfulTokens(family),
    ..._providerMetadataTokens(provider),
  };
  if (targetTokens.isEmpty) return groups;

  List<QuotaSummaryGroup> rankBy(String Function(QuotaSummaryGroup g) textOf) {
    var bestScore = 0;
    final matched = <QuotaSummaryGroup>[];
    for (final g in groups) {
      final groupTokens = _meaningfulTokens(textOf(g));
      final score = targetTokens.intersection(groupTokens).length;
      if (score > bestScore) {
        bestScore = score;
        matched
          ..clear()
          ..add(g);
      } else if (score > 0 && score == bestScore) {
        matched.add(g);
      }
    }
    return matched;
  }

  final byGroupMeta = rankBy((g) => '${g.displayName} ${g.description}');
  if (byGroupMeta.isNotEmpty) return byGroupMeta;

  final byBucketMeta = rankBy(
    (g) => g.buckets
        .map((b) => '${b.bucketId} ${b.displayName} ${b.description}')
        .join(' '),
  );
  return byBucketMeta.isNotEmpty ? byBucketMeta : groups;
}

class ClusterNodes {
  ClusterNodes(
    this._controller, {
    required this.isRunning,
    this.isAwaitingPlanApproval,
    required this.notify,
    required this.readSelectedAccounts,
  });

  final ClusterHost _controller;
  final bool Function() isRunning;
  final bool Function()? isAwaitingPlanApproval;
  final VoidCallback notify;
  final List<AccountProfile> Function() readSelectedAccounts;
  bool _disposed = false;

  bool get _isPlanReview => isAwaitingPlanApproval?.call() ?? false;

  /// `0` = off, `-1` = immediately after run, `> 0` = minutes of idle time.
  int _autoSleepMinutes = 5;
  Timer? _idleSleepTimer;
  int get autoSleepMinutes => _autoSleepMinutes;
  void setAutoSleepMinutes(int minutes) {
    if (_autoSleepMinutes == minutes) return;
    _autoSleepMinutes = minutes;
    if (!isRunning()) {
      scheduleAutoSleepIfNeeded();
    }
    notify();
  }

  Future<void> powerOnSelectedNodes() async {
    if (_disposed) return;
    _idleSleepTimer?.cancel();
    final targets = readSelectedAccounts();
    if (targets.isEmpty) return;
    await Future.wait([for (final acc in targets) ensureNodeRunning(acc.id)]);
    if (_disposed) return;
    scheduleAutoSleepIfNeeded();
    notify();
  }

  Future<void> powerOnNode(String profileId) async {
    if (_disposed) return;
    _idleSleepTimer?.cancel();
    await ensureNodeRunning(profileId);
    if (_disposed) return;
    scheduleAutoSleepIfNeeded();
    notify();
  }

  void powerOffNode(String profileId) {
    if (profileId == _controller.activeAccount.id) return;
    _controller.stopPoolWorker(profileId);
    notify();
  }

  void powerOffAllPoolNodes() {
    _idleSleepTimer?.cancel();
    _controller.stopAllPoolWorkers();
    notify();
  }

  void scheduleAutoSleepIfNeeded({bool afterRun = false}) {
    _idleSleepTimer?.cancel();
    if (_disposed ||
        _autoSleepMinutes == 0 ||
        isRunning() ||
        _isPlanReview) {
      return;
    }
    final hasExtraWorkers = _controller.poolWorkerStatuses.values.any(
      (s) => s.isRunning || s.isStarting,
    );
    if (!hasExtraWorkers) return;

    if (_autoSleepMinutes < 0) {
      if (!afterRun) return;
      _controller.logDiag(
        'INFO',
        'POOL',
        'Auto-sleeping pool workers immediately after cluster run',
      );
      _controller.stopAllPoolWorkers();
      return;
    }
    _idleSleepTimer = Timer(Duration(minutes: _autoSleepMinutes), () {
      if (_disposed || isRunning() || _isPlanReview) return;
      final stillHasWorkers = _controller.poolWorkerStatuses.values.any(
        (s) => s.isRunning || s.isStarting,
      );
      if (!stillHasWorkers) return;
      _controller.logDiag(
        'INFO',
        'POOL',
        'Auto-sleeping idle pool workers after ${_autoSleepMinutes}m',
      );
      _controller.stopAllPoolWorkers();
      notify();
    });
  }

  Future<bool> ensureNodeRunning(
    String profileId, {
    bool Function()? isCancelled,
  }) async {
    if (_disposed || isCancelled?.call() == true) return false;
    final current = _controller.poolWorkerStatusFor(profileId);
    final isProbe = _controller.isQuotaProbeWorker(profileId);
    if (current.isRunning && !isProbe) return true;
    if ((isProbe || !current.isStarting) &&
        _controller.startPoolWorker(profileId).isError) {
      return false;
    }

    final deadline = DateTime.now().add(const Duration(seconds: 35));
    while (DateTime.now().isBefore(deadline)) {
      if (_disposed || isCancelled?.call() == true) return false;
      if (!_controller.accounts.any((account) => account.id == profileId)) {
        return false;
      }
      final st = _controller.poolWorkerStatusFor(profileId);
      if (st.isRunning && !_controller.isQuotaProbeWorker(profileId)) {
        return true;
      }
      if (st.isError) return false;
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    return _controller.poolWorkerStatusFor(profileId).isRunning &&
        !_controller.isQuotaProbeWorker(profileId);
  }

  /// Pre-flight checks auth status and model quota for a running worker before
  /// splitting the task. Returns `null` when healthy, or a failure reason.
  Future<String?> preflightCheckNode(
    String profileId, {
    String? modelId,
    ModelOption? modelOption,
    required bool Function() isCancelled,
  }) async {
    if (isCancelled()) return null;
    try {
      final authResp = await _controller.poolRpc(
        profileId,
        'GetAuthStatus',
        const {},
        kLanguageServerService,
        const Duration(seconds: 6),
      );
      if (authResp.isNotEmpty) {
        final rawStatus = authResp['authStatus'] is Map<String, dynamic>
            ? authResp['authStatus'] as Map<String, dynamic>
            : authResp;
        final hasExplicitInvalid =
            rawStatus['hasValidAuth'] == false ||
            rawStatus['needsLogin'] == true;
        if (hasExplicitInvalid) {
          final uiMsg = rawStatus['uiMessage']?.toString().trim() ?? '';
          return uiMsg.isNotEmpty
              ? 'Auth required: $uiMsg'
              : 'Not signed in — open this profile to sign in';
        }
      }
    } catch (e) {
      reportCaughtError('HARNESS_PREFLIGHT_AUTH', e, null, 'DEBUG');
    }

    if (isCancelled()) return null;
    try {
      final quotaResp = await _controller.readPreflightQuota(profileId);
      final rawGroups = quotaResp['groups'] as List<dynamic>? ?? const [];
      final groups = rawGroups
          .whereType<Map<String, dynamic>>()
          .map((g) => QuotaSummaryGroup.fromJson(g, requireFraction: true))
          .where((g) => g.buckets.isNotEmpty)
          .toList();
      if (groups.isNotEmpty) {
        final checked = matchQuotaGroupsForModel(groups, model: modelOption);
        final allExhausted = checked.every(
          (g) => g.buckets.every((b) => b.remainingFraction <= 0.0),
        );
        if (allExhausted) {
          return 'Quota exhausted for selected model';
        }
      }
    } catch (e) {
      reportCaughtError('HARNESS_PREFLIGHT_QUOTA', e, null, 'DEBUG');
    }
    return null;
  }

  void cancelAutoSleep() => _idleSleepTimer?.cancel();

  void dispose() {
    _disposed = true;
    cancelAutoSleep();
  }
}
