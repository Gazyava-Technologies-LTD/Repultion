import '../../l10n/messages.dart';
import 'parsing.dart';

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

  String get shortWindowLabel => switch (window.toLowerCase()) {
        'weekly' => 'Weekly limit',
        '5h' => '5h limit',
        _ => displayName.isNotEmpty ? displayName : window,
      };

  String get resetRelativeLabel => resetLabel('en');

  String resetLabel(String language) {
    final rt = resetTime;
    if (rt == null) return '';
    final diff = rt.toUtc().difference(DateTime.now().toUtc());
    if (diff.isNegative) return translate(language, 'Resets soon');
    final days = diff.inDays;
    final hours = diff.inHours % 24;
    final mins = diff.inMinutes % 60;
    if (days > 0) return translate(language, 'Resets in {0}d {1}h', [days, hours]);
    if (hours > 0) return translate(language, 'Resets in {0}h {1}m', [hours, mins]);
    if (mins == 0) return translate(language, 'Resets in <1m');
    return translate(language, 'Resets in {0}m', [mins]);
  }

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
              return reset != null && reset.isAfter(now ?? DateTime.now());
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
    final effectiveFetchedAt = fetchedAt ?? DateTime.now();
    final response = (json['response'] as Map<String, dynamic>?) ?? json;
    final groups = response['groups'] as List? ?? const [];
    return AccountQuotaSnapshot(
      groups: [
        for (final group in groups.whereType<Map<String, dynamic>>())
          QuotaSummaryGroup.fromJson(
            group,
            requireFraction: true,
            now: effectiveFetchedAt,
          ),
      ],
      fetchedAt: effectiveFetchedAt,
    );
  }
}
