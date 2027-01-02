import 'dart:math' as math;

import '../models.dart';

enum QuotaUsageRange { hours, days, weeks }

/// Normalizes an account email used to scope quota usage history so relogins
/// on the same profile ID do not mix samples from different accounts.
String normalizeQuotaAccountEmail(String? email) =>
    (email ?? '').trim().toLowerCase();

/// Aggregated hourly quota burn (percentage points consumed during one local
/// hour for a specific account identity, quota group, and window).
class QuotaBurnSample {
  const QuotaBurnSample({
    required this.hourEpochMs,
    required this.accountId,
    this.accountEmail = '',
    required this.groupKey,
    required this.window,
    required this.burnedPct,
    this.externalBurnedPct = 0.0,
  });

  final int hourEpochMs;
  final String accountId;
  final String accountEmail;
  final String groupKey; // 'gemini' | 'claude' | other normalized key
  final String window; // '5h' | 'weekly'
  final double burnedPct;
  final double externalBurnedPct;

  DateTime get hourLocal => DateTime.fromMillisecondsSinceEpoch(hourEpochMs);

  QuotaBurnSample copyWith({double? burnedPct, double? externalBurnedPct}) =>
      QuotaBurnSample(
        hourEpochMs: hourEpochMs,
        accountId: accountId,
        accountEmail: accountEmail,
        groupKey: groupKey,
        window: window,
        burnedPct: burnedPct ?? this.burnedPct,
        externalBurnedPct: externalBurnedPct ?? this.externalBurnedPct,
      );

  Map<String, dynamic> toJson() => {
    'h': hourEpochMs,
    'a': accountId,
    if (accountEmail.isNotEmpty) 'e': accountEmail,
    'g': groupKey,
    'w': window,
    'p': double.parse(burnedPct.toStringAsFixed(2)),
    if (externalBurnedPct > 0)
      'x': double.parse(externalBurnedPct.toStringAsFixed(2)),
  };

  static QuotaBurnSample? tryFromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final h = (raw['h'] as num?)?.toInt();
    final a = raw['a']?.toString() ?? '';
    final e = normalizeQuotaAccountEmail(raw['e']?.toString());
    final g = raw['g']?.toString() ?? '';
    final w = raw['w']?.toString() ?? '';
    final p = (raw['p'] as num?)?.toDouble();
    final x = (raw['x'] as num?)?.toDouble() ?? 0.0;
    if (h == null || a.isEmpty || g.isEmpty || w.isEmpty) return null;
    if (p == null || !p.isFinite || p < 0 || p > 10000) return null;
    if (!x.isFinite || x < 0 || x > 10000) return null;
    return QuotaBurnSample(
      hourEpochMs: h,
      accountId: a,
      accountEmail: e,
      groupKey: g,
      window: w,
      burnedPct: p,
      externalBurnedPct: x,
    );
  }
}

class QuotaChartBar {
  const QuotaChartBar({
    required this.label,
    required this.fullLabel,
    required this.totalPct,
    required this.toCurrentCutoffPct,
    required this.isCurrent,
  });

  final String label;
  final String fullLabel;
  final double totalPct;
  final double toCurrentCutoffPct;
  final bool isCurrent;
}

enum QuotaComparisonTrend { lower, higher, similar, collecting }

class QuotaUsageChartSummary {
  const QuotaUsageChartSummary({
    required this.range,
    required this.bars,
    required this.averagePct,
    required this.currentPct,
    required this.peakPct,
    required this.trend,
    required this.hasHistoricalBaseline,
    this.currentExternalPct = 0.0,
  });

  final QuotaUsageRange range;
  final List<QuotaChartBar> bars;
  final double averagePct;
  final double currentPct;
  final double peakPct;
  final QuotaComparisonTrend trend;
  final bool hasHistoricalBaseline;
  final double currentExternalPct;
}

/// Normalizes a quota group display name into a stable short key.
String canonicalQuotaGroupKey(String displayName) {
  final lower = displayName.toLowerCase();
  if (lower.contains('gemini')) return 'gemini';
  if (lower.contains('claude') || lower.contains('gpt')) return 'claude';
  final slug = lower
      .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
  return slug.isEmpty ? 'default' : slug;
}

/// Tracks incremental quota percentage burn across refreshes in hourly buckets
/// (retained for 35 days) and computes Hour / Day / Week chart projections.
class QuotaUsageHistory {
  static const Duration retention = Duration(days: 35);
  static const int maxSamples = 4096;

  final Map<(int, String, String, String, String), QuotaBurnSample> _buckets = {};

  List<QuotaBurnSample> get samples => _buckets.values.toList()
    ..sort((a, b) => a.hourEpochMs.compareTo(b.hourEpochMs));

  bool get isEmpty => _buckets.isEmpty;

  static int floorHourMs(DateTime dt) {
    final local = dt.toLocal();
    // Subtract from the actual instant rather than reconstructing an
    // ambiguous local wall-clock hour (the fall-back hour occurs twice).
    return local
        .subtract(
          Duration(
            minutes: local.minute,
            seconds: local.second,
            milliseconds: local.millisecond,
            microseconds: local.microsecond,
          ),
        )
        .millisecondsSinceEpoch;
  }

  /// Records percentage burn between [previous] and [current] snapshots for
  /// [accountId] + [accountEmail]. Returns `true` if any burn was added.
  ///
  /// When [sharedSubscription] is `true` (e.g. a family plan sharing one quota
  /// pool across members/devices):
  /// - Cold-start seeding (`previous == null`) is skipped so pre-existing
  ///   spend by other members is never attributed to the current hour.
  /// - Deltas observed while [hadLocalActivity] is `false` are tracked in
  ///   [QuotaBurnSample.externalBurnedPct] rather than local [QuotaBurnSample.burnedPct].
  bool recordTransition({
    required String accountId,
    String accountEmail = '',
    required AccountQuotaSnapshot? previous,
    required AccountQuotaSnapshot current,
    bool sharedSubscription = false,
    bool hadLocalActivity = true,
  }) {
    var changed = false;
    final normalizedEmail = normalizeQuotaAccountEmail(accountEmail);
    final hourMs = floorHourMs(current.fetchedAt);

    QuotaBucketInfo? findPrevBucket(String groupKey, String window) {
      if (previous == null) return null;
      for (final g in previous.groups) {
        if (canonicalQuotaGroupKey(g.displayName) != groupKey) continue;
        for (final b in g.buckets) {
          if (b.canonicalWindow == window) return b;
        }
      }
      return null;
    }

    for (final group in current.groups) {
      final groupKey = canonicalQuotaGroupKey(group.displayName);
      for (final bucket in group.buckets) {
        final window = bucket.canonicalWindow;
        if (window != '5h' && window != 'weekly') continue;
        final currFrac = bucket.remainingFraction.clamp(0.0, 1.0);
        final prevBucket = findPrevBucket(groupKey, window);

        double deltaPct = 0;
        if (prevBucket == null) {
          // Cold start: seed current hour only for solo subscriptions so a
          // shared/family plan never dumps other members' prior spend into the
          // local hour on app startup.
          if (!sharedSubscription) {
            final key = (hourMs, accountId, normalizedEmail, groupKey, window);
            if (!_buckets.containsKey(key) && currFrac < 0.999) {
              deltaPct = (1.0 - currFrac) * 100.0;
            }
          }
        } else {
          final prevFrac = prevBucket.remainingFraction.clamp(0.0, 1.0);
          final resetChanged =
              bucket.resetTime != null &&
              prevBucket.resetTime != null &&
              bucket.resetTime!
                      .difference(prevBucket.resetTime!)
                      .abs() >
                  const Duration(minutes: 2);
          final refilled = resetChanged || (currFrac > prevFrac + 0.02);
          if (refilled) {
            // Window rolled over: count only what was already burned in the new
            // window without treating the refill jump as negative usage.
            deltaPct = (1.0 - currFrac) * 100.0;
          } else if (currFrac < prevFrac) {
            deltaPct = (prevFrac - currFrac) * 100.0;
          }
        }

        if (deltaPct >= 0.05) {
          if (sharedSubscription && !hadLocalActivity) {
            addExternalBurn(
              hourEpochMs: hourMs,
              accountId: accountId,
              accountEmail: normalizedEmail,
              groupKey: groupKey,
              window: window,
              externalBurnedPct: deltaPct,
            );
          } else {
            addBurn(
              hourEpochMs: hourMs,
              accountId: accountId,
              accountEmail: normalizedEmail,
              groupKey: groupKey,
              window: window,
              burnedPct: deltaPct,
            );
          }
          changed = true;
        }
      }
    }

    if (changed) {
      prune(current.fetchedAt);
    }
    return changed;
  }

  void addBurn({
    required int hourEpochMs,
    required String accountId,
    String accountEmail = '',
    required String groupKey,
    required String window,
    required double burnedPct,
  }) {
    if (!burnedPct.isFinite || burnedPct <= 0) return;
    final normalizedEmail = normalizeQuotaAccountEmail(accountEmail);
    final key = (hourEpochMs, accountId, normalizedEmail, groupKey, window);
    final existing = _buckets[key];
    final nextPct = ((existing?.burnedPct ?? 0.0) + burnedPct).clamp(0.0, 10000.0);
    _buckets[key] = QuotaBurnSample(
      hourEpochMs: hourEpochMs,
      accountId: accountId,
      accountEmail: normalizedEmail,
      groupKey: groupKey,
      window: window,
      burnedPct: nextPct,
      externalBurnedPct: existing?.externalBurnedPct ?? 0.0,
    );
  }

  void addExternalBurn({
    required int hourEpochMs,
    required String accountId,
    String accountEmail = '',
    required String groupKey,
    required String window,
    required double externalBurnedPct,
  }) {
    if (!externalBurnedPct.isFinite || externalBurnedPct <= 0) return;
    final normalizedEmail = normalizeQuotaAccountEmail(accountEmail);
    final key = (hourEpochMs, accountId, normalizedEmail, groupKey, window);
    final existing = _buckets[key];
    final nextExt = ((existing?.externalBurnedPct ?? 0.0) + externalBurnedPct)
        .clamp(0.0, 10000.0);
    _buckets[key] = QuotaBurnSample(
      hourEpochMs: hourEpochMs,
      accountId: accountId,
      accountEmail: normalizedEmail,
      groupKey: groupKey,
      window: window,
      burnedPct: existing?.burnedPct ?? 0.0,
      externalBurnedPct: nextExt,
    );
  }

  /// Drops samples belonging to profiles no longer present (including when a
  /// profile ID was relogged into a different email). Returns `true` if any
  /// sample was removed.
  bool retainProfiles(Set<({String id, String email})> profiles) {
    final valid = {
      for (final p in profiles) (p.id, normalizeQuotaAccountEmail(p.email)),
    };
    final before = _buckets.length;
    _buckets.removeWhere(
      (key, _) => !valid.contains((key.$2, key.$3)),
    );
    return _buckets.length != before;
  }

  /// Removes all samples for [accountId]. Returns `true` if any were removed.
  bool removeAccount(String accountId) {
    final before = _buckets.length;
    _buckets.removeWhere((key, _) => key.$2 == accountId);
    return _buckets.length != before;
  }

  void prune(DateTime now) {
    final cutoffMs = now.toLocal().subtract(retention).millisecondsSinceEpoch;
    _buckets.removeWhere((key, _) => key.$1 < cutoffMs);
    if (_buckets.length > maxSamples) {
      final sortedKeys = _buckets.keys.toList()
        ..sort((a, b) => a.$1.compareTo(b.$1));
      final dropCount = _buckets.length - maxSamples;
      for (var i = 0; i < dropCount; i++) {
        _buckets.remove(sortedKeys[i]);
      }
    }
  }

  void loadFromJsonList(List<dynamic> rawList, DateTime now) {
    for (final raw in rawList) {
      final sample = QuotaBurnSample.tryFromJson(raw);
      if (sample == null) continue;
      final key = (
        sample.hourEpochMs,
        sample.accountId,
        sample.accountEmail,
        sample.groupKey,
        sample.window,
      );
      final existing = _buckets[key];
      if (existing == null) {
        _buckets[key] = sample;
      } else {
        _buckets[key] = existing.copyWith(
          burnedPct: math.max(existing.burnedPct, sample.burnedPct),
          externalBurnedPct: math.max(
            existing.externalBurnedPct,
            sample.externalBurnedPct,
          ),
        );
      }
    }
    prune(now);
  }

  List<Map<String, dynamic>> toJsonList() => [
    for (final s in samples) s.toJson(),
  ];

  /// Builds chart bars + baseline comparison matching the Battery-style usage
  /// view for [range] (`hours`, `days`, `weeks`).
  QuotaUsageChartSummary buildChart({
    required QuotaUsageRange range,
    required DateTime now,
    required String window,
    String? accountId,
    String? accountEmail,
    String? groupKey,
    List<String> weekdayLabels = const ['M', 'T', 'W', 'T', 'F', 'S', 'S'],
    String weekPrefix = 'W',
  }) {
    final localNow = now.toLocal();
    final filterEmail = accountEmail == null
        ? null
        : normalizeQuotaAccountEmail(accountEmail);
    final filtered = _buckets.values.where((s) {
      if (s.window != window) return false;
      if (accountId != null &&
          accountId.isNotEmpty &&
          s.accountId != accountId) {
        return false;
      }
      if (filterEmail != null && s.accountEmail != filterEmail) {
        return false;
      }
      if (groupKey != null && groupKey.isNotEmpty && s.groupKey != groupKey) {
        return false;
      }
      return true;
    }).toList();

    final byHour = <int, double>{};
    final externalByHour = <int, double>{};
    for (final s in filtered) {
      byHour[s.hourEpochMs] = (byHour[s.hourEpochMs] ?? 0.0) + s.burnedPct;
      if (s.externalBurnedPct > 0) {
        externalByHour[s.hourEpochMs] =
            (externalByHour[s.hourEpochMs] ?? 0.0) + s.externalBurnedPct;
      }
    }

    // Date-only UTC keys are a calendar representation, not sample timestamps:
    // stepping these dates by whole days always advances one calendar day.
    // Group actual hourly instants instead of constructing all 24 wall hours;
    // a DST gap has no bucket, and both occurrences of a repeated hour count.
    final today = DateTime.utc(localNow.year, localNow.month, localNow.day);
    final currentHourMs = floorHourMs(localNow);
    final cutoffHour = localNow.hour;
    final byDay =
        <
          DateTime,
          ({
            double full,
            double cutoff,
            double externalFull,
            double externalCutoff,
          })
        >{};
    for (final s in filtered) {
      final at = s.hourLocal;
      final date = DateTime.utc(at.year, at.month, at.day);
      final withinCutoff = date == today
          ? s.hourEpochMs <= currentHourMs
          : at.hour <= cutoffHour;
      final prev = byDay[date];
      byDay[date] = (
        full: (prev?.full ?? 0.0) + s.burnedPct,
        cutoff: (prev?.cutoff ?? 0.0) + (withinCutoff ? s.burnedPct : 0.0),
        externalFull: (prev?.externalFull ?? 0.0) + s.externalBurnedPct,
        externalCutoff:
            (prev?.externalCutoff ?? 0.0) +
            (withinCutoff ? s.externalBurnedPct : 0.0),
      );
    }

    final bars = <QuotaChartBar>[];
    double baselineSum = 0.0;
    int baselineCount = 0;
    double currentExternalPct = 0.0;

    switch (range) {
      case QuotaUsageRange.hours:
        final currentHourStart = DateTime.fromMillisecondsSinceEpoch(
          currentHourMs,
        );
        currentExternalPct =
            externalByHour[currentHourStart.millisecondsSinceEpoch] ?? 0.0;
        for (var i = 23; i >= 0; i--) {
          final slot = currentHourStart.subtract(Duration(hours: i));
          final val = byHour[slot.millisecondsSinceEpoch] ?? 0.0;
          final isCurrent = i == 0;
          final hh = slot.hour.toString().padLeft(2, '0');
          final showLabel = i == 0 || slot.hour % 6 == 0;
          bars.add(
            QuotaChartBar(
              label: showLabel ? hh : '',
              fullLabel: '$hh:00',
              totalPct: val,
              toCurrentCutoffPct: val,
              isCurrent: isCurrent,
            ),
          );
          if (!isCurrent && val > 0) {
            baselineSum += val;
            baselineCount++;
          }
        }
      case QuotaUsageRange.days:
        // 7 prior calendar days + today = 8 bars.
        for (var d = 7; d >= 0; d--) {
          final dayStart = today.subtract(Duration(days: d));
          final day = byDay[dayStart];
          final fullDay = day?.full ?? 0.0;
          final toCutoff = day?.cutoff ?? 0.0;
          final isCurrent = d == 0;
          if (isCurrent) {
            currentExternalPct = day?.externalCutoff ?? 0.0;
          }
          final wd = weekdayLabels[(dayStart.weekday - 1).clamp(0, 6)];
          final dateLabel =
              '$wd ${dayStart.day.toString().padLeft(2, '0')}.${dayStart.month.toString().padLeft(2, '0')}';
          bars.add(
            QuotaChartBar(
              label: wd,
              fullLabel: dateLabel,
              totalPct: isCurrent ? toCutoff : fullDay,
              toCurrentCutoffPct: toCutoff,
              isCurrent: isCurrent,
            ),
          );
          if (!isCurrent && fullDay > 0) {
            baselineSum += toCutoff;
            baselineCount++;
          }
        }
      case QuotaUsageRange.weeks:
        final thisWeekMonday = today.subtract(
          Duration(days: localNow.weekday - 1),
        );
        final cutoffDayOffset = localNow.weekday - 1;
        for (var w = 3; w >= 0; w--) {
          final weekStart = thisWeekMonday.subtract(Duration(days: w * 7));
          final isCurrent = w == 0;
          var fullWeek = 0.0;
          var toCutoff = 0.0;
          for (var dayOff = 0; dayOff < 7; dayOff++) {
            final date = weekStart.add(Duration(days: dayOff));
            final day = byDay[date];
            if (day == null) continue;
            fullWeek += day.full;
            if (dayOff < cutoffDayOffset) {
              toCutoff += day.full;
              if (isCurrent) currentExternalPct += day.externalFull;
            } else if (dayOff == cutoffDayOffset) {
              toCutoff += day.cutoff;
              if (isCurrent) currentExternalPct += day.externalCutoff;
            }
          }
          final weekLabel = isCurrent
              ? '${weekPrefix}4'
              : '$weekPrefix${4 - w}';
          final rangeLabel =
              '${weekStart.day.toString().padLeft(2, '0')}.${weekStart.month.toString().padLeft(2, '0')}';
          bars.add(
            QuotaChartBar(
              label: weekLabel,
              fullLabel: '$weekLabel ($rangeLabel)',
              totalPct: isCurrent ? toCutoff : fullWeek,
              toCurrentCutoffPct: toCutoff,
              isCurrent: isCurrent,
            ),
          );
          if (!isCurrent && fullWeek > 0) {
            baselineSum += toCutoff;
            baselineCount++;
          }
        }
    }

    final currentPct = bars.isNotEmpty ? bars.last.toCurrentCutoffPct : 0.0;
    final hasBaseline = baselineCount > 0;
    final avgPct = hasBaseline ? baselineSum / baselineCount : currentPct;
    final peakPct = bars.fold<double>(
      0.0,
      (acc, b) => math.max(acc, math.max(b.totalPct, b.toCurrentCutoffPct)),
    );

    final QuotaComparisonTrend trend;
    if (!hasBaseline) {
      trend = QuotaComparisonTrend.collecting;
    } else if (currentPct <= avgPct * 0.92 && (avgPct - currentPct) >= 1.5) {
      trend = QuotaComparisonTrend.lower;
    } else if (currentPct >= avgPct * 1.08 && (currentPct - avgPct) >= 1.5) {
      trend = QuotaComparisonTrend.higher;
    } else {
      trend = QuotaComparisonTrend.similar;
    }

    return QuotaUsageChartSummary(
      range: range,
      bars: bars,
      averagePct: avgPct,
      currentPct: currentPct,
      peakPct: peakPct,
      trend: trend,
      hasHistoricalBaseline: hasBaseline,
      currentExternalPct: currentExternalPct,
    );
  }
}
