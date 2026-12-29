import 'package:clock/clock.dart';

import '../../l10n/messages.dart';
import 'parsing.dart';

const _enShortMonths = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];
const _ruShortMonths = [
  'янв', 'фев', 'мар', 'апр', 'мая', 'июн',
  'июл', 'авг', 'сен', 'окт', 'ноя', 'дек',
];
const _lvShortMonths = [
  'janv.', 'febr.', 'marts', 'apr.', 'maijs', 'jūn.',
  'jūl.', 'aug.', 'sept.', 'okt.', 'nov.', 'dec.',
];

String _formatLocalClockTime(DateTime localTime, String language) {
  final minute = localTime.minute.toString().padLeft(2, '0');
  if (language == 'ru' || language == 'lv') {
    final hour = localTime.hour.toString().padLeft(2, '0');
    return '$hour:$minute';
  }
  final hour12 = localTime.hour % 12 == 0 ? 12 : localTime.hour % 12;
  final period = localTime.hour >= 12 ? 'PM' : 'AM';
  return '$hour12:$minute $period';
}

String _formatLocalShortDay(DateTime localTime, String language) {
  final monthIdx = (localTime.month - 1).clamp(0, 11);
  return switch (language) {
    'ru' => '${localTime.day} ${_ruShortMonths[monthIdx]}',
    'lv' => '${localTime.day}. ${_lvShortMonths[monthIdx]}',
    _ => '${_enShortMonths[monthIdx]} ${localTime.day}',
  };
}

/// Formats relative countdown to [resetTime] using [now] (defaults to [clock.now()]).
/// Treats timestamps at or before [now] identically to [formatQuotaResetAbsolute]
/// as `'Resets soon'`.
String formatQuotaResetRelative(
  DateTime? resetTime,
  String language, {
  DateTime? now,
}) {
  if (resetTime == null) return '';
  final nowUtc = (now ?? clock.now()).toUtc();
  final resetUtc = resetTime.toUtc();
  if (!resetUtc.isAfter(nowUtc)) return translate(language, 'Resets soon');
  final diff = resetUtc.difference(nowUtc);
  final days = diff.inDays;
  final hours = diff.inHours % 24;
  final mins = diff.inMinutes % 60;
  if (days > 0) return translate(language, 'Resets in {0}d {1}h', [days, hours]);
  if (hours > 0) {
    return translate(language, 'Resets in {0}h {1}m', [hours, mins]);
  }
  if (mins == 0) return translate(language, 'Resets in <1m');
  return translate(language, 'Resets in {0}m', [mins]);
}

/// Formats absolute local reset time (time only for today, otherwise day + time;
/// 24-hour clock for ru/lv). Returns `'Resets soon'` for past or equal timestamps
/// and `''` when [resetTime] is null.
String formatQuotaResetAbsolute(
  DateTime? resetTime,
  String language, {
  DateTime? now,
}) {
  if (resetTime == null) return '';
  final snapshot = now ?? clock.now();
  if (!resetTime.toUtc().isAfter(snapshot.toUtc())) {
    return translate(language, 'Resets soon');
  }
  final nowLocal = snapshot.toLocal();
  final rtLocal = resetTime.toLocal();
  final timeStr = _formatLocalClockTime(rtLocal, language);
  final dayDiff = DateTime.utc(rtLocal.year, rtLocal.month, rtLocal.day)
      .difference(DateTime.utc(nowLocal.year, nowLocal.month, nowLocal.day))
      .inDays;
  if (dayDiff == 0) {
    return translate(language, 'Resets at {0}', [timeStr]);
  }
  if (dayDiff == 1) {
    return translate(language, 'Resets tomorrow, {0}', [timeStr]);
  }
  final dayStr = _formatLocalShortDay(rtLocal, language);
  return translate(language, 'Resets {0}, {1}', [dayStr, timeStr]);
}

/// Combines absolute local reset time with relative countdown when in future,
/// taking a single [now] snapshot so both parts never disagree at the boundary.
String formatQuotaResetCombined(
  DateTime? resetTime,
  String language, {
  DateTime? now,
}) {
  if (resetTime == null) return '';
  final snapshot = now ?? clock.now();
  final absolute = formatQuotaResetAbsolute(resetTime, language, now: snapshot);
  if (absolute.isEmpty) return '';
  final relative = formatQuotaResetRelative(resetTime, language, now: snapshot);
  if (relative.isEmpty || relative == absolute) return absolute;
  return '$absolute ($relative)';
}

final _weeklyWindowRe = RegExp(
  r'(^|[^a-z0-9])(weekly|7d|7[-_\s]?days?|1[-_\s]?week|week)([^a-z0-9]|$)',
);
final _fiveHourWindowRe = RegExp(
  r'(^|[^a-z0-9])(5h|5hrs?|5[-_\s]?hours?|five[-_\s]?hours?)([^a-z0-9]|$)',
);

String _classifyQuotaWindow(String raw) {
  final lower = raw.trim().toLowerCase();
  if (lower.isEmpty) return '';
  if (lower == 'weekly' || lower == '7d' || _weeklyWindowRe.hasMatch(lower)) {
    return 'weekly';
  }
  if (lower == '5h' || _fiveHourWindowRe.hasMatch(lower)) {
    return '5h';
  }
  return '';
}

class QuotaBucketInfo {
  const QuotaBucketInfo({
    required this.bucketId,
    required this.window,
    required this.displayName,
    required this.remainingFraction,
    this.resetTime,
    this.description = '',
  });

  final String bucketId;
  final String window; // "weekly" | "5h"
  final String displayName;
  final double remainingFraction;
  final DateTime? resetTime;
  final String description;

  /// Normalized window identifier (`'weekly'`, `'5h'`, or `''`).
  ///
  /// Checks `window` first (including AICode `refreshWindowLabel` variants like
  /// `"5 hours"`, `"5-hour"`, `"7 days"`, `"7d"`), then falls back to `bucketId`
  /// and `displayName` when `window` is empty or unrecognized. Never inspects
  /// `description`, which can mention the other window in explanatory copy.
  String get canonicalWindow {
    final fromWindow = _classifyQuotaWindow(window);
    if (fromWindow.isNotEmpty) return fromWindow;
    final fromBucketId = _classifyQuotaWindow(bucketId);
    if (fromBucketId.isNotEmpty) return fromBucketId;
    return _classifyQuotaWindow(displayName);
  }

  String get shortWindowLabel => switch (canonicalWindow) {
        'weekly' => 'Weekly limit',
        '5h' => '5h limit',
        _ => displayName.isNotEmpty ? displayName : window,
      };

  String get resetRelativeLabel => resetLabel('en');

  String resetLabel(String language) =>
      formatQuotaResetRelative(resetTime, language);

  String resetAbsoluteLabel(String language) =>
      formatQuotaResetAbsolute(resetTime, language);

  String resetCombinedLabel(String language) =>
      formatQuotaResetCombined(resetTime, language);

  Map<String, dynamic> toJson() => {
        'bucketId': bucketId,
        'window': window,
        'displayName': displayName,
        'remainingFraction': remainingFraction,
        if (resetTime != null) 'resetTime': resetTime!.toUtc().toIso8601String(),
        if (description.isNotEmpty) 'description': description,
      };

  factory QuotaBucketInfo.fromJson(Map<String, dynamic> json) => QuotaBucketInfo(
        bucketId: json['bucketId']?.toString() ?? '',
        window: json['window']?.toString() ?? '',
        displayName: json['displayName']?.toString() ?? '',
        remainingFraction: (json['remainingFraction'] as num?)?.toDouble() ?? 0.0,
        resetTime: parseTimestamp(json['resetTime']),
        description: json['description']?.toString() ?? '',
      );
}

class QuotaSummaryGroup {
  const QuotaSummaryGroup({
    required this.displayName,
    required this.buckets,
    this.description = '',
  });

  final String displayName;
  final List<QuotaBucketInfo> buckets;
  final String description;

  Map<String, dynamic> toJson() => {
        'displayName': displayName,
        if (description.isNotEmpty) 'description': description,
        'buckets': [for (final b in buckets) b.toJson()],
      };

  factory QuotaSummaryGroup.fromJson(
    Map<String, dynamic> json, {
    bool requireFraction = false,
    DateTime? now,
  }) => QuotaSummaryGroup(
        displayName: json['displayName']?.toString() ?? 'Models',
        description: json['description']?.toString() ?? '',
        buckets: (json['buckets'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .where((bucket) {
              // Missing data in the switcher must not look like a zero balance,
              // unless proto3 omitted a zero remainingFraction for an active window.
              final value = bucket['remainingFraction'];
              if (value != null) {
                return !requireFraction || (value is num && value.isFinite);
              }
              if (!requireFraction) return true;
              final reset = parseTimestamp(bucket['resetTime']);
              return reset != null && reset.isAfter(now ?? clock.now());
            })
            .map(QuotaBucketInfo.fromJson)
            .toList(),
      );
}

/// Last successful quota read for one profile, persisted across restarts.
class AccountQuotaSnapshot {
  const AccountQuotaSnapshot({required this.groups, required this.fetchedAt});

  final List<QuotaSummaryGroup> groups;
  final DateTime fetchedAt;

  /// True when at least one bucket's reset deadline has passed since [fetchedAt].
  bool hasExpiredBucket(DateTime now) => groups.any(
        (g) => g.buckets.any((bucket) {
          final reset = bucket.resetTime;
          return reset != null &&
              reset.isAfter(fetchedAt) &&
              !reset.isAfter(now);
        }),
      );

  /// True when any partially-spent bucket lacks a reset timestamp, so only a
  /// periodic fallback can detect when its window rolls over.
  bool get hasUnfilledBucketWithoutReset => groups.any(
        (g) => g.buckets.any(
          (bucket) =>
              bucket.resetTime == null &&
              bucket.remainingFraction.isFinite &&
              bucket.remainingFraction < 1.0,
        ),
      );

  /// A cached group can have a new five-hour window but a valid weekly one.
  List<QuotaSummaryGroup> currentGroups(DateTime now) {
    final current = <QuotaSummaryGroup>[];
    for (final group in groups) {
      final buckets = group.buckets.where((b) => b.resetTime?.isAfter(now) ?? true).toList();
      if (buckets.isEmpty) continue;
      current.add(buckets.length == group.buckets.length
          ? group
          : QuotaSummaryGroup(
              displayName: group.displayName,
              description: group.description,
              buckets: buckets,
            ));
    }
    return current;
  }

  Map<String, dynamic> toJson() => {
        'fetchedAt': fetchedAt.toUtc().toIso8601String(),
        'groups': [for (final g in groups) g.toJson()],
      };

  static AccountQuotaSnapshot? tryFromCacheJson(Map<String, dynamic> json) {
    final fetchedAt = parseTimestamp(json['fetchedAt']);
    if (fetchedAt == null) return null;
    final snapshot = AccountQuotaSnapshot.fromJson(json, fetchedAt: fetchedAt);
    if (!snapshot.groups.any((g) => g.buckets.isNotEmpty)) return null;
    return snapshot;
  }

  factory AccountQuotaSnapshot.fromJson(Map<String, dynamic> json, {DateTime? fetchedAt}) {
    final effectiveFetchedAt = fetchedAt ?? clock.now();
    final summary = (json['summary'] as Map<String, dynamic>?) ?? json;
    final response = (summary['response'] as Map<String, dynamic>?) ?? summary;
    final rawGroups = response['groups'] as List? ?? const [];
    final parsedGroups = <QuotaSummaryGroup>[
      for (final group in rawGroups.whereType<Map<String, dynamic>>())
        QuotaSummaryGroup.fromJson(
          group,
          requireFraction: true,
          now: effectiveFetchedAt,
        ),
    ];
    if (parsedGroups.isEmpty) {
      final rawBuckets = response['buckets'] as List?;
      if (rawBuckets != null && rawBuckets.isNotEmpty) {
        parsedGroups.add(
          QuotaSummaryGroup.fromJson(
            {
              'displayName': 'Models',
              'description': response['description']?.toString() ?? '',
              'buckets': rawBuckets,
            },
            requireFraction: true,
            now: effectiveFetchedAt,
          ),
        );
      }
    }
    return AccountQuotaSnapshot(
      groups: parsedGroups,
      fetchedAt: effectiveFetchedAt,
    );
  }
}
