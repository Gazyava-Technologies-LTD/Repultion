import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:path/path.dart' as p;

import '../../../l10n/strings.dart';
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

const int _kMaxMentionSymbolScanLines = 5000;
const int _kMaxTerminalSnippetLines = 40;
const int _kMaxTerminalSnippetBytes = 64 * 1024;
const int _kMaxTerminalAnsiScanChars = 256 * 1024;
const int _kMaxAnsiPrefixLookback = 16 * 1024;
final RegExp _terminalAnsiRe = RegExp(
  r'\x1B\[[0-?]*[ -/]*(?:[@-~]|$)|\x1B\][^\x07\x1B]*(?:\x07|\x1B\\|(?=\x1B[\[\]@-Z\\-_])|\x1B|$)|\x1B[@-Z\\-_]',
);
final RegExp _mentionSymbolRe = RegExp(
  r'^\s*(?:pub\s+)?(?:abstract\s+)?(?:class|enum|struct|trait|fn|func|def|interface|type)\s+([A-Za-z_][A-Za-z0-9_]*)',
);

final Expando<_MentionCache> _mentionCaches = Expando<_MentionCache>(
  'mentionCandidatesCache',
);
int _mentionCacheGeneration = 0;
int _debugLastMentionSymbolLinesScanned = 0;

@visibleForTesting
int get debugLastMentionSymbolLinesScanned =>
    _debugLastMentionSymbolLinesScanned;

@visibleForTesting
void resetMentionCandidatesCache() {
  _mentionCacheGeneration++;
  _debugLastMentionSymbolLinesScanned = 0;
}

// Controller lists and _mentionWorkspaceFiles are replaced with new instances
// (never mutated by index with unchanged length), so identity + length checks
// avoid O(N) element scans on cache hits.
class _MentionCache {
  _MentionCache(this.generation);

  final int generation;

  String? openedFileUri;
  String openedFileContent = '';
  bool hasSymbols = false;
  List<MentionCandidate> symbols = const [];

  String? termId;
  String? termTitle;
  String termOutput = '';
  bool hasTermSnippet = false;
  String termSnippet = '';

  bool hasBaseItems = false;
  bool baseIsCloud = false;
  String? baseLanguage;
  List<MentionCandidate>? baseSymbolsRef;
  String? baseTermId;
  String? baseTermTitle;
  String baseTermOutput = '';
  VcsState? baseVcsState;
  String baseVcsCurrentRef = '';
  List<VcsChangeItem>? baseVcsStaged;
  int baseVcsStagedLen = 0;
  List<VcsChangeItem>? baseVcsWorking;
  int baseVcsWorkingLen = 0;
  List<WorkspaceEntry>? baseDirEntries;
  int baseDirEntriesLen = 0;
  List<String>? baseWorkspaceFiles;
  int baseWorkspaceFilesLen = 0;
  List<FileDiffItem>? baseActiveDiffs;
  int baseActiveDiffsLen = 0;
  List<ConversationSummary>? baseConversations;
  int baseConversationsLen = 0;
  String? baseActiveCascadeId;
  List<CustomizationItem>? baseRules;
  int baseRulesLen = 0;
  List<CustomizationItem>? baseSkills;
  int baseSkillsLen = 0;
  List<McpServerItem>? baseMcpServers;
  int baseMcpServersLen = 0;
  List<ContextProviderInfo>? baseContextProviders;
  int baseContextProvidersLen = 0;
  List<MentionCandidate> baseItems = const [];

  String? lastQuery;
  List<MentionCandidate> lastResult = const [];
}

_MentionCache _cacheForController(AgyController ctrl) {
  final existing = _mentionCaches[ctrl];
  if (existing != null && existing.generation == _mentionCacheGeneration) {
    return existing;
  }
  final created = _MentionCache(_mentionCacheGeneration);
  _mentionCaches[ctrl] = created;
  return created;
}

bool _isWhitespaceCodeUnit(int c) {
  if (c <= 0x20) {
    return c == 0x20 ||
        c == 0x09 ||
        c == 0x0A ||
        c == 0x0D ||
        c == 0x0C ||
        c == 0x0B;
  }
  if (c < 0x80) return false;
  return String.fromCharCode(c).trim().isEmpty;
}

bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

bool _allWhitespace(String text, int start, int end) {
  if (end <= start) return true;
  final limit = end - start > _kMaxTerminalAnsiScanChars
      ? end - _kMaxTerminalAnsiScanChars
      : start;
  for (var i = end - 1; i >= limit; i--) {
    if (!_isWhitespaceCodeUnit(text.codeUnitAt(i))) return false;
  }
  return limit == start;
}

int _utf8ByteLengthForRune(int rune) {
  if (rune <= 0x7F) return 1;
  if (rune <= 0x7FF) return 2;
  if (rune <= 0xFFFF) return 3;
  return 4;
}

String _trimToTrailingUtf8Bytes(String text, int maxBytes) {
  var bytes = 0;
  var start = text.length;
  while (start > 0) {
    final unit = text.codeUnitAt(start - 1);
    if (_isLowSurrogate(unit) &&
        start >= 2 &&
        _isHighSurrogate(text.codeUnitAt(start - 2))) {
      if (bytes + 4 > maxBytes) break;
      bytes += 4;
      start -= 2;
    } else {
      final charBytes = _utf8ByteLengthForRune(unit);
      if (bytes + charBytes > maxBytes) break;
      bytes += charBytes;
      start -= 1;
    }
  }
  return start == 0 ? text : text.substring(start);
}

int _adjustSurrogateStart(String text, int index, int end) {
  if (index > 0 &&
      index < end &&
      _isLowSurrogate(text.codeUnitAt(index)) &&
      _isHighSurrogate(text.codeUnitAt(index - 1))) {
    return index + 1;
  }
  return index;
}

int _trailingLinesStart(String text, int end, int maxLines) {
  var lineCount = 0;
  var searchFrom = end - 1;
  while (searchFrom >= 0) {
    final nl = text.lastIndexOf('\n', searchFrom);
    if (nl == -1) return 0;
    lineCount++;
    if (lineCount >= maxLines) return nl + 1;
    searchFrom = nl - 1;
  }
  return 0;
}

({int start, bool sawBoundary}) _findAnsiPrefixStart(
  String output,
  int scanStart,
) {
  final minIndex = scanStart > _kMaxAnsiPrefixLookback
      ? scanStart - _kMaxAnsiPrefixLookback
      : 0;
  for (var i = scanStart - 1; i >= minIndex; i--) {
    final code = output.codeUnitAt(i);
    if (code == 0x07 || code == 0x0A) {
      return (start: scanStart, sawBoundary: true);
    }
    if (code == 0x5C && i > 0 && output.codeUnitAt(i - 1) == 0x1B) {
      return (start: scanStart, sawBoundary: true);
    }
    if (code == 0x1B) {
      return (start: i, sawBoundary: true);
    }
  }
  return (start: scanStart, sawBoundary: false);
}

const int _kMaxTerminalOscLookback = 512 * 1024;

int _skipTruncatedOscTail(String output, int scanStart, int end) {
  // Check bounded lookback for an unclosed ESC ] opener before scanStart.
  final minBack = scanStart > _kMaxTerminalOscLookback
      ? scanStart - _kMaxTerminalOscLookback
      : 0;
  var inOsc = false;
  var sawBoundary = false;
  for (var i = scanStart - 1; i >= minBack; i--) {
    final code = output.codeUnitAt(i);
    if (code == 0x07 || code == 0x0A) {
      sawBoundary = true;
      break;
    }
    if (code == 0x5C && i > 0 && output.codeUnitAt(i - 1) == 0x1B) {
      sawBoundary = true;
      break;
    }
    if (code == 0x1B && i + 1 < scanStart) {
      final next = output.codeUnitAt(i + 1);
      if (next == 0x5D) {
        inOsc = true;
        sawBoundary = true;
        break;
      }
      if (next == 0x5B) {
        sawBoundary = true;
        break;
      }
    }
  }
  // If we hit the lookback limit without a boundary, still skip a leading
  // OSC terminator (BEL or ST) that precedes any newline or new ESC ] opener.
  if (inOsc) {
    for (var i = scanStart; i < end; i++) {
      final code = output.codeUnitAt(i);
      if (code == 0x07) return i + 1;
      if (code == 0x1B) {
        if (i + 1 < end && output.codeUnitAt(i + 1) == 0x5C) {
          return i + 2;
        }
        return i;
      }
    }
    return end;
  }
  if (minBack > 0 && !sawBoundary) {
    for (var i = scanStart; i < end; i++) {
      final code = output.codeUnitAt(i);
      if (code == 0x0A) break;
      if (code == 0x07) return i + 1;
      if (code == 0x1B) {
        if (i + 1 < end && output.codeUnitAt(i + 1) == 0x5C) {
          return i + 2;
        }
        if (i + 1 < end &&
            (output.codeUnitAt(i + 1) == 0x5D ||
                output.codeUnitAt(i + 1) == 0x5B)) {
          break;
        }
      }
    }
  }
  return scanStart;
}

String _formatTerminalFence(String snippet) {
  var maxRun = 0;
  var run = 0;
  for (var i = 0; i < snippet.length; i++) {
    if (snippet.codeUnitAt(i) == 0x60) {
      run++;
      if (run > maxRun) maxRun = run;
    } else {
      run = 0;
    }
  }
  final fence = '`' * (maxRun >= 3 ? maxRun + 1 : 3);
  return '${fence}terminal\n$snippet\n$fence';
}

String _extractTerminalTailSnippet(String output) {
  var end = output.length;
  while (end > 0 && _isWhitespaceCodeUnit(output.codeUnitAt(end - 1))) {
    end--;
  }
  if (end == 0) return '';

  // Restrict backward scanning to the trailing bounded window so a
  // multi-megabyte single line is never scanned back to index 0.
  var scanStart = end > _kMaxTerminalAnsiScanChars
      ? end - _kMaxTerminalAnsiScanChars
      : 0;
  if (scanStart > 0) {
    final prefix = _findAnsiPrefixStart(output, scanStart);
    if (prefix.start < scanStart) {
      scanStart = prefix.start;
    } else {
      if (!prefix.sawBoundary) {
        scanStart = _skipTruncatedOscTail(output, scanStart, end);
        if (scanStart >= end) return '';
      }
      scanStart = _adjustSurrogateStart(output, scanStart, end);
    }
  }
  final escIndex = output.indexOf('\x1b', scanStart);
  if (escIndex != -1 && escIndex < end) {
    final cleaned = output
        .substring(scanStart, end)
        .replaceAll(_terminalAnsiRe, '');
    var cleanedEnd = cleaned.length;
    while (cleanedEnd > 0 &&
        _isWhitespaceCodeUnit(cleaned.codeUnitAt(cleanedEnd - 1))) {
      cleanedEnd--;
    }
    if (cleanedEnd == 0) return '';
    final lineStart = _trailingLinesStart(
      cleaned,
      cleanedEnd,
      _kMaxTerminalSnippetLines,
    );
    var start = lineStart;
    final prefixAllWs =
        _allWhitespace(output, 0, scanStart) &&
        _allWhitespace(cleaned, 0, lineStart);
    if (prefixAllWs) {
      while (start < cleanedEnd &&
          _isWhitespaceCodeUnit(cleaned.codeUnitAt(start))) {
        start++;
      }
    }
    return _trimToTrailingUtf8Bytes(
      cleaned.substring(start, cleanedEnd),
      _kMaxTerminalSnippetBytes,
    );
  }

  final rawWindowStart = end > _kMaxTerminalSnippetBytes
      ? end - _kMaxTerminalSnippetBytes
      : 0;
  var windowStart = rawWindowStart < scanStart ? scanStart : rawWindowStart;
  windowStart = _adjustSurrogateStart(output, windowStart, end);
  final rawTail = output.substring(windowStart, end);
  final startInTail = _trailingLinesStart(
    rawTail,
    rawTail.length,
    _kMaxTerminalSnippetLines,
  );
  var start = windowStart + startInTail;
  // Match `output.trim().split('\n')`: trim leading whitespace at `start`
  // only when everything before `start` is whitespace.
  if (start == 0 || _allWhitespace(output, 0, start)) {
    while (start < end && _isWhitespaceCodeUnit(output.codeUnitAt(start))) {
      start++;
    }
  }
  final sliced = start == windowStart ? rawTail : output.substring(start, end);
  return _trimToTrailingUtf8Bytes(sliced, _kMaxTerminalSnippetBytes);
}

bool _hasValidSymbolsCache(_MentionCache cache, AgyController ctrl) =>
    cache.hasSymbols &&
    cache.openedFileUri == ctrl.openedFileUri &&
    identical(cache.openedFileContent, ctrl.openedFileContent);

bool _hasValidBaseCache(
  _MentionCache cache,
  AgyController ctrl,
  List<MentionCandidate> symbols,
  List<String> workspaceFiles,
) {
  if (!cache.hasBaseItems ||
      cache.baseLanguage != ctrl.settings.uiLanguage ||
      !identical(cache.baseSymbolsRef, symbols)) {
    return false;
  }
  final activeTerm = ctrl.activeTerminal;
  final termId = activeTerm?.terminalId;
  final termTitle = activeTerm?.title;
  final termOutput = activeTerm?.output ?? '';
  if (cache.baseTermId != termId ||
      cache.baseTermTitle != termTitle ||
      !identical(cache.baseTermOutput, termOutput)) {
    return false;
  }
  final vcs = ctrl.vcsState;
  if (!identical(cache.baseVcsState, vcs) ||
      cache.baseVcsCurrentRef != vcs.currentRef ||
      !identical(cache.baseVcsStaged, vcs.stagedChanges) ||
      cache.baseVcsStagedLen != vcs.stagedChanges.length ||
      !identical(cache.baseVcsWorking, vcs.workingChanges) ||
      cache.baseVcsWorkingLen != vcs.workingChanges.length) {
    return false;
  }
  final dirEntries = ctrl.dirEntries;
  if (!identical(cache.baseDirEntries, dirEntries) ||
      cache.baseDirEntriesLen != dirEntries.length) {
    return false;
  }
  if (!identical(cache.baseWorkspaceFiles, workspaceFiles) ||
      cache.baseWorkspaceFilesLen != workspaceFiles.length) {
    return false;
  }
  final activeDiffs = ctrl.activeDiffs;
  if (!identical(cache.baseActiveDiffs, activeDiffs) ||
      cache.baseActiveDiffsLen != activeDiffs.length) {
    return false;
  }
  final conversations = ctrl.conversations;
  if (!identical(cache.baseConversations, conversations) ||
      cache.baseConversationsLen != conversations.length ||
      cache.baseActiveCascadeId != ctrl.activeCascadeId) {
    return false;
  }
  final rules = ctrl.rules;
  if (!identical(cache.baseRules, rules) ||
      cache.baseRulesLen != rules.length) {
    return false;
  }
  final skills = ctrl.skills;
  if (!identical(cache.baseSkills, skills) ||
      cache.baseSkillsLen != skills.length) {
    return false;
  }
  if (cache.baseIsCloud != ctrl.activeIsCloud) return false;
  final mcpServers = ctrl.mcpServers;
  if (!identical(cache.baseMcpServers, mcpServers) ||
      cache.baseMcpServersLen != mcpServers.length) {
    return false;
  }
  final contextProviders = ctrl.contextProviders;
  return identical(cache.baseContextProviders, contextProviders) &&
      cache.baseContextProvidersLen == contextProviders.length;
}

List<MentionCandidate> _scanOpenedFileSymbols(String? uri, String content) {
  if (uri == null || content.isEmpty) return const [];
  final fsPath = mentionFilePathFromUri(uri);
  final mentionPath = formatMentionPath(fsPath);
  final baseName = p.basename(fsPath);
  final symbolItems = <MentionCandidate>[];
  var lineStart = 0;
  var li = 0;
  while (li < _kMaxMentionSymbolScanLines && lineStart < content.length) {
    final nl = content.indexOf('\n', lineStart);
    final lineEnd = nl == -1 ? content.length : nl;
    _debugLastMentionSymbolLinesScanned++;
    final line = content.substring(lineStart, lineEnd);
    final m = _mentionSymbolRe.firstMatch(line);
    if (m != null) {
      final symName = m.group(1)!;
      symbolItems.add(
        MentionCandidate(
          category: 'Symbol',
          label: symName,
          subtitle: '$baseName:${li + 1}',
          insertText: '$mentionPath#L${li + 1} $symName',
          icon: Symbols.data_object_rounded,
        ),
      );
    }
    if (nl == -1) break;
    lineStart = nl + 1;
    li++;
  }
  return symbolItems;
}

bool isMentionCandidatesCacheValid(
  AgyController ctrl,
  String? q, {
  List<String> workspaceFiles = const [],
}) {
  if (q == null) return false;
  final cache = _mentionCaches[ctrl];
  if (cache == null || cache.generation != _mentionCacheGeneration) {
    return false;
  }
  final query = q.toLowerCase();
  if (cache.lastQuery != query) return false;
  if (!_hasValidSymbolsCache(cache, ctrl)) return false;
  if (query.startsWith('symbol:')) return true;
  return _hasValidBaseCache(cache, ctrl, cache.symbols, workspaceFiles);
}

List<MentionCandidate> matchingMentions(
  AgyController ctrl,
  String? q, {
  List<String> workspaceFiles = const [],
}) {
  _debugLastMentionSymbolLinesScanned = 0;
  if (q == null) return const [];
  final query = q.toLowerCase();
  final isSymbolPrefix = query.startsWith('symbol:');
  final cache = _cacheForController(ctrl);

  // Surface symbols from the currently opened file, capped at the first 5000
  // lines without splitting the entire file content.
  if (!_hasValidSymbolsCache(cache, ctrl)) {
    final uri = ctrl.openedFileUri;
    final content = ctrl.openedFileContent;
    cache.openedFileUri = uri;
    cache.openedFileContent = content;
    cache.symbols = _scanOpenedFileSymbols(uri, content);
    cache.hasSymbols = true;
    cache.hasBaseItems = false;
    cache.lastQuery = null;
    cache.lastResult = const [];
  }

  final symbolItems = cache.symbols;
  if (isSymbolPrefix) {
    if (cache.lastQuery == query) return cache.lastResult;
    final symQuery = query.substring('symbol:'.length);
    final result = List<MentionCandidate>.unmodifiable(
      _rankMentions(symbolItems, symQuery),
    );
    cache.lastQuery = query;
    cache.lastResult = result;
    return result;
  }

  if (_hasValidBaseCache(cache, ctrl, symbolItems, workspaceFiles)) {
    if (cache.lastQuery == query) return cache.lastResult;
    final result = List<MentionCandidate>.unmodifiable(
      _rankMentions(cache.baseItems, query),
    );
    cache.lastQuery = query;
    cache.lastResult = result;
    return result;
  }

  final items = <MentionCandidate>[];

  // Context providers: @terminal, @git, @symbol
  final activeTerm = ctrl.activeTerminal;
  final termId = activeTerm?.terminalId;
  final termTitle = activeTerm?.title;
  final termOutput = activeTerm?.output ?? '';
  if (!cache.hasTermSnippet ||
      cache.termId != termId ||
      cache.termTitle != termTitle ||
      !identical(cache.termOutput, termOutput)) {
    cache.termId = termId;
    cache.termTitle = termTitle;
    cache.termOutput = termOutput;
    cache.termSnippet = activeTerm != null && termOutput.isNotEmpty
        ? _extractTerminalTailSnippet(termOutput)
        : '';
    cache.hasTermSnippet = true;
  }
  final termSnippet = cache.termSnippet;
  items.add(
    MentionCandidate(
      category: 'Context',
      label: 'terminal',
      subtitle: activeTerm != null
          ? translate(ctrl.settings.uiLanguage, 'Active terminal ({0}) output', [activeTerm.title])
          : translate(ctrl.settings.uiLanguage, 'Include active terminal output'),
      insertText: termSnippet.isNotEmpty
          ? _formatTerminalFence(termSnippet)
          : '@terminal',
      icon: Symbols.terminal_rounded,
    ),
  );
  final vcs = ctrl.vcsState;
  final gitSummary = vcs.currentRef.isNotEmpty
      ? translate(ctrl.settings.uiLanguage, 'Branch: {0} (staged: {1}, modified: {2})', [vcs.currentRef, vcs.stagedChanges.length, vcs.workingChanges.length])
      : translate(ctrl.settings.uiLanguage, 'Insert @git reference');
  items.add(
    MentionCandidate(
      category: 'Context',
      label: 'git',
      subtitle: gitSummary,
      insertText: vcs.currentRef.isNotEmpty
          ? '@git (${vcs.currentRef}: ${[...vcs.stagedChanges, ...vcs.workingChanges].map((c) => c.path).take(15).join(', ')})'
          : '@git',
      icon: Symbols.account_tree_rounded,
    ),
  );
  items.add(
    MentionCandidate(
      category: 'Context',
      label: 'symbol',
      subtitle: translate(ctrl.settings.uiLanguage, 'Symbols in open file'),
      insertText: '@symbol:',
      icon: Symbols.data_object_rounded,
    ),
  );
  items.addAll(symbolItems.take(12));

  final caps = ctrl.activeCapabilities;

  // Workspace files & directories from current folder
  final seenPaths = <String>{};
  if (caps.localPaths) {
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
              ? Symbols.folder_rounded
              : Symbols.description_rounded,
          filePath: fsPath,
          isDirectory: entry.isDirectory,
        ),
      );
    }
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
        icon: Symbols.description_rounded,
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
          icon: Symbols.edit_note_rounded,
          filePath: fsPath,
        ),
      );
    }
  }
  // Conversations
  if (caps.conversationMentions) {
    for (final conv in ctrl.conversations.take(12)) {
      if (conv.cascadeId == ctrl.activeCascadeId) continue;
      items.add(
        MentionCandidate(
          category: 'Chat',
          label: conv.title,
          subtitle: conv.workspaceName,
          insertText: '@[${conv.title}](conversation://${conv.cascadeId})',
          icon: Symbols.chat_bubble_rounded,
        ),
      );
    }
  }
  // Rules & Skills
  for (final r in ctrl.rules) {
    items.add(
      MentionCandidate(
        category: 'Rule',
        label: r.name,
        subtitle: r.description,
        insertText: '@${r.name}',
        icon: Symbols.gavel_rounded,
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
        icon: Symbols.auto_awesome_rounded,
      ),
    );
  }
  // MCP Servers & Context Providers
  if (caps.pluginMentions) {
    for (final srv in ctrl.mcpServers) {
      if (srv.disabled) continue;
      items.add(
        MentionCandidate(
          category: 'MCP',
          label: srv.name,
          subtitle: translate(ctrl.settings.uiLanguage, '{0} tools', [srv.tools.length]),
          insertText: '@mcp:${srv.name}',
          icon: Symbols.extension_rounded,
        ),
      );
    }
    for (final provider in ctrl.contextProviders) {
      if (provider.id.isEmpty) continue;
      items.add(
        MentionCandidate(
          category: 'Context',
          label: provider.displayLabel,
          subtitle: provider.description.isNotEmpty
              ? provider.description
              : provider.pluginName,
          insertText: '@${provider.id}:',
          icon: Symbols.hub_rounded,
        ),
      );
    }
  }

  final activeDiffs = ctrl.activeDiffs;
  final conversations = ctrl.conversations;
  final activeCascadeId = ctrl.activeCascadeId;
  final rules = ctrl.rules;
  final skills = ctrl.skills;
  final mcpServers = ctrl.mcpServers;
  final contextProviders = ctrl.contextProviders;
  final dirEntries = ctrl.dirEntries;

  cache.baseSymbolsRef = symbolItems;
  cache.baseTermId = termId;
  cache.baseTermTitle = termTitle;
  cache.baseTermOutput = termOutput;
  cache.baseVcsState = vcs;
  cache.baseVcsCurrentRef = vcs.currentRef;
  cache.baseVcsStaged = vcs.stagedChanges;
  cache.baseVcsStagedLen = vcs.stagedChanges.length;
  cache.baseVcsWorking = vcs.workingChanges;
  cache.baseVcsWorkingLen = vcs.workingChanges.length;
  cache.baseDirEntries = dirEntries;
  cache.baseDirEntriesLen = dirEntries.length;
  cache.baseWorkspaceFiles = workspaceFiles;
  cache.baseWorkspaceFilesLen = workspaceFiles.length;
  cache.baseActiveDiffs = activeDiffs;
  cache.baseActiveDiffsLen = activeDiffs.length;
  cache.baseConversations = conversations;
  cache.baseConversationsLen = conversations.length;
  cache.baseActiveCascadeId = activeCascadeId;
  cache.baseRules = rules;
  cache.baseRulesLen = rules.length;
  cache.baseSkills = skills;
  cache.baseSkillsLen = skills.length;
  cache.baseMcpServers = mcpServers;
  cache.baseMcpServersLen = mcpServers.length;
  cache.baseContextProviders = contextProviders;
  cache.baseContextProvidersLen = contextProviders.length;
  cache.baseItems = items;
  cache.baseIsCloud = ctrl.activeIsCloud;
  cache.baseLanguage = ctrl.settings.uiLanguage;
  cache.hasBaseItems = true;

  final result = List<MentionCandidate>.unmodifiable(
    _rankMentions(items, query),
  );
  cache.lastQuery = query;
  cache.lastResult = result;
  return result;
}

Map<String, SlashCommandItem> allSlashCommands(AgyController ctrl) {
  final combined = <String, SlashCommandItem>{};
  final caps = ctrl.activeCapabilities;

  bool isAllowedBuiltin(String name) {
    final lower = name.toLowerCase();
    if (!caps.sideQuestion && lower == '/btw') return false;
    if (!caps.browserSubagent && lower == '/browser') return false;
    return true;
  }

  void addIfAbsent(SlashCommandItem item) {
    final key = item.name.toLowerCase();
    if (key.length > 1 && isAllowedBuiltin(key)) {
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
  if (caps.pluginMentions) {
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
              : translate(ctrl.settings.uiLanguage, 'From plugin {0}', [plugin.effectiveDisplayName]),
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

  final queryBody = query.length > 1 ? query.substring(1).toLowerCase() : '';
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
        item.description.toLowerCase().contains(queryBody) ||
        (item.category == 'builtin' &&
            translate(ctrl.settings.uiLanguage, item.description)
                .toLowerCase()
                .contains(queryBody))) {
      contains.add(item);
    }
  }
  return [...starts, ...contains];
}
