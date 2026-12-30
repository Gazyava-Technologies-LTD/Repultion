import '../diag_reporter.dart';
import '../models.dart';

/// Builds a binary Allow/Deny response payload for `HandleCascadeUserInteraction`
/// strictly from `step.requestedInteraction.keys.first`.
///
/// Covers every `CascadeUserInteraction` variant in the Antigravity language
/// server protocol (plus legacy aliases), returning `null` for multi-field
/// interactions (`askQuestion`, `elicitation`) that must use their dedicated
/// builders ([askQuestionDecision], [elicitationDecision]).
Map<String, dynamic>? interactionDecision(
  ChatStep step, {
  required bool allow,
  DiagLogSink? logDiag,
  bool reportUnsupported = true,
}) {
  final requested = step.requestedInteraction;
  if (requested == null || requested.isEmpty) {
    if (reportUnsupported) {
      _reportUnsupported(
        'Empty requestedInteraction on step ${step.index} (${step.kind.name})',
        logDiag,
      );
    }
    return null;
  }
  final key = requested.keys.first;
  final rawSpec = requested[key];
  final spec = rawSpec is Map ? rawSpec : const <dynamic, dynamic>{};

  return switch (key) {
    'runCommand' || 'run_command' => {
      'runCommand': {'confirm': allow},
    },
    'mcp' => {
      'mcp': {'confirm': allow},
    },
    'sendCommandInput' || 'send_command_input' => {
      'sendCommandInput': {'confirm': allow},
    },
    'browserAction' || 'browser_action' => {
      'browserAction': {'confirm': allow},
    },
    'openBrowserSetup' || 'open_browser_setup' => {
      'openBrowserSetup': {'confirm': allow},
    },
    'confirmBrowserSetup' || 'confirm_browser_setup' => {
      'confirmBrowserSetup': {'confirm': allow},
    },
    'openBrowserUrl' || 'open_browser_url' => {
      'openBrowserUrl': {'confirm': allow},
    },
    'executeBrowserJavascript' || 'execute_browser_javascript' => {
      'executeBrowserJavascript': {'confirm': allow},
    },
    'captureBrowserScreenshot' || 'capture_browser_screenshot' => {
      'captureBrowserScreenshot': {'confirm': allow},
    },
    'clickBrowserPixel' || 'click_browser_pixel' => {
      'clickBrowserPixel': {'confirm': allow},
    },
    'readUrlContent' || 'read_url_content' => {
      'readUrlContent': {'confirm': allow},
    },
    'runExtensionCode' || 'run_extension_code' => {
      'runExtensionCode': {'confirm': allow},
    },
    'approvalInteraction' || 'approval_interaction' => {
      'approvalInteraction': {'confirm': allow},
    },
    'deploy' => {
      'deploy': {'cancel': !allow},
    },
    'permission' => {
      'permission': {
        'allow': allow,
        if (allow) 'scope': 'PERMISSION_SCOPE_ONCE',
      },
    },
    'filePermission' || 'file_permission' => () {
      final uri =
          (spec['absolutePathUri'] ??
                  spec['absolute_path_uri'] ??
                  step.fileUri ??
                  '')
              .toString()
              .trim();
      return {
        'filePermission': {
          'allow': allow,
          if (allow) 'scope': 'PERMISSION_SCOPE_ONCE',
          if (uri.isNotEmpty) 'absolutePathUri': uri,
        },
      };
    }(),
    'fileAccess' => {
      'fileAccess': {'allow': allow},
    },
    'browser' => {
      'browser': {'allow': allow},
    },
    'askQuestion' || 'ask_question' || 'elicitation' => null,
    _ => _reportUnknownKey(
      key,
      step,
      logDiag,
      reportUnsupported: reportUnsupported,
    ),
  };
}

/// Pure check for UI rendering: returns `true` when [step] supports a binary
/// Allow/Deny decision without emitting diagnostic logs.
bool canBinaryApproveInteraction(ChatStep step) =>
    interactionDecision(step, allow: true, reportUnsupported: false) != null;

/// Builds the response payload for an `askQuestion` interaction.
Map<String, dynamic> askQuestionDecision(
  List<Map<String, dynamic>> responses, {
  bool cancelled = false,
}) => {
  'askQuestion': {'responses': responses, 'cancelled': cancelled},
};

/// Builds the response payload for an MCP `elicitation` interaction.
/// [action] is one of `'accept'`, `'decline'`, or `'cancel'`.
Map<String, dynamic> elicitationDecision({
  required String action,
  String? contentJson,
}) => {
  'elicitation': {
    'action': action,
    if (contentJson != null && contentJson.isNotEmpty)
      'contentJson': contentJson,
  },
};

/// Returns `true` when [step] represents an `askQuestion` interaction, either
/// via `requestedInteraction.keys.first` or (when empty/missing) `rawType`.
bool isAskQuestionInteraction(ChatStep step) {
  final requested = step.requestedInteraction;
  if (requested != null && requested.isNotEmpty) {
    final key = requested.keys.first;
    return key == 'askQuestion' || key == 'ask_question';
  }
  if (step.raw['askQuestion'] is Map || step.raw['ask_question'] is Map) {
    return true;
  }
  final meta = step.raw['metadata'];
  if (meta is Map) {
    final toolCall = meta['toolCall'];
    if (toolCall is Map) {
      final name = toolCall['name']?.toString().trim().toLowerCase() ?? '';
      if (name == 'ask_question' || name == 'askquestion') return true;
    }
  }
  return step.rawType.toUpperCase().contains('ASK_QUESTION');
}

/// Returns `true` when [step] represents an MCP `elicitation` interaction.
bool isElicitationInteraction(ChatStep step) {
  final requested = step.requestedInteraction;
  if (requested != null && requested.isNotEmpty) {
    return requested.keys.first == 'elicitation';
  }
  return false;
}

/// Extracts a concise human-readable detail line for a binary approval prompt
/// (reason, target path/URL, or action description) when present in
/// `step.requestedInteraction`.
String? describeInteractionDetail(ChatStep step) {
  final requested = step.requestedInteraction;
  if (requested == null || requested.isEmpty) return null;
  final rawSpec = requested.values.first;
  if (rawSpec is! Map) return null;

  String? nonEmpty(Object? v) {
    final s = v?.toString().trim() ?? '';
    return s.isEmpty ? null : s;
  }

  final reason = nonEmpty(rawSpec['reason']);
  final actionDesc =
      nonEmpty(rawSpec['actionDescription'] ?? rawSpec['action_description']);
  final absUri =
      nonEmpty(rawSpec['absolutePathUri'] ?? rawSpec['absolute_path_uri']);
  final resource = rawSpec['resource'];
  String? resourceTarget;
  if (resource is Map) {
    final action = nonEmpty(resource['action']);
    final target = nonEmpty(resource['target']);
    if (action != null && target != null) {
      resourceTarget = '$action: $target';
    } else {
      resourceTarget = target ?? action;
    }
  }
  final url = nonEmpty(rawSpec['url']);
  final parts = <String>[
    ?actionDesc,
    if (reason != null && reason != actionDesc) reason,
    ?resourceTarget,
    ?absUri,
    ?url,
  ];
  return parts.isEmpty ? null : parts.join(' — ');
}

Map<String, dynamic>? _reportUnknownKey(
  String key,
  ChatStep step,
  DiagLogSink? logDiag, {
  required bool reportUnsupported,
}) {
  if (reportUnsupported) {
    _reportUnsupported(
      'Unknown requestedInteraction key "$key" on step ${step.index} '
          '(${step.kind.name})',
      logDiag,
    );
  }
  return null;
}

void _reportUnsupported(String message, DiagLogSink? logDiag) {
  if (logDiag != null) {
    logDiag('WARN', 'INTERACTION_DECISION', message);
  } else {
    reportCaughtError('INTERACTION_DECISION', message);
  }
}
