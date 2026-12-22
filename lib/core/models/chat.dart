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
      status.contains('PENDING');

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

  factory ChatStep.fromJson(int index, Map<String, dynamic> json) {
    final rawType = json['type']?.toString() ?? '';
    final status = json['status']?.toString() ?? '';
    final reqInteraction = json.object('requestedInteraction');
    final waiting =
        status.contains('WAITING') || (reqInteraction != null && reqInteraction.isNotEmpty);

    final meta = json.object('metadata');
    final startedAt = parseTimestamp(meta?['startedAt']) ??
        parseTimestamp(meta?['createdAt']);
    final completedAt = parseTimestamp(meta?['finishedGeneratingAt']) ??
        parseTimestamp(meta?['completedAt']);
    final toolCall = meta?.object('toolCall');
    final toolCallName = toolCall?['name']?.toString() ?? '';
    Map<String, dynamic>? toolCallArgs;
    final rawArgsJson = toolCall?['argumentsJson']?.toString() ?? '';
    if (rawArgsJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawArgsJson);
        if (decoded is Map<String, dynamic>) {
          toolCallArgs = decoded;
        }
      } catch (e) {
        reportCaughtError('STEP_ARGS', e, null, 'DEBUG');
      }
    }
    final toolSummary = (meta?['toolSummary']?.toString() ?? '').trim().isNotEmpty
        ? meta!['toolSummary'].toString().trim()
        : (toolCallArgs?['toolSummary']?.toString() ?? '').trim();
    final modelInfo = meta?.object('modelInfo');
    final modelLabel = modelInfo?['displayName']?.toString() ??
        modelInfo?['label']?.toString() ??
        '';

    // Antigravity 2.0 live checklist (`update_steps`) & live focus (`update_focus`)
    // emitted via CortexStepGeneric + metadata.toolCall.
    final genericMap = json.object('generic');
    final genericArgs = genericMap?.object('args');
    if (toolCallName == 'update_steps' ||
        rawType.toUpperCase().contains('UPDATE_STEPS') ||
        (genericArgs != null && genericArgs.containsKey('steps'))) {
      Object? rawSteps = toolCallArgs?['steps'] ?? genericArgs?['steps'];
      if (rawSteps is String && rawSteps.trim().isNotEmpty) {
        try {
          rawSteps = jsonDecode(rawSteps);
        } catch (e) {
          reportCaughtError('STEP_CHECKLIST', e, null, 'DEBUG');
        }
      }
      final items = <AgentChecklistItem>[];
      if (rawSteps is List) {
        for (final it in rawSteps) {
          if (it is Map) {
            final title = it['title']?.toString().trim() ?? '';
            final st = it['status']?.toString().trim().toLowerCase() ?? 'pending';
            if (title.isNotEmpty) {
              items.add(AgentChecklistItem(title: title, status: st));
            }
          }
        }
      }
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
          raw: json,
        );
      }
    }

    if (toolCallName == 'update_focus' ||
        rawType.toUpperCase().contains('UPDATE_FOCUS') ||
        (genericArgs != null && genericArgs.containsKey('focus'))) {
      final focus = (toolCallArgs?['focus'] ?? genericArgs?['focus'])
              ?.toString()
              .trim() ??
          '';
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
            final data = m['inlineData']?.toString() ??
                m['base64Data']?.toString() ??
                m['data']?.toString() ??
                '';
            final uri = m['uri']?.toString() ?? '';
            final desc = m['description']?.toString() ??
                m['caption']?.toString() ??
                (uri.isNotEmpty ? shortFileName(uri) : 'attachment');
            if (data.isNotEmpty || uri.isNotEmpty) {
              out.add(PendingAttachment(
                name: desc,
                mimeType: mime,
                base64Data: data,
                filePath: uri.isNotEmpty ? fileUriToPath(uri) : null,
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
      final items = ui['items'] as List<dynamic>? ?? const [];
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
        raw: json,
      );
    }

    if (json['plannerResponse'] is Map<String, dynamic>) {
      final pr = json['plannerResponse'] as Map<String, dynamic>;
      final resp = (pr['modifiedResponse'] as String?)?.isNotEmpty == true
          ? pr['modifiedResponse'] as String
          : (pr['response']?.toString() ?? '');
      final thinking = pr['thinking']?.toString() ?? pr['rawThinking']?.toString() ?? '';
      final thinkDur = _parseProtoDuration(pr['thinkingDuration']);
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
        raw: json,
      );
    }

    if (json['notifyUser'] is Map<String, dynamic>) {
      final nu = json['notifyUser'] as Map<String, dynamic>;
      final uris = (nu['reviewAbsoluteUris'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList();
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
        exitCode: (rc['exitCode'] as num?)?.toInt(),
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        raw: json,
      );
    }

    if (json['viewFile'] is Map<String, dynamic>) {
      final vf = json['viewFile'] as Map<String, dynamic>;
      final uri = vf['absolutePathUri']?.toString() ?? '';
      final start = (vf['startLine'] as num?)?.toInt();
      final end = (vf['endLine'] as num?)?.toInt();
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
      final spec = ca['actionSpec'] as Map<String, dynamic>?;
      final cmdSpec = spec?['command'] as Map<String, dynamic>?;
      final createSpec = spec?['createFile'] as Map<String, dynamic>?;
      final deleteSpec = spec?['deleteFile'] as Map<String, dynamic>?;
      final sedSpec = spec?['sed'] as Map<String, dynamic>?;
      final actionRes = ca['actionResult'] as Map<String, dynamic>?;
      final editRes = actionRes?['edit'] as Map<String, dynamic>?;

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
        final cci = cmdSpec?['codeContext'] as Map<String, dynamic>?;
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

      final diffBlock = editRes?['diff'] as Map<String, dynamic>?;
      final unifiedDiff = diffBlock?['unifiedDiff'] as Map<String, dynamic>?;
      final diffLines = unifiedDiff?['lines'] as List<dynamic>? ?? const [];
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
        final chunks = cmdSpec?['replacementChunks'] as List<dynamic>? ?? const [];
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

      final stats = ca['diffStats'] as Map<String, dynamic>?;
      if (added == 0 && removed == 0 && stats != null) {
        added = (stats['linesAdded'] as num?)?.toInt() ?? 0;
        removed = (stats['linesRemoved'] as num?)?.toInt() ?? 0;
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
      return ChatStep(
        index: index,
        kind: ChatStepKind.codeAction,
        rawType: rawType,
        status: status,
        title: wf['fileCreated'] == true ? 'Create File' : 'Write File',
        text: shortFileName(uri),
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
      final count = (ld['results'] as List<dynamic>? ?? ld['children'] as List<dynamic>? ?? const [])
          .length;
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
    final nanos = (value['nanos'] as num?)?.toInt() ?? 0;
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
  final mins = totalSeconds ~/ 60;
  final remSecs = totalSeconds % 60;
  return remSecs == 0 ? '${mins}m' : '${mins}m ${remSecs}s';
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
