import 'dart:convert';

import '../../l10n/messages.dart';
import '../diag_reporter.dart';

import 'attachment.dart';
import 'parsing.dart';
import 'plugin.dart';
import 'usage.dart' show StepTokenUsage;
import 'verification.dart';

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

final _kToolNameSepPattern = RegExp(r'[_-]');
final _kCompactStepPattern = RegExp(r'[\s_-]+');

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
  return name.toLowerCase().replaceAll(_kToolNameSepPattern, '');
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
    final compact = text.toLowerCase().replaceAll(_kCompactStepPattern, '');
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

/// Structured retry status for `ExecutionStatus.model_request`
/// (`exa.jetski_cortex_pb.ModelRequestStatus`, matching `ref_ui/main.js` `Psd`).
class ModelRequestStatus {
  const ModelRequestStatus({
    this.attempt = 0,
    this.maxAttempts = 0,
    this.retryAt,
  });

  final int attempt;
  final int maxAttempts;
  final DateTime? retryAt;

  bool get hasAttempts => attempt > 0 && maxAttempts > 0;

  /// Remaining whole seconds until [retryAt], rounded up (`Math.ceil`),
  /// matching Antigravity 2.0 `Psd`.
  int retrySecondsRemaining(DateTime now) {
    final target = retryAt;
    if (target == null) return 0;
    final diffMs = target.difference(now).inMilliseconds;
    if (diffMs <= 0) return 0;
    return (diffMs + 999) ~/ 1000;
  }

  static int _parseNonNegativeInt(Object? raw) {
    if (raw is num && raw.isFinite) {
      final v = raw.toInt();
      return v > 0 ? v : 0;
    }
    if (raw is String) {
      final v = int.tryParse(raw.trim()) ?? 0;
      return v > 0 ? v : 0;
    }
    return 0;
  }

  static ModelRequestStatus? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final attempt = _parseNonNegativeInt(raw['attempt']);
    final maxAttempts = _parseNonNegativeInt(
      raw['maxAttempts'] ?? raw['max_attempts'],
    );
    final retryAt = parseTimestamp(raw['retryAt'] ?? raw['retry_at']);
    return ModelRequestStatus(
      attempt: attempt,
      maxAttempts: maxAttempts,
      retryAt: retryAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ModelRequestStatus &&
          other.attempt == attempt &&
          other.maxAttempts == maxAttempts &&
          other.retryAt == retryAt;

  @override
  int get hashCode => Object.hash(attempt, maxAttempts, retryAt);
}

/// Parses `AgentStateUpdate.executionStatus` (`exa.jetski_cortex_pb.ExecutionStatus`)
/// into either an initialization/status text or a structured [ModelRequestStatus].
({String text, ModelRequestStatus? modelRequest}) parseExecutionStatus(
  Object? raw,
) {
  if (raw is! Map) return (text: '', modelRequest: null);
  final initText = raw['initialization']?.toString().trim() ?? '';
  if (initText.isNotEmpty) {
    return (text: initText, modelRequest: null);
  }
  final modelReq = raw['modelRequest'] ?? raw['model_request'];
  if (modelReq != null) {
    return (
      text: '',
      modelRequest:
          ModelRequestStatus.fromJson(modelReq) ?? const ModelRequestStatus(),
    );
  }
  if (raw['toolExecution'] != null || raw['tool_execution'] != null) {
    return (text: 'Running tool…', modelRequest: null);
  }
  return (text: '', modelRequest: null);
}

class ActiveHookStatus {
  const ActiveHookStatus({
    required this.hookName,
    this.hookType = '',
    this.startedAt,
  });

  final String hookName;
  final String hookType;
  final DateTime? startedAt;

  /// Matches Antigravity 2.0 `ref_ui/main.js` (`context_summary: "Compacting"`).
  bool get isCompacting => hookName == 'context_summary';

  static ActiveHookStatus? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final hookName =
        (raw['hookName'] ?? raw['hook_name'])?.toString().trim() ?? '';
    if (hookName.isEmpty) return null;
    final hookType =
        (raw['hookType'] ?? raw['hook_type'])?.toString().trim() ?? '';
    final startedAt = parseTimestamp(raw['startedAt'] ?? raw['started_at']);
    return ActiveHookStatus(
      hookName: hookName,
      hookType: hookType,
      startedAt: startedAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ActiveHookStatus &&
          other.hookName == hookName &&
          other.hookType == hookType &&
          other.startedAt == startedAt;

  @override
  int get hashCode => Object.hash(hookName, hookType, startedAt);
}

/// Formats elapsed time for long-running compaction hooks identically to
/// Antigravity 2.0 (`ref_ui/main.js`: `35s`, `1m 5s`).
String formatCompactingElapsed(Duration elapsed) {
  final totalSeconds = elapsed.inSeconds < 0 ? 0 : elapsed.inSeconds;
  if (totalSeconds < 60) return '${totalSeconds}s';
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '${minutes}m ${seconds}s';
}

/// True when [uri] points to an Antigravity URL-link artifact (`.url.json` or
/// `.url`), mirroring `HJ` in `ref_ui/main.js`.
bool isUrlArtifactUri(String? uri) {
  if (uri == null || uri.isEmpty) return false;
  var clean = uri.trim();
  final hash = clean.indexOf('#');
  if (hash >= 0) clean = clean.substring(0, hash);
  final query = clean.indexOf('?');
  if (query >= 0) clean = clean.substring(0, query);
  final lower = clean.toLowerCase();
  return lower.endsWith('.url.json') || lower.endsWith('.url');
}

/// Strips the `.url.json` or `.url` suffix from an artifact display name,
/// mirroring `VGb` in `ref_ui/main.js`
/// (`helium-yandex-fork.zip.url.json` -> `helium-yandex-fork.zip`).
String stripUrlArtifactExtension(String name) {
  final trimmed = name.trim();
  final lower = trimmed.toLowerCase();
  if (lower.endsWith('.url.json') && trimmed.length > 9) {
    return trimmed.substring(0, trimmed.length - 9);
  }
  if (lower.endsWith('.url') && trimmed.length > 4) {
    return trimmed.substring(0, trimmed.length - 4);
  }
  return trimmed;
}

/// Extracts a safe `http://` or `https://` target URL from `.url.json`,
/// Windows `.url` INI content, or a code-action diff snippet, mirroring `NJ`
/// and `ZK` in `ref_ui/main.js`.
String? extractUrlArtifactTarget(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;

  String? validateHttpUrl(String? candidate) {
    if (candidate == null) return null;
    final clean = candidate.trim();
    if (clean.isEmpty) return null;
    final parsed = Uri.tryParse(clean);
    if (parsed == null) return null;
    final scheme = parsed.scheme.toLowerCase();
    if ((scheme == 'http' || scheme == 'https') && parsed.host.isNotEmpty) {
      return clean;
    }
    return null;
  }

  // 1. Direct JSON object (`{"url": "https://..."}`).
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is Map) {
      final url = validateHttpUrl(decoded['url']?.toString());
      if (url != null) return url;
    }
  } on FormatException {
    // ignore-silent-catch: raw content may be INI (.url) or unified diff text.
  }

  // 2. Strip unified diff `+ ` prefixes and re-try JSON or INI (`URL=...`).
  final unprefixed = const LineSplitter()
      .convert(trimmed)
      .map((line) => line.startsWith('+ ') ? line.substring(2) : line)
      .join('\n')
      .trim();
  if (unprefixed != trimmed) {
    try {
      final decoded = jsonDecode(unprefixed);
      if (decoded is Map) {
        final url = validateHttpUrl(decoded['url']?.toString());
        if (url != null) return url;
      }
    } on FormatException {
      // ignore-silent-catch: fall through to INI/regex extraction.
    }
  }

  // 3. INI-style `.url` (`URL=https://...`).
  for (final line in const LineSplitter().convert(unprefixed)) {
    final match = RegExp(r'^\s*url\s*=\s*(.+)$', caseSensitive: false)
        .firstMatch(line);
    if (match != null) {
      final url = validateHttpUrl(match.group(1));
      if (url != null) return url;
    }
  }
  return null;
}

/// Snapshot of an artifact received via `StreamAgentStateUpdates`
/// (`artifactSnapshotsUpdate`, mirroring `ArtifactSnapshot` / `OJ` in `ref_ui/main.js`).
class ArtifactSnapshot {
  const ArtifactSnapshot({
    required this.artifactAbsoluteUri,
    this.artifactName = '',
    this.url = '',
    this.title = '',
    this.summary = '',
    this.userFacing = true,
    this.requestFeedback = false,
  });

  final String artifactAbsoluteUri;
  final String artifactName;
  final String url;
  final String title;
  final String summary;
  final bool userFacing;
  final bool requestFeedback;

  bool get isUrlArtifact => isUrlArtifactUri(artifactAbsoluteUri) || url.isNotEmpty;

  String get displayName {
    if (title.isNotEmpty) return title;
    final raw = artifactName.isNotEmpty
        ? artifactName
        : shortFileName(artifactAbsoluteUri);
    return isUrlArtifactUri(artifactAbsoluteUri)
        ? stripUrlArtifactExtension(raw)
        : raw;
  }

  static ArtifactSnapshot? fromJson(Map<String, dynamic> json) {
    final uri =
        (json['artifactAbsoluteUri'] ?? json['artifact_absolute_uri'] ?? '')
            .toString()
            .trim();
    if (uri.isEmpty) return null;
    final name = (json['artifactName'] ?? json['artifact_name'] ?? '')
        .toString()
        .trim();
    final meta = _asStringMap(
      json['artifactMetadata'] ?? json['artifact_metadata'],
    );
    final urlPayload = _asStringMap(
      json['urlArtifactPayload'] ?? json['url_artifact_payload'],
    );
    var parsedUrl = (urlPayload?['url'] ?? '').toString().trim();
    if (parsedUrl.isEmpty && isUrlArtifactUri(uri)) {
      final content = json['content']?.toString() ?? '';
      if (content.isNotEmpty) {
        parsedUrl = extractUrlArtifactTarget(content) ?? '';
      }
    }
    final title = (urlPayload?['title'] ?? '').toString().trim();
    final summary = (meta?['summary'] ?? meta?['Summary'] ?? '')
        .toString()
        .trim();
    final explicitUserFacing =
        meta?['userFacing'] ?? meta?['user_facing'] ?? meta?['UserFacing'];
    final reqFeedback =
        meta?['requestFeedback'] == true ||
        meta?['request_feedback'] == true ||
        meta?['RequestFeedback'] == true;
    return ArtifactSnapshot(
      artifactAbsoluteUri: uri,
      artifactName: name,
      url: parsedUrl,
      title: title,
      summary: summary,
      userFacing: explicitUserFacing != false,
      requestFeedback: reqFeedback,
    );
  }
}

/// Preview entry returned by `GetRevertPreview` (`CodeEditRevertPreview`).
class RevertFilePreview {
  const RevertFilePreview({
    required this.fileUri,
    this.actionType = '',
  });

  final String fileUri;
  final String actionType;

  String get displayName => shortFileName(fileUri);

  static RevertFilePreview? fromJson(Map<String, dynamic> json) {
    final uri = (json['fileUri'] ?? json['file_uri'] ?? '').toString().trim();
    if (uri.isEmpty) return null;
    return RevertFilePreview(
      fileUri: uri,
      actionType:
          (json['actionType'] ?? json['action_type'] ?? '').toString().trim(),
    );
  }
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
    this.userFacing = false,
    this.requestFeedback = false,
    this.artifactSummary = '',
    this.artifactUrl = '',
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
    this.verificationRequired,
    this.raw = const {},
    this.rawFingerprint,
    this.rawCompacted = false,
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
  final bool userFacing;
  final bool requestFeedback;
  final String artifactSummary;
  final String artifactUrl;

  bool get isUrlArtifact => isUrlArtifactUri(fileUri);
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
  final AccountVerificationInfo? verificationRequired;
  final Map<String, dynamic> raw;
  final ({int hi, int lo})? rawFingerprint;
  final bool rawCompacted;

  /// Checks whether this step was parsed from a JSON map equivalent to [incoming],
  /// using the 128-bit pre-compaction structural fingerprint when [rawCompacted]
  /// is true so compacted terminal steps still deduplicate accurately.
  bool matchesRawJson(Map<String, dynamic> incoming) {
    if (!rawCompacted) return _stepJsonEquals(raw, incoming);
    return rawFingerprint != null &&
        rawFingerprint == structuralJsonFingerprint(incoming);
  }

  /// Checks raw payload equivalence between two [ChatStep] instances.
  bool matchesStepRaw(ChatStep other) {
    if (identical(this, other)) return true;
    if (rawCompacted || other.rawCompacted) {
      final aFp = rawFingerprint ?? structuralJsonFingerprint(raw);
      final bFp = other.rawFingerprint ?? structuralJsonFingerprint(other.raw);
      return aFp == bFp;
    }
    return _stepJsonEquals(raw, other.raw);
  }

  /// Rough Dart heap estimate (bytes) used to enforce memory budgets in
  /// `ConversationSnapshotCache`.
  int get estimatedBytes {
    var bytes =
        384 +
        2 *
            (text.length +
                thinking.length +
                title.length +
                subtitle.length +
                codeOrOutput.length +
                artifactSummary.length +
                mcpToolArgsJson.length +
                mcpProgressMessage.length +
                (fileUri?.length ?? 0));
    for (final att in mediaBase64) {
      bytes += 128 + 2 * att.base64Data.length + att.name.length * 2;
    }
    if (!rawCompacted && raw.isNotEmpty) {
      // Uncompacted step retains a parallel copy of raw fields.
      bytes += (bytes ~/ 2);
    }
    return bytes;
  }

  ChatStep _copyWithCompactedRaw(
    Map<String, dynamic> compactedRaw,
    ({int hi, int lo}) fingerprint,
  ) => ChatStep(
    index: index,
    kind: kind,
    rawType: rawType,
    status: status,
    text: text,
    thinking: thinking,
    thinkingDuration: thinkingDuration,
    startedAt: startedAt,
    completedAt: completedAt,
    messageId: messageId,
    modelLabel: modelLabel,
    title: title,
    subtitle: subtitle,
    codeOrOutput: codeOrOutput,
    fileUri: fileUri,
    exitCode: exitCode,
    isArtifact: isArtifact,
    userFacing: userFacing,
    requestFeedback: requestFeedback,
    artifactSummary: artifactSummary,
    artifactUrl: artifactUrl,
    waitingForInteraction: waitingForInteraction,
    requestedInteraction: requestedInteraction,
    mediaBase64: mediaBase64,
    checklistItems: checklistItems,
    inlineChecklistItems: inlineChecklistItems,
    inlineFocus: inlineFocus,
    mcpAppView: mcpAppView,
    mcpServerName: mcpServerName,
    mcpToolName: mcpToolName,
    mcpToolArgsJson: mcpToolArgsJson,
    mcpProgressMessage: mcpProgressMessage,
    mcpProgress: mcpProgress,
    mcpProgressTotal: mcpProgressTotal,
    verificationRequired: verificationRequired,
    raw: compactedRaw,
    rawFingerprint: fingerprint,
    rawCompacted: true,
  );

  ChatStep _compactRawIfHeavy() {
    if (!isTerminalStepStatus(status) ||
        waitingForInteraction ||
        requestedInteraction?.isNotEmpty == true ||
        raw.isEmpty) {
      return this;
    }
    if (!_hasHeavyDuplicateRawField(raw)) return this;
    final fp = structuralJsonFingerprint(raw);
    final compacted = _compactRawMap(raw);
    return _copyWithCompactedRaw(compacted, fp);
  }

  bool get isRunning =>
      status.contains('RUNNING') ||
      status.contains('GENERATING') ||
      (status.contains('PENDING') &&
          !waitingForInteraction &&
          requestedInteraction?.isNotEmpty != true);

  /// True when this step represents a trajectory `CHECKPOINT` compaction step
  /// (`ref_ui/main.js`: `step.case === "checkpoint"`).
  bool get isCheckpointStep =>
      rawType.toUpperCase().contains('CHECKPOINT') ||
      raw.containsKey('checkpoint');

  /// True when this compaction checkpoint step is actively running
  /// (`RUNNING`, `PENDING`, `GENERATING`, or `WAITING`, matching `ref_ui/main.js`).
  bool get isActiveCheckpointStep {
    if (!isCheckpointStep) return false;
    final s = status.toUpperCase();
    return s.contains('RUNNING') ||
        s.contains('PENDING') ||
        s.contains('GENERATING') ||
        s.contains('WAITING');
  }

  /// True for the server-inserted ephemeral boundary separating inherited
  /// parent-conversation history from a `/btw` side question.
  bool get isSideQuestionBoundary {
    if (isExplicitSideQuestionBoundary) return true;
    if (!rawType.toUpperCase().contains('EPHEMERAL')) return false;
    final eph = raw['ephemeralMessage'] ?? raw['ephemeral_message'];
    if (eph is! Map) return false;
    final content = (eph['content']?.toString() ?? '').toLowerCase();
    return content.contains('side question') ||
        content.contains('parent conversation');
  }

  /// True for steps cloned from a parent conversation via `forkFrom`.
  ///
  /// When [cascadeId] or [trajectoryId] of the current conversation is provided,
  /// self-referencing `sourceTrajectoryStepInfo` metadata (or an empty map) is
  /// not treated as inherited from a parent conversation.
  bool isInheritedFromForkFor({String? cascadeId, String? trajectoryId}) {
    final meta = raw['metadata'];
    if (meta is! Map) return false;
    final info =
        meta['sourceTrajectoryStepInfo'] ?? meta['source_trajectory_step_info'];
    if (info is! Map || info.isEmpty) return false;
    final srcCascade =
        (info['cascadeId'] ?? info['cascade_id'])?.toString().trim() ?? '';
    final srcTrajectory =
        (info['trajectoryId'] ?? info['trajectory_id'])?.toString().trim() ??
        '';
    final curCascade = cascadeId?.trim() ?? '';
    final curTrajectory = trajectoryId?.trim() ?? '';
    if (curCascade.isNotEmpty &&
        srcCascade.isNotEmpty &&
        srcCascade == curCascade) {
      return false;
    }
    if (curTrajectory.isNotEmpty &&
        srcTrajectory.isNotEmpty &&
        srcTrajectory == curTrajectory) {
      return false;
    }
    return true;
  }

  /// True for steps cloned from a parent conversation via `forkFrom`.
  bool get isInheritedFromFork => isInheritedFromForkFor();

  /// Parent cascadeId recorded on a forked step, if available.
  String? get forkSourceCascadeId {
    final meta = raw['metadata'];
    if (meta is! Map) return null;
    final info =
        meta['sourceTrajectoryStepInfo'] ?? meta['source_trajectory_step_info'];
    if (info is! Map) return null;
    final id = (info['cascadeId'] ?? info['cascade_id'])?.toString().trim();
    return (id != null && id.isNotEmpty) ? id : null;
  }

  /// True only when an ephemeral step explicitly carries the server-generated
  /// `side_question_boundary` metadata flag (not heuristic content matching).
  bool get isExplicitSideQuestionBoundary {
    if (!rawType.toUpperCase().contains('EPHEMERAL')) return false;
    final eph = raw['ephemeralMessage'] ?? raw['ephemeral_message'];
    if (eph is! Map) return false;
    final ephMeta = eph['metadata'];
    return ephMeta is Map &&
        (ephMeta.containsKey('side_question_boundary') ||
            ephMeta.containsKey('sideQuestionBoundary'));
  }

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

  /// Parsed Antigravity Voice Mode payload when `userInput` wraps spoken lines
  /// inside `<voice_instructions>` / `<talker_agent_context>`.
  VoiceUserMessage? get voiceUserMessage =>
      kind == ChatStepKind.userInput ? parseVoiceUserMessage(text) : null;

  /// User-facing text for `userInput` steps, stripping internal Voice Mode
  /// `<voice_instructions>` / `<talker_agent_context>` wrappers.
  String get displayUserText => voiceUserMessage?.userText ?? text;

  /// Attachments shown above a user bubble, hiding synthetic Voice Mode
  /// `uploaded_media_*.wav` audio clips automatically attached by the server.
  List<PendingAttachment> get visibleUserMedia {
    if (voiceUserMessage == null || mediaBase64.isEmpty) return mediaBase64;
    return [
      for (final att in mediaBase64)
        if (!isInternalVoiceAudioAttachment(att)) att,
    ];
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
  }) => _parseFromJson(
    index,
    json,
    interactionResumed: interactionResumed,
  )._compactRawIfHeavy();

  static ChatStep _parseFromJson(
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
        if (item is! Map<String, dynamic>) continue;
        if (item['text'] != null) {
          buf.write(item['text']);
          continue;
        }
        final scope = item['item'];
        if (scope is Map<String, dynamic>) {
          final conv = scope['conversation'];
          if (conv is Map<String, dynamic>) {
            final cid = conv['id']?.toString().trim() ?? '';
            final title = (conv['title']?.toString().trim() ?? '').isNotEmpty
                ? conv['title'].toString().trim()
                : cid;
            if (cid.isNotEmpty) {
              buf.write('@[$title](conversation://$cid)');
            }
          }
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

      final isUrlArtifact = isUrlArtifactUri(uri);
      final fileName = shortFileName(uri);
      final cleanFileName =
          isUrlArtifact ? stripUrlArtifactExtension(fileName) : fileName;
      final desc = ca['description']?.toString() ??
          ca['codeInstruction']?.toString() ??
          cmdSpec?['instruction']?.toString() ??
          createSpec?['instruction']?.toString() ??
          '';
      final displayText = cleanFileName.isNotEmpty ? cleanFileName : desc;

      final artifactMeta = _asStringMap(
        ca['artifactMetadata'] ?? ca['artifact_metadata'],
      );
      final reqFeedback =
          artifactMeta?['requestFeedback'] == true ||
          artifactMeta?['request_feedback'] == true ||
          artifactMeta?['RequestFeedback'] == true;
      final explicitUserFacing =
          artifactMeta?['userFacing'] ??
          artifactMeta?['user_facing'] ??
          artifactMeta?['UserFacing'];
      final isArtifactFile = ca['isArtifactFile'] == true || isUrlArtifact;
      final isUserFacing =
          isArtifactFile &&
          (explicitUserFacing == true ||
              (explicitUserFacing == null && isUrlArtifact));
      final artSummary =
          (artifactMeta?['summary'] ?? artifactMeta?['Summary'] ?? '')
              .toString()
              .trim();
      final diffText = diffBuf.toString().trimRight();
      final rawUrlSource =
          createSpec?['replacementContent']?.toString() ??
          createSpec?['content']?.toString() ??
          diffText;
      final parsedArtifactUrl = isUrlArtifact
          ? (extractUrlArtifactTarget(rawUrlSource) ??
                extractUrlArtifactTarget(diffText) ??
                '')
          : '';

      return ChatStep(
        index: index,
        kind: ChatStepKind.codeAction,
        rawType: rawType,
        status: status,
        title: actionTitle,
        subtitle: statStr,
        text: displayText,
        codeOrOutput: diffText,
        fileUri: uri.isNotEmpty ? uri : null,
        isArtifact: isArtifactFile,
        userFacing: isUserFacing,
        requestFeedback: isArtifactFile && reqFeedback,
        artifactSummary: artSummary,
        artifactUrl: parsedArtifactUrl,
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
      final isUrlArtifact = isUrlArtifactUri(uri);
      final fileName = shortFileName(uri);
      final displayText =
          isUrlArtifact ? stripUrlArtifactExtension(fileName) : fileName;
      final parsedArtifactUrl =
          isUrlArtifact ? (extractUrlArtifactTarget(codeContent) ?? '') : '';
      return ChatStep(
        index: index,
        kind: ChatStepKind.codeAction,
        rawType: rawType,
        status: status,
        title: isUrlArtifact
            ? 'Artifact'
            : (wf['fileCreated'] == true ? 'Create File' : 'Write File'),
        text: displayText,
        codeOrOutput: codeContent,
        fileUri: uri.isNotEmpty ? uri : null,
        isArtifact: isUrlArtifact,
        userFacing: isUrlArtifact,
        artifactUrl: parsedArtifactUrl,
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
      final verification = parseAccountVerificationRequired(
        rawMap: json,
        rawDetails: details,
        fallbackText: [fullErr, shortErr, userMsg, fallbackStr].join('\n'),
      );
      return ChatStep(
        index: index,
        kind: ChatStepKind.error,
        rawType: rawType,
        status: status,
        title: verification != null ? 'Verification required' : 'Error',
        text: msg,
        codeOrOutput: extraParts.join('\n'),
        startedAt: startedAt,
        completedAt: completedAt,
        waitingForInteraction: waiting,
        requestedInteraction: reqInteraction,
        verificationRequired: verification,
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

const int _kHeavyRawStringThreshold = 256;

const Set<String> _kHeavyDuplicateRawKeys = {
  'inlineData',
  'inline_data',
  'data',
  'response',
  'modifiedResponse',
  'modified_response',
  'thinking',
  'thought',
  'thoughtText',
  'thought_text',
  'combinedOutput',
  'combined_output',
  'output',
  'stdout',
  'stderr',
  'delta',
  'content',
  'fileContent',
  'file_content',
  'originalContent',
  'original_content',
  'modifiedContent',
  'modified_content',
  'replacementContent',
  'replacement_content',
  'targetContent',
  'target_content',
  'codeContent',
  'code_content',
  'unifiedDiff',
  'unified_diff',
  'diff',
  'resultString',
  'result_string',
  'toolOutput',
  'tool_output',
  'argumentsJson',
  'arguments_json',
};

bool _hasHeavyDuplicateRawField(Object? value, [int depth = 0]) {
  if (depth > 8 || value == null) return false;
  if (value is Map) {
    for (final entry in value.entries) {
      final key = entry.key;
      final v = entry.value;
      if (v is String &&
          v.length > _kHeavyRawStringThreshold &&
          key is String &&
          _kHeavyDuplicateRawKeys.contains(key)) {
        return true;
      }
      if ((v is Map || v is List) && _hasHeavyDuplicateRawField(v, depth + 1)) {
        return true;
      }
    }
  } else if (value is List) {
    for (final item in value) {
      if ((item is Map || item is List) &&
          _hasHeavyDuplicateRawField(item, depth + 1)) {
        return true;
      }
    }
  }
  return false;
}

Map<String, dynamic> _compactRawMap(Map<String, dynamic> map, [int depth = 0]) {
  if (depth > 8) return map;
  final out = <String, dynamic>{};
  map.forEach((key, value) {
    if (value is String &&
        value.length > _kHeavyRawStringThreshold &&
        _kHeavyDuplicateRawKeys.contains(key)) {
      return;
    }
    if (value is Map<String, dynamic>) {
      out[key] = _compactRawMap(value, depth + 1);
    } else if (value is List) {
      out[key] = _compactRawList(value, depth + 1);
    } else {
      out[key] = value;
    }
  });
  return out;
}

List<dynamic> _compactRawList(List<dynamic> list, int depth) {
  if (depth > 8) return list;
  return [
    for (final item in list)
      if (item is Map<String, dynamic>)
        _compactRawMap(item, depth + 1)
      else if (item is List)
        _compactRawList(item, depth + 1)
      else
        item,
  ];
}

bool _stepJsonEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  if (a is List && b is List) {
    final len = a.length;
    if (len != b.length) return false;
    for (var i = 0; i < len; i++) {
      if (!_stepJsonEquals(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !_stepJsonEquals(a[key], b[key])) return false;
    }
    return true;
  }
  return a == b;
}

/// Computes a fast, allocation-free 128-bit (two independent 53-bit-safe lanes)
/// structural fingerprint of a JSON-compatible value. Map keys are combined in
/// order-independent fashion (XOR + sum) so key insertion order does not affect
/// equality, matching [jsonEquals].
({int hi, int lo}) structuralJsonFingerprint(Object? value) {
  var h1 = 0x811c9dc5;
  var h2 = 0x01000193;

  void mix(int v) {
    h1 = ((h1 ^ (v & 0xffffffff)) * 0x01000193) & 0xffffffff;
    h2 = ((h2 ^ ((v + 0x9e3779b9) & 0xffffffff)) * 0x85ebca6b) & 0xffffffff;
  }

  void mixString(String s) {
    mix(0x53);
    final len = s.length;
    mix(len);
    for (var i = 0; i < len; i++) {
      final cu = s.codeUnitAt(i);
      h1 = ((h1 ^ cu) * 0x01000193) & 0xffffffff;
      h2 = ((h2 ^ (cu + i)) * 0x85ebca6b) & 0xffffffff;
    }
  }

  void visit(Object? v) {
    if (v == null) {
      mix(0x00);
    } else if (v is bool) {
      mix(v ? 0x02 : 0x01);
    } else if (v is int) {
      mix(0x03);
      mix(v);
      mix(v >> 32);
    } else if (v is double) {
      mix(0x04);
      mix(v.hashCode);
    } else if (v is String) {
      mixString(v);
    } else if (v is List) {
      mix(0x05);
      mix(v.length);
      for (var i = 0; i < v.length; i++) {
        visit(v[i]);
      }
    } else if (v is Map) {
      mix(0x06);
      mix(v.length);
      var xorHi = 0;
      var xorLo = 0;
      var sumHi = 0;
      var sumLo = 0;
      v.forEach((k, val) {
        final kFp = structuralJsonFingerprint(k);
        final vFp = structuralJsonFingerprint(val);
        final eHi = ((kFp.hi * 31) ^ vFp.hi) & 0xffffffff;
        final eLo = ((kFp.lo * 37) ^ vFp.lo) & 0xffffffff;
        xorHi ^= eHi;
        xorLo ^= eLo;
        sumHi = (sumHi + eHi) & 0xffffffff;
        sumLo = (sumLo + eLo) & 0xffffffff;
      });
      mix(xorHi);
      mix(xorLo);
      mix(sumHi);
      mix(sumLo);
    } else {
      mix(0x07);
      mix(v.hashCode);
    }
  }

  visit(value);
  return (hi: h1, lo: h2);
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

/// Formats a completed work-group duration matching Antigravity 2.0:
/// `<1s`, `18s`, `57s` under 1 minute; rounded whole minutes (`3m`, `5m`, `7m`)
/// from 1 minute up to 1 hour; `1h` / `1h 5m` for hours; `1d` / `1d 2h` for days.
String formatWorkedDuration(Duration d) {
  if (d.inMilliseconds < 1000) return '<1s';
  final totalSeconds = d.inSeconds;
  if (totalSeconds < 60) return '${totalSeconds}s';
  final roundedMinutes = (totalSeconds / 60).round();
  if (roundedMinutes < 60) return '${roundedMinutes}m';
  if (roundedMinutes < 1440) {
    final hours = roundedMinutes ~/ 60;
    final remMins = roundedMinutes % 60;
    return remMins == 0 ? '${hours}h' : '${hours}h ${remMins}m';
  }
  final days = roundedMinutes ~/ 1440;
  final remHours = (roundedMinutes % 1440) ~/ 60;
  return remHours == 0 ? '${days}d' : '${days}d ${remHours}h';
}

/// Formats a task stopwatch duration with second precision (`42s`, `14m 05s`, `1h 05m 12s`).
String formatStopwatchDuration(Duration d, {String language = 'en'}) {
  final (hUnit, mUnit, sUnit) = switch (language) {
    'ru' => ('ч', 'м', 'с'),
    'lv' => ('h', 'min', 's'),
    _ => ('h', 'm', 's'),
  };
  if (d.isNegative) return '0$sUnit';
  final totalSeconds = d.inSeconds;
  if (totalSeconds < 60) return '$totalSeconds$sUnit';
  if (totalSeconds < 3600) {
    final mins = totalSeconds ~/ 60;
    final secs = totalSeconds % 60;
    return '$mins$mUnit ${secs.toString().padLeft(2, '0')}$sUnit';
  }
  final hours = totalSeconds ~/ 3600;
  final mins = (totalSeconds % 3600) ~/ 60;
  final secs = totalSeconds % 60;
  return '$hours$hUnit ${mins.toString().padLeft(2, '0')}$mUnit '
      '${secs.toString().padLeft(2, '0')}$sUnit';
}

/// Active worked-time stopwatch for a conversation: sums the input-to-output
/// duration of each turn (excluding idle gaps between turns) and ticks live
/// on the active turn while the agent is running.
class TaskElapsedTiming {
  const TaskElapsedTiming({
    required this.firstInputAt,
    this.lastOutputAt,
    this.lastTurnStartAt,
    this.userTurnCount = 0,
    this.priorTurnsWorked = Duration.zero,
    this.latestTurnWorked,
  });

  final DateTime firstInputAt;
  final DateTime? lastOutputAt;
  final DateTime? lastTurnStartAt;
  final int userTurnCount;

  /// Cumulative worked duration of all turns prior to the latest turn.
  final Duration priorTurnsWorked;

  /// Worked duration of the latest turn once it has produced output.
  final Duration? latestTurnWorked;

  static const Duration _maxActiveStepGap = Duration(minutes: 10);

  /// Computes active worked time for a single turn from chronological
  /// non-internal step timestamps. Handles steps that only carry a single
  /// `createdAt` timestamp (never collapsing to `0s`) while excluding long
  /// idle/wait gaps (>10m) inside a turn (e.g. timers or user approvals).
  static Duration _computeTurnWorked(
    List<({DateTime start, DateTime end})> events,
  ) {
    if (events.isEmpty) return Duration.zero;
    final sorted = List<({DateTime start, DateTime end})>.of(events)
      ..sort((a, b) => a.start.compareTo(b.start));
    var total = Duration.zero;
    var curStart = sorted.first.start;
    var curEnd = sorted.first.end;
    for (var i = 1; i < sorted.length; i++) {
      final ev = sorted[i];
      if (!ev.start.isAfter(curEnd)) {
        if (ev.end.isAfter(curEnd)) curEnd = ev.end;
      } else {
        final gap = ev.start.difference(curEnd);
        if (gap <= _maxActiveStepGap) {
          if (ev.end.isAfter(curEnd)) curEnd = ev.end;
        } else {
          total += curEnd.difference(curStart);
          curStart = ev.start;
          curEnd = ev.end;
        }
      }
    }
    total += curEnd.difference(curStart);
    return total;
  }

  static TaskElapsedTiming? fromSteps(
    List<ChatStep> steps, {
    DateTime? fallbackCreatedAt,
    DateTime? fallbackLastModifiedAt,
  }) {
    if (steps.isEmpty) return null;
    DateTime? firstUserAt;
    DateTime? firstAnyAt;
    DateTime? lastNonUserAt;
    var userTurns = 0;
    var hasNonUser = false;

    // Partition visible/work steps into turns delimited by `userInput`.
    // Internal protocol steps (`SYSTEM_MESSAGE`, `EPHEMERAL`, `CHECKPOINT`,
    // `GENERIC`, etc.) are excluded so late background bookkeeping never
    // inflates worked time. Within each turn we bridge consecutive steps up
    // to `_maxActiveStepGap` (so createdAt-only steps work accurately) while
    // excluding long idle/wait gaps (>10m).
    final turns = <({
      DateTime? start,
      DateTime? end,
      bool hasWork,
      List<({DateTime start, DateTime end})> events,
    })>[];
    DateTime? curStart;
    DateTime? curEnd;
    var curHasWork = false;
    var curEvents = <({DateTime start, DateTime end})>[];
    var curHasStarted = false;

    void closeCurrentTurn() {
      if (!curHasStarted) return;
      turns.add((
        start: curStart,
        end: curEnd,
        hasWork: curHasWork,
        events: curEvents,
      ));
      curStart = null;
      curEnd = null;
      curHasWork = false;
      curEvents = <({DateTime start, DateTime end})>[];
      curHasStarted = false;
    }

    for (final step in steps) {
      if (step.kind != ChatStepKind.userInput && step.isInternalStep) {
        continue;
      }
      final start = step.startedAt ?? step.completedAt;
      var end = step.completedAt ?? step.startedAt;
      if (start != null && end != null && end == start) {
        final think = step.effectiveThinkingDuration;
        if (think != null && think > Duration.zero) {
          end = start.add(think);
        }
      }
      if (start != null && (firstAnyAt == null || start.isBefore(firstAnyAt))) {
        firstAnyAt = start;
      }
      if (step.kind == ChatStepKind.userInput) {
        closeCurrentTurn();
        userTurns++;
        curHasStarted = true;
        curStart = start;
        if (start != null) {
          curEvents.add((start: start, end: start));
          if (firstUserAt == null || start.isBefore(firstUserAt)) {
            firstUserAt = start;
          }
        }
      } else {
        hasNonUser = true;
        curHasWork = true;
        if (!curHasStarted) {
          curHasStarted = true;
        }
        if (curStart == null && start != null) {
          curStart = start;
        }
        if (start != null && end != null && !end.isBefore(start)) {
          curEvents.add((start: start, end: end));
        }
        if (end != null) {
          final prevCurEnd = curEnd;
          if (prevCurEnd == null || end.isAfter(prevCurEnd)) {
            curEnd = end;
          }
          if (lastNonUserAt == null || end.isAfter(lastNonUserAt)) {
            lastNonUserAt = end;
          }
        }
      }
    }
    closeCurrentTurn();

    final firstInput = firstUserAt ?? firstAnyAt ?? fallbackCreatedAt;
    if (firstInput == null) return null;

    DateTime? lastOutput = lastNonUserAt;
    if (lastOutput == null &&
        hasNonUser &&
        fallbackLastModifiedAt != null &&
        !fallbackLastModifiedAt.isBefore(firstInput)) {
      lastOutput = fallbackLastModifiedAt;
    }

    var priorWorked = Duration.zero;
    Duration? latestWorked;
    DateTime? latestStart;
    if (turns.isNotEmpty) {
      for (var i = 0; i < turns.length - 1; i++) {
        final t = turns[i];
        if (t.hasWork) {
          priorWorked += _computeTurnWorked(t.events);
        }
      }
      final last = turns.last;
      latestStart = last.start;
      if (last.hasWork && last.events.isNotEmpty) {
        latestWorked = _computeTurnWorked(last.events);
      } else if (turns.length == 1 &&
          lastOutput != null &&
          !lastOutput.isBefore(firstInput)) {
        latestWorked = lastOutput.difference(firstInput);
      }
    }

    return TaskElapsedTiming(
      firstInputAt: firstInput,
      lastOutputAt: lastOutput,
      lastTurnStartAt: latestStart ?? firstInput,
      userTurnCount: userTurns,
      priorTurnsWorked: priorWorked,
      latestTurnWorked: latestWorked,
    );
  }

  Duration? elapsed(DateTime now, {required bool isRunning}) {
    if (isRunning) {
      final activeStart = lastTurnStartAt ?? firstInputAt;
      final activeDiff = now.difference(activeStart);
      return priorTurnsWorked +
          (activeDiff.isNegative ? Duration.zero : activeDiff);
    }
    if (latestTurnWorked != null) {
      return priorTurnsWorked + latestTurnWorked!;
    }
    if (priorTurnsWorked > Duration.zero) {
      return priorTurnsWorked;
    }
    final end = lastOutputAt;
    if (end == null || end.isBefore(firstInputAt)) return null;
    return end.difference(firstInputAt);
  }

  Duration? latestTurnElapsed(DateTime now, {required bool isRunning}) {
    final turnStart = lastTurnStartAt;
    if (userTurnCount <= 1 || turnStart == null) return null;
    if (isRunning) {
      final diff = now.difference(turnStart);
      return diff.isNegative ? Duration.zero : diff;
    }
    return latestTurnWorked;
  }

  static String formatClock(DateTime dt, {required bool includeDate}) {
    final local = dt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final ss = local.second.toString().padLeft(2, '0');
    if (!includeDate) return '$hh:$mm:$ss';
    final y = local.year.toString().padLeft(4, '0');
    final mo = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    return '$y-$mo-$d $hh:$mm:$ss';
  }

  String tooltipText(
    DateTime now, {
    required bool isRunning,
    StepTokenUsage? conversationUsage,
    String language = 'en',
  }) {
    final total = elapsed(now, isRunning: isRunning);
    final turn = latestTurnElapsed(now, isRunning: isRunning);
    final end = isRunning ? now : lastOutputAt;
    final startLocal = firstInputAt.toLocal();
    final endLocal = end?.toLocal();
    final crossDay =
        endLocal != null &&
        (startLocal.year != endLocal.year ||
            startLocal.month != endLocal.month ||
            startLocal.day != endLocal.day);

    final lines = <String>[
      if (total != null)
        userTurnCount > 1
            ? translate(language, 'Total worked ({0} turns): {1}', [
                userTurnCount,
                formatStopwatchDuration(total, language: language),
              ])
            : translate(
                language,
                isRunning
                    ? 'Worked time (input → now): {0}'
                    : 'Worked time (input → output): {0}',
                [formatStopwatchDuration(total, language: language)],
              ),
      if (turn != null)
        translate(language, 'Latest turn: {0}', [
          formatStopwatchDuration(turn, language: language),
        ]),
      translate(language, 'Started: {0}', [
        formatClock(firstInputAt, includeDate: crossDay),
      ]),
      if (!isRunning && lastOutputAt != null)
        translate(language, 'Last output: {0}', [
          formatClock(lastOutputAt!, includeDate: crossDay),
        ]),
      if (conversationUsage != null && conversationUsage.hasData) ...[
        translate(language, 'Conversation tokens: {0}', [
          conversationUsage.compactLabelFor(language),
        ]),
      ],
    ];
    return lines.join('\n');
  }
}

/// Wall-clock duration of a single turn: from that turn's `userInput`
/// to its final output step (works for both live and historical turns).
class TurnElapsedTiming {
  const TurnElapsedTiming({
    required this.startedAt,
    required this.completedAt,
  });

  final DateTime startedAt;
  final DateTime completedAt;

  Duration get duration {
    final diff = completedAt.difference(startedAt);
    return diff.isNegative ? Duration.zero : diff;
  }

  String get label => labelFor('en');

  String labelFor(String language) =>
      formatStopwatchDuration(duration, language: language);

  String get tooltipText => tooltipTextFor('en');

  String tooltipTextFor(String language) {
    final startLocal = startedAt.toLocal();
    final endLocal = completedAt.toLocal();
    final crossDay =
        startLocal.year != endLocal.year ||
        startLocal.month != endLocal.month ||
        startLocal.day != endLocal.day;
    return '${translate(language, 'Turn time (input → output): {0}', [labelFor(language)])}\n'
        '${translate(language, 'Input: {0}', [TaskElapsedTiming.formatClock(startedAt, includeDate: crossDay)])}\n'
        '${translate(language, 'Output: {0}', [TaskElapsedTiming.formatClock(completedAt, includeDate: crossDay)])}';
  }

  static TurnElapsedTiming? forStep(Iterable<ChatStep> steps, int stepIndex) {
    ChatStep? turnUserStep;
    ChatStep? targetStep;
    for (final s in steps) {
      if (s.index == stepIndex) {
        targetStep = s;
      } else if (s.index < stepIndex && s.kind == ChatStepKind.userInput) {
        if (turnUserStep == null || s.index > turnUserStep.index) {
          turnUserStep = s;
        }
      }
    }
    final target = targetStep;
    if (target == null) return null;

    final turnStartIdx = turnUserStep?.index ?? -1;
    DateTime? inputAt = turnUserStep?.startedAt ?? turnUserStep?.completedAt;
    DateTime? outputAt = target.completedAt ?? target.startedAt;

    for (final s in steps) {
      if (s.index <= turnStartIdx || s.index > stepIndex) continue;
      if (s.isInternalStep) continue;
      final sStart = s.startedAt ?? s.completedAt;
      final sEnd = s.completedAt ?? s.startedAt;
      if (turnUserStep == null &&
          sStart != null &&
          (inputAt == null || sStart.isBefore(inputAt))) {
        inputAt = sStart;
      } else if (inputAt == null && sStart != null) {
        inputAt = sStart;
      }
      if (sEnd != null && (outputAt == null || sEnd.isAfter(outputAt))) {
        outputAt = sEnd;
      }
    }

    if (inputAt == null || outputAt == null || outputAt.isBefore(inputAt)) {
      return null;
    }
    return TurnElapsedTiming(startedAt: inputAt, completedAt: outputAt);
  }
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

class VoiceContextLine {
  const VoiceContextLine({
    required this.speaker,
    required this.text,
    this.timestamp,
  });

  final String speaker; // 'user' | 'talker'
  final String text;
  final String? timestamp;

  bool get isUser => speaker == 'user';
  bool get isTalker => speaker == 'talker';
}

class VoiceUserMessage {
  const VoiceUserMessage({
    required this.lines,
    this.extraText = '',
  });

  final List<VoiceContextLine> lines;
  final String extraText;

  List<VoiceContextLine> get userLines => [
    for (final line in lines)
      if (line.isUser && line.text.isNotEmpty) line,
  ];

  List<VoiceContextLine> get talkerLines => [
    for (final line in lines)
      if (line.isTalker && line.text.isNotEmpty) line,
  ];

  String get userText {
    final parts = <String>[
      for (final line in userLines) line.text,
      if (extraText.trim().isNotEmpty) extraText.trim(),
    ];
    if (parts.isNotEmpty) return parts.join('\n');
    return 'Voice message';
  }
}

final RegExp _kVoiceInstructionsBlockPattern = RegExp(
  r'<voice_instructions\b[^>]*>[\s\S]*?</voice_instructions>',
  caseSensitive: false,
);

final RegExp _kTalkerContextBlockPattern = RegExp(
  r'<talker_agent_context\b[^>]*>([\s\S]*?)</talker_agent_context>',
  caseSensitive: false,
);

final RegExp _kTalkerContextLinePattern = RegExp(
  r'^(?:\[([^\]]+)\]\s*)?(user|talker)\s*:\s*(.*)$',
  caseSensitive: false,
);

final RegExp _kInternalVoiceAudioNamePattern = RegExp(
  r'^uploaded_media_\d+\.(wav|pcm|ogg|mp3|m4a|webm)$',
  caseSensitive: false,
);

bool isInternalVoiceAudioAttachment(PendingAttachment att) {
  final mime = att.mimeType.trim().toLowerCase();
  if (mime.startsWith('audio/')) return true;
  return _kInternalVoiceAudioNamePattern.hasMatch(att.name.trim());
}

String _unquoteVoiceUtterance(String raw) {
  var trimmed = raw.trim();
  if (trimmed.length >= 2 &&
      trimmed.startsWith('"') &&
      trimmed.endsWith('"')) {
    trimmed = trimmed.substring(1, trimmed.length - 1);
    trimmed = trimmed.replaceAll(r'\"', '"').replaceAll(r'\\', r'\');
  }
  return trimmed.trim();
}

VoiceUserMessage? parseVoiceUserMessage(String rawText) {
  if (!rawText.contains('<voice_instructions') &&
      !rawText.contains('<talker_agent_context')) {
    return null;
  }

  final lines = <VoiceContextLine>[];
  for (final match in _kTalkerContextBlockPattern.allMatches(rawText)) {
    final body = match.group(1) ?? '';
    for (final rawLine in body.split('\n')) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) continue;
      final parsed = _kTalkerContextLinePattern.firstMatch(trimmed);
      if (parsed != null) {
        final ts = parsed.group(1)?.trim();
        final speaker = parsed.group(2)!.toLowerCase();
        final utterance = _unquoteVoiceUtterance(parsed.group(3) ?? '');
        if (utterance.isNotEmpty) {
          lines.add(
            VoiceContextLine(
              speaker: speaker,
              text: utterance,
              timestamp: ts,
            ),
          );
        }
      } else if (lines.isNotEmpty) {
        final prev = lines.removeLast();
        final cont = _unquoteVoiceUtterance(trimmed);
        lines.add(
          VoiceContextLine(
            speaker: prev.speaker,
            text: cont.isEmpty ? prev.text : '${prev.text}\n$cont',
            timestamp: prev.timestamp,
          ),
        );
      }
    }
  }

  final stripped = rawText
      .replaceAll(_kVoiceInstructionsBlockPattern, '')
      .replaceAll(_kTalkerContextBlockPattern, '')
      .trim();

  if (lines.isEmpty && stripped.isEmpty) {
    return const VoiceUserMessage(lines: []);
  }
  return VoiceUserMessage(lines: lines, extraText: stripped);
}

class SuggestedUserInput {
  const SuggestedUserInput({
    required this.text,
    this.stepIndex = 0,
    this.predictionId = '',
  });

  final String text;
  final int stepIndex;
  final String predictionId;

  bool get isEmpty => text.trim().isEmpty;

  factory SuggestedUserInput.fromJson(
    String cascadeId,
    Map<String, dynamic> json,
  ) {
    final text = (json['suggestedUserInput'] ??
            json['suggested_user_input'] ??
            json['text'] ??
            '')
        .toString()
        .trim();
    final stepIndex =
        ((json['stepIndex'] ?? json['step_index']) as num?)?.toInt() ?? 0;
    return SuggestedUserInput(
      text: text,
      stepIndex: stepIndex,
      predictionId: '$cascadeId:$stepIndex',
    );
  }
}

class InputCompletionResult {
  const InputCompletionResult({
    required this.completionId,
    this.startOffset = 0,
    this.endOffset = 0,
    this.replacement = '',
    this.outputTextId = '',
  });

  final String completionId;
  final int startOffset;
  final int endOffset;
  final String replacement;
  final String outputTextId;

  bool get isEmpty => replacement.isEmpty;

  factory InputCompletionResult.fromJson(
    Map<String, dynamic> json, {
    String fallbackCompletionId = '',
  }) => InputCompletionResult(
    completionId:
        (json['completionId'] ?? json['completion_id'] ?? fallbackCompletionId)
            .toString()
            .trim(),
    startOffset:
        ((json['startOffset'] ?? json['start_offset']) as num?)?.toInt() ?? 0,
    endOffset:
        ((json['endOffset'] ?? json['end_offset']) as num?)?.toInt() ?? 0,
    replacement: (json['replacement'] ?? '').toString(),
    outputTextId:
        (json['outputTextId'] ?? json['output_text_id'] ?? '').toString(),
  );
}

class ConversationChapter {
  const ConversationChapter({
    required this.startStepIndex,
    required this.endStepIndexExclusive,
    required this.title,
    this.generatedAt,
  });

  final int startStepIndex;
  final int endStepIndexExclusive;
  final String title;
  final DateTime? generatedAt;

  bool containsStep(int stepIndex) =>
      stepIndex >= startStepIndex && stepIndex < endStepIndexExclusive;

  factory ConversationChapter.fromJson(Map<String, dynamic> json) =>
      ConversationChapter(
        startStepIndex:
            ((json['startStepIndex'] ?? json['start_step_index']) as num?)
                ?.toInt() ??
            0,
        endStepIndexExclusive:
            ((json['endStepIndexExclusive'] ??
                        json['end_step_index_exclusive'])
                    as num?)
                ?.toInt() ??
            0,
        title: (json['title'] ?? '').toString().trim(),
        generatedAt: DateTime.tryParse(
          (json['generatedAt'] ?? json['generated_at'] ?? '').toString(),
        ),
      );
}

class TrajectoryTurnSummary {
  const TrajectoryTurnSummary({
    required this.stepIndex,
    this.turnNumber = 0,
    this.title = '',
    this.userPrompt = '',
    this.assistantSummary = '',
    this.stepCount = 0,
  });

  final int stepIndex;
  final int turnNumber;
  final String title;
  final String userPrompt;
  final String assistantSummary;
  final int stepCount;

  factory TrajectoryTurnSummary.fromJson(Map<String, dynamic> json) {
    final steps = json['steps'] as List<dynamic>? ?? const [];
    return TrajectoryTurnSummary(
      stepIndex:
          ((json['stepIndex'] ?? json['startStepIndex'] ?? json['step_index'])
                  as num?)
              ?.toInt() ??
          0,
      turnNumber:
          ((json['turnNumber'] ?? json['turnIndex'] ?? json['turn_number'])
                  as num?)
              ?.toInt() ??
          0,
      title: (json['title'] ?? json['chapterTitle'] ?? '').toString().trim(),
      userPrompt: (json['userPrompt'] ?? json['userInput'] ?? '')
          .toString()
          .trim(),
      assistantSummary: (json['assistantSummary'] ?? json['summary'] ?? '')
          .toString()
          .trim(),
      stepCount:
          ((json['stepCount'] ?? json['step_count']) as num?)?.toInt() ??
          steps.length,
    );
  }
}
