import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart' show boundedImageCachePxForDpr;
import 'dialog_lifecycle.dart';

class SwarmWorkerInfo {
  const SwarmWorkerInfo({
    required this.name,
    this.role = '',
    this.model = '',
    this.state = 'waiting',
    this.conversationId = '',
    this.task = '',
  });

  final String name;
  final String role;
  final String model;
  final String state; // working | waiting | stopped | killed
  final String conversationId;
  final String task;
}

class SwarmThreadInfo {
  const SwarmThreadInfo({
    required this.id,
    required this.title,
    required this.goal,
    required this.tasks,
  });

  final String id;
  final String title;
  final String goal;
  final List<String> tasks;
}

class SwarmBoardMessage {
  const SwarmBoardMessage({
    required this.author,
    required this.body,
    this.timestamp = '',
    this.mentions = const [],
    this.screenshots = const [],
  });

  final String author;
  final String body;
  final String timestamp;
  final List<String> mentions;
  final List<SwarmScreenshotEntry> screenshots;
}

class SwarmScreenshotEntry {
  const SwarmScreenshotEntry({
    required this.path,
    required this.caption,
    required this.author,
    this.timestamp = '',
    this.baseDir,
  });

  final String path;
  final String caption;
  final String author;
  final String timestamp;
  final String? baseDir;
}

class SwarmSnapshot {
  const SwarmSnapshot({
    this.title = '',
    this.goalTitle = '',
    this.goalLine = '',
    this.workers = const [],
    this.threads = const [],
    this.messages = const [],
    this.messagesTruncated = false,
    this.screenshots = const [],
  });

  final String title;
  final String goalTitle;
  final String goalLine;
  final List<SwarmWorkerInfo> workers;
  final List<SwarmThreadInfo> threads;
  final List<SwarmBoardMessage> messages;
  final bool messagesTruncated;
  final List<SwarmScreenshotEntry> screenshots;

  bool get isEmpty =>
      title.isEmpty &&
      goalTitle.isEmpty &&
      goalLine.isEmpty &&
      workers.isEmpty &&
      threads.isEmpty &&
      messages.isEmpty &&
      screenshots.isEmpty;

  static final RegExp _screenshotLineRe = RegExp(
    r'^\s*Screenshot:\s*([^|\r\n]+?)(?:\s*\|\s*(.+))?$',
    multiLine: true,
    caseSensitive: false,
  );
  static final RegExp _mentionRe = RegExp(
    r'(?<![a-z0-9_.-])@([a-z0-9_-]+)',
    caseSensitive: false,
  );
  static final RegExp _windowsDrivePathRe = RegExp(r'^[a-zA-Z]:');

  static String _normalizeMemberState(Map<dynamic, dynamic> member) =>
      (member['state'] ?? member['phase'] ?? member['status'] ?? 'waiting')
          .toString()
          .trim()
          .toLowerCase()
          .replaceAll('swarm_member_phase_', '');

  /// Parses raw `swarm.json`, `plan.json`, and `board.jsonl` contents into a
  /// structured [SwarmSnapshot]. When [baseDir] is provided, relative
  /// screenshot paths are resolved against it instead of the process CWD.
  static SwarmSnapshot parse({
    Map<String, dynamic>? swarmJson,
    Map<String, dynamic>? planJson,
    String? boardJsonl,
    String? baseDir,
  }) {
    final title = swarmJson?['title']?.toString().trim() ?? '';
    final goal = planJson?['goal'] as Map<String, dynamic>?;
    final goalTitle = goal?['title']?.toString().trim() ?? '';
    final goalLine = goal?['line']?.toString().trim() ?? '';

    final taskMap = <String, String>{};
    final rawTasks = planJson?['tasks'];
    if (rawTasks is Map) {
      rawTasks.forEach((k, v) {
        final key = k.toString().trim();
        final val = v?.toString().trim() ?? '';
        if (key.isNotEmpty) taskMap[key] = val;
      });
    }

    final threads = <SwarmThreadInfo>[];
    final rawThreads = planJson?['threads'];
    if (rawThreads is List) {
      for (final item in rawThreads) {
        if (item is! Map) continue;
        final tTasks = (item['tasks'] as List<dynamic>? ?? const [])
            .map((e) => e.toString().trim())
            .where((s) => s.isNotEmpty)
            .toList();
        threads.add(SwarmThreadInfo(
          id: item['id']?.toString() ?? '',
          title: item['title']?.toString() ?? '',
          goal: item['goal']?.toString() ?? '',
          tasks: tTasks,
        ));
      }
    }

    final workersByName = <String, SwarmWorkerInfo>{};
    final rawMembers = swarmJson?['members'] ??
        swarmJson?['workers'] ??
        swarmJson?['roster'];
    if (rawMembers is List) {
      for (final m in rawMembers) {
        if (m is! Map) continue;
        final name = (m['name'] ?? m['memberName'] ?? '').toString().trim();
        if (name.isEmpty) continue;
        workersByName[name] = SwarmWorkerInfo(
          name: name,
          role: m['role']?.toString() ?? '',
          model: m['model']?.toString() ?? '',
          state: _normalizeMemberState(m),
          conversationId:
              (m['conversationId'] ?? m['conversation_id'] ?? '').toString(),
          task: taskMap[name] ?? '',
        );
      }
    } else if (rawMembers is Map) {
      rawMembers.forEach((k, v) {
        final name = k.toString().trim();
        if (name.isEmpty || v is! Map) return;
        workersByName[name] = SwarmWorkerInfo(
          name: name,
          role: v['role']?.toString() ?? '',
          model: v['model']?.toString() ?? '',
          state: _normalizeMemberState(v),
          conversationId:
              (v['conversationId'] ?? v['conversation_id'] ?? '').toString(),
          task: taskMap[name] ?? '',
        );
      });
    }

    // Ensure workers named in plan.json tasks also appear even if swarm.json is absent.
    for (final entry in taskMap.entries) {
      workersByName.putIfAbsent(
        entry.key,
        () => SwarmWorkerInfo(name: entry.key, task: entry.value),
      );
    }

    const maxMessages = 500;
    var messagesTruncated = false;
    final messages = ListQueue<SwarmBoardMessage>();
    if (boardJsonl != null) {
      for (final rawLine in LineSplitter.split(boardJsonl)) {
        final line = rawLine.trim();
        if (line.isEmpty) continue;
        try {
          final decoded = jsonDecode(line);
          if (decoded is! Map) continue;
          final author = (decoded['from'] ??
                  decoded['author'] ??
                  decoded['sender'] ??
                  decoded['member'] ??
                  'coordinator')
              .toString()
              .trim();
          final body = (decoded['body'] ??
                  decoded['text'] ??
                  decoded['message'] ??
                  decoded['content'] ??
                  '')
              .toString()
              .trim();
          final ts = (decoded['timestamp'] ??
                  decoded['time'] ??
                  decoded['createdAt'] ??
                  decoded['ts'] ??
                  '')
              .toString()
              .trim();
          if (body.isEmpty) continue;

          final mentions = _mentionRe
              .allMatches(body)
              .map((m) => (m.group(1) ?? '').toLowerCase())
              .where((s) => s.isNotEmpty)
              .toSet()
              .toList();

          final msgShots = <SwarmScreenshotEntry>[];
          for (final match in _screenshotLineRe.allMatches(body)) {
            final shotPath = (match.group(1) ?? '').trim();
            final caption = (match.group(2) ?? '').trim();
            if (shotPath.isNotEmpty) {
              String? resolvedPath;
              if (baseDir != null && baseDir.isNotEmpty) {
                final normalizedBase = p.normalize(baseDir);
                if (p.isAbsolute(shotPath)) {
                  final candidate = p.normalize(shotPath);
                  if (p.isWithin(normalizedBase, candidate)) {
                    resolvedPath = candidate;
                  }
                } else if (!_windowsDrivePathRe.hasMatch(shotPath)) {
                  final candidate = p.normalize(
                    p.join(normalizedBase, shotPath),
                  );
                  if (p.isWithin(normalizedBase, candidate)) {
                    resolvedPath = candidate;
                  }
                }
              } else {
                resolvedPath = shotPath;
              }
              if (resolvedPath != null) {
                final entry = SwarmScreenshotEntry(
                  path: resolvedPath,
                  caption: caption.isEmpty ? p.basename(shotPath) : caption,
                  author: author,
                  timestamp: ts,
                  baseDir: (baseDir != null && baseDir.isNotEmpty)
                      ? p.normalize(baseDir)
                      : null,
                );
                msgShots.add(entry);
              }
            }
          }

          if (messages.length == maxMessages) {
            messages.removeFirst();
            messagesTruncated = true;
          }
          messages.addLast(
            SwarmBoardMessage(
              author: author,
              body: body,
              timestamp: ts,
              mentions: mentions,
              screenshots: msgShots,
            ),
          );
        } catch (e) {
          reportCaughtError('SWARM_BOARD_LINE', e, null, 'DEBUG');
        }
      }
    }

    return SwarmSnapshot(
      title: title,
      goalTitle: goalTitle,
      goalLine: goalLine,
      workers: workersByName.values.toList(),
      threads: threads,
      messages: messages.toList(),
      messagesTruncated: messagesTruncated,
      screenshots: [for (final message in messages) ...message.screenshots],
    );
  }
}

const int _kMaxSwarmScreenshotBytes = 15 * 1024 * 1024;

@visibleForTesting
Future<File?> debugResolveContainedScreenshotFile(
  String path,
  String? baseDir,
) => _resolveContainedScreenshotFile(path, baseDir);

Future<File?> _resolveContainedScreenshotFile(
  String path,
  String? baseDir,
) async {
  if (baseDir == null || baseDir.isEmpty) return null;
  final file = File(path);
  try {
    final stat = await file.stat();
    const fileTypeMask = 0xf000;
    const regularFileType = 0x8000;
    if (stat.type != FileSystemEntityType.file ||
        (!Platform.isWindows && (stat.mode & fileTypeMask) != regularFileType) ||
        stat.size > _kMaxSwarmScreenshotBytes) {
      return null;
    }
    final resolvedBase = await Directory(baseDir).resolveSymbolicLinks();
    final resolvedFile = await file.resolveSymbolicLinks();
    if (!p.isWithin(resolvedBase, resolvedFile)) return null;
    return File(resolvedFile);
  } on FileSystemException catch (e, st) {
    reportCaughtError('SWARM_SCREENSHOT', e, st, 'DEBUG');
    return null;
  }
}

const int _kMaxSwarmFileBytes = 2 * 1024 * 1024;

@visibleForTesting
String? debugSwarmBrainRoot;

@visibleForTesting
bool debugIsSafeCascadeSegment(String cascadeId) =>
    _isSafeCascadeSegment(cascadeId);

@visibleForTesting
Future<String?> debugReadBoardTail(File file) => _readBoardTail(file);

bool _isSafeCascadeSegment(String cascadeId) {
  if (cascadeId.isEmpty || cascadeId == '.' || cascadeId == '..') {
    return false;
  }
  if (cascadeId.endsWith('.') ||
      cascadeId.endsWith(' ') ||
      cascadeId.contains(':') ||
      cascadeId.contains('/') ||
      cascadeId.contains(r'\') ||
      cascadeId.contains('\x00') ||
      p.isAbsolute(cascadeId) ||
      p.isRootRelative(cascadeId)) {
    return false;
  }
  return p.basename(cascadeId) == cascadeId;
}

Future<String?> _readBoardTail(File file) async {
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  if (type != FileSystemEntityType.file) return null;
  final raf = await file.open();
  try {
    final total = await raf.length();
    if (total <= 0) return '';
    final truncated = total > _kMaxSwarmFileBytes;
    final start = truncated ? total - _kMaxSwarmFileBytes : 0;
    if (start > 0) await raf.setPosition(start);
    final bytes = await raf.read(total - start);
    var text = utf8.decode(bytes, allowMalformed: true);
    if (truncated) {
      final nl = text.indexOf('\n');
      text = nl >= 0 ? text.substring(nl + 1) : '';
    }
    return text;
  } finally {
    await raf.close();
  }
}

@visibleForTesting
Future<Map<String, dynamic>?> debugReadBoundedSwarmJson(
  File file, {
  String diagTag = 'SWARM_JSON',
}) => _readBoundedSwarmJson(file, diagTag);

Future<Map<String, dynamic>?> _readBoundedSwarmJson(
  File file,
  String diagTag,
) async {
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  if (type != FileSystemEntityType.file) return null;
  RandomAccessFile? raf;
  try {
    raf = await file.open();
    final bytes = await raf.read(_kMaxSwarmFileBytes + 1);
    if (bytes.length > _kMaxSwarmFileBytes) {
      reportCaughtError(
        diagTag,
        'Swarm metadata exceeds $_kMaxSwarmFileBytes bytes',
        null,
        'WARN',
      );
      return null;
    }
    final dec = jsonDecode(utf8.decode(bytes));
    return dec is Map<String, dynamic> ? dec : null;
  } catch (e) {
    reportCaughtError(diagTag, e, null, 'DEBUG');
    return null;
  } finally {
    await raf?.close();
  }
}

Future<SwarmSnapshot> _parseSwarmBoard(
  String boardPath,
  Map<String, dynamic>? swarmJson,
  Map<String, dynamic>? planJson,
) => Isolate.run(() async {
  final file = File(boardPath);
  return SwarmSnapshot.parse(
    swarmJson: swarmJson,
    planJson: planJson,
    boardJsonl: await _readBoardTail(file),
    baseDir: p.dirname(boardPath),
  );
});

/// Native Swarm UI pane displaying Overview (goal + threads + worker roster),
/// Message Board (`board.jsonl`), and Screenshot Timeline.
class SwarmPanel extends StatefulWidget {
  const SwarmPanel({
    super.key,
    required this.controller,
  });

  final AgyController controller;

  @visibleForTesting
  static bool debugIsOpeningScreenshot(State<SwarmPanel> state) =>
      (state as _SwarmPanelState)._openingScreenshot;

  @override
  State<SwarmPanel> createState() => _SwarmPanelState();
}

class _SwarmPanelState extends State<SwarmPanel> {
  int _subTab = 0; // 0 = Overview, 1 = Board, 2 = Timeline
  (AgyController, int, String?, String?)? _loadedScope;
  late Listenable _scopeChanges;
  int _loadRequest = 0;
  bool _loading = false;
  bool _openingScreenshot = false;
  SwarmSnapshot _snapshot = const SwarmSnapshot();
  String _filterWorker = '';
  final Map<(String, String?), Future<File?>> _screenshotFileFutures = {};

  Future<File?> _screenshotFileFor(SwarmScreenshotEntry s) =>
      _screenshotFileFutures.putIfAbsent(
        (s.path, s.baseDir),
        () => _resolveContainedScreenshotFile(s.path, s.baseDir),
      );

  @override
  void initState() {
    super.initState();
    _listenToScope();
  }

  @override
  void didUpdateWidget(covariant SwarmPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      _scopeChanges.removeListener(_syncScope);
      _listenToScope();
    } else {
      _syncScope();
    }
  }

  @override
  void dispose() {
    _scopeChanges.removeListener(_syncScope);
    super.dispose();
  }

  (AgyController, int, String?, String?) get _currentScope => (
    widget.controller,
    widget.controller.workspaceGeneration,
    widget.controller.settings.activeWorkspaceUri,
    widget.controller.activeCascadeId,
  );

  void _listenToScope() {
    final controller = widget.controller;
    _scopeChanges = Listenable.merge([
      controller.workspaceChanges,
      controller.settingsChanges,
      controller.conversationChanges,
    ]);
    _scopeChanges.addListener(_syncScope);
    _syncScope();
  }

  void _syncScope() {
    if (_currentScope != _loadedScope) _loadSwarmData();
  }

  Future<Directory?> _resolveSwarmDir(String cascadeId) async {
    if (!_isSafeCascadeSegment(cascadeId)) return null;
    final overrideRoot = debugSwarmBrainRoot;
    final String brainRoot;
    if (overrideRoot != null && overrideRoot.isNotEmpty) {
      brainRoot = overrideRoot;
    } else {
      final home =
          Platform.environment['USERPROFILE'] ??
          Platform.environment['HOME'] ??
          '';
      if (home.isEmpty) return null;
      brainRoot = p.join(home, '.gemini', 'antigravity', 'brain');
    }
    final normRoot = p.normalize(brainRoot);
    final brainDir = p.normalize(p.join(normRoot, cascadeId));
    if (!p.isWithin(normRoot, brainDir)) return null;
    final candidates = [
      Directory(p.join(brainDir, '.system_generated', 'swarm')),
      Directory(p.join(brainDir, 'swarm')),
    ];
    for (final dir in candidates) {
      if (await dir.exists()) return dir;
    }
    return null;
  }

  Future<void> _loadSwarmData() async {
    final request = ++_loadRequest;
    final scope = _currentScope;
    final cid = scope.$4;
    bool isCurrent() =>
        mounted && scope == _currentScope && request == _loadRequest;
    setState(() {
      if (scope != _loadedScope) {
        _snapshot = const SwarmSnapshot();
        _filterWorker = '';
        _screenshotFileFutures.clear();
        _loadedScope = scope;
      }
      _loading = cid != null && cid.isNotEmpty;
    });
    if (cid == null || cid.isEmpty) return;
    try {
      final dir = await _resolveSwarmDir(cid);
      if (!isCurrent()) return;
      Map<String, dynamic>? swarmJson;
      Map<String, dynamic>? planJson;
      SwarmSnapshot? parsed;

      if (dir != null) {
        swarmJson = await _readBoundedSwarmJson(
          File(p.join(dir.path, 'swarm.json')),
          'SWARM_JSON',
        );
        planJson = await _readBoundedSwarmJson(
          File(p.join(dir.path, 'plan.json')),
          'SWARM_PLAN',
        );
        if (!isCurrent()) return;
        try {
          parsed = await _parseSwarmBoard(
            p.join(dir.path, 'board.jsonl'),
            swarmJson,
            planJson,
          );
        } on FileSystemException catch (e) {
          reportCaughtError('SWARM_BOARD', e, null, 'DEBUG');
        }
      }

      final snapshot =
          parsed ??
          SwarmSnapshot.parse(
            swarmJson: swarmJson,
            planJson: planJson,
            baseDir: dir?.path,
          );
      if (isCurrent()) {
        setState(() {
          _screenshotFileFutures.clear();
          _snapshot = snapshot;
          _loading = false;
        });
      }
    } catch (e) {
      reportCaughtError('SWARM_LOAD', e, null, 'DEBUG');
      if (isCurrent()) setState(() => _loading = false);
    }
  }

  Color _stateColor(String state, ColorScheme scheme) {
    return switch (state.toLowerCase()) {
      'working' || 'running' || 'active' => scheme.primary,
      'waiting' || 'idle' => scheme.tertiary,
      'killed' || 'failed' || 'error' => scheme.error,
      _ => scheme.onSurfaceVariant,
    };
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final snap = _snapshot;

    if (_loading && snap.isEmpty) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (snap.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Symbols.hub_rounded,
                size: 36,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
              ),
              const SizedBox(height: 12),
              Text(
                context.tr('No active swarm in this conversation'),
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              const SizedBox(height: 6),
              Text(
                context.tr('Use /swarm in chat to coordinate multiple worker agents on a shared message board.'),
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
              ),
              const SizedBox(height: 14),
              FilledButton.tonalIcon(
                onPressed: _loadSwarmData,
                icon: const Icon(Symbols.refresh_rounded, size: 16),
                label: Text(context.tr('Refresh')),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
          child: Row(
            children: [
              Icon(Symbols.hub_rounded, size: 16, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  snap.title.isNotEmpty
                      ? snap.title
                      : (snap.goalTitle.isNotEmpty ? snap.goalTitle : context.tr('Swarm')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
              IconButton(
                tooltip: context.tr('Refresh swarm state'),
                onPressed: _loadSwarmData,
                icon: const Icon(Symbols.refresh_rounded, size: 16),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
          child: Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              _pillTab(context, 0, context.tr('Overview')),
              _pillTab(
                context,
                1,
                snap.messagesTruncated
                    ? context.tr('Board ({0}+)', [snap.messages.length])
                    : context.tr('Board ({0})', [snap.messages.length]),
              ),
              _pillTab(context, 2, context.tr('Timeline ({0})', [snap.screenshots.length])),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: switch (_subTab) {
            0 => _buildOverview(context, snap),
            1 => _buildBoard(context, snap),
            _ => _buildTimeline(context, snap),
          },
        ),
      ],
    );
  }

  Widget _pillTab(BuildContext context, int idx, String label) {
    final scheme = Theme.of(context).colorScheme;
    final active = _subTab == idx;
    const shape = BorderRadius.all(Radius.circular(7));
    return Semantics(
      selected: active,
      child: Material(
        color: active ? scheme.secondaryContainer : Colors.transparent,
        borderRadius: shape,
        animationDuration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : ExpressiveMotion.durationFast,
        child: InkWell(
          borderRadius: shape,
          onTap: () => setState(() => _subTab = idx),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 32),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                child: Text(
                  label,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: active
                        ? scheme.onSecondaryContainer
                        : scheme.onSurfaceVariant,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _promptDirectAgentMessage(
    BuildContext context,
    SwarmWorkerInfo worker,
  ) async {
    final textCtrl = TextEditingController();
    try {
      final msg = await showManagedDialog<String>(
        context: context,
        builder: (dCtx) => AlertDialog(
          title: Text(dCtx.tr('Message to {0}', [worker.name])),
          content: TextField(
            controller: textCtrl,
            autofocus: true,
            maxLines: 3,
            decoration: InputDecoration(
              hintText: dCtx.tr('Enter message for agent…'),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dCtx).pop(),
              child: Text(dCtx.tr('Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dCtx).pop(textCtrl.text.trim()),
              child: Text(dCtx.tr('Send')),
            ),
          ],
        ),
      );
      if (msg == null || msg.isEmpty || !context.mounted) return;
      final ok = await widget.controller.sendAgentMessage(
        recipient: worker.conversationId,
        content: msg,
        senderId: widget.controller.activeCascadeId,
        displayTitle: worker.name,
      );
      if (ok && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('Message sent to agent.'))),
        );
      }
    } finally {
      textCtrl.dispose();
    }
  }

  Widget _buildOverview(BuildContext context, SwarmSnapshot snap) {
    final scheme = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(8),
      children: [
        if (snap.goalTitle.isNotEmpty || snap.goalLine.isNotEmpty)
          Container(
            padding: const EdgeInsets.all(8),
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'GOAL',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.primary,
                        letterSpacing: 0.8,
                        fontWeight: FontWeight.w700,
                      ),
                ),
                if (snap.goalTitle.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    snap.goalTitle,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                ],
                if (snap.goalLine.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    snap.goalLine,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                  ),
                ],
              ],
            ),
          ),
        if (snap.workers.isNotEmpty) ...[
          Text(
            context.tr('WORKERS ({0})', [snap.workers.length]),
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  letterSpacing: 0.7,
                  fontWeight: FontWeight.w600,
                ),
          ),
          const SizedBox(height: 8),
          for (final w in snap.workers)
            _SwarmWorkerTile(
              worker: w,
              stateColor: _stateColor(w.state, scheme),
              onMessage: w.conversationId.isNotEmpty
                  ? () => _promptDirectAgentMessage(context, w)
                  : null,
              onTap: w.conversationId.isNotEmpty
                  ? () => widget.controller.openSplitConversation(
                      w.conversationId,
                    )
                  : () => setState(() {
                      _filterWorker = w.name;
                      _subTab = 1;
                    }),
            ),
          const SizedBox(height: 8),
        ],
        if (snap.threads.isNotEmpty) ...[
          Text(
            context.tr('THREADS ({0})', [snap.threads.length]),
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  letterSpacing: 0.7,
                  fontWeight: FontWeight.w600,
                ),
          ),
          const SizedBox(height: 8),
          for (final t in snap.threads)
            Container(
              padding: const EdgeInsets.all(8),
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    t.title.isEmpty ? context.tr('Thread') : t.title,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                  if (t.goal.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      t.goal,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                    ),
                  ],
                  if (t.tasks.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final worker in t.tasks)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerHigh,
                              borderRadius: ExpressiveShape.radius(
                                ExpressiveShape.full,
                              ),
                            ),
                            child: Text(
                              '@$worker',
                              style: Theme.of(context)
                                  .textTheme
                                  .labelSmall
                                  ?.copyWith(color: scheme.primary),
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildBoard(BuildContext context, SwarmSnapshot snap) {
    final scheme = Theme.of(context).colorScheme;
    final filterLower = _filterWorker.toLowerCase();
    final filtered = filterLower.isEmpty
        ? snap.messages
        : snap.messages
            .where((m) =>
                m.author.toLowerCase() == filterLower ||
                m.mentions.any((name) => name.toLowerCase() == filterLower))
            .toList();

    return Column(
      children: [
        if (snap.messagesTruncated)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(
                context.tr('Showing latest {0} messages', [snap.messages.length]),
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        if (_filterWorker.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    context.tr('Filtered by @{0}', [_filterWorker]),
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: scheme.primary,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() => _filterWorker = ''),
                  child: Text(context.tr('Clear')),
                ),
              ],
            ),
          ),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: Text(
                    context.tr('No board messages yet.'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(8),
                  itemCount: filtered.length,
                  itemBuilder: (context, idx) {
                    final m = filtered[idx];
                    return Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerLow,
                        borderRadius:
                            ExpressiveShape.radius(ExpressiveShape.small),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '@${m.author}',
                                style: Theme.of(context)
                                    .textTheme
                                    .labelMedium
                                    ?.copyWith(
                                      color: scheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                              if (m.timestamp.isNotEmpty)
                                Text(
                                  m.timestamp,
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelSmall
                                      ?.copyWith(
                                        color: scheme.onSurfaceVariant,
                                      ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 5),
                          SelectableText(
                            m.body,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildTimeline(BuildContext context, SwarmSnapshot snap) {
    final scheme = Theme.of(context).colorScheme;
    if (snap.screenshots.isEmpty) {
      return Center(
        child: Text(
          context.tr('No flagged screenshots in board messages.'),
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(8),
      itemCount: snap.screenshots.length,
      itemBuilder: (context, idx) {
        final s = snap.screenshots[idx];
        Widget unavailable(BuildContext context) => Padding(
          padding: const EdgeInsets.all(8),
          child: Text(
            context.tr('Unable to load image: {0}', [s.path]),
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: scheme.error),
          ),
        );
        Future<void> openScreenshot() async {
          if (_openingScreenshot) return;
          _openingScreenshot = true;
          try {
            final scope = _currentScope;
            final request = _loadRequest;
            final resolvedFile = await _resolveContainedScreenshotFile(
              s.path,
              s.baseDir,
            );
            if (resolvedFile == null ||
                !context.mounted ||
                !mounted ||
                scope != _currentScope ||
                request != _loadRequest) {
              return;
            }
            await showManagedDialog<void>(
              context: context,
              builder: (dialogContext) => Dialog(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: InteractiveViewer(
                        child: Image.file(
                          resolvedFile,
                          fit: BoxFit.contain,
                          cacheWidth: boundedImageCachePxForDpr(
                            1920,
                            MediaQuery.devicePixelRatioOf(
                              dialogContext,
                            ),
                            maxPx: 2560,
                          ),
                          errorBuilder: (context, _, _) =>
                              unavailable(context),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(8),
                      child: Text(
                        '${s.caption} (@${s.author})',
                        style: Theme.of(dialogContext)
                            .textTheme
                            .bodySmall,
                      ),
                    ),
                  ],
                ),
              ),
            );
          } finally {
            _openingScreenshot = false;
          }
        }
        return Container(
          margin: const EdgeInsets.only(bottom: 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                container: true,
                button: true,
                label: context.tr('Open screenshot: {0}', [s.caption]),
                onTap: () => unawaited(openScreenshot()),
                excludeSemantics: true,
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    focusColor: scheme.primary,
                    onTap: () => unawaited(openScreenshot()),
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 180),
                        child: FutureBuilder<File?>(
                          future: _screenshotFileFor(s),
                          builder: (context, snapshot) {
                            if (snapshot.connectionState !=
                                ConnectionState.done) {
                              return const SizedBox(height: 60);
                            }
                            final resolved = snapshot.data;
                            if (resolved == null) {
                              return unavailable(context);
                            }
                            return Image.file(
                              resolved,
                              fit: BoxFit.cover,
                              cacheHeight: boundedImageCachePxForDpr(
                                180,
                                MediaQuery.devicePixelRatioOf(context),
                              ),
                              errorBuilder: (context, _, _) =>
                                  unavailable(context),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(8),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      s.caption,
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                    Text(
                      '@${s.author}',
                      style: Theme.of(context).textTheme.labelSmall
                          ?.copyWith(color: scheme.primary),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SwarmWorkerTile extends StatelessWidget {
  const _SwarmWorkerTile({
    required this.worker,
    required this.stateColor,
    required this.onTap,
    this.onMessage,
  });

  final SwarmWorkerInfo worker;
  final Color stateColor;
  final VoidCallback onTap;
  final VoidCallback? onMessage;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    const shape = BorderRadius.all(Radius.circular(7));
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Material(
        color: scheme.surfaceContainerLow,
        borderRadius: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: shape,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: LayoutBuilder(
              builder: (context, constraints) => Row(
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: stateColor,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 2,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              worker.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (worker.model.isNotEmpty)
                              Text(
                                worker.model,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                        if (worker.task.isNotEmpty)
                          Text(
                            worker.task,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (onMessage != null)
                    IconButton(
                      tooltip: context.tr('Message agent'),
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints.tightFor(
                        width: 28,
                        height: 28,
                      ),
                      padding: EdgeInsets.zero,
                      iconSize: 15,
                      onPressed: onMessage,
                      icon: Icon(
                        Symbols.send_rounded,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  const SizedBox(width: 4),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: constraints.maxWidth / 3,
                    ),
                    child: Text(
                      worker.state,
                      textAlign: TextAlign.end,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: stateColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
