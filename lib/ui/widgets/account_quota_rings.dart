import 'package:clock/clock.dart';

import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models.dart';

/// Read-only indicators. The entire row remains a single account switch target.
class AccountQuotaRings extends StatelessWidget {
  const AccountQuotaRings({
    super.key,
    required this.snapshot,
    required this.selected,
  });

  final AccountQuotaSnapshot? snapshot;
  final bool selected;

  static const _diameter = 28.0;
  static const _gap = 4.0;
  static const _numberWidth = 30.0;
  static const _spacing = 8.0;

  static double _scale(BuildContext context) =>
      MediaQuery.textScalerOf(context).scale(11) / 11;
  static double _singleInlineWidth(BuildContext context) =>
      (_diameter + _gap + _numberWidth) * _scale(context);
  static double inlineWidth(BuildContext context) =>
      2 * _singleInlineWidth(context) + _spacing;

  @override
  Widget build(BuildContext context) {
    final now = clock.now();
    final snapshot = this.snapshot;
    final hasFiveHourBucket =
        snapshot != null &&
        snapshot.groups.any(
          (g) => g.buckets.any((b) => b.canonicalWindow == '5h'),
        );
    final hasWeeklyBucket =
        snapshot != null &&
        snapshot.groups.any(
          (g) => g.buckets.any((b) => b.canonicalWindow == 'weekly'),
        );
    // Free / Starter and Google AI Plus plans only have a weekly (7d) quota
    // bucket; omit the 5h ring when the snapshot explicitly reports only weekly
    // buckets so the UI does not show a misleading "5h — No data" gauge.
    final showFiveHourRing =
        snapshot == null || hasFiveHourBucket || !hasWeeklyBucket;
    return LayoutBuilder(
      builder: (context, constraints) {
        final requiredWidth = showFiveHourRing
            ? inlineWidth(context)
            : _singleInlineWidth(context);
        final stacked = constraints.maxWidth < requiredWidth;
        return Wrap(
          spacing: stacked ? 16 : _spacing,
          runSpacing: 4,
          children: [
            if (showFiveHourRing) _ring(context, now, stacked, weekly: false),
            _ring(context, now, stacked, weekly: true),
          ],
        );
      },
    );
  }

  Widget _ring(
    BuildContext context,
    DateTime now,
    bool stacked, {
    required bool weekly,
  }) {
    final window = weekly ? 'weekly' : '5h';
    final label = weekly ? '7d' : '5h';
    final title = weekly ? context.tr('Weekly limit') : context.tr('5-hour limit');
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final snapshot = this.snapshot;
    final scale = _scale(context);
    // Prefer Gemini model pool limits for the summary rings (5h and 7d);
    // fall back to the lowest available pool when no Gemini group is present,
    // and list all pools on hover.
    final limits =
        [
          if (snapshot != null)
            for (final group in snapshot.groups)
              for (final bucket in group.buckets)
                if (bucket.canonicalWindow == window &&
                    bucket.remainingFraction.isFinite &&
                    (bucket.resetTime?.isAfter(now) ?? true))
                  (group: group.displayName, bucket: bucket),
        ]..sort(
          (a, b) =>
              a.bucket.remainingFraction.compareTo(b.bucket.remainingFraction),
        );
    final geminiLimit = limits
        .where((entry) => entry.group.toLowerCase().contains('gemini'))
        .firstOrNull;
    final primaryLimit = geminiLimit ?? limits.firstOrNull;
    final fraction = primaryLimit?.bucket.remainingFraction.clamp(
      0.0,
      1.0,
    );
    final value = fraction == null ? '—' : _percent(fraction);
    final color = switch (fraction) {
      null => scheme.outline,
      < 0.12 => scheme.error,
      // AgyStatusColors.warning stays under 3:1 on light containers, so the
      // ring keeps its contrast-tuned amber pair.
      < 0.30 =>
        theme.brightness == Brightness.dark
            ? const Color(0xFFF9D382)
            : const Color(0xFF8B5C08),
      _ => scheme.primary,
    };
    final labelColor = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    final valueColor = fraction != null && fraction < 0.12
        ? scheme.error
        : selected || fraction == null
        ? labelColor
        : scheme.onSurface;
    final track = selected
        ? scheme.onSecondaryContainer.withValues(alpha: 0.28)
        : color.withValues(alpha: fraction == null ? 0.45 : 0.22);
    final localizations = MaterialLocalizations.of(context);
    final updated = snapshot?.fetchedAt.toLocal();
    final primaryQualifier = limits.length <= 1
        ? ''
        : (geminiLimit != null && geminiLimit.group.trim().isNotEmpty
              ? ' (${geminiLimit.group.trim()})'
              : context.tr(' (lowest)'));
    final orderedLimits = geminiLimit == null
        ? limits
        : [geminiLimit, ...limits.where((l) => !identical(l, geminiLimit))];
    final tooltip = [
      if (fraction == null)
        context.tr('{0} · No data', [title])
      else
        context.tr('{0} · {1} left{2}', [title, value, primaryQualifier]),
      for (final limit in orderedLimits) ...() {
        final header = [
          if (limit.group.trim().isNotEmpty) limit.group.trim(),
          if (limits.length > 1)
            context.tr('{0} left', [_percent(limit.bucket.remainingFraction)]),
        ].join(' · ');
        final reset = limit.bucket.resetTime != null
            ? limit.bucket.resetCombinedLabel(context.uiLanguage)
            : '';
        return [
          if (header.isNotEmpty) header,
          if (reset.isNotEmpty) (header.isNotEmpty ? '  $reset' : reset),
        ];
      }(),
      if (snapshot == null && !selected)
        context.tr('Click Refresh or switch to this account to check its limits.'),
      if (updated != null)
        context.tr('Last checked {0} · {1}', [localizations.formatShortDate(updated), localizations.formatTimeOfDay(TimeOfDay.fromDateTime(updated))]),
    ].where((line) => line.isNotEmpty).join('\n');

    return Tooltip(
      message: tooltip,
      excludeFromSemantics: true,
      child: Semantics(
        label: tooltip,
        excludeSemantics: true,
        child: Flex(
          direction: stacked ? Axis.vertical : Axis.horizontal,
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox.square(
              dimension: _diameter * scale,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  TweenAnimationBuilder<double>(
                    tween: Tween(end: fraction ?? 0),
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : ExpressiveMotion.durationDefault,
                    curve: ExpressiveMotion.emphasizedDecelerate,
                    builder: (context, amount, _) => CircularProgressIndicator(
                      value: amount,
                      strokeWidth: fraction == null ? 1.5 : 3,
                      trackGap: 0,
                      // Rounded caps draw a dot even for a zero-length arc.
                      strokeCap: amount == 0 ? StrokeCap.butt : StrokeCap.round,
                      strokeAlign: CircularProgressIndicator.strokeAlignInside,
                      padding: EdgeInsets.zero,
                      color: color,
                      backgroundColor: track,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(5),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        label,
                        maxLines: 1,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: 10,
                          height: 1,
                          fontWeight: FontWeight.w700,
                          color: fraction == 0 ? scheme.error : labelColor,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(width: _gap * scale, height: 2),
            SizedBox(
              width: _numberWidth * scale,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: stacked
                    ? Alignment.center
                    : AlignmentDirectional.centerStart,
                child: Text(
                  value,
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                    fontWeight: FontWeight.w600,
                    color: valueColor,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _percent(double fraction) {
  if (fraction > 0 && fraction < 0.01) return '<1%';
  return '${(fraction.clamp(0.0, 1.0) * 100).round()}%';
}
