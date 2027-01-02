import 'chat.dart';
import 'parsing.dart';

/// Represents a `/goal` entry exposed by `StreamAgentStateUpdates`
/// (`accumulatedSectionsUpdate` with `key == "active_goal"` or `"all_goals"`)
/// or recovered from conversation `/goal` turns.
class ActiveGoalItem {
  const ActiveGoalItem({
    required this.id,
    required this.title,
    required this.isActive,
    this.stepIndex = -1,
  });

  final String id;
  final String title;
  final bool isActive;
  final int stepIndex;

  factory ActiveGoalItem.fromAccumulatedItem(
    Map<String, dynamic> raw, {
    bool forceActive = false,
  }) {
    final renderInfo = raw['renderInfo'] is Map<String, dynamic>
        ? raw['renderInfo'] as Map<String, dynamic>
        : (raw['render_info'] is Map<String, dynamic>
              ? raw['render_info'] as Map<String, dynamic>
              : const <String, dynamic>{});
    final id = (raw['id'] ?? raw['goalId'] ?? raw['goal_id'] ?? '')
        .toString()
        .trim();
    final label = (renderInfo['label'] ??
            raw['label'] ??
            raw['title'] ??
            raw['prompt'] ??
            '')
        .toString()
        .trim();
    final icon = (renderInfo['icon'] ?? '').toString().toLowerCase();
    final status = (raw['status'] ??
            raw['state'] ??
            renderInfo['status'] ??
            '')
        .toString()
        .toUpperCase();
    final isActive =
        forceActive ||
        icon == 'progress_activity' ||
        icon.contains('spinner') ||
        icon.contains('loading') ||
        status == 'ACTIVE' ||
        status == 'GOAL_STATE_ACTIVE' ||
        status == '1' ||
        status.contains('RUNNING');
    final stepIndex =
        ((raw['stepIndex'] ?? raw['step_index']) as num?)?.toInt() ?? -1;
    final effectiveTitle = label.isNotEmpty ? label : (id.isNotEmpty ? id : 'Goal');
    final effectiveId = id.isNotEmpty
        ? id
        : (stepIndex >= 0 ? 'goal-$stepIndex' : effectiveTitle);
    return ActiveGoalItem(
      id: effectiveId,
      title: effectiveTitle,
      isActive: isActive,
      stepIndex: stepIndex,
    );
  }

  ActiveGoalItem copyWith({
    String? title,
    bool? isActive,
    int? stepIndex,
  }) => ActiveGoalItem(
    id: id,
    title: title ?? this.title,
    isActive: isActive ?? this.isActive,
    stepIndex: stepIndex ?? this.stepIndex,
  );
}

/// Represents a background task (terminal command, timer, sub-task) exposed by
/// `StreamAgentStateUpdates` (`backgroundTasksUpdate` /
/// `accumulatedSectionsUpdate[key="background_tasks"]`) or recovered from
/// trajectory steps.
class BackgroundTaskItem {
  const BackgroundTaskItem({
    required this.id,
    required this.label,
    this.command = '',
    this.logUri = '',
    this.stepIndex = -1,
    this.toolName = '',
    this.isRunning = false,
    this.isFailed = false,
    this.isTimer = false,
    this.inlineOutput = '',
    this.exitCode,
  });

  final String id;
  final String label;
  final String command;
  final String logUri;
  final int stepIndex;
  final String toolName;
  final bool isRunning;
  final bool isFailed;
  final bool isTimer;
  final String inlineOutput;
  final int? exitCode;

  String get displayTitle {
    final trimmed = label.trim();
    if (trimmed.isNotEmpty) return trimmed;
    final cmd = command.trim();
    if (cmd.isNotEmpty) return cmd;
    return id;
  }

  String get displayCommand {
    final cmd = command.trim();
    if (cmd.isNotEmpty) return cmd;
    return label.trim();
  }

  static bool _looksLikeTimer(String text, String toolName) {
    final lowerTool = toolName.toLowerCase();
    if (lowerTool.contains('schedule') || lowerTool.contains('timer')) {
      return true;
    }
    final lower = text.toLowerCase();
    return lower.endsWith('timer') ||
        RegExp(r'^\d+[smhd](\s+\d+[smhd])*\s+timer$').hasMatch(lower);
  }

  factory BackgroundTaskItem.fromRunningProto(Map<String, dynamic> raw) {
    final snap = raw['taskSnapshot'] is Map<String, dynamic>
        ? raw['taskSnapshot'] as Map<String, dynamic>
        : (raw['task_snapshot'] is Map<String, dynamic>
              ? raw['task_snapshot'] as Map<String, dynamic>
              : raw);
    final id =
        (snap['taskId'] ??
                snap['task_id'] ??
                raw['taskId'] ??
                raw['task_id'] ??
                raw['id'] ??
                '')
            .toString()
            .trim();
    final stepIndex =
        ((snap['stepIndex'] ?? snap['step_index'] ?? raw['stepIndex']) as num?)
            ?.toInt() ??
        -1;
    final summary = (snap['toolSummary'] ?? snap['tool_summary'] ?? '')
        .toString()
        .trim();
    final desc = (snap['description'] ?? raw['description'] ?? '')
        .toString()
        .trim();
    final toolName = (snap['toolName'] ?? snap['tool_name'] ?? '')
        .toString()
        .trim();
    final logUri = (snap['logUri'] ?? snap['log_uri'] ?? raw['logUri'] ?? '')
        .toString()
        .trim();
    final command = (snap['command'] ?? snap['commandLine'] ?? desc)
        .toString()
        .trim();
    final label = summary.isNotEmpty
        ? summary
        : (desc.isNotEmpty
              ? desc
              : (toolName.isNotEmpty
                    ? toolName
                    : (id.isNotEmpty ? id : 'Task')));
    final effectiveId = id.isNotEmpty
        ? id
        : (stepIndex >= 0 ? 'step-$stepIndex' : label);
    final status = (raw['status'] ?? snap['status'] ?? '')
        .toString()
        .trim()
        .toUpperCase();
    final done =
        status.contains('DONE') ||
        status.contains('COMPLETE') ||
        status.contains('ERROR') ||
        status.contains('FAIL') ||
        status.contains('CANCEL') ||
        status.contains('KILLED') ||
        status.split('_').last == 'INACTIVE';
    final failed = status.contains('ERROR') || status.contains('FAIL');
    return BackgroundTaskItem(
      id: effectiveId,
      label: label,
      command: command,
      logUri: logUri,
      stepIndex: stepIndex,
      toolName: toolName,
      isRunning: !done,
      isFailed: failed,
      isTimer: _looksLikeTimer(label, toolName),
    );
  }

  factory BackgroundTaskItem.fromAccumulatedItem(Map<String, dynamic> raw) {
    final renderInfo = raw['renderInfo'] is Map<String, dynamic>
        ? raw['renderInfo'] as Map<String, dynamic>
        : (raw['render_info'] is Map<String, dynamic>
              ? raw['render_info'] as Map<String, dynamic>
              : const <String, dynamic>{});
    final content = renderInfo['content'] is Map<String, dynamic>
        ? renderInfo['content'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final taskView = content['taskView'] is Map<String, dynamic>
        ? content['taskView'] as Map<String, dynamic>
        : (content['task_view'] is Map<String, dynamic>
              ? content['task_view'] as Map<String, dynamic>
              : const <String, dynamic>{});
    final id = (raw['id'] ?? raw['taskId'] ?? raw['task_id'] ?? '')
        .toString()
        .trim();
    final label = (renderInfo['label'] ?? raw['label'] ?? id).toString().trim();
    final header =
        (taskView['commandLine'] ??
                taskView['command_line'] ??
                taskView['command'] ??
                taskView['header'] ??
                '')
            .toString()
            .trim();
    final logUri = (taskView['logUri'] ?? taskView['log_uri'] ?? '')
        .toString()
        .trim();
    final icon = (renderInfo['icon'] ?? '').toString().toLowerCase();
    final status = (raw['status'] ?? renderInfo['status'] ?? '')
        .toString()
        .trim()
        .toUpperCase();
    final statusValue = status.split('_').last;
    final isFailed =
        icon.contains('error') ||
        icon.contains('fail') ||
        icon.contains('cancel') ||
        icon.contains('close') ||
        status.contains('ERROR') ||
        status.contains('FAIL');
    final isTimer =
        icon.contains('timer') ||
        icon.contains('schedule') ||
        icon.contains('clock') ||
        _looksLikeTimer(label, '');
    final inlineOutput =
        (taskView['output'] ??
                taskView['inlineOutput'] ??
                taskView['inline_output'] ??
                '')
            .toString();
    final stepIndex =
        ((raw['stepIndex'] ??
                    raw['step_index'] ??
                    taskView['stepIndex'] ??
                    taskView['step_index'])
                as num?)
            ?.toInt() ??
        -1;
    final exitCode =
        ((taskView['exitCode'] ?? taskView['exit_code']) as num?)?.toInt();
    final isRunning =
        statusValue != 'INACTIVE' &&
        (statusValue == 'RUNNING' ||
            statusValue == 'ACTIVE' ||
            icon.contains('spinner') ||
            icon.contains('loading'));
    return BackgroundTaskItem(
      id: id.isNotEmpty
          ? id
          : (stepIndex >= 0
                ? 'step-$stepIndex'
                : (label.isNotEmpty ? label : 'task')),
      label: label.isNotEmpty ? label : (header.isNotEmpty ? header : id),
      command: header.isNotEmpty ? header : label,
      logUri: logUri,
      stepIndex: stepIndex,
      isRunning: isRunning,
      isFailed: isFailed || (exitCode != null && exitCode != 0),
      isTimer: isTimer,
      inlineOutput: inlineOutput,
      exitCode: exitCode,
    );
  }

  factory BackgroundTaskItem.fromStep(ChatStep step) {
    final label = step.title.trim().isNotEmpty && step.title != 'Run Command'
        ? step.title.trim()
        : (step.subtitle.trim().isNotEmpty
              ? step.subtitle.trim()
              : (step.text.trim().isNotEmpty ? step.text.trim() : step.rawType));
    final raw = step.raw;
    final rc = raw['runCommand'] is Map<String, dynamic>
        ? raw['runCommand'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final logUri = (rc['logUri'] ??
            rc['log_uri'] ??
            raw['logUri'] ??
            raw['log_uri'] ??
            '')
        .toString()
        .trim();
    final exitCode = step.exitCode ?? (rc['exitCode'] as num?)?.toInt();
    final st = step.status.toUpperCase();
    final failed =
        step.kind == ChatStepKind.error ||
        st.contains('ERROR') ||
        st.contains('FAIL') ||
        (exitCode != null && exitCode != 0);
    final rawCommand =
        (rc['commandLine'] ??
                rc['proposedCommandLine'] ??
                rc['command'] ??
                '')
            .toString()
            .trim();
    final command = rawCommand.isNotEmpty
        ? rawCommand
        : (step.text.trim().isNotEmpty
              ? step.text.trim()
              : (step.subtitle.trim().isNotEmpty ? step.subtitle.trim() : label));
    final toolName =
        (raw['toolName'] ?? raw['tool_name'] ?? step.rawType).toString();
    return BackgroundTaskItem(
      id: 'step-${step.index}',
      label: label.isNotEmpty ? label : 'step-${step.index}',
      command: command,
      logUri: logUri,
      stepIndex: step.index,
      toolName: toolName,
      isRunning: step.isRunning,
      isFailed: failed,
      isTimer: _looksLikeTimer(label, toolName),
      inlineOutput: step.codeOrOutput,
      exitCode: exitCode,
    );
  }

  BackgroundTaskItem copyWith({
    String? label,
    String? command,
    String? logUri,
    int? stepIndex,
    String? toolName,
    bool? isRunning,
    bool? isFailed,
    bool? isTimer,
    String? inlineOutput,
    int? exitCode,
  }) => BackgroundTaskItem(
    id: id,
    label: label ?? this.label,
    command: command ?? this.command,
    logUri: logUri ?? this.logUri,
    stepIndex: stepIndex ?? this.stepIndex,
    toolName: toolName ?? this.toolName,
    isRunning: isRunning ?? this.isRunning,
    isFailed: isFailed ?? this.isFailed,
    isTimer: isTimer ?? this.isTimer,
    inlineOutput: inlineOutput ?? this.inlineOutput,
    exitCode: exitCode ?? this.exitCode,
  );

  /// Normalizes a `file://` URI or local path into a filesystem path if possible.
  String? get localLogPath {
    final trimmed = logUri.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.toLowerCase().startsWith('file:')) {
      final path = fileUriToPath(trimmed).trim();
      return path.isEmpty ? null : path;
    }
    return trimmed;
  }
}

/// Applies a sparse indexed proto update (`indices`, `items`, `totalLength`)
/// while preserving empty (`null`) slots so subsequent sparse updates land at
/// their exact server positions even when they arrive out of index order.
List<T?> applySparseIndexedSlots<T>({
  required List<T?> current,
  required List<dynamic> incoming,
  List<dynamic>? indices,
  int? totalLength,
  required T? Function(dynamic raw) parse,
}) {
  if (indices == null || indices.isEmpty) {
    final full = <T?>[];
    for (final raw in incoming) {
      final parsed = parse(raw);
      if (parsed != null) full.add(parsed);
    }
    if (totalLength != null && totalLength >= 0 && full.length > totalLength) {
      full.removeRange(totalLength, full.length);
    }
    return full;
  }

  final next = List<T?>.from(current);
  final maxLen = totalLength ?? next.length;
  while (next.length < maxLen) {
    next.add(null);
  }
  final count = incoming.length < indices.length
      ? incoming.length
      : indices.length;
  for (var i = 0; i < count; i++) {
    final idx = (indices[i] as num?)?.toInt();
    if (idx == null || idx < 0) continue;
    final parsed = parse(incoming[i]);
    if (parsed == null) continue;
    while (next.length <= idx) {
      next.add(null);
    }
    next[idx] = parsed;
  }
  if (totalLength != null && totalLength >= 0 && next.length > totalLength) {
    next.removeRange(totalLength, next.length);
  }
  return next;
}

/// Applies a sparse indexed proto update (`indices`, `items`, `totalLength`)
/// into a dense list of items, matching Antigravity's `backgroundTasksUpdate`.
List<T> applySparseIndexedList<T>({
  required List<T> current,
  required List<dynamic> incoming,
  List<dynamic>? indices,
  int? totalLength,
  required T? Function(dynamic raw) parse,
}) => [
  for (final item in applySparseIndexedSlots<T>(
    current: List<T?>.from(current),
    incoming: incoming,
    indices: indices,
    totalLength: totalLength,
    parse: parse,
  ))
    ?item,
];
