import '../diag_reporter.dart';
import '../models.dart';

/// Builds a binary Allow/Deny response payload for `HandleCascadeUserInteraction`
/// strictly from `step.requestedInteraction.keys.first`.
///
/// Returns `null` when `requestedInteraction` is missing/empty, uses an unknown
/// key, or represents an `askQuestion` interaction that must be answered via
/// [askQuestionDecision] instead of Allow/Deny.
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
  return switch (key) {
    'runCommand' => {
      'runCommand': {'confirm': allow},
    },
    'mcp' => {
      'mcp': {'confirm': allow},
    },
    'permission' => {
      'permission': {'allow': allow},
    },
    'fileAccess' => {
      'fileAccess': {'allow': allow},
    },
    'browser' => {
      'browser': {'allow': allow},
    },
    'askQuestion' || 'ask_question' => null,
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
