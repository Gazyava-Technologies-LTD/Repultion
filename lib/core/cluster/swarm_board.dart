import 'models.dart';

final _swarmMentionRe = RegExp(
  r'(?<![a-zA-Z0-9_.-])@([a-z0-9][a-z0-9_-]*)',
  caseSensitive: false,
);
final _fencedCodeRe = RegExp(r'```[\s\S]*?```');
final _inlineCodeRe = RegExp(r'`[^`\r\n]*`');

/// Extracts unique, lowercased `@mentions` from [text] that match either
/// `'all'` or one of [validRosterNames], excluding [excludeSelf].
/// Mentions inside Markdown fenced or inline code spans are ignored.
List<String> extractSwarmMentions(
  String text, {
  required Iterable<String> validRosterNames,
  String? excludeSelf,
}) {
  final stripped = text
      .replaceAll(_fencedCodeRe, ' ')
      .replaceAll(_inlineCodeRe, ' ');
  final valid = {for (final name in validRosterNames) name.trim().toLowerCase()}
    ..removeWhere((n) => n.isEmpty);
  final self = excludeSelf?.trim().toLowerCase();
  final out = <String>[];
  final seen = <String>{};
  for (final match in _swarmMentionRe.allMatches(stripped)) {
    final token = match.group(1)?.toLowerCase();
    if (token == null || token.isEmpty) continue;
    if (token == self) continue;
    if (token != 'all' && !valid.contains(token)) continue;
    if (seen.add(token)) out.add(token);
  }
  return out;
}

/// Resolves target `rosterName`s for a list of parsed [mentions].
/// When [mentions] contains `'all'` (or is empty and [defaultToAll] is true),
/// returns all members in [rosterOrder] except [excludeSelf].
List<String> resolveSwarmMentionTargets(
  List<String> mentions, {
  required List<String> rosterOrder,
  String? excludeSelf,
  bool defaultToAll = false,
}) {
  final self = excludeSelf?.trim().toLowerCase();
  final normalizedRoster = [
    for (final name in rosterOrder)
      if (name.trim().isNotEmpty) name.trim().toLowerCase(),
  ];
  final wantsAll =
      mentions.contains('all') || (mentions.isEmpty && defaultToAll);
  if (wantsAll) {
    return normalizedRoster.where((n) => n != self).toList();
  }
  final mentionSet = mentions.map((m) => m.toLowerCase()).toSet();
  return normalizedRoster
      .where((n) => n != self && mentionSet.contains(n))
      .toList();
}

/// Builds the initial prompt for a peer worker node in Swarm cluster mode,
/// including the roster, peer assignments, silent worktree guidance, and
/// `@mention` board protocol.
String buildSwarmWorkerPrompt({
  required String rosterName,
  required String assignedTitle,
  required String assignedPrompt,
  required String overallGoal,
  required List<HarnessSlice> peers,
  required bool hasIsolatedCopy,
}) {
  final rosterLines = [
    for (final peer in peers)
      if (peer.rosterName.isNotEmpty)
        '- `${peer.rosterName}`${peer.rosterName == rosterName ? " (you)" : ""}: ${peer.title}',
  ].join('\n');

  final isolationNote = hasIsolatedCopy
      ? 'You are running in your own isolated copy of the repository. '
            'Your file edits will be automatically merged back when the round completes — '
            'stay within your assigned files/area so merges stay conflict-free.'
      : 'You are working directly in the shared workspace. '
            'Stay strictly within your assigned files/area so peers do not collide.';

  return 'You are `$rosterName` in a multi-account Repultion Swarm.\n'
      'Overall goal:\n$overallGoal\n\n'
      'Active swarm roster:\n$rosterLines\n\n'
      'Your assigned focus ($assignedTitle):\n$assignedPrompt\n\n'
      'Workspace & coordination rules:\n'
      '- $isolationNote\n'
      '- Your final message is posted directly to the shared Swarm Board.\n'
      '- Mention a peer with `@<name>` (or `@all`) ONLY if you genuinely need them to verify, adjust, or continue work based on your findings.\n'
      '- If your part is complete and no peer follow-up is needed, post your concise summary without mentions so you go idle cleanly.';
}

/// Builds a follow-up prompt delivered into an existing worker session when one
/// or more new board messages mention that worker.
String buildSwarmBoardDeliveryPrompt({
  required String rosterName,
  required List<ClusterSwarmMessage> incomingMessages,
  required bool finalRound,
}) {
  final buf = StringBuffer()
    ..writeln('New messages on the shared Swarm Board addressed to @$rosterName:')
    ..writeln();
  for (final msg in incomingMessages) {
    final sender = msg.author == 'user'
        ? 'User'
        : msg.author == 'coordinator'
        ? 'Coordinator'
        : '@${msg.author}';
    buf
      ..writeln('[$sender]:')
      ..writeln(msg.body.trim())
      ..writeln();
  }
  buf.writeln(
    finalRound
        ? 'This is the final coordination round. Address the requests above concisely and finish without @mentions.'
        : 'Respond concisely to the messages above on the Swarm Board. '
              'Mention @<name> only if another peer must act next; otherwise finish without @mentions.',
  );
  return buf.toString().trim();
}
