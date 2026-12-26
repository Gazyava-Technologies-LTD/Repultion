import 'dart:convert';

import '../diag_reporter.dart';

import 'attachment.dart';
import 'parsing.dart';
import 'plugin.dart';

class SlashCommandItem {
  const SlashCommandItem({
    required this.name,
    this.title = '',
    this.description = '',
    this.category = 'server', // builtin | mcp | skill | workflow | server
  });

  final String name;
  final String title;
  final String description;
  final String category;

  String get displayName => name.startsWith('/') ? name.substring(1) : name;

  factory SlashCommandItem.fromJson(Map<String, dynamic> json) {
    final info = json['info'] as Map<String, dynamic>?;
    final rawName = info?['name']?.toString() ??
        json['name']?.toString() ??
        json['title']?.toString() ??
        '';
    return SlashCommandItem(
      name: rawName.startsWith('/') ? rawName : '/$rawName',
      title: json['title']?.toString() ?? rawName,
      description: json['description']?.toString() ?? info?['description']?.toString() ?? '',
      category: rawName.startsWith('mcp:') ? 'mcp' : 'server',
    );
  }
}

enum ChatStepKind {
  userInput,
  plannerResponse,
  runCommand,
  viewFile,
  codeAction,
  search,
  mcpTool,
  notifyUser,
  taskBoundary,
  updateSteps,
  updateFocus,
  error,
  other,
}

class AgentChecklistItem {
  const AgentChecklistItem({
    required this.title,
    required this.status,
  });

  final String title;
  final String status; // pending | in_progress | done | skipped | failed

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AgentChecklistItem &&
          other.title == title &&
          other.status == status;

  @override
  int get hashCode => Object.hash(title, status);
}

String _normalizeToolName(String raw) {
  var name = raw.trim();
  final colon = name.lastIndexOf(':');
  if (colon >= 0 && colon + 1 < name.length) {
    name = name.substring(colon + 1);
  }
  final dot = name.lastIndexOf('.');
  if (dot >= 0 && dot + 1 < name.length) {
    name = name.substring(dot + 1);
  }
  return name.toLowerCase().replaceAll(RegExp(r'[_-]'), '');
}

bool _isStepsToolName(String normalized) => const {
  'updatesteps',
  'setsteps',
  'plansteps',
  'updatetodos',
  'writetodos',
  'todowrite',
}.contains(normalized);

bool _isFocusToolName(String normalized) =>
    normalized == 'updatefocus' || normalized == 'setfocus';

Map<String, dynamic>? _decodeJsonObject(Object? raw, String tag) {
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) {
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }
  if (raw is String && raw.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
    } catch (e) {
      reportCaughtError(tag, e, null, 'DEBUG');
    }
  }
  return null;
}

Map<String, dynamic>? _extractToolCallArgs(Map<String, dynamic>? toolCall) {
  if (toolCall == null) return null;
  final fromArguments = _decodeJsonObject(toolCall['arguments'], 'STEP_ARGS');
  if (fromArguments != null) return fromArguments;
  final fromArgs = _decodeJsonObject(toolCall['args'], 'STEP_ARGS');
  if (fromArgs != null) return fromArgs;
  final fromJson = _decodeJsonObject(toolCall['argumentsJson'], 'STEP_ARGS');
  if (fromJson != null) return fromJson;
  return _decodeJsonObject(toolCall['input'], 'STEP_ARGS');
}

String _normalizeChecklistStatus(Object? raw, {Map? item}) {
  if (raw is int) {
    return switch (raw) {
      2 => 'in_progress',
      3 => 'done',
      4 => 'skipped',
      5 => 'failed',
      _ => 'pending',
    };
  }
  if (raw is bool) {
    return raw ? 'done' : 'pending';
  }
  final text = raw?.toString().trim() ?? '';
  if (text.isNotEmpty) {
    final compact = text.toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');
    if (compact.contains('inprogress') ||
        compact.contains('running') ||
        compact.contains('active') ||
        compact.contains('working')) {
      return 'in_progress';
    }
    if (compact.contains('done') ||
        compact.contains('complete') ||
        compact.contains('finished')) {
      return 'done';
    }
    if (compact.contains('skip') || compact.contains('cancel')) {
      return 'skipped';
    }
    if (compact.contains('fail') || compact.contains('error')) {
      return 'failed';
    }
    if (compact.contains('pending') ||
        compact.contains('todo') ||
        compact.contains('notstarted') ||
        compact.contains('unspecified')) {
      return 'pending';
    }
  }
  if (item != null) {
    if (item['done'] == true || item['completed'] == true) {
      return 'done';
    }
  }
  return 'pending';
}

List<AgentChecklistItem> _parseChecklistItems(Object? raw) {
  Object? value = raw;
  if (value is String && value.trim().isNotEmpty) {
    try {
      value = jsonDecode(value);
    } catch (e) {
      reportCaughtError('STEP_CHECKLIST', e, null, 'DEBUG');
      return const [];
    }
  }
  if (value is Map) {
    for (final key in const ['steps', 'items', 'tasks', 'todos', 'checklist']) {
      if (value.containsKey(key)) {
        return _parseChecklistItems(value[key]);
      }
    }
    return const [];
  }
  if (value is! List) return const [];
  final items = <AgentChecklistItem>[];
  for (final entry in value) {
    if (entry is String) {
      final title = entry.trim();
      if (title.isNotEmpty) {
        items.add(AgentChecklistItem(title: title, status: 'pending'));
      }
      continue;
    }
    if (entry is Map) {
      String title = '';
      for (final key in const [
        'title',
        'label',
        'text',
        'description',
        'content',
        'name',
        'task',
      ]) {
        final candidate = entry[key]?.toString().trim() ?? '';
        if (candidate.isNotEmpty) {
          title = candidate;
          break;
        }
      }
      if (title.isEmpty) continue;
      final status = _normalizeChecklistStatus(
        entry['status'] ?? entry['state'],
        item: entry,
      );
      items.add(AgentChecklistItem(title: title, status: status));
    }
  }
  return items;
}

String _extractFocusString(Object? raw) {
  if (raw is String) return raw.trim();
  final map = _decodeJsonObject(raw, 'STEP_ARGS');
  if (map == null) return '';
  for (final key in const ['focus', 'text', 'title', 'message', 'status']) {
    final value = map[key]?.toString().trim() ?? '';
    if (value.isNotEmpty) return value;
  }
  return '';
}

class ChatStep {
  const ChatStep({
    required this.index,
    required this.kind,
    required this.rawType,
    required this.status,
    this.text = '',
    this.thinking = '',
    this.thinkingDuration,
    this.startedAt,
    this.completedAt,
    this.messageId = '',
    this.modelLabel = '',
    this.title = '',
    this.subtitle = '',
    this.codeOrOutput = '',
    this.fileUri,
    this.exitCode,
    this.isArtifact = false,
    this.waitingForInteraction = false,
    this.requestedInteraction,
    this.mediaBase64 = const [],
    this.checklistItems = const [],
    this.inlineChecklistItems = const [],
    this.inlineFocus = '',
    this.mcpAppView,
    this.mcpServerName = '',
    this.mcpToolName = '',
    this.mcpToolArgsJson = '',
    this.mcpProgressMessage = '',
    this.mcpProgress,
    this.mcpProgressTotal,
    this.raw = const {},
  });

  final int index;
  final ChatStepKind kind;
  final String rawType;
  final String status;
  final String text;
  final String thinking;
  final Duration? thinkingDuration;
  final DateTime? startedAt;
  final DateTime? completedAt;
  final String messageId;
  final String modelLabel;
  final String title;
  final String subtitle;
  final String codeOrOutput;
  final String? fileUri;
  final int? exitCode;
  final bool isArtifact;
  final bool waitingForInteraction;
  final Map<String, dynamic>? requestedInteraction;
  final List<PendingAttachment> mediaBase64;
  final List<AgentChecklistItem> checklistItems;
  final List<AgentChecklistItem> inlineChecklistItems;
  final String inlineFocus;
  final McpAppViewInfo? mcpAppView;
  final String mcpServerName;
  final String mcpToolName;
  final String mcpToolArgsJson;
  final String mcpProgressMessage;
  final double? mcpProgress;
  final double? mcpProgressTotal;
  final Map<String, dynamic> raw;

  bool get isRunning =>
      status.contains('RUNNING') ||
      status.contains('GENERATING') ||
      (status.contains('PENDING') &&
          !waitingForInteraction &&
          requestedInteraction?.isNotEmpty != true);

  /// Internal protocol/bookkeeping steps that Antigravity 2.0 hides from the
  /// user-facing timeline (e.g. `SYSTEM_MESSAGE`, `GENERIC`, `CHECKPOINT`).
  bool get isInternalStep {
    if (waitingForInteraction) return false;
    if (kind == ChatStepKind.updateSteps || kind == ChatStepKind.updateFocus) {
      return false;
    }
    final t = rawType.toUpperCase();
    if (t.contains('SYSTEM_MESSAGE') ||
        t.contains('EPHEMERAL') ||
        t.contains('CHECKPOINT') ||
        t.contains('CONVERSATION_HISTORY') ||
        t.contains('USER_STATUS') ||
        t.contains('KNOWLEDGE_ARTIFACTS') ||
        t.contains('FINISH') ||
        t.endsWith('_GENERIC') ||
        t == 'GENERIC') {
      return true;
    }
    if (kind == ChatStepKind.other &&
        text.trim().isEmpty &&
        codeOrOutput.trim().isEmpty &&
        (fileUri == null || fileUri!.isEmpty)) {
      return true;
    }
    return false;
  }

  /// True for intermediate agent work steps that belong inside a collapsible
  /// `Worked for Xs` group (matching Antigravity 2.0).
  bool get isWorkStep {
    if (waitingForInteraction) return false;
    if (kind == ChatStepKind.plannerResponse) {
      // Thinking-only planner steps (tool-call turns with no visible response)
      // belong inside the `Worked for Xs` group.
      return text.trim().isEmpty && mediaBase64.isEmpty;
    }
    return kind == ChatStepKind.viewFile ||
        kind == ChatStepKind.runCommand ||
        kind == ChatStepKind.codeAction ||
        kind == ChatStepKind.search ||
        kind == ChatStepKind.mcpTool ||
        kind == ChatStepKind.other;
  }

  /// Best available duration for thinking/step execution.
  Duration? get effectiveThinkingDuration {
    if (thinkingDuration != null) return thinkingDuration;
    if (startedAt != null && completedAt != null) {
      final diff = completedAt!.difference(startedAt!);
      if (!diff.isNegative) return diff;
    }
    return null;
  }

  static bool isTerminalStepStatus(String status) {
    const prefix = 'CORTEX_STEP_STATUS_';
    final normalized = status.trim().toUpperCase();
    final name = normalized.startsWith(prefix)
        ? normalized.substring(prefix.length)
        : normalized;
    return switch (name) {
      'DONE' ||
      'ERROR' ||
      'CANCEL' ||
      'CANCELED' ||
      'CANCELLED' ||
      'FAIL' ||
      'FAILED' ||
      'SKIP' ||
      'SKIPPED' ||
      'COMPLETED' ||
      'INTERRUPTED' ||
      'CLEARED' ||
      'INVALID' ||
      'HALTED' => true,
      _ => false,
    };
  }

  /// Set [interactionResumed] when execution has resumed and the snapshot still
  /// carries the confirmed request. An explicit waiting status still applies.
  factory ChatStep.fromJson(
    int index,
    Map<String, dynamic> json, {
    bool interactionResumed = false,
  }) {
    final rawType = json['type']?.toString() ?? '';
    final upperType = rawType.toUpperCase();
    final status = json['status']?.toString() ?? '';
    final reqInteraction = json.object('requestedInteraction');
    final waiting =
        !isTerminalStepStatus(status) &&
        (status.toUpperCase().contains('WAITING') ||
            (!interactionResumed &&
                reqInteraction != null &&
                reqInteraction.isNotEmpty));

    final meta = json.object('metadata');
    final startedAt = parseTimestamp(meta?['startedAt']) ??
        parseTimestamp(meta?['createdAt']);
    final completedAt = parseTimestamp(meta?['finishedGeneratingAt']) ??
        parseTimestamp(meta?['completedAt']);
    final toolCall = meta?.object('toolCall');
    final toolCallName = toolCall?['name']?.toString() ?? '';
    final normToolCallName = _normalizeToolName(toolCallName);
    final toolCallArgs = _extractToolCallArgs(toolCall);
    final toolSummary = (meta?['toolSummary']?.toString() ?? '').trim().isNotEmpty
        ? meta!['toolSummary'].toString().trim()
        : (toolCallArgs?['toolSummary']?.toString() ?? '').trim();
    final modelInfo = meta?.object('modelInfo');
    final modelLabel = modelInfo?['displayName']?.toString() ??
        modelInfo?['label']?.toString() ??
        '';

    // Antigravity 2.0 live checklist (`update_steps`) & live focus (`update_focus`)
    // emitted via CortexStepGeneric, dedicated fields, or metadata.toolCall.
    final genericMap = json.object('generic');
    final genericToolName = _normalizeToolName(
      (genericMap?['toolName'] ?? genericMap?['name'])?.toString() ?? '',
    );
    final genericArgs =
        _decodeJsonObject(genericMap?['args'], 'STEP_ARGS') ??
        _decodeJsonObject(genericMap?['arguments'], 'STEP_ARGS') ??
        _decodeJsonObject(genericMap?['argumentsJson'], 'STEP_ARGS') ??
        _decodeJsonObject(genericMap?['payload'], 'STEP_ARGS') ??
        _decodeJsonObject(genericMap?['input'], 'STEP_ARGS');

    Object? rawStepsPayload;
    for (final key in const [
      'updateSteps',
      'update_steps',
      'planSteps',
      'plan_steps',
      'stepChecklist',
      'step_checklist',
      'checklist',
      'todoList',
      'todo_list',
    ]) {
      if (json[key] != null) {
        rawStepsPayload = json[key];
        break;
      }
    }
    if (rawStepsPayload == null &&
        (_isStepsToolName(normToolCallName) ||
            _isStepsToolName(genericToolName) ||
            upperType.contains('UPDATE_STEPS') ||
            upperType.contains('PLAN_STEPS') ||
            upperType.contains('CHECKLIST'))) {
      rawStepsPayload =
          toolCallArgs ??
          genericArgs ??
          genericMap?['steps'] ??
          json['steps'];
    } else if (rawStepsPayload == null &&
        genericArgs != null &&
        (genericArgs.containsKey('steps') ||
            genericArgs.containsKey('todos') ||
            genericArgs.containsKey('checklist'))) {
      rawStepsPayload = genericArgs;
    } else if (rawStepsPayload == null && genericMap?['steps'] != null) {
      rawStepsPayload = genericMap?['steps'];
    }
    if (rawStepsPayload != null) {
      final items = _parseChecklistItems(rawStepsPayload);
      if (items.isNotEmpty) {
        return ChatStep(
          index: index,
          kind: ChatStepKind.updateSteps,
          rawType: rawType,
          status: status,
          title: 'Steps',
          startedAt: startedAt,
          completedAt: completedAt,
          checklistItems: items,
          waitingForInteraction: waiting,
          requestedInteraction: reqInteraction,
          raw: json,
        );
      }
    }

    Object? rawFocusPayload;
    for (final key in const ['updateFocus', 'update_focus']) {
      if (json[key] != null) {
        rawFocusPayload = json[key];
        break;
      }
    }
    if (rawFocusPayload == null &&
        (_isFocusToolName(normToolCallName) ||
            _isFocusToolName(genericToolName) ||
            upperType.contains('UPDATE_FOCUS'))) {
      rawFocusPayload =
          toolCallArgs ??
          genericArgs ??
          genericMap?['focus'] ??
          json['focus'];
    } else if (rawFocusPayload == null &&
        genericArgs != null &&
        genericArgs.containsKey('focus')) {
      rawFocusPayload = genericArgs;
    } else if (rawFocusPayload == null && genericMap?['focus'] != null) {
      rawFocusPayload = genericMap?['focus'];
    }
    if (rawFocusPayload != null) {
      final focus = _extractFocusString(rawFocusPayload);
      if (focus.isNotEmpty) {
        return ChatStep(
          index: index,
          kind: ChatStepKind.updateFocus,
          rawType: rawType,
          status: status,
          title: 'Focus',
          text: focus,
          startedAt: startedAt,
          completedAt: completedAt,
          waitingForInteraction: waiting,
          requestedInteraction: reqInteraction,
          raw: json,
        );
      }
    }

    List<PendingAttachment> parseMedia(Object? rawList, [Object? rawImages]) {
      final out = <PendingAttachment>[];
      void collect(Object? list) {
        if (list is! List) return;
        for (final m in list) {
          if (m is Map<String, dynamic>) {
            final mime = m['mimeType']?.toString() ?? 'image/png';
            final data = (m['inlineData']?.toString() ??
                    m['base64Data']?.toString() ??
                    m['data']?.toString() ??
                    '')
                .trim();
            final trimmedUri = (m['uri']?.toString() ?? '').trim();
            final resolvedPath = trimmedUri.isNotEmpty
                ? fileUriToPath(trimmedUri)
                : '';
            final desc = m['description']?.toString() ??
                m['caption']?.toString() ??
                (trimmedUri.isNotEmpty ? shortFileName(trimmedUri) : 'attachment');
            if (data.isNotEmpty || trimmedUri.isNotEmpty) {
              out.add(PendingAttachment(
                name: desc,
                mimeType: mime,
                base64Data: data,
                filePath: resolvedPath.isNotEmpty ? resolvedPath : null,
                uri: trimmedUri.isNotEmpty ? trimmedUri : null,
              ));
            }
          }
        }
      }

      collect(rawList);
      collect(rawImages);
      return out;
    }

    if (json['userInput'] is Map<String, dynamic>) {
      final ui = json['userInput'] as Map<String, dynamic>;
      final rawItems = ui['items'];
      final items = rawItems is List ? rawItems : const [];
      final buf = StringBuffer();
      for (final item in items) {
        if (item is Map<String, dynamic> && item['text'] != null) {
          buf.write(item['text']);
        }
      }
      final text = buf.isNotEmpty
          ? buf.toString()
          : (ui['userResponse']?.toString() ?? ui['query']?.toString() ?? '');
      return ChatStep(
        index: index,
        kind: ChatStepKind.userInput,
        rawType: rawType,
        status: status,
        text: text,
        startedAt: startedAt,
        completedAt: completedAt,
        title: 'You',
        mediaBase64: parseMedia(ui['media'], ui['images']),
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['plannerResponse'] is Map<String, dynamic>) {
      final pr = json['plannerResponse'] as Map<String, dynamic>;
      final modifiedResponse = pr['modifiedResponse'];
      final resp = modifiedResponse is String && modifiedResponse.isNotEmpty
          ? modifiedResponse
          : (pr['response']?.toString() ?? '');
      final thinking = pr['thinking']?.toString() ?? pr['rawThinking']?.toString() ?? '';
      final thinkDur = _parseProtoDuration(pr['thinkingDuration']);

      var inlineSteps = const <AgentChecklistItem>[];
      var inlineFocus = '';
      void scanToolCall(Object? rawTc) {
        final tc = _decodeJsonObject(rawTc, 'STEP_ARGS');
        if (tc == null) return;
        final tcName = _normalizeToolName(tc['name']?.toString() ?? '');
        final tcArgs = _extractToolCallArgs(tc);
        if (_isStepsToolName(tcName)) {
          final parsed = _parseChecklistItems(tcArgs ?? tc['steps']);
          if (parsed.isNotEmpty) inlineSteps = parsed;
        } else if (_isFocusToolName(tcName)) {
          final parsed = _extractFocusString(tcArgs ?? tc['focus']);
          if (parsed.isNotEmpty) inlineFocus = parsed;
        }
      }

      if (pr['toolCalls'] is List) {
        for (final tc in pr['toolCalls'] as List) {
          scanToolCall(tc);
        }
      }
      if (pr['toolCall'] != null) scanToolCall(pr['toolCall']);
      if (meta?['toolCalls'] is List) {
        for (final tc in meta!['toolCalls'] as List) {
          scanToolCall(tc);
        }
      }

      return ChatStep(
        index: index,
        kind: ChatStepKind.plannerResponse,
        rawType: rawType,
        status: status,
        text: resp,
        thinking: thinking,
        thinkingDuration: thinkDur,
        startedAt: startedAt,
        completedAt: completedAt,
        messageId: pr['messageId']?.toString() ?? '',
        modelLabel: modelLabel,
        title: 'Assistant',
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        mediaBase64: parseMedia(pr['media']),
        inlineChecklistItems: inlineSteps,
        inlineFocus: inlineFocus,
        raw: json,
      );
    }

    if (json['notifyUser'] is Map<String, dynamic>) {
      final nu = json['notifyUser'] as Map<String, dynamic>;
      final rawUris = nu['reviewAbsoluteUris'];
      final uris = rawUris is List
          ? rawUris.map((uri) => uri.toString()).toList()
          : const <String>[];
      return ChatStep(
        index: index,
        kind: ChatStepKind.notifyUser,
        rawType: rawType,
        status: status,
        text: nu['notificationContent']?.toString() ?? '',
        startedAt: startedAt,
        completedAt: completedAt,
        title: 'Update',
        subtitle: uris.isNotEmpty ? uris.join(', ') : '',
        fileUri: uris.isNotEmpty ? uris.first : null,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['runCommand'] is Map<String, dynamic>) {
      final rc = json['runCommand'] as Map<String, dynamic>;
      final cmd = rc['commandLine']?.toString() ??
          rc['proposedCommandLine']?.toString() ??
          rc['command']?.toString() ??
          '';
      final cwd = rc['cwd']?.toString() ?? '';
      final combined = rc['combinedOutput'] is Map
          ? (rc['combinedOutput']['full'] ?? rc['combinedOutput']['text'] ?? '').toString()
          : '';
      final out = combined.isNotEmpty
          ? combined
          : [rc['stdout']?.toString() ?? '', rc['stderr']?.toString() ?? '']
              .where((s) => s.isNotEmpty)
              .join('\n');
      final rcSummary = (rc['toolSummary']?.toString() ?? '').trim();
      final effectiveSummary = rcSummary.isNotEmpty ? rcSummary : toolSummary;
      return ChatStep(
        index: index,
        kind: ChatStepKind.runCommand,
        rawType: rawType,
        status: status,
        title: effectiveSummary.isNotEmpty ? effectiveSummary : 'Run Command',
        subtitle: cwd,
        text: cmd,
        codeOrOutput: out,
        startedAt: startedAt,
        completedAt: completedAt,
        exitCode: _asInt(rc['exitCode']),
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['viewFile'] is Map<String, dynamic>) {
      final vf = json['viewFile'] as Map<String, dynamic>;
      final uri = vf['absolutePathUri']?.toString() ?? '';
      final start = _asInt(vf['startLine']);
      final end = _asInt(vf['endLine']);
      final range = (start != null && end != null && end > 0) ? 'L$start–$end' : '';
      return ChatStep(
        index: index,
        kind: ChatStepKind.viewFile,
        rawType: rawType,
        status: status,
        title: 'Read File',
        subtitle: range,
        fileUri: uri,
        text: shortFileName(uri),
        codeOrOutput: vf['content']?.toString() ?? '',
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['codeAction'] is Map<String, dynamic>) {
      final ca = json['codeAction'] as Map<String, dynamic>;
      final spec = _asStringMap(ca['actionSpec']);
      final cmdSpec = _asStringMap(spec?['command']);
      final createSpec = _asStringMap(spec?['createFile']);
      final deleteSpec = _asStringMap(spec?['deleteFile']);
      final sedSpec = _asStringMap(spec?['sed']);
      final actionRes = _asStringMap(ca['actionResult']);
      final editRes = _asStringMap(actionRes?['edit']);

      String extractPathScopeUri(Object? scope) {
        if (scope is! Map<String, dynamic>) return '';
        final u = scope['absoluteUri']?.toString() ??
            scope['absolutePathMigrateMeToUri']?.toString() ??
            '';
        if (u.isNotEmpty) return u;
        final relMap = scope['workspaceUrisToRelativePaths'];
        if (relMap is Map && relMap.isNotEmpty) {
          return relMap.values.first?.toString() ?? '';
        }
        return '';
      }

      String uri = spec?['targetFileUri']?.toString() ?? '';
      if (uri.isEmpty) uri = extractPathScopeUri(cmdSpec?['file']);
      if (uri.isEmpty) {
        final cci = _asStringMap(cmdSpec?['codeContext']);
        uri = cci?['absoluteUri']?.toString() ?? '';
      }
      if (uri.isEmpty) uri = extractPathScopeUri(createSpec?['path']);
      if (uri.isEmpty) uri = extractPathScopeUri(deleteSpec?['path']);
      if (uri.isEmpty) uri = extractPathScopeUri(sedSpec?['path']);
      if (uri.isEmpty) {
        uri = editRes?['absoluteUri']?.toString() ??
            editRes?['absolutePathMigrateMeToUri']?.toString() ??
            '';
      }

      // Build unified diff & +/- counts from actionResult.edit.diff or replacementChunks.
      int added = 0;
      int removed = 0;
      final diffBuf = StringBuffer();

      final diffBlock = _asStringMap(editRes?['diff']);
      final unifiedDiff = _asStringMap(diffBlock?['unifiedDiff']);
      final diffLines = _asList(unifiedDiff?['lines']);
      if (diffLines.isNotEmpty) {
        for (final rawLine in diffLines) {
          if (rawLine is! Map<String, dynamic>) continue;
          final lineText = rawLine['text']?.toString() ?? '';
          final lineType = rawLine['type']?.toString().toUpperCase() ?? '';
          if (lineType.contains('INSERT') || lineType.contains('ADD')) {
            added++;
            diffBuf.writeln('+ $lineText');
          } else if (lineType.contains('DELETE') || lineType.contains('REMOVE')) {
            removed++;
            diffBuf.writeln('- $lineText');
          } else {
            diffBuf.writeln('  $lineText');
          }
        }
      } else {
        final chunks = _asList(cmdSpec?['replacementChunks']);
        for (final rawChunk in chunks) {
          if (rawChunk is! Map<String, dynamic>) continue;
          final target = rawChunk['targetContent']?.toString() ?? '';
          final repl = rawChunk['replacementContent']?.toString() ?? '';
          if (target.isNotEmpty) {
            for (final l in const LineSplitter().convert(target)) {
              removed++;
              diffBuf.writeln('- $l');
            }
          }
          if (repl.isNotEmpty) {
            for (final l in const LineSplitter().convert(repl)) {
              added++;
              diffBuf.writeln('+ $l');
            }
          }
          if (chunks.length > 1) diffBuf.writeln('---');
        }
      }

      final stats = _asStringMap(ca['diffStats']);
      if (added == 0 && removed == 0 && stats != null) {
        added = _asInt(stats['linesAdded']) ?? 0;
        removed = _asInt(stats['linesRemoved']) ?? 0;
      }
      final statStr = (added > 0 || removed > 0) ? '+$added -$removed' : '';

      final String actionTitle;
      if (ca['isArtifactFile'] == true) {
        actionTitle = 'Artifact';
      } else if (createSpec != null) {
        actionTitle = 'Created';
      } else if (deleteSpec != null) {
        actionTitle = 'Deleted';
      } else {
        actionTitle = 'Edited';
      }

      final fileName = shortFileName(uri);
      final desc = ca['description']?.toString() ??
          ca['codeInstruction']?.toString() ??
          cmdSpec?['instruction']?.toString() ??
          createSpec?['instruction']?.toString() ??
          '';
      final displayText = fileName.isNotEmpty ? fileName : desc;

      return ChatStep(
        index: index,
        kind: ChatStepKind.codeAction,
        rawType: rawType,
        status: status,
        title: actionTitle,
        subtitle: statStr,
        text: displayText,
        codeOrOutput: diffBuf.toString().trimRight(),
        fileUri: uri.isNotEmpty ? uri : null,
        isArtifact: ca['isArtifactFile'] == true,
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['writeToFile'] is Map<String, dynamic>) {
      final wf = json['writeToFile'] as Map<String, dynamic>;
      final uri = wf['targetFileUri']?.toString() ?? '';
      final rawCode = wf['codeContent']?.toString() ?? '';
      final codeContent =
          rawCode.isNotEmpty ? rawCode : (wf['content']?.toString() ?? '');
      return ChatStep(
        index: index,
        kind: ChatStepKind.codeAction,
        rawType: rawType,
        status: status,
        title: wf['fileCreated'] == true ? 'Create File' : 'Write File',
        text: shortFileName(uri),
        codeOrOutput: codeContent,
        fileUri: uri.isNotEmpty ? uri : null,
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['listDirectory'] is Map<String, dynamic>) {
      final ld = json['listDirectory'] as Map<String, dynamic>;
      final uri = ld['directoryPathUri']?.toString() ?? '';
      final count = switch ((ld['results'], ld['children'])) {
        (final List results, _) => results.length,
        (_, final List children) => children.length,
        _ => 0,
      };
      return ChatStep(
        index: index,
        kind: ChatStepKind.search,
        rawType: rawType,
        status: status,
        title: 'List Directory',
        text: shortFileName(uri),
        subtitle: '$count items',
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    final mt = json.object('mcpTool');
    if (mt != null) {
      final mcpCall = mt.object('toolCall');
      final serverInfoName = mt.object('serverInfo')?.string('name') ?? '';
      final serverName = mt.string(
        'serverName',
        mcpCall?.string('serverName', serverInfoName) ?? serverInfoName,
      );
      final fallbackToolName = mt.string('toolName');
      final toolName =
          mcpCall?.string('name', fallbackToolName) ?? fallbackToolName;
      final appViewJson = mt.object('appView');
      final appView = appViewJson == null
          ? null
          : McpAppViewInfo.fromJson(appViewJson);
      final tool = mcpCall != null
          ? '${mcpCall.value('serverName') ?? ''}:${mcpCall.value('name') ?? ''}'
          : (mt.value('toolName')?.toString() ?? 'MCP Tool');
      return ChatStep(
        index: index,
        kind: ChatStepKind.mcpTool,
        rawType: rawType,
        status: status,
        title: toolSummary.isNotEmpty ? toolSummary : 'MCP Tool',
        text: tool,
        codeOrOutput: mt.value('resultString')?.toString() ?? '',
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        mediaBase64: parseMedia(mt.value('media'), mt.value('images')),
        mcpAppView: appView != null && appView.resourceUri.trim().isNotEmpty
            ? appView
            : null,
        mcpServerName: serverName,
        mcpToolName: toolName,
        mcpToolArgsJson: jsonString(mcpCall?.value('argumentsJson')),
        mcpProgressMessage: mt.string('progressMessage'),
        mcpProgress: finiteDouble(mt.value('progress')),
        mcpProgressTotal: finiteDouble(mt.value('progressTotal')),
        raw: json,
      );
    }

    if (json['taskBoundary'] is Map<String, dynamic>) {
      final tb = json['taskBoundary'] as Map<String, dynamic>;
      return ChatStep(
        index: index,
        kind: ChatStepKind.taskBoundary,
        rawType: rawType,
        status: status,
        title: tb['taskName']?.toString() ?? 'Task',
        subtitle: tb['taskStatus']?.toString() ?? '',
        text: tb['taskSummary']?.toString() ?? '',
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    final errMsgRaw = json['errorMessage'];
    final errMsgMap = errMsgRaw is Map ? errMsgRaw : null;
    final topErrRaw = json['error'];
    final topErrMap = topErrRaw is Map ? topErrRaw : null;
    if (errMsgMap != null ||
        topErrMap != null ||
        (errMsgRaw is String && errMsgRaw.trim().isNotEmpty) ||
        (rawType.toUpperCase().contains('ERROR') && topErrRaw != null)) {
      final rawErr = errMsgMap != null
          ? (errMsgMap['error'] ?? topErrRaw)
          : (errMsgRaw is String && errMsgRaw.trim().isNotEmpty
              ? errMsgRaw
              : topErrRaw);
      final err = rawErr is Map ? rawErr : null;
      final userMsg = err?['userErrorMessage']?.toString() ??
          errMsgMap?['userErrorMessage']?.toString() ??
          '';
      final shortErr = err?['shortError']?.toString() ??
          errMsgMap?['shortError']?.toString() ??
          '';
      final fullErr = err?['fullError']?.toString() ??
          errMsgMap?['fullError']?.toString() ??
          '';
      final details = err?['details']?.toString() ??
          errMsgMap?['details']?.toString() ??
          '';
      final errId = err?['errorId']?.toString() ??
          errMsgMap?['errorId']?.toString() ??
          '';
      final fallbackStr =
          err == null && rawErr != null ? rawErr.toString().trim() : '';
      final msg = userMsg.isNotEmpty
          ? userMsg
          : (shortErr.isNotEmpty
              ? shortErr
              : (fullErr.isNotEmpty
                  ? fullErr
                  : (fallbackStr.isNotEmpty ? fallbackStr : 'Error')));
      final extraParts = <String>[
        if (shortErr.isNotEmpty && shortErr != msg) shortErr,
        if (fullErr.isNotEmpty && fullErr != msg && fullErr != shortErr) fullErr,
        if (details.isNotEmpty && details != msg) details,
        if (fallbackStr.isNotEmpty && fallbackStr != msg) fallbackStr,
        if (errId.isNotEmpty) 'Error ID: $errId',
      ];
      return ChatStep(
        index: index,
        kind: ChatStepKind.error,
        rawType: rawType,
        status: status,
        title: 'Error',
        text: msg,
        codeOrOutput: extraParts.join('\n'),
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['grepSearch'] is Map<String, dynamic> ||
        json['find'] is Map<String, dynamic> ||
        json['codeSearch'] is Map<String, dynamic> ||
        json['searchWeb'] is Map<String, dynamic>) {
      final payload = (json['grepSearch'] ??
          json['find'] ??
          json['codeSearch'] ??
          json['searchWeb']) as Map<String, dynamic>;
      final query = payload['query']?.toString() ??
          payload['pattern']?.toString() ??
          payload['searchPathUri']?.toString() ??
          '';
      return ChatStep(
        index: index,
        kind: ChatStepKind.search,
        rawType: rawType,
        status: status,
        title: toolSummary.isNotEmpty ? toolSummary : _prettyStepType(rawType),
        text: query,
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    final isAskQuestion =
        json.object('askQuestion') != null ||
        json.object('ask_question') != null ||
        reqInteraction?.containsKey('askQuestion') == true ||
        reqInteraction?.containsKey('ask_question') == true ||
        rawType.toUpperCase().contains('ASK_QUESTION') ||
        toolCallName.toLowerCase() == 'ask_question' ||
        toolCallName.toLowerCase() == 'askquestion';

    return ChatStep(
      index: index,
      kind: ChatStepKind.other,
      rawType: rawType,
      status: status,
      title: toolSummary.isNotEmpty
          ? toolSummary
          : (isAskQuestion ? 'Question' : _prettyStepType(rawType)),
      startedAt: startedAt,
      completedAt: completedAt,
      waitingForInteraction: waiting,
      requestedInteraction: reqInteraction,
      raw: json,
    );
  }
}

Map<String, dynamic>? _asStringMap(Object? value) =>
    value is Map<String, dynamic> ? value : null;

int? _asInt(Object? value) => switch (value) {
  final num n when n.isFinite => n.toInt(),
  final String s => int.tryParse(s.trim()),
  _ => null,
};

List<dynamic> _asList(Object? value) => value is List ? value : const [];

/// Parses ProtoJSON `google.protobuf.Duration` (e.g. `"2.415s"`, `"12s"`,
/// or `{"seconds": "3", "nanos": 500000000}`).
Duration? _parseProtoDuration(Object? value) {
  if (value == null) return null;
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.endsWith('s')) {
      final secs = double.tryParse(trimmed.substring(0, trimmed.length - 1));
      if (secs != null && secs >= 0) {
        return Duration(milliseconds: (secs * 1000).round());
      }
    }
  }
  if (value is Map<String, dynamic>) {
    final secs = int.tryParse(value['seconds']?.toString() ?? '0') ?? 0;
    final nanos = _asInt(value['nanos']) ?? 0;
    if (secs >= 0) {
      return Duration(seconds: secs, microseconds: nanos ~/ 1000);
    }
  }
  return null;
}

String formatThoughtDuration(Duration d) {
  final totalSeconds = d.inSeconds;
  if (d.inMilliseconds < 1000) return '<1s';
  if (totalSeconds < 60) return '${totalSeconds}s';
  if (totalSeconds < 3600) {
    final mins = totalSeconds ~/ 60;
    final remSecs = totalSeconds % 60;
    return remSecs == 0 ? '${mins}m' : '${mins}m ${remSecs}s';
  }
  if (totalSeconds < 86400) {
    final hours = totalSeconds ~/ 3600;
    final remMins = (totalSeconds % 3600) ~/ 60;
    return remMins == 0 ? '${hours}h' : '${hours}h ${remMins}m';
  }
  final days = totalSeconds ~/ 86400;
  final remHours = (totalSeconds % 86400) ~/ 3600;
  return remHours == 0 ? '${days}d' : '${days}d ${remHours}h';
}

String _prettyStepType(String raw) {
  final cleaned = raw
      .replaceFirst('CORTEX_STEP_TYPE_', '')
      .replaceAll('_', ' ')
      .toLowerCase();
  if (cleaned.isEmpty) return 'Step';
  return cleaned
      .split(' ')
      .map((w) => w.isEmpty ? '' : '${w[0].toUpperCase()}${w.substring(1)}')
      .join(' ');
}
