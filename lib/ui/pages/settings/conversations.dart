import 'package:flutter/services.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';

import 'controls.dart';

class ConversationSettings extends StatefulWidget {
  const ConversationSettings(this.controller, this.expandedBreakdowns, {super.key});

  final AgyController controller;
  final Set<String> expandedBreakdowns;

  @override
  State<ConversationSettings> createState() => _ConversationSettingsState();
}

class _ConversationSettingsState extends State<ConversationSettings> {
  AgyController get ctrl => widget.controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller.extensionsChanges,
    builder: (context, _) => buildContent(context),
  );

  Widget buildContent(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final skills = ctrl.skills;
    final rules = ctrl.rules;
    final workflows = ctrl.workflows;
    final mcps = ctrl.mcpServers;
    final tokenBase = ctrl.customizationTokenBase;

    int fallbackTokens(Iterable<CustomizationItem> items) {
      var chars = 0;
      for (final i in items) {
        chars += i.name.length + i.description.length + i.content.length;
      }
      return (chars / 4).round();
    }

    final hasExact = tokenBase.hasData;
    final rulesBudget = tokenBase.rulesBudget;
    final otherBudget = tokenBase.customizationBudget;
    final rulesTokens = hasExact ? tokenBase.rulesTokens : fallbackTokens(rules);
    final skillsTokens = hasExact ? tokenBase.skillsTokens : fallbackTokens(skills);
    final mcpTokens = hasExact
        ? tokenBase.mcpTokens
        : mcps.fold<int>(0, (sum, m) => sum + (m.tools.isEmpty ? 120 : m.tools.length * 140));
    final otherTokens = hasExact
        ? tokenBase.otherCustomizationsTokens
        : (skillsTokens + mcpTokens);
    final extraOtherTokens =
        (otherTokens - skillsTokens - mcpTokens).clamp(0, otherTokens);

    final rulesChildren = tokenBase.childrenForKind('rules');
    final skillsChildren = tokenBase.childrenForKind('skills');
    final mcpChildren = tokenBase.childrenForKind('mcp');

    final rulesColor = scheme.primary;
    final skillsColor = scheme.tertiary;
    final mcpColor = scheme.secondary;

    return pageShell(
      context,
      page: SettingsPageId.conversations,
      title: context.tr('Conversations'),
      subtitle: context.tr('Settings for conversations outside of projects.'),
      children: [
        SettingsHeading(context.tr('Customizations')),
        ExpressiveCard(
          color: Colors.transparent,
          corner: 10,
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                context.tr('The breakdown below shows token usage from customizations like rules, skills, and MCP. If a budget is exceeded, large rules are demoted to path pointers and large customizations are excluded automatically.'),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      height: 1.45,
                    ),
              ),
              const SizedBox(height: 16),
              _budgetBarRow(
                context,
                label: context.tr('Rules'),
                tokens: rulesTokens,
                budget: rulesBudget,
                segments: [(rulesTokens, rulesColor)],
                exact: hasExact,
              ),
              const SizedBox(height: 14),
              _budgetBarRow(
                context,
                label: context.tr('Other Customizations'),
                tokens: otherTokens,
                budget: otherBudget,
                segments: [
                  (skillsTokens, skillsColor),
                  (mcpTokens, mcpColor),
                  if (extraOtherTokens > 0) (extraOtherTokens, scheme.secondary),
                ],
                exact: hasExact,
              ),
              const SizedBox(height: 14),
              _breakdownLegendRow(
                context,
                keyId: 'rules',
                color: rulesColor,
                label: context.tr('Rules'),
                tokens: rulesTokens,
                budget: rulesBudget,
                children: rulesChildren,
              ),
              const SizedBox(height: 8),
              _breakdownLegendRow(
                context,
                keyId: 'skills',
                color: skillsColor,
                label: context.tr('Skills'),
                tokens: skillsTokens,
                budget: otherBudget,
                children: skillsChildren,
              ),
              const SizedBox(height: 8),
              _breakdownLegendRow(
                context,
                keyId: 'mcp',
                color: mcpColor,
                label: context.tr('Mcp Tools'),
                tokens: mcpTokens,
                budget: otherBudget,
                children: mcpChildren,
              ),
            ],
          ),
        ),
        if (skills.isNotEmpty) ...[
          SettingsHeading(context.tr('Skills ({0})', [skills.length])),
          SettingsGroup(
            children: [
              for (final s in skills)
                _customizationRow(context, s),
            ],
          ),
        ],
        if (rules.isNotEmpty) ...[
          SettingsHeading(context.tr('Rules ({0})', [rules.length])),
          SettingsGroup(
            children: [
              for (final r in rules)
                _customizationRow(context, r),
            ],
          ),
        ],
        if (workflows.isNotEmpty) ...[
          SettingsHeading(context.tr('Workflows ({0})', [workflows.length])),
          SettingsGroup(
            children: [
              for (final w in workflows)
                _customizationRow(context, w),
            ],
          ),
        ],
      ],
    );
  }

  Widget _budgetBarRow(
    BuildContext context, {
    required String label,
    required int tokens,
    required int budget,
    required List<(int, Color)> segments,
    required bool exact,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final safeBudget = budget > 0 ? budget : 1;
    final rawPct = (tokens / safeBudget) * 100;
    final prefix = exact ? '' : '~';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        settingsActionRow(
          gap: 0,
          label: Text(
            label,
            style: Theme.of(context).textTheme.labelLarge
                ?.copyWith(fontWeight: FontWeight.w600),
          ),
          action: Text(
            context.tr('{0}{1} / {2} tokens ({3}%)', [prefix, formatCommaInt(tokens), formatCommaInt(budget), rawPct.toStringAsFixed(1)]),
            textAlign: TextAlign.right,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(5),
          child: Container(
            height: 6,
            color: scheme.surfaceContainerHighest,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (amount, color) in segments)
                  if (amount > 0)
                    Expanded(flex: amount, child: ColoredBox(color: color)),
                if (tokens < safeBudget) Spacer(flex: safeBudget - tokens),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _breakdownLegendRow(
    BuildContext context, {
    required String keyId,
    required Color color,
    required String label,
    required int tokens,
    required int budget,
    required List<TokenGroupItem> children,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final safeBudget = budget > 0 ? budget : 1;
    final pct = ((tokens / safeBudget) * 100).toStringAsFixed(1);
    final expanded = widget.expandedBreakdowns.contains(keyId);
    final count = children.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                context.tr('{0}  ({1} tokens) {2}%', [label, formatCommaInt(tokens), pct]),
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
              ),
            ),
            if (count > 0)
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () => setState(() {
                  if (expanded) {
                    widget.expandedBreakdowns.remove(keyId);
                  } else {
                    widget.expandedBreakdowns.add(keyId);
                  }
                }),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  child: Text(
                    expanded
                        ? context.tr('Hide breakdown')
                        : context.tr(count == 1 ? 'Show {0} breakdown' : 'Show {0} breakdowns', [count]),
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w500,
                        ),
                  ),
                ),
              ),
          ],
        ),
        if (expanded && children.isNotEmpty) ...[
          const SizedBox(height: 6),
          Container(
            margin: const EdgeInsets.only(left: 15),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              children: [
                for (final item in children)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            item.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelMedium?.copyWith(
                                  color: scheme.onSurface,
                                ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          context.tr('{0} tokens', [formatCommaInt(item.numTokens)]),
                          style: Theme.of(context).textTheme.labelMedium?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _customizationRow(BuildContext context, CustomizationItem item) {
    final scheme = Theme.of(context).colorScheme;
    final subtitle = item.description.isNotEmpty ? item.description : item.path;
    return SettingsTile(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        item.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                    ),
                    if (item.scope.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 120),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.primaryContainer.withValues(
                              alpha: 0.65,
                            ),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            context.tr(item.scope),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  fontSize: 10,
                                  color: scheme.onPrimaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: item.description.isNotEmpty ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                  ),
                ],
              ],
            ),
          ),
          if (item.path.isNotEmpty) ...[
            const SizedBox(width: 8),
            IconButton(
              tooltip: context.tr('Copy file path'),
              visualDensity: VisualDensity.compact,
              onPressed: () {
                Clipboard.setData(ClipboardData(text: item.path));
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(context.tr('Path copied')),
                    duration: Duration(seconds: 1),
                  ),
                );
              },
              icon: Icon(
                Symbols.content_copy_rounded,
                size: 15,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

}
