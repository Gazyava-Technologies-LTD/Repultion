import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';

import 'controls.dart';

Future<({List<CustomizationItem> hooks, List<CustomizationItem> subagents})>
loadLocalCustomizations() async {
  final home =
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
  if (home.isEmpty) {
    return (
      hooks: const <CustomizationItem>[],
      subagents: const <CustomizationItem>[],
    );
  }
  final hooks = _loadLocalHooks(home);
  final subagents = _loadLocalCustomSubagents(home);
  return (hooks: await hooks, subagents: await subagents);
}

Future<List<CustomizationItem>> _loadLocalHooks(String home) async {
  final hooksFile = File(p.join(home, '.gemini', 'hooks.json'));
  try {
    if (!await hooksFile.exists()) return const [];
    final decoded = jsonDecode(await hooksFile.readAsString());
    final items = <CustomizationItem>[];
    if (decoded is Map<String, dynamic>) {
      decoded.forEach((eventName, val) {
        final count = val is List ? val.length : 1;
        items.add(
          CustomizationItem(
            kind: 'hook',
            name: eventName,
            description: '$count handler${count == 1 ? '' : 's'} in hooks.json',
            path: hooksFile.path,
            scope: 'global',
          ),
        );
      });
    }
    return items;
  } catch (e, st) {
    reportCaughtError('GLOBAL_HOOKS', e, st, 'DEBUG');
    return const [];
  }
}

Future<List<CustomizationItem>> _loadLocalCustomSubagents(String home) async {
  final dir = Directory(p.join(home, '.gemini', 'agents'));
  final items = <CustomizationItem>[];
  try {
    if (!await dir.exists()) return const [];
    await for (final entity in dir.list()) {
      if (entity is File && entity.path.toLowerCase().endsWith('.md')) {
        final name = p.basenameWithoutExtension(entity.path);
        items.add(
          CustomizationItem(
            kind: 'subagent',
            name: name,
            description: entity.path,
            path: entity.path,
            scope: 'global',
          ),
        );
      }
    }
  } catch (e, st) {
    reportCaughtError('GLOBAL_CUSTOMIZATIONS', e, st, 'DEBUG');
  }
  return items;
}

Widget buildCustomizationsList(
  AgyController ctrl, {
  required Future<
    ({List<CustomizationItem> hooks, List<CustomizationItem> subagents})
  >?
  localCustomizations,
}) => FutureBuilder(
  future: localCustomizations,
  builder: (context, snapshot) => ListView(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
    children: [
      _CustomizationExpressiveSection(
        title: 'Skills',
        icon: Icons.auto_fix_high_rounded,
        items: ctrl.skills,
      ),
      _CustomizationExpressiveSection(
        title: 'Rules',
        icon: Icons.rule_rounded,
        items: ctrl.rules,
      ),
      _CustomizationExpressiveSection(
        title: 'Hooks (hooks.json)',
        icon: Icons.webhook_rounded,
        items: snapshot.data?.hooks ?? const [],
      ),
      _CustomizationExpressiveSection(
        title: 'Custom Subagents',
        icon: Icons.groups_outlined,
        items: snapshot.data?.subagents ?? const [],
      ),
      _CustomizationExpressiveSection(
        title: 'Workflows',
        icon: Icons.account_tree_outlined,
        items: ctrl.workflows,
      ),
    ],
  ),
);

class _CustomizationExpressiveSection extends StatelessWidget {
  const _CustomizationExpressiveSection({
    required this.title,
    required this.icon,
    required this.items,
  });

  final String title;
  final IconData icon;
  final List<CustomizationItem> items;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExtensionsSectionHeader('$title (${items.length})', icon: icon),
        if (items.isEmpty)
          ExpressiveCard(
            corner: 8,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            color: scheme.surfaceContainerLow,
            child: Text(
              'None discovered.',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          )
        else
          ExpressiveGroup(
            outerCorner: 8,
            children: [
              for (final item in items)
                ExpressiveGroupTile(
                  color: scheme.surfaceContainerLow,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.name,
                              style: Theme.of(context).textTheme.titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          if (item.isBuiltin) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHigh,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                'Built-in',
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (item.description.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          item.description,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
      ],
    );
  }
}
