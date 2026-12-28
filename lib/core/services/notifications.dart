import '../../l10n/messages.dart';
import '../models/chat.dart';
import '../models/parsing.dart' show shortFileName;

typedef NotificationCopy = ({
  String title,
  List<Object> titleArgs,
  String body,
  List<Object> bodyArgs,
});

final _kLineBreakRe = RegExp(r'[\t\n\v\f\r\u0085\u2028\u2029]+');
final _kAnsiAndControlRe = RegExp(
  r'(?:\x1b\]|\x9d)[^\x07\x1b\x9c\x9d]*(?:\x07|\x1b\\|\x9c)|'
  r'(?:\x1b\[|\x9b)[0-?]*[ -/]*[@-~]|'
  r'[\x00-\x1f\x7f-\x9f]',
);
final _kMultiSpaceRe = RegExp(r'\s+');
final _kWhitespaceSplitRe = RegExp(r'\s+');

/// Strips ANSI escapes, control characters, and line breaks, then truncates to
/// [maxLength] code units without splitting a UTF-16 surrogate pair.
/// Mirrors Antigravity 2.0's `Lrb` notification sanitizer.
String sanitizeNotificationText(String raw, {int maxLength = 200}) {
  final cleaned = raw
      .replaceAll(_kLineBreakRe, ' ')
      .replaceAll(_kAnsiAndControlRe, '')
      .replaceAll(_kMultiSpaceRe, ' ')
      .trim();
  if (cleaned.length <= maxLength) return cleaned;
  var cut = maxLength;
  final prev = cleaned.codeUnitAt(cut - 1);
  if (prev >= 0xD800 && prev <= 0xDBFF) {
    cut--;
  }
  return '${cleaned.substring(0, cut).trimRight()}…';
}

/// Formats the agent completion notification matching Antigravity 2.0:
/// title = app name (`Repultion`), body = `Agent finished: <title>` (or
/// `Agent finished` when the conversation has no title yet).
NotificationCopy formatAgentFinishedNotification(String? conversationTitle) {
  final raw = conversationTitle?.trim() ?? '';
  final clean = (raw.isEmpty || raw == 'New Conversation')
      ? ''
      : sanitizeNotificationText(raw, maxLength: 140);
  if (clean.isNotEmpty) {
    return (
      title: 'Repultion',
      titleArgs: const [],
      body: 'Agent finished: {0}',
      bodyArgs: [clean],
    );
  }
  return (
    title: 'Repultion',
    titleArgs: const [],
    body: 'Agent finished',
    bodyArgs: const [],
  );
}

Map<String, dynamic>? _asMap(Object? value) =>
    value is Map<String, dynamic> ? value : null;

String _readString(Map<String, dynamic>? map, List<String> keys) {
  if (map == null) return '';
  for (final key in keys) {
    final value = map[key];
    if (value is String && value.trim().isNotEmpty) return value;
  }
  return '';
}

bool _isSensitivePermission(Map<String, dynamic>? perm) {
  if (perm == null) return false;
  return perm['sensitiveAction'] == true ||
      perm['requireExplicitConfirmation'] == true ||
      perm['isSensitive'] == true ||
      perm['sensitive'] != null;
}

bool _isComputerAppAccessPermission(
  Map<String, dynamic>? perm,
  Map<String, dynamic>? req,
) {
  if (perm != null &&
      (perm['computerAppAccess'] != null ||
          perm['appAccess'] != null ||
          perm['computerUse'] != null ||
          perm['applicationAccess'] != null)) {
    return true;
  }
  if (req != null &&
      (req['computerUse'] != null || req['computerAppAccess'] != null)) {
    return true;
  }
  return false;
}

NotificationCopy? _formatSpecialPermission(
  Map<String, dynamic>? perm,
  Map<String, dynamic>? req,
  String workflowDesc,
) {
  final sensitive = _isSensitivePermission(perm);
  final appAccess = !sensitive && _isComputerAppAccessPermission(perm, req);
  if (!sensitive && !appAccess) return null;
  if (sensitive) {
    return (
      title: workflowDesc.isNotEmpty
          ? 'Workflow confirmation ({0})'
          : 'Confirm sensitive action',
      titleArgs: workflowDesc.isNotEmpty ? [workflowDesc] : const [],
      body: 'Open to review and confirm before the agent continues.',
      bodyArgs: const [],
    );
  }
  return (
    title: workflowDesc.isNotEmpty
        ? 'Workflow app access ({0})'
        : 'Computer app access',
    titleArgs: workflowDesc.isNotEmpty ? [workflowDesc] : const [],
    body: 'Open to review and confirm before the agent continues.',
    bodyArgs: const [],
  );
}

/// Builds a deduplication key for a waiting step notification matching
/// Antigravity 2.0's `Nrb` (`<cascadeId>:<stepIndex>[:<action>:<target>]`).
String waitingStepNotificationKey(
  String cascadeId,
  int stepIndex,
  Map<String, dynamic> stepRaw,
) {
  final req =
      _asMap(stepRaw['requestedInteraction']) ??
      _asMap(stepRaw['requested_interaction']);
  final perm = _asMap(req?['permission']) ?? _asMap(req?['permissionRequest']);
  final resource = _asMap(perm?['resource']);
  final action = _readString(resource, const ['action']);
  final target = _readString(resource, const ['target']);
  if (target.isNotEmpty) {
    return '$cascadeId:$stepIndex:$action:$target';
  }
  return '$cascadeId:$stepIndex';
}

/// Formats a specific permission / input-required notification from a waiting
/// step payload, matching Antigravity 2.0's `Srb` + `Orb` logic 1:1.
NotificationCopy formatWaitingStepNotification(
  Map<String, dynamic> stepRaw, {
  ChatStep? parsedStep,
}) {
  final req =
      _asMap(stepRaw['requestedInteraction']) ??
      _asMap(stepRaw['requested_interaction']) ??
      parsedStep?.requestedInteraction;
  final perm = _asMap(req?['permission']) ?? _asMap(req?['permissionRequest']);
  final workflowCall = _asMap(perm?['workflowCall']);
  final resource = _asMap(perm?['resource']);
  final resourceAction = _readString(resource, const ['action']).trim();
  final resourceTarget = sanitizeNotificationText(
    _readString(resource, const ['target']),
  );

  // 1. Workflow permission call.
  if (workflowCall != null) {
    final desc = sanitizeNotificationText(
      _readString(workflowCall, const ['workflowDescription', 'description']),
      maxLength: 120,
    );
    final special = _formatSpecialPermission(perm, req, desc);
    if (special != null) return special;
    final toolName = sanitizeNotificationText(
      _readString(workflowCall, const ['toolName', 'tool']),
      maxLength: 80,
    );
    final title = desc.isNotEmpty
        ? 'Workflow permission ({0}):'
        : 'Requesting your permission:';
    final titleArgs = desc.isNotEmpty ? <Object>[desc] : const <Object>[];
    if (toolName.isNotEmpty && resourceTarget.isNotEmpty) {
      return (
        title: title,
        titleArgs: titleArgs,
        body: '{0}: {1}',
        bodyArgs: [toolName, resourceTarget],
      );
    }
    if (resourceTarget.isNotEmpty) {
      return (
        title: title,
        titleArgs: titleArgs,
        body: resourceTarget,
        bodyArgs: const [],
      );
    }
    if (toolName.isNotEmpty) {
      return (
        title: title,
        titleArgs: titleArgs,
        body: 'Tool: {0}',
        bodyArgs: [toolName],
      );
    }
    return (
      title: title,
      titleArgs: titleArgs,
      body: 'The agent is waiting for your input.',
      bodyArgs: const [],
    );
  }

  // 2. Site open / download URL resource permission.
  if (resourceTarget.isNotEmpty) {
    if (resourceAction == 'execute_url') {
      return (
        title: 'Requesting your permission to open site:',
        titleArgs: const [],
        body: resourceTarget,
        bodyArgs: const [],
      );
    }
    if (resourceAction == 'download_url') {
      return (
        title: 'Requesting your permission to download from:',
        titleArgs: const [],
        body: resourceTarget,
        bodyArgs: const [],
      );
    }
  }

  final rawType = (stepRaw['type']?.toString() ?? parsedStep?.rawType ?? '')
      .toUpperCase();

  // 3. Terminal command execution permission.
  final runCmd = _asMap(stepRaw['runCommand']);
  final reqRunCmd = _asMap(req?['runCommand']);
  if (runCmd != null ||
      reqRunCmd != null ||
      rawType.contains('RUN_COMMAND') ||
      parsedStep?.kind == ChatStepKind.runCommand) {
    final cmd = sanitizeNotificationText(
      _readString(runCmd, const ['commandLine', 'command'])
          .ifEmpty(() => _readString(reqRunCmd, const [
                'proposedCommandLine',
                'commandLine',
                'command',
              ]))
          .ifEmpty(() => parsedStep?.title ?? ''),
    );
    return (
      title: 'Requesting your permission in Terminal:',
      titleArgs: const [],
      body: cmd.isNotEmpty ? 'Command: {0}' : 'The agent is waiting for your input.',
      bodyArgs: cmd.isNotEmpty ? [cmd] : const [],
    );
  }

  // 4. Open browser URL permission.
  final openUrl = _asMap(stepRaw['openBrowserUrl']);
  final reqOpenUrl = _asMap(req?['openBrowserUrl']);
  if (openUrl != null ||
      reqOpenUrl != null ||
      rawType.contains('OPEN_BROWSER_URL')) {
    final url = sanitizeNotificationText(
      _readString(openUrl, const ['url', 'targetUrl'])
          .ifEmpty(() => _readString(reqOpenUrl, const ['url', 'targetUrl'])),
    );
    return (
      title: 'Requesting your permission to open URL:',
      titleArgs: const [],
      body: url.isNotEmpty ? 'URL: {0}' : 'The agent is waiting for your input.',
      bodyArgs: url.isNotEmpty ? [url] : const [],
    );
  }

  // 5. AskQuestion / clarifying questions.
  final askQ = _asMap(stepRaw['askQuestion']) ?? _asMap(req?['askQuestion']);
  if (askQ != null || rawType.contains('ASK_QUESTION')) {
    final rawQuestions = askQ?['questions'];
    final questions = rawQuestions is List ? rawQuestions : const <dynamic>[];
    final count = questions.length;
    final firstQuestion = questions.isNotEmpty
        ? sanitizeNotificationText(
            _readString(_asMap(questions.first), const ['question', 'prompt']),
          )
        : '';
    return (
      title: count > 1
          ? 'The agent has questions for you:'
          : 'The agent has a question for you:',
      titleArgs: const [],
      body: firstQuestion.isNotEmpty
          ? firstQuestion
          : (count > 1
                ? 'Click to respond to the questions.'
                : 'Click to respond to the question.'),
      bodyArgs: const [],
    );
  }

  // 6. Sensitive / computer app access / target / MCP tool / file fallback.
  final special = _formatSpecialPermission(perm, req, '');
  if (special != null) return special;
  if (resourceTarget.isNotEmpty) {
    return (
      title: 'Requesting your permission:',
      titleArgs: const [],
      body: resourceTarget,
      bodyArgs: const [],
    );
  }
  final mcpTool = sanitizeNotificationText(
    parsedStep?.mcpToolName ?? '',
    maxLength: 80,
  );
  if (mcpTool.isNotEmpty) {
    return (
      title: 'Requesting your permission:',
      titleArgs: const [],
      body: 'Tool: {0}',
      bodyArgs: [mcpTool],
    );
  }
  final fileUri = parsedStep?.fileUri?.trim() ?? '';
  if (fileUri.isNotEmpty) {
    return (
      title: 'Requesting your permission:',
      titleArgs: const [],
      body: sanitizeNotificationText(shortFileName(fileUri)),
      bodyArgs: const [],
    );
  }
  return (
    title: 'Action requires your attention',
    titleArgs: const [],
    body: 'The agent is waiting for your input.',
    bodyArgs: const [],
  );
}

extension _EmptyFallback on String {
  String ifEmpty(String Function() fallback) =>
      trim().isNotEmpty ? this : fallback();
}

/// Number of rotating empty-home greetings (matches Antigravity 2.0's `Ove`).
const int kHomeGreetingCount = 3;

/// Returns one of the 3 official Antigravity 2.0 dynamic home greetings for
/// [index] (`0`, `1`, `2`), personalized with the first token of [userName].
String formatHomeGreeting({
  required String language,
  required String userName,
  required int index,
}) {
  final trimmed = userName.trim();
  final firstName = trimmed.isEmpty
      ? ''
      : trimmed.split(_kWhitespaceSplitRe).first;
  final slot = ((index % kHomeGreetingCount) + kHomeGreetingCount) %
      kHomeGreetingCount;
  return switch (slot) {
    1 =>
      firstName.isNotEmpty
          ? translate(language, 'Welcome back, {0}. Where should we pick up?', [
              firstName,
            ])
          : translate(language, 'Welcome back. Where should we pick up?'),
    2 =>
      firstName.isNotEmpty
          ? translate(language, 'Hey {0}, what should we build today?', [
              firstName,
            ])
          : translate(language, 'Hey there, what should we build today?'),
    _ =>
      firstName.isNotEmpty
          ? translate(language, "Good to see you, {0}. What's next?", [
              firstName,
            ])
          : translate(language, "Good to see you. What's next?"),
  };
}
