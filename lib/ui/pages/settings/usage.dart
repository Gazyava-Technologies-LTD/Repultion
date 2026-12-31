import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../../core/services/quota.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import '../../theme.dart';
import 'controls.dart';

/// Battery-style quota burn dashboard placed under Settings → Conversations.
/// Shows current remaining limit, an Hours / Days / Weeks comparison bar chart
/// with average baseline and partial-day cutoff overlay, plus group/account
/// breakdown.
class QuotaUsageSettings extends StatefulWidget {
  const QuotaUsageSettings(this.controller, {super.key});

  final AgyController controller;

  @override
  State<QuotaUsageSettings> createState() => _QuotaUsageSettingsState();
}

class _QuotaUsageSettingsState extends State<QuotaUsageSettings> {
  QuotaUsageRange _range = QuotaUsageRange.days;
  String _selectedWindow = '5h'; // '5h' | 'weekly'
  String? _selectedAccountId; // null => active account
  String _selectedGroupKey = 'gemini';
  int? _selectedBarIndex;

  AgyController get _ctrl => widget.controller;

  @override
  void initState() {
    super.initState();
    if (_ctrl.quotaGroups.isEmpty && _ctrl.serverStatus.isRunning) {
      unawaited(_ctrl.refreshQuota(forceRefresh: false));
    }
  }

  AccountProfile _resolveAccount() {
    final accounts = _ctrl.accounts;
    if (_selectedAccountId != null) {
      final match = accounts
          .where((a) => a.id == _selectedAccountId)
          .firstOrNull;
      if (match != null) return match;
    }
    return _ctrl.activeAccount;
  }

  List<QuotaSummaryGroup> _groupsForAccount(
    AccountProfile account,
    DateTime now,
  ) {
    final snap = _ctrl.quotaForAccount(account);
    if (snap != null) {
      return snap.currentGroups(now);
    }
    if (account.id == _ctrl.activeAccount.id) {
      return _ctrl.quotaGroups;
    }
    return const [];
  }

  QuotaBucketInfo? _activeBucket(
    List<QuotaSummaryGroup> groups,
    String groupKey,
    String window,
  ) {
    for (final g in groups) {
      if (canonicalQuotaGroupKey(g.displayName) != groupKey) continue;
      for (final b in g.buckets) {
        if (b.canonicalWindow == window) return b;
      }
    }
    return null;
  }

  List<String> _availableWindowsForGroup(
    List<QuotaSummaryGroup> groups,
    String groupKey,
  ) {
    final windows = <String>[];
    for (final g in groups) {
      if (canonicalQuotaGroupKey(g.displayName) != groupKey) continue;
      for (final b in g.buckets) {
        final w = b.canonicalWindow;
        if ((w == '5h' || w == 'weekly') && !windows.contains(w)) {
          windows.add(w);
        }
      }
    }
    return windows;
  }

  String _formatClock(DateTime dt) {
    final local = dt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  String _formatResetCountdown(BuildContext context, DateTime? reset, DateTime now) {
    if (reset == null) return context.tr('Reset time unavailable');
    final diff = reset.difference(now);
    if (diff.isNegative || diff.inMinutes < 1) {
      return context.tr('Resets soon');
    }
    final days = diff.inDays;
    final hours = diff.inHours % 24;
    final mins = diff.inMinutes % 60;
    if (days > 0) {
      return context.tr('Resets in {0}d {1}h', [days, hours]);
    }
    if (hours > 0) {
      return context.tr('Resets in {0}h {1}m', [hours, mins]);
    }
    return context.tr('Resets in {0}m', [mins]);
  }

  List<String> _localizedWeekdays(String lang) => switch (lang) {
    'ru' => const ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'],
    'lv' => const ['P', 'O', 'T', 'C', 'Pk', 'S', 'Sv'],
    _ => const ['M', 'T', 'W', 'T', 'F', 'S', 'S'],
  };

  String _weekPrefix(String lang) => switch (lang) {
    'ru' => 'Н',
    'lv' => 'N',
    _ => 'W',
  };

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _ctrl.serverChanges,
        _ctrl.settingsChanges,
        _ctrl.mainConversationChanges,
      ]),
      builder: (context, _) => _buildPage(context),
    );
  }

  Widget _buildPage(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final now = _ctrl.currentQuotaTime;
    final lang = context.uiLanguage;
    final account = _resolveAccount();
    final groups = _groupsForAccount(account, now);
    final availableGroupKeys = <String, String>{
      for (final g in groups) canonicalQuotaGroupKey(g.displayName): g.displayName,
    };
    final effectiveGroupKey = availableGroupKeys.containsKey(_selectedGroupKey)
        ? _selectedGroupKey
        : (availableGroupKeys.containsKey('gemini')
              ? 'gemini'
              : (availableGroupKeys.keys.firstOrNull ?? 'gemini'));

    final availableWindows = _availableWindowsForGroup(
      groups,
      effectiveGroupKey,
    );
    final effectiveWindow =
        (availableWindows.isEmpty || availableWindows.contains(_selectedWindow))
        ? _selectedWindow
        : availableWindows.first;

    final activeBucket = _activeBucket(
      groups,
      effectiveGroupKey,
      effectiveWindow,
    );
    final remainingFraction = activeBucket?.remainingFraction.clamp(0.0, 1.0);
    final remainingPct = remainingFraction != null
        ? (remainingFraction * 100).round()
        : null;

    final chart = _ctrl.quotaUsageHistory.buildChart(
      range: _range,
      now: now,
      window: effectiveWindow,
      accountId: account.id,
      accountEmail: account.email,
      groupKey: effectiveGroupKey,
      weekdayLabels: _localizedWeekdays(lang),
      weekPrefix: _weekPrefix(lang),
    );
    final clockText = _formatClock(now);

    final sectionHeading = switch (_range) {
      QuotaUsageRange.hours => context.tr('Hourly usage (24h)'),
      QuotaUsageRange.days => context.tr('Daily usage'),
      QuotaUsageRange.weeks => context.tr('Weekly usage'),
    };
    final currentMetricLabel = switch (_range) {
      QuotaUsageRange.hours => context.tr('This hour'),
      QuotaUsageRange.days => context.tr('Today'),
      QuotaUsageRange.weeks => context.tr('This week'),
    };
    final insightText = _buildInsightText(context, chart, clockText);

    final selectedBar =
        (_selectedBarIndex != null &&
            _selectedBarIndex! >= 0 &&
            _selectedBarIndex! < chart.bars.length)
        ? chart.bars[_selectedBarIndex!]
        : null;

    final barColor = (remainingPct != null && remainingPct <= 15)
        ? scheme.error
        : scheme.primary;
    final isSharedSub = _ctrl.isSharedQuotaSubscriptionFor(account);

    return pageShell(
      context,
      page: SettingsPageId.usage,
      title: context.tr('Usage'),
      subtitle: context.tr(
        'Quota balance and limit burn statistics by hours, days, and weeks.',
      ),
      children: [
        // Top hero card: remaining quota balance (Battery-style top card)
        ExpressiveCard(
          color: scheme.surfaceContainerLow,
          corner: ExpressiveShape.large,
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 8,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      if (remainingPct != null)
                        TweenAnimationBuilder<double>(
                          tween: Tween<double>(end: remainingPct.toDouble()),
                          duration: MediaQuery.disableAnimationsOf(context)
                              ? Duration.zero
                              : ExpressiveMotion.durationDefault,
                          curve: ExpressiveMotion.emphasizedDecelerate,
                          builder: (context, val, _) => Text(
                            '${val.round()}',
                            key: const ValueKey('usage_remaining_pct'),
                            style: theme.textTheme.displaySmall?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        )
                      else
                        Text(
                          '—',
                          key: const ValueKey('usage_remaining_pct'),
                          style: theme.textTheme.displaySmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      if (remainingPct != null) ...[
                        const SizedBox(width: 4),
                        Text(
                          '%',
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w500,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      choiceGroup(
                        context,
                        options: [
                          if (availableWindows.isEmpty ||
                              availableWindows.contains('5h'))
                            ('5h', context.tr('5h')),
                          if (availableWindows.isEmpty ||
                              availableWindows.contains('weekly'))
                            ('weekly', context.tr('7d')),
                        ],
                        selected: effectiveWindow,
                        onSelected: (v) => setState(() {
                          _selectedWindow = v;
                          _selectedBarIndex = null;
                        }),
                      ),
                      IconButton(
                        tooltip: context.tr('Refresh quota'),
                        onPressed: _ctrl.refreshingQuota
                            ? null
                            : () => unawaited(_ctrl.refreshQuota()),
                        icon: _ctrl.refreshingQuota
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  padding: EdgeInsets.zero,
                                ),
                              )
                            : const Icon(Symbols.refresh_rounded, size: 18),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    remainingPct == 100
                        ? context.tr('Full quota available · no reset needed')
                        : activeBucket != null
                        ? _formatResetCountdown(
                            context,
                            activeBucket.resetTime,
                            now,
                          )
                        : context.tr('Quota balance not loaded yet'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (availableGroupKeys.isNotEmpty)
                    Text(
                      '· ${availableGroupKeys[effectiveGroupKey] ?? effectiveGroupKey}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              RepaintBoundary(
                child: ClipRRect(
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
                  child: Container(
                    height: 12,
                    color: scheme.surfaceContainerHighest,
                    alignment: AlignmentDirectional.centerStart,
                    child: AnimatedFractionallySizedBox(
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : ExpressiveMotion.durationDefault,
                      curve: ExpressiveMotion.emphasizedDecelerate,
                      widthFactor: remainingFraction ?? 0.0,
                      child: AnimatedContainer(
                        duration: MediaQuery.disableAnimationsOf(context)
                            ? Duration.zero
                            : ExpressiveMotion.durationFast,
                        curve: ExpressiveMotion.emphasizedDecelerate,
                        decoration: BoxDecoration(
                          color: barColor,
                          borderRadius: ExpressiveShape.radius(
                            ExpressiveShape.full,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (_ctrl.accounts.length > 1) ...[
                const SizedBox(height: 12),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final acc in _ctrl.accounts)
                      ChoiceChip(
                        label: Text(acc.displayTitleFor(lang)),
                        selected: account.id == acc.id,
                        onSelected: (_) => setState(() {
                          _selectedAccountId = acc.id;
                          _selectedBarIndex = null;
                        }),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),

        const SizedBox(height: 20),

        // Range header + Hours / Days / Weeks segmented toggle
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 8,
          children: [
            Text(
              sectionHeading,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
            ExpressiveSlidingToggle<QuotaUsageRange>(
              key: const ValueKey('usage_range_selector'),
              expand: false,
              options: [
                ExpressiveToggleOption(
                  value: QuotaUsageRange.hours,
                  label: context.tr('Hours'),
                ),
                ExpressiveToggleOption(
                  value: QuotaUsageRange.days,
                  label: context.tr('Days'),
                ),
                ExpressiveToggleOption(
                  value: QuotaUsageRange.weeks,
                  label: context.tr('Weeks'),
                ),
              ],
              selected: _range,
              onSelected: (next) => setState(() {
                _range = next;
                _selectedBarIndex = null;
              }),
            ),
          ],
        ),
        const SizedBox(height: 10),

        // Main usage chart card (Battery-style comparison card)
        ExpressiveCard(
          color: scheme.surfaceContainerLow,
          corner: ExpressiveShape.large,
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AnimatedSwitcher(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : ExpressiveMotion.durationFast,
                switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                layoutBuilder: (current, previous) => Stack(
                  alignment: AlignmentDirectional.centerStart,
                  children: [...previous, ?current],
                ),
                child: Text(
                  insightText,
                  key: ValueKey(insightText),
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    height: 1.35,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              const Divider(height: 24),
              Wrap(
                spacing: 28,
                runSpacing: 12,
                crossAxisAlignment: WrapCrossAlignment.end,
                children: [
                  _kpiColumn(
                    context,
                    label: context.tr('Average'),
                    numericValue: chart.averagePct,
                    labelColor: scheme.onSurfaceVariant,
                    valueColor: scheme.onSurfaceVariant,
                  ),
                  _kpiColumn(
                    context,
                    label: currentMetricLabel,
                    numericValue: chart.currentPct,
                    labelColor: scheme.primary,
                    valueColor: scheme.primary,
                  ),
                  if (isSharedSub && chart.currentExternalPct >= 0.5)
                    _kpiColumn(
                      context,
                      valueKey: const ValueKey('usage_external_pct'),
                      label: context.tr('External'),
                      numericValue: chart.currentExternalPct,
                      labelColor: scheme.tertiary,
                      valueColor: scheme.tertiary,
                    ),
                  AnimatedSwitcher(
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : ExpressiveMotion.durationSnappy,
                    switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                    switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                    child: selectedBar != null
                        ? Container(
                            key: ValueKey(
                              'bar_${_range.name}_${_selectedBarIndex}_${selectedBar.totalPct.round()}',
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerHigh,
                              borderRadius: ExpressiveShape.radius(
                                ExpressiveShape.small,
                              ),
                            ),
                            child: Text(
                              _range == QuotaUsageRange.hours ||
                                      selectedBar.isCurrent
                                  ? '${selectedBar.fullLabel} · ${selectedBar.totalPct.round()}%'
                                  : _range == QuotaUsageRange.weeks
                                  ? '${selectedBar.fullLabel} · ${selectedBar.totalPct.round()}% (${context.tr('{0}% to same weekday', [selectedBar.toCurrentCutoffPct.round()])})'
                                  : '${selectedBar.fullLabel} · ${selectedBar.totalPct.round()}% (${context.tr('{0}% by {1}', [selectedBar.toCurrentCutoffPct.round(), clockText])})',
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: scheme.onSurface,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              ExpressiveFadeSlideSwitcher(
                fillStack: false,
                duration: ExpressiveMotion.durationFast,
                slideOffset: const Offset(0, 0.02),
                child: KeyedSubtree(
                  key: ValueKey(_range),
                  child: _QuotaBurnBarChart(
                    summary: chart,
                    selectedIndex: _selectedBarIndex,
                    averageLabel: context.tr('Average'),
                    onSelectBar: (idx) => setState(() {
                      _selectedBarIndex = _selectedBarIndex == idx ? null : idx;
                    }),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 16,
                runSpacing: 6,
                children: _legendItems(context, scheme, clockText),
              ),
            ],
          ),
        ),

        if (groups.isNotEmpty) ...[
          SettingsHeading(
            context.tr('Quota groups'),
            subtitle: context.tr(
              'Select a model group to filter the burn chart above.',
            ),
          ),
          SettingsGroup(
            children: [
              for (final group in groups)
                _buildGroupTile(
                  context,
                  group: group,
                  selected:
                      canonicalQuotaGroupKey(group.displayName) ==
                      effectiveGroupKey,
                  now: now,
                  onTap: () => setState(() {
                    _selectedGroupKey = canonicalQuotaGroupKey(
                      group.displayName,
                    );
                    _selectedBarIndex = null;
                  }),
                ),
            ],
          ),
        ],

        SettingsHeading(
          context.tr('Tracking accuracy'),
          subtitle: context.tr(
            'Filter out quota spent on other devices or by family group members.',
          ),
        ),
        SettingsGroup(
          children: [
            switchTile(
              context,
              title: context.tr('Shared / family subscription'),
              subtitle: _ctrl.accounts.length > 1
                  ? '${account.displayTitleFor(lang)} · ${context.tr('Count limit burn only during local activity and skip initial cold-start seeding.')}'
                  : context.tr(
                      'Count limit burn only during local activity and skip initial cold-start seeding.',
                    ),
              value: isSharedSub,
              onChanged: (v) => unawaited(
                _ctrl.setAccountSharedQuotaSubscription(account.id, v),
              ),
            ),
            if (_ctrl.conversationTokenUsage case final localTokens?
                when localTokens.hasData)
              SettingsTile(
                child: Row(
                  children: [
                    Icon(
                      Symbols.token_rounded,
                      size: 18,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            context.tr('Active conversation tokens'),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w500,
                              color: scheme.onSurface,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            context.tr(
                              'Exact local token count (unaffected by shared quota).',
                            ),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      localTokens.compactLabelFor(lang),
                      key: const ValueKey('usage_local_tokens'),
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: scheme.primary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }

  String _buildInsightText(
    BuildContext context,
    QuotaUsageChartSummary chart,
    String clockText,
  ) {
    if (!chart.hasHistoricalBaseline) {
      return switch (_range) {
        QuotaUsageRange.hours => context.tr(
          'Tracking hourly quota burn as limits refresh ({0}% used this hour).',
          [chart.currentPct.round()],
        ),
        QuotaUsageRange.days => context.tr(
          'Collecting daily baseline — {0}% burned so far today by {1}.',
          [chart.currentPct.round(), clockText],
        ),
        QuotaUsageRange.weeks => context.tr(
          'Collecting weekly baseline — {0}% burned so far this week.',
          [chart.currentPct.round()],
        ),
      };
    }
    return switch ((_range, chart.trend)) {
      (QuotaUsageRange.days, QuotaComparisonTrend.lower) => context.tr(
        'Today you are using less quota than usual by {0}.',
        [clockText],
      ),
      (QuotaUsageRange.days, QuotaComparisonTrend.higher) => context.tr(
        'Today you are using more quota than usual by {0}.',
        [clockText],
      ),
      (QuotaUsageRange.days, _) => context.tr(
        'Your quota usage today is close to your usual pace by {0}.',
        [clockText],
      ),
      (QuotaUsageRange.hours, QuotaComparisonTrend.lower) => context.tr(
        'This hour your quota burn is lower than your 24h average.',
      ),
      (QuotaUsageRange.hours, QuotaComparisonTrend.higher) => context.tr(
        'This hour your quota burn is higher than your 24h average.',
      ),
      (QuotaUsageRange.hours, _) => context.tr(
        'This hour your quota burn matches your 24h average.',
      ),
      (QuotaUsageRange.weeks, QuotaComparisonTrend.lower) => context.tr(
        'This week you are burning less quota than your recent weekly average.',
      ),
      (QuotaUsageRange.weeks, QuotaComparisonTrend.higher) => context.tr(
        'This week you are burning more quota than your recent weekly average.',
      ),
      (QuotaUsageRange.weeks, _) => context.tr(
        'This week your quota burn is close to your recent weekly average.',
      ),
    };
  }

  List<Widget> _legendItems(
    BuildContext context,
    ColorScheme scheme,
    String clockText,
  ) {
    Widget dot(Color color, String label) => Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        Text(
          label,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );

    final fullColor = scheme.onSurface.withValues(alpha: 0.14);
    final cutoffColor = scheme.onSurfaceVariant.withValues(alpha: 0.45);
    return switch (_range) {
      QuotaUsageRange.hours => [
        dot(cutoffColor, context.tr('Previous hours')),
        dot(scheme.primary, context.tr('Current hour')),
      ],
      QuotaUsageRange.days => [
        dot(fullColor, context.tr('Full day')),
        dot(cutoffColor, context.tr('Total by {0}', [clockText])),
        dot(scheme.primary, context.tr('Today')),
      ],
      QuotaUsageRange.weeks => [
        dot(fullColor, context.tr('Full week')),
        dot(cutoffColor, context.tr('To same weekday')),
        dot(scheme.primary, context.tr('This week')),
      ],
    };
  }

  Widget _kpiColumn(
    BuildContext context, {
    Key? valueKey,
    required String label,
    required double numericValue,
    required Color labelColor,
    required Color valueColor,
  }) {
    final theme = Theme.of(context);
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationDefault;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: theme.textTheme.labelMedium?.copyWith(
            color: labelColor,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            TweenAnimationBuilder<double>(
              tween: Tween<double>(end: numericValue),
              duration: duration,
              curve: ExpressiveMotion.emphasizedDecelerate,
              builder: (context, val, _) => Text(
                '${val.round()}',
                key: valueKey,
                style: theme.textTheme.headlineMedium?.copyWith(
                  color: valueColor,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            const SizedBox(width: 2),
            Text(
              '%',
              style: theme.textTheme.titleSmall?.copyWith(
                color: valueColor.withValues(alpha: 0.8),
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildGroupTile(
    BuildContext context, {
    required QuotaSummaryGroup group,
    required bool selected,
    required DateTime now,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final b5h = group.buckets
        .where((b) => b.canonicalWindow == '5h')
        .firstOrNull;
    final b7d = group.buckets
        .where((b) => b.canonicalWindow == 'weekly')
        .firstOrNull;
    final primaryBucket = (_selectedWindow == 'weekly' ? b7d : b5h) ??
        b5h ??
        b7d ??
        group.buckets.firstOrNull;
    final pct = primaryBucket != null
        ? (primaryBucket.remainingFraction.clamp(0.0, 1.0) * 100).round()
        : null;

    return SettingsTile(
      child: InkWell(
        onTap: onTap,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            spacing: 12,
            children: [
              Icon(
                selected
                    ? Symbols.radio_button_checked_rounded
                    : Symbols.radio_button_unchecked_rounded,
                size: 18,
                color: selected ? scheme.primary : scheme.onSurfaceVariant,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      group.displayName,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Wrap(
                      spacing: 10,
                      runSpacing: 2,
                      children: [
                        if (b5h != null)
                          Text(
                            '5h: ${(b5h.remainingFraction.clamp(0.0, 1.0) * 100).round()}%',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        if (b7d != null)
                          Text(
                            '7d: ${(b7d.remainingFraction.clamp(0.0, 1.0) * 100).round()}%',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        if (primaryBucket?.resetTime != null)
                          Text(
                            _formatResetCountdown(
                              context,
                              primaryBucket!.resetTime,
                              now,
                            ),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              if (pct != null)
                Text(
                  '$pct%',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontFamily: kCodeFontFamily,
                    fontWeight: FontWeight.w600,
                    color: selected ? scheme.primary : scheme.onSurface,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuotaBurnBarChart extends StatelessWidget {
  const _QuotaBurnBarChart({
    required this.summary,
    required this.selectedIndex,
    required this.averageLabel,
    required this.onSelectBar,
  });

  final QuotaUsageChartSummary summary;
  final int? selectedIndex;
  final String averageLabel;
  final ValueChanged<int> onSelectBar;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bars = summary.bars;
    final maxValue = math.max(
      25.0,
      math.max(summary.peakPct, summary.averagePct) * 1.15,
    );
    const chartHeight = 148.0;
    final avgFraction = (summary.averagePct / maxValue).clamp(0.0, 1.0);
    final avgBottom = avgFraction * chartHeight;

    final fullBarColor = scheme.onSurface.withValues(alpha: 0.13);
    final cutoffBarColor = scheme.onSurfaceVariant.withValues(alpha: 0.42);
    final lineColor = scheme.onSurfaceVariant.withValues(alpha: 0.32);

    return LayoutBuilder(
      builder: (context, constraints) {
        final isDense = bars.length > 12;
        final barSlotWidth = bars.isEmpty
            ? 24.0
            : ((constraints.maxWidth - (isDense ? 16 : 84)) / bars.length)
                  .clamp(isDense ? 8.0 : 18.0, isDense ? 16.0 : 32.0);
        final barRadius = Radius.circular(isDense ? 3.5 : 6.5);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: chartHeight,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  // Horizontal average baseline across the chart.
                  if (summary.averagePct > 0.1) ...[
                    AnimatedPositioned(
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : ExpressiveMotion.durationDefault,
                      curve: ExpressiveMotion.emphasizedDecelerate,
                      left: 0,
                      right: 0,
                      bottom: avgBottom,
                      child: Container(height: 1.5, color: lineColor),
                    ),
                    AnimatedPositioned(
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : ExpressiveMotion.durationDefault,
                      curve: ExpressiveMotion.emphasizedDecelerate,
                      right: 0,
                      bottom: avgBottom > chartHeight - 28
                          ? math.max(0.0, avgBottom - 20)
                          : avgBottom + 4,
                      child: Text(
                        averageLabel,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                  // Bars aligned along the baseline.
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (var i = 0; i < bars.length; i++)
                        Expanded(
                          child: _buildBarSlot(
                            context,
                            index: i,
                            bar: bars[i],
                            maxValue: maxValue,
                            chartHeight: chartHeight,
                            barWidth: barSlotWidth,
                            radius: barRadius,
                            fullColor: fullBarColor,
                            cutoffColor: cutoffBarColor,
                            activeColor: scheme.primary,
                            selected: selectedIndex == i,
                          ),
                        ),
                      if (!isDense) const SizedBox(width: 72),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            if (isDense)
              Stack(
                children: [
                  for (var i = 0; i < bars.length; i++)
                    if (bars[i].label.isNotEmpty)
                      Align(
                        alignment: Alignment(
                          bars.length <= 1
                              ? 0.0
                              : (-1.0 + 2.0 * (i + 0.5) / bars.length)
                                    .clamp(-1.0, 1.0),
                          0.0,
                        ),
                        child: Text(
                          bars[i].label,
                          maxLines: 1,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: bars[i].isCurrent
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                            fontWeight: bars[i].isCurrent
                                ? FontWeight.w700
                                : FontWeight.w500,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                ],
              )
            else
              Row(
                children: [
                  for (var i = 0; i < bars.length; i++)
                    Expanded(
                      child: Text(
                        bars[i].label,
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.clip,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: bars[i].isCurrent
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                          fontWeight: bars[i].isCurrent
                              ? FontWeight.w700
                              : FontWeight.w500,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  const SizedBox(width: 72),
                ],
              ),
          ],
        );
      },
    );
  }

  Widget _buildBarSlot(
    BuildContext context, {
    required int index,
    required QuotaChartBar bar,
    required double maxValue,
    required double chartHeight,
    required double barWidth,
    required Radius radius,
    required Color fullColor,
    required Color cutoffColor,
    required Color activeColor,
    required bool selected,
  }) {
    final fullHeight = bar.totalPct > 0
        ? math.max(5.0, (bar.totalPct / maxValue).clamp(0.0, 1.0) * chartHeight)
        : 3.0;
    final cutoffHeight = bar.toCurrentCutoffPct > 0
        ? math.max(
            5.0,
            (bar.toCurrentCutoffPct / maxValue).clamp(0.0, 1.0) * chartHeight,
          )
        : 0.0;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationDefault;
    final tooltip = '${bar.fullLabel}: ${bar.totalPct.round()}%';

    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onSelectBar(index),
        child: SizedBox(
          height: chartHeight,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: AnimatedContainer(
              duration: duration,
              curve: ExpressiveMotion.emphasizedDecelerate,
              width: barWidth,
              height: fullHeight,
              decoration: BoxDecoration(
                color: bar.isCurrent
                    ? (bar.totalPct > 0
                          ? activeColor
                          : activeColor.withValues(alpha: 0.25))
                    : fullColor,
                borderRadius: BorderRadius.all(radius),
                border: selected
                    ? Border.all(
                        color: Theme.of(context).colorScheme.primary,
                        width: 1.5,
                      )
                    : null,
              ),
              clipBehavior: Clip.antiAlias,
              alignment: Alignment.bottomCenter,
              child: !bar.isCurrent
                  ? AnimatedContainer(
                      duration: duration,
                      curve: ExpressiveMotion.emphasizedDecelerate,
                      width: barWidth,
                      height: cutoffHeight > 0
                          ? math.min(cutoffHeight, fullHeight)
                          : 0.0,
                      decoration: BoxDecoration(
                        color: cutoffColor,
                        borderRadius: BorderRadius.all(radius),
                      ),
                    )
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}
