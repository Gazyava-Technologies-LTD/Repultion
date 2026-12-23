import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import 'suggestions.dart';

@visibleForTesting
String mentionFilePathFromUri(String uri, {bool? windows}) {
  final useWindows = windows ?? (p.style == p.Style.windows);
  final usePosix = !useWindows || isPosixFileUri(uri);
  return fileUriToPath(uri, windows: !usePosix);
}

const List<SlashCommandItem> _builtinSlashCommands = [
  SlashCommandItem(
    name: '/btw',
    title: 'btw',
    description:
        'Ask a quick question without interrupting the main conversation.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/goal',
    title: 'goal',
    description: 'Run until the specified goal is completely finished.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/plan',
    title: 'plan',
    description: 'Conduct structured planning and create an implementation plan before editing.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/compact',
    title: 'compact',
    description: 'Summarize conversation history into a checkpoint to free up context window.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/grill-me',
    title: 'grill-me',
    description: 'Interview you step by step to resolve design decisions before starting.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/learn',
    title: 'learn',
    description: 'Turn corrections and fixes from this session into persistent rules and skills.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/boost',
    title: 'boost',
    description:
        'Solve complex tasks through deep multi-agent reasoning loops.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/browser',
    title: 'browser',
    description: 'Delegate web browsing, UI verification, and debugging to the browser subagent.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/schedule',
    title: 'schedule',
    description: 'Set a one-shot timer or recurring cron schedule within this conversation.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/automation',
    title: 'automation',
    description:
        'Design, create, or troubleshoot a scheduled background automation.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/swarm',
    title: 'swarm',
    description: 'Run a swarm of parallel agents coordinating on a shared message board.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/teamwork',
    title: 'teamwork',
    description: 'Deploy a collaborative multi-agent team for large projects.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/run-workflow',
    title: 'run-workflow',
    description:
        'Orchestrate parallel and staged agents via a Python workflow script.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/generative_ui',
    title: 'generative_ui',
    description:
        'Render interactive HTML widgets, diagrams, and visualizations.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/agy-customizations',
    title: 'agy-customizations',
    description: 'Create, fix, or explain rules, skills, plugins, hooks, and MCP configs.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/plugin',
    title: 'plugin',
    description:
        'Manage, enable, disable, install, or author Antigravity plugins.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/theme',
    title: 'theme',
    description: 'Create, customize, or apply a UI theme plugin.',
    category: 'builtin',
  ),
  SlashCommandItem(
    name: '/antigravity-guide',
    title: 'antigravity-guide',
    description:
        'Ask how to use, configure, or troubleshoot Google Antigravity.',
    category: 'builtin',
  ),
];
String formatMentionPath(String fsPath) {
  if (fsPath.contains(RegExp(r'\s'))) {
    return '@"$fsPath"';
  }
  return '@$fsPath';
}

int? _mentionMatchRank(MentionCandidate item, String query) {
  final label = item.label.toLowerCase();
  if (label == query) return 0;
  if (label.startsWith(query)) return 1;
  if (label.contains(query)) return 2;
  if (item.subtitle.toLowerCase().contains(query)) return 3;
  if (item.category.toLowerCase().contains(query)) return 4;
  return null;
}

List<MentionCandidate> _rankMentions(
  List<MentionCandidate> items,
  String query, {
  int limit = 12,
}) {
  if (query.isEmpty) return items.take(limit).toList();
  final ranked = <({MentionCandidate item, int rank, int order})>[];
  for (var i = 0; i < items.length; i++) {
    final item = items[i];
    final rank = _mentionMatchRank(item, query);
    if (rank != null) {
      ranked.add((item: item, rank: rank, order: i));
    }
  }
  ranked.sort((a, b) {
    final rankCmp = a.rank.compareTo(b.rank);
    if (rankCmp != 0) return rankCmp;
    if (a.rank <= 2) {
      final lenCmp = a.item.label.length.compareTo(b.item.label.length);
      if (lenCmp != 0) return lenCmp;
    }
    return a.order.compareTo(b.order);
  });
  return ranked.take(limit).map((e) => e.item).toList();
}

List<MentionCandidate> matchingMentions(
  AgyController ctrl,
  String? q, {
  List<String> workspaceFiles = const [],
}) {
  if (q == null) return const [];
  final query = q.toLowerCase();
  final isSymbolPrefix = query.startsWith('symbol:');
  final symbolItems = <MentionCandidate>[];

  // Surface symbols from the currently opened file. When filtering with @symbol:,
  // scan the whole file so matches after the first 12 declarations are reachable.
  if (ctrl.openedFileUri != null && ctrl.openedFileContent.isNotEmpty) {
    final symRe = RegExp(
      r'^\s*(?:pub\s+)?(?:abstract\s+)?(?:class|enum|struct|trait|fn|func|def|interface|type)\s+([A-Za-z_][A-Za-z0-9_]*)',
      multiLine: true,
    );
    final fsPath = mentionFilePathFromUri(ctrl.openedFileUri!);
    final mentionPath = formatMentionPath(fsPath);
    final lines = ctrl.openedFileContent.split('\n');
    for (var li = 0; li < lines.length; li++) {
      if (!isSymbolPrefix && symbolItems.length >= 12) break;
      final m = symRe.firstMatch(lines[li]);
      if (m != null) {
        final symName = m.group(1)!;
        symbolItems.add(
          MentionCandidate(
            category: 'Symbol',
            label: symName,
            subtitle: '${p.basename(fsPath)}:${li + 1}',
            insertText: '$mentionPath#L${li + 1} $symName',
            icon: Icons.data_object_rounded,
          ),
        );
      }
    }
  }

  if (isSymbolPrefix) {
    final symQuery = query.substring('symbol:'.length);
    return _rankMentions(symbolItems, symQuery);
  }

  final items = <MentionCandidate>[];

  // Context providers: @terminal, @git, @symbol
  final activeTerm = ctrl.activeTerminal;
  final termSnippet = activeTerm != null && activeTerm.output.trim().isNotEmpty
      ? activeTerm.output
            .trim()
            .split('\n')
            .reversed
            .take(40)
            .toList()
            .reversed
            .join('\n')
      : '';
  items.add(
    MentionCandidate(
      category: 'Context',
      label: 'terminal',
      subtitle: activeTerm != null
          ? 'Active terminal (${activeTerm.title}) output'
          : 'Include active terminal output',
      insertText: termSnippet.isNotEmpty
          ? '```terminal\n$termSnippet\n```'
          : '@terminal',
      icon: Icons.terminal_rounded,
    ),
  );
  final vcs = ctrl.vcsState;
  final gitSummary = vcs.currentRef.isNotEmpty
      ? 'Branch: ${vcs.currentRef} (staged: ${vcs.stagedChanges.length}, modified: ${vcs.workingChanges.length})'
      : 'Current git status & branch';
  items.add(
    MentionCandidate(
      category: 'Context',
      label: 'git',
      subtitle: gitSummary,
      insertText: vcs.currentRef.isNotEmpty
          ? '@git (${vcs.currentRef}: ${[...vcs.stagedChanges, ...vcs.workingChanges].map((c) => c.path).take(15).join(', ')})'
          : '@git',
      icon: Icons.account_tree_rounded,
    ),
  );
  items.add(
    MentionCandidate(
      category: 'Context',
      label: 'symbol',
      subtitle: 'Symbols in open file',
      insertText: '@symbol:',
      icon: Icons.data_object_rounded,
    ),
  );
  items.addAll(symbolItems);

  // Workspace files & directories from current folder
  final seenPaths = <String>{};
  for (final entry in ctrl.dirEntries) {
    final fsPath = mentionFilePathFromUri(entry.uri);
    seenPaths.add(fsPath.toLowerCase());
    items.add(
      MentionCandidate(
        category: entry.isDirectory ? 'Folder' : 'File',
        label: entry.name,
        subtitle: fsPath,
        insertText: formatMentionPath(fsPath),
        icon: entry.isDirectory
            ? Icons.folder_outlined
            : Icons.description_outlined,
        filePath: fsPath,
        isDirectory: entry.isDirectory,
      ),
    );
  }
  // Workspace index results from read-only queryWorkspaceFiles
  for (final raw in workspaceFiles) {
    final fsPath = mentionFilePathFromUri(raw);
    if (fsPath.isEmpty || !seenPaths.add(fsPath.toLowerCase())) continue;
    items.add(
      MentionCandidate(
        category: 'File',
        label: isPosixFileUri(raw) ? p.posix.basename(fsPath) : p.basename(fsPath),
        subtitle: fsPath,
        insertText: formatMentionPath(fsPath),
        icon: Icons.description_outlined,
        filePath: fsPath,
      ),
    );
  }
  // Active diffs (modified files)
  for (final diff in ctrl.activeDiffs) {
    final fsPath = mentionFilePathFromUri(diff.uri);
    if (seenPaths.add(fsPath.toLowerCase())) {
      items.add(
        MentionCandidate(
          category: 'Modified',
          label: diff.displayName,
          subtitle: fsPath,
          insertText: formatMentionPath(fsPath),
          icon: Icons.edit_note_rounded,
          filePath: fsPath,
        ),
      );
    }
  }
  // Conversations
  for (final conv in ctrl.conversations.take(12)) {
    if (conv.cascadeId == ctrl.activeCascadeId) continue;
    items.add(
      MentionCandidate(
        category: 'Chat',
        label: conv.title,
        subtitle: conv.workspaceName,
        insertText: '@[${conv.title}](conversation://${conv.cascadeId})',
        icon: Icons.chat_bubble_outline_rounded,
      ),
    );
  }
  // Rules & Skills
  for (final r in ctrl.rules) {
    items.add(
      MentionCandidate(
        category: 'Rule',
        label: r.name,
        subtitle: r.description,
        insertText: '@${r.name}',
        icon: Icons.gavel_rounded,
      ),
    );
  }
  for (final s in ctrl.skills) {
    items.add(
      MentionCandidate(
        category: 'Skill',
        label: s.name,
        subtitle: s.description,
        insertText: '@${s.name}',
        icon: Icons.auto_awesome_outlined,
      ),
    );
  }
  // MCP Servers
  for (final srv in ctrl.mcpServers) {
    if (srv.disabled) continue;
    items.add(
      MentionCandidate(
        category: 'MCP',
        label: srv.name,
        subtitle: '${srv.tools.length} tools',
        insertText: '@mcp:${srv.name}',
        icon: Icons.extension_outlined,
      ),
    );
  }

  return _rankMentions(items, query);
}

Map<String, SlashCommandItem> allSlashCommands(AgyController ctrl) {
  final combined = <String, SlashCommandItem>{};

  void addIfAbsent(SlashCommandItem item) {
    final key = item.name.toLowerCase();
    if (key.length > 1) {
      combined.putIfAbsent(key, () => item);
    }
  }

  // Server-reported slash commands
  for (final c in ctrl.slashCommands) {
    addIfAbsent(c);
  }
  // Built-in Antigravity 2.0 slash commands (/btw, /goal, /plan, ...)
  for (final b in _builtinSlashCommands) {
    addIfAbsent(b);
  }
  // MCP server prompts (/mcp:<server>:<prompt>)
  for (final srv in ctrl.mcpServers) {
    if (srv.disabled) continue;
    for (final prompt in srv.prompts) {
      addIfAbsent(
        SlashCommandItem(
          name: '/mcp:${srv.name}:${prompt.name}',
          title: 'mcp:${srv.name}:${prompt.name}',
          description: prompt.description,
          category: 'mcp',
        ),
      );
    }
  }
  // Installed skills, plugin skills, and legacy workflows
  for (final s in ctrl.skills) {
    addIfAbsent(
      SlashCommandItem(
        name: '/${s.name}',
        title: s.name,
        description: s.description,
        category: 'skill',
      ),
    );
  }
  for (final plugin in ctrl.plugins) {
    if (!plugin.enabled || plugin.forceDisabled) continue;
    for (final skill in plugin.skills) {
      if (skill.disableSlashCommand || skill.name.trim().isEmpty) continue;
      addIfAbsent(
        SlashCommandItem(
          name: '/${skill.name}',
          title: skill.effectiveDisplayName,
          description: skill.description.isNotEmpty
              ? '${skill.description} (${plugin.effectiveDisplayName})'
              : 'From plugin ${plugin.effectiveDisplayName}',
          category: 'skill',
        ),
      );
    }
  }
  for (final w in ctrl.workflows) {
    addIfAbsent(
      SlashCommandItem(
        name: '/${w.name}',
        title: w.name,
        description: w.description,
        category: 'workflow',
      ),
    );
  }
  return combined;
}

List<SlashCommandItem> matchingSlashCommands(AgyController ctrl, String query) {
  if (query.isEmpty) return const [];
  final combined = allSlashCommands(ctrl);

  final queryBody = query.length > 1 ? query.substring(1) : '';
  if (queryBody.isEmpty) {
    return combined.values.toList();
  }

  final starts = <SlashCommandItem>[];
  final contains = <SlashCommandItem>[];
  for (final item in combined.values) {
    final lower = item.displayName.toLowerCase();
    if (lower.startsWith(queryBody)) {
      starts.add(item);
    } else if (lower.contains(queryBody) ||
        item.description.toLowerCase().contains(queryBody)) {
      contains.add(item);
    }
  }
  return [...starts, ...contains];
}
