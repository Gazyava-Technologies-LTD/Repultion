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
}) {
  final requested = step.requestedInteraction;
  if (requested == null || requested.isEmpty) {
    _reportUnsupported(
      'Empty requestedInteraction on step ${step.index} (${step.kind.name})',
      logDiag,
    );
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
    _ => _reportUnknownKey(key, step, logDiag),
  };
}

/// Builds the response payload for an `askQuestion` interaction.
Map<String, dynamic> askQuestionDecision(
  List<Map<String, dynamic>> responses, {
  bool cancelled = false,
}) => {
  'askQuestion': {'responses': responses, 'cancelled': cancelled},
};

/// Returns `true` when [step]'s primary interaction request key is `askQuestion`.
bool isAskQuestionInteraction(ChatStep step) {
  final requested = step.requestedInteraction;
  if (requested == null || requested.isEmpty) return false;
  final key = requested.keys.first;
  return key == 'askQuestion' || key == 'ask_question';
}

Map<String, dynamic>? _reportUnknownKey(
  String key,
  ChatStep step,
  DiagLogSink? logDiag,
) {
  _reportUnsupported(
    'Unknown requestedInteraction key "$key" on step ${step.index} '
        '(${step.kind.name})',
    logDiag,
  );
  return null;
}

void _reportUnsupported(String message, DiagLogSink? logDiag) {
  if (logDiag != null) {
    logDiag('WARN', 'INTERACTION_DECISION', message);
  } else {
    reportCaughtError('INTERACTION_DECISION', message);
  }
}
