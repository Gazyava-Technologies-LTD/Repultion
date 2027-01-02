import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../widgets/dialog_lifecycle.dart';

import 'controls.dart';

Future<({List<CustomizationItem> hooks, List<CustomizationItem> subagents})>
loadLocalCustomizations([String language = 'en']) async {
  final home =
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
  if (home.isEmpty) {
    return (
      hooks: const <CustomizationItem>[],
      subagents: const <CustomizationItem>[],
    );
  }
  final hooks = _loadLocalHooks(home, language);
  final subagents = _loadLocalCustomSubagents(home);
  return (hooks: await hooks, subagents: await subagents);
}

Future<List<CustomizationItem>> _loadLocalHooks(String home, String language) async {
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
            description: translate(language, count == 1 ? '{0} handler in hooks.json' : '{0} handlers in hooks.json', [count]),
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
      Align(
        alignment: Alignment.centerRight,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              OutlinedButton.icon(
                onPressed: ctrl.serverStatus.isRunning
                    ? () => unawaited(_showNativeMemoriesDialog(context, ctrl))
                    : null,
                icon: const Icon(Symbols.psychology_rounded, size: 16),
                label: Text(context.tr('Native memories')),
              ),
              OutlinedButton.icon(
                onPressed: ctrl.serverStatus.isRunning
                    ? () =>
                        unawaited(_showCustomizationPathsDialog(context, ctrl))
                    : null,
                icon: const Icon(Symbols.folder_managed_rounded, size: 16),
                label: Text(context.tr('Customization paths')),
              ),
              OutlinedButton.icon(
                onPressed: ctrl.serverStatus.isRunning
                    ? () => unawaited(
                        _showExternalMigrationsDialog(context, ctrl),
                      )
                    : null,
                icon: const Icon(Symbols.move_to_inbox_rounded, size: 16),
                label: Text(context.tr('Import external agents')),
              ),
            ],
          ),
        ),
      ),
      _CustomizationExpressiveSection(
        title: context.tr('Skills'),
        icon: Symbols.auto_fix_high_rounded,
        items: ctrl.skills,
        onDelete: (item) => unawaited(ctrl.deleteSkill(item.name)),
      ),
      _CustomizationExpressiveSection(
        title: context.tr('Rules'),
        icon: Symbols.rule_rounded,
        items: ctrl.rules,
      ),
      _CustomizationExpressiveSection(
        title: context.tr('Hooks (hooks.json)'),
        icon: Symbols.webhook_rounded,
        items: snapshot.data?.hooks ?? const [],
      ),
      _CustomizationExpressiveSection(
        title: context.tr('Custom Subagents'),
        icon: Symbols.groups_rounded,
        items: snapshot.data?.subagents ?? const [],
      ),
      _CustomizationExpressiveSection(
        title: context.tr('Workflows'),
        icon: Symbols.account_tree_rounded,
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
    this.onDelete,
  });

  final String title;
  final IconData icon;
  final List<CustomizationItem> items;
  final ValueChanged<CustomizationItem>? onDelete;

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
              context.tr('None discovered.'),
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
                                context.tr('Built-in'),
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ),
                          ] else if (onDelete != null) ...[
                            const SizedBox(width: 4),
                            IconButton(
                              tooltip: context.tr('Delete skill'),
                              iconSize: 16,
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints.tightFor(
                                width: 28,
                                height: 28,
                              ),
                              padding: EdgeInsets.zero,
                              onPressed: () async {
                                final confirmed = await showManagedDialog<bool>(
                                  context: context,
                                  builder: (dCtx) => AlertDialog(
                                    title: Text(
                                      dCtx.tr('Delete skill "{0}"?', [
                                        item.name,
                                      ]),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            popRouteOnce(dCtx, false),
                                        child: Text(dCtx.tr('Cancel')),
                                      ),
                                      FilledButton(
                                        onPressed: () =>
                                            popRouteOnce(dCtx, true),
                                        child: Text(dCtx.tr('Delete')),
                                      ),
                                    ],
                                  ),
                                );
                                if (confirmed == true) onDelete!(item);
                              },
                              icon: const Icon(Symbols.delete_outline_rounded),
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

Future<void> _showExternalMigrationsDialog(
  BuildContext context,
  AgyController ctrl,
) async {
  final future = ctrl.detectExternalAgentMigrations();
  final selectedItems = <String>{};
  final selectedSessions = <String>{};
  var importing = false;
  var initialized = false;
  await showManagedDialog<void>(
    context: context,
    builder: (dCtx) => StatefulBuilder(
      builder: (dCtx, setDialogState) => AlertDialog(
        title: Text(dCtx.tr('Import external agents')),
        content: SizedBox(
          width: 480,
          child: FutureBuilder<ExternalAgentMigrationsResult?>(
            future: future,
            builder: (dCtx, snap) {
              if (snap.connectionState == ConnectionState.waiting) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              final data = snap.data;
              if (data == null || data.isEmpty) {
                return Text(
                  dCtx.tr('No external agent settings found to import.'),
                  style: Theme.of(dCtx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(dCtx).colorScheme.onSurfaceVariant,
                  ),
                );
              }
              if (!initialized) {
                initialized = true;
                selectedItems.addAll(data.items.map((e) => e.id));
                selectedSessions.addAll(data.sessions.map((e) => e.id));
              }
              return ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 300),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final item in data.items)
                      CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: selectedItems.contains(item.id),
                        onChanged: importing
                            ? null
                            : (v) => setDialogState(() {
                                if (v == true) {
                                  selectedItems.add(item.id);
                                } else {
                                  selectedItems.remove(item.id);
                                }
                              }),
                        title: Text(item.displayLabel),
                        subtitle: item.source.isNotEmpty
                            ? Text(item.source)
                            : null,
                      ),
                    for (final sess in data.sessions)
                      CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: selectedSessions.contains(sess.id),
                        onChanged: importing
                            ? null
                            : (v) => setDialogState(() {
                                if (v == true) {
                                  selectedSessions.add(sess.id);
                                } else {
                                  selectedSessions.remove(sess.id);
                                }
                              }),
                        title: Text(sess.displayLabel),
                        subtitle: sess.source.isNotEmpty
                            ? Text(sess.source)
                            : null,
                      ),
                  ],
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: importing ? null : () => popRouteOnce(dCtx),
            child: Text(dCtx.tr('Close')),
          ),
          FilledButton(
            onPressed:
                importing ||
                    (selectedItems.isEmpty && selectedSessions.isEmpty)
                ? null
                : () async {
                    setDialogState(() => importing = true);
                    final ok = await ctrl.importExternalAgentMigrations(
                      selectedItemIds: selectedItems.toList(),
                      selectedSessionIds: selectedSessions.toList(),
                    );
                    if (dCtx.mounted) {
                      setDialogState(() => importing = false);
                      if (ok) popRouteOnce(dCtx);
                    }
                  },
            child: Text(dCtx.tr('Import')),
          ),
        ],
      ),
    ),
  );
}

Future<void> _showNativeMemoriesDialog(
  BuildContext context,
  AgyController ctrl,
) async {
  final future = ctrl.refreshNativeMemories(includeContent: true);
  await showManagedDialog<void>(
    context: context,
    builder: (dCtx) {
      final scheme = Theme.of(dCtx).colorScheme;
      final textTheme = Theme.of(dCtx).textTheme;
      return AlertDialog(
        title: Text(dCtx.tr('Native memories')),
        content: SizedBox(
          width: 520,
          child: FutureBuilder<NativeMemoriesResult?>(
            future: future,
            builder: (dCtx, snap) {
              if (snap.connectionState == ConnectionState.waiting) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              final res = snap.data;
              if (res == null || res.memories.isEmpty) {
                final msg = res?.yieldedToPlugin == true
                    ? dCtx.tr('Memory is managed by an installed plugin.')
                    : dCtx.tr('No native memories saved.');
                return Text(
                  msg,
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                );
              }
              return ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 380),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: res.memories.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final mem = res.memories[i];
                    final body = mem.content.isNotEmpty
                        ? mem.content
                        : mem.summary;
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        mem.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: body.isNotEmpty
                          ? Text(
                              body,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            )
                          : null,
                      trailing: mem.scope.isNotEmpty
                          ? Text(
                              mem.scope,
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.primary,
                              ),
                            )
                          : null,
                    );
                  },
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(dCtx),
            child: Text(dCtx.tr('Close')),
          ),
        ],
      );
    },
  );
}

Future<void> _showCustomizationPathsDialog(
  BuildContext context,
  AgyController ctrl,
) async {
  var future = ctrl.listCustomizationPathsByFile();
  final newPathCtrl = TextEditingController();
  try {
    await showManagedDialog<void>(
      context: context,
      builder: (dCtx) => StatefulBuilder(
        builder: (dCtx, setDialogState) {
          final scheme = Theme.of(dCtx).colorScheme;
          final textTheme = Theme.of(dCtx).textTheme;
          return AlertDialog(
            title: Text(dCtx.tr('Customization paths')),
            content: SizedBox(
              width: 520,
              child: FutureBuilder<List<CustomizationPathsFile>>(
                future: future,
                builder: (dCtx, snap) {
                  if (snap.connectionState == ConnectionState.waiting) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Center(child: CircularProgressIndicator()),
                    );
                  }
                  final files = snap.data ?? const [];
                  if (files.isEmpty) {
                    return Text(
                      dCtx.tr('No custom path entries configured.'),
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    );
                  }
                  return ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 360),
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final file in files) ...[
                          Text(
                            file.filePath,
                            style: textTheme.labelMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 4),
                          for (final pathEntry in file.paths)
                            ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Text(pathEntry, style: textTheme.bodySmall),
                              trailing: IconButton(
                                iconSize: 16,
                                tooltip: dCtx.tr('Remove'),
                                onPressed: () async {
                                  final next = file.paths
                                      .where((p) => p != pathEntry)
                                      .toList();
                                  await ctrl.updateCustomizationPathsFile(
                                    filePath: file.filePath,
                                    paths: next,
                                  );
                                  if (dCtx.mounted) {
                                    setDialogState(() {
                                      future = ctrl
                                          .listCustomizationPathsByFile();
                                    });
                                  }
                                },
                                icon: const Icon(Symbols.delete_rounded),
                              ),
                            ),
                          Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  controller: newPathCtrl,
                                  decoration: InputDecoration(
                                    hintText: dCtx.tr('Add path…'),
                                    isDense: true,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              FilledButton.tonal(
                                onPressed: () async {
                                  final added = newPathCtrl.text.trim();
                                  if (added.isEmpty) return;
                                  newPathCtrl.clear();
                                  await ctrl.updateCustomizationPathsFile(
                                    filePath: file.filePath,
                                    paths: [...file.paths, added],
                                  );
                                  if (dCtx.mounted) {
                                    setDialogState(() {
                                      future = ctrl
                                          .listCustomizationPathsByFile();
                                    });
                                  }
                                },
                                child: Text(dCtx.tr('Add')),
                              ),
                            ],
                          ),
                          const Divider(height: 16),
                        ],
                      ],
                    ),
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => popRouteOnce(dCtx),
                child: Text(dCtx.tr('Close')),
              ),
            ],
          );
        },
      ),
    );
  } finally {
    newPathCtrl.dispose();
  }
}
