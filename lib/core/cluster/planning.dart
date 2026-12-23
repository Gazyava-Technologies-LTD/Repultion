import 'dart:async';
import 'dart:convert';

import '../diag_reporter.dart';
import '../models.dart';

import 'models.dart';

final _failoverStatusCodeRe = RegExp(r'\b(?:429|503)\b');
final _failoverKeywordRe = RegExp(
  r'\b(?:resource[_ ]exhausted|unavailable|rate limit|too many requests|overloaded|timed out|timeoutexception)\b|quota',
  caseSensitive: false,
);
final _cascadeIdInMessageRe = RegExp(
  r'\bCascade\s+\S+(?=\s+(?:ended\s+with|timed\s+out)\b)',
  caseSensitive: false,
);
final _uuidRe = RegExp(
  r'\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b',
  caseSensitive: false,
);

/// Returns true when a node error looks transient/rate-limited/timed-out and
/// should be automatically reassigned to another healthy node in the cluster.
bool isFailoverEligibleError(Object error, {String? cascadeId}) {
  if (error is TimeoutException) return true;
  var message = switch (error) {
    StateError(:final message) => message,
    _ => error.toString(),
  };
  if (cascadeId != null && cascadeId.isNotEmpty) {
    final escaped = RegExp.escape(cascadeId);
    message = message.replaceAll(
      RegExp(r'\bCascade\s+' + escaped + r'\b', caseSensitive: false),
      'Cascade',
    );
    final isBareNumericCode = RegExp(r'^\d+$').hasMatch(cascadeId);
    if (cascadeId.length >= 8 ||
        (!isBareNumericCode && RegExp(r'\d').hasMatch(cascadeId))) {
      message = message.replaceAll(RegExp(escaped, caseSensitive: false), '');
    }
  }
  message = message
      .replaceAll(_cascadeIdInMessageRe, 'Cascade')
      .replaceAll(_uuidRe, '');
  return _failoverStatusCodeRe.hasMatch(message) ||
      _failoverKeywordRe.hasMatch(message);
}

/// Parses structured sub-tasks produced by the coordinator account during
/// Auto-Split decomposition. Handles raw JSON, fenced JSON, numbered sections,
/// deduplicates prompts, reports count mismatches, and guarantees exactly
/// [targetCount] usable slices.
({
  List<({String title, String prompt})> slices,
  int parsedCount,
  bool wasPadded,
  bool wasTruncated,
  List<String> warnings,
})
parseDecomposedSlicesDetailed(
  String rawResponse,
  int targetCount,
  String fallbackPrompt,
) {
  if (targetCount <= 0) {
    return (
      slices: const [],
      parsedCount: 0,
      wasPadded: false,
      wasTruncated: false,
      warnings: const [],
    );
  }
  final trimmed = rawResponse.trim();
  final parsed = <({String title, String prompt})>[];
  final warnings = <String>[];

  // 1. Try JSON array (raw or inside a ```json ... ``` fence).
  if (trimmed.isNotEmpty) {
    final fenceMatch = RegExp(
      r'```(?:json)?\s*([\s\S]*?)```',
      caseSensitive: false,
    ).firstMatch(trimmed);
    final candidates = <String>[
      if (fenceMatch != null && fenceMatch.group(1) != null)
        fenceMatch.group(1)!.trim(),
      trimmed,
    ];
    for (final candidate in candidates) {
      final start = candidate.indexOf('[');
      final end = candidate.lastIndexOf(']');
      if (start == -1 || end <= start) continue;
      try {
        final decoded = jsonDecode(candidate.substring(start, end + 1));
        if (decoded is List) {
          for (var i = 0; i < decoded.length; i++) {
            final item = decoded[i];
            if (item is Map) {
              final title = (item['title'] ?? item['name'] ?? 'Part ${i + 1}')
                  .toString()
                  .trim();
              final prompt =
                  (item['prompt'] ?? item['task'] ?? item['instruction'] ?? '')
                      .toString()
                      .trim();
              if (prompt.isNotEmpty) {
                parsed.add((
                  title: title.isEmpty ? 'Part ${i + 1}' : title,
                  prompt: prompt,
                ));
              }
            } else if (item is String && item.trim().isNotEmpty) {
              parsed.add((title: 'Part ${i + 1}', prompt: item.trim()));
            }
          }
          if (parsed.isNotEmpty) break;
        }
      } catch (e) {
        reportCaughtError('HARNESS_PARSE_JSON', e, null, 'DEBUG');
      }
    }
  }

  // 2. Fallback: top-level numbered items ("1. **Title**: prompt" or "1) ...").
  if (parsed.isEmpty && trimmed.isNotEmpty) {
    final itemHeaderRe = RegExp(r'^(?:#{1,4}\s*)?(\d+)[.)]\s+(.+)$');
    final lines = trimmed.split('\n');
    final candidates = <({int lineIndex, int number, String text})>[];
    for (var i = 0; i < lines.length; i++) {
      final m = itemHeaderRe.firstMatch(lines[i]);
      if (m != null) {
        final numVal = int.tryParse(m.group(1) ?? '');
        final head = m.group(2);
        if (numVal != null && head != null) {
          candidates.add((lineIndex: i, number: numVal, text: head));
        }
      }
    }

    final headerLines = <int, String>{};
    var lastNum = 0;
    var inSublist = false;
    for (var i = 0; i < candidates.length; i++) {
      final c = candidates[i];
      if (lastNum == 0 || (!inSublist && c.number > lastNum)) {
        headerLines[c.lineIndex] = c.text;
        lastNum = c.number;
      } else if (c.number <= lastNum) {
        inSublist = true;
      } else if (c.number == lastNum + 1) {
        // Inside an unindented nested list, only exit if no later candidate
        // with the same number appears before the sequence resets to <= lastNum.
        var duplicateAhead = false;
        for (var j = i + 1; j < candidates.length; j++) {
          final nextNum = candidates[j].number;
          if (nextNum <= lastNum) break;
          if (nextNum == c.number) {
            duplicateAhead = true;
            break;
          }
        }
        if (!duplicateAhead) {
          headerLines[c.lineIndex] = c.text;
          lastNum = c.number;
          inSublist = false;
        }
      }
    }

    String? currentHead;
    final currentBody = <String>[];
    void flushSection() {
      final head = (currentHead ?? '').replaceAll('**', '').trim();
      final body = currentBody.join('\n').trim();
      if (head.isEmpty && body.isEmpty) return;
      final colonIdx = head.indexOf(':');
      if (body.isEmpty && colonIdx > 0 && colonIdx < head.length - 1) {
        parsed.add((
          title: head.substring(0, colonIdx).trim(),
          prompt: head.substring(colonIdx + 1).trim(),
        ));
      } else {
        parsed.add((
          title: head.isNotEmpty ? head : 'Part ${parsed.length + 1}',
          prompt: body.isNotEmpty ? '$head\n\n$body' : head,
        ));
      }
    }

    for (var i = 0; i < lines.length; i++) {
      final header = headerLines[i];
      if (header != null) {
        flushSection();
        currentHead = header;
        currentBody.clear();
      } else if (currentHead != null) {
        currentBody.add(lines[i]);
      }
    }
    flushSection();
  }

  // 3. Remove duplicate prompts before normalizing to exact targetCount.
  final seenPrompts = <String>{};
  final deduped = <({String title, String prompt})>[];
  var duplicateCount = 0;
  for (final item in parsed) {
    final key = item.prompt.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
    if (key.isEmpty || !seenPrompts.add(key)) {
      duplicateCount++;
      continue;
    }
    deduped.add(item);
  }
  if (duplicateCount > 0) {
    warnings.add('Removed $duplicateCount duplicate slice prompt(s).');
  }

  final parsedCount = deduped.length;
  var wasTruncated = false;
  var wasPadded = false;
  if (deduped.length > targetCount) {
    wasTruncated = true;
    warnings.add(
      'Decomposition returned $parsedCount slices for $targetCount workers; extra slices were truncated.',
    );
    return (
      slices: deduped.sublist(0, targetCount),
      parsedCount: parsedCount,
      wasPadded: false,
      wasTruncated: true,
      warnings: warnings,
    );
  }
  if (deduped.length < targetCount) {
    wasPadded = true;
    warnings.add(
      'Decomposition returned $parsedCount of $targetCount unique slices; remaining slices use fallback prompts.',
    );
  }
  while (deduped.length < targetCount) {
    final idx = deduped.length + 1;
    deduped.add((
      title: 'Part $idx of $targetCount',
      prompt:
          'You are worker node $idx of $targetCount in a parallel compute cluster. '
          'Focus on a distinct angle/part ($idx/$targetCount) of the following request '
          'and provide concrete, thorough findings:\n\n$fallbackPrompt',
    ));
  }
  return (
    slices: deduped,
    parsedCount: parsedCount,
    wasPadded: wasPadded,
    wasTruncated: wasTruncated,
    warnings: warnings,
  );
}

List<({String title, String prompt})> parseDecomposedSlices(
  String rawResponse,
  int targetCount,
  String fallbackPrompt,
) => parseDecomposedSlicesDetailed(rawResponse, targetCount, fallbackPrompt)
    .slices;

String buildDecompositionPrompt(
  String userPrompt,
  List<AccountProfile> selectedAccounts, {
  String workspaceContext = '',
  HarnessWorkspaceMode workspaceMode = HarnessWorkspaceMode.readOnly,
}) {
  final n = selectedAccounts.length;
  final labels = selectedAccounts
      .asMap()
      .entries
      .map((e) => '${e.key + 1}. ${e.value.displayTitle}')
      .join('\n');
  final modeGuidance = switch (workspaceMode) {
    HarnessWorkspaceMode.readOnly => '- Workers run in READ-ONLY audit/research mode: do not ask workers to edit files; assign distinct modules/angles for inspection.\n',
    HarnessWorkspaceMode.gitWorktree => '- Each worker runs in its own isolated git worktree branch: assign disjoint files/modules to avoid merge conflicts.\n',
    HarnessWorkspaceMode.sharedWorkspace => '- Workers share the workspace directory: assign completely non-overlapping files/areas so edits never collide.\n',
  };
  final contextSection = workspaceContext.trim().isNotEmpty
      ? '\nRepository / Workspace Context:\n${workspaceContext.trim()}\n'
      : '';

  return 'Split the following user request into exactly $n independent, '
      'non-overlapping sub-tasks so that $n parallel worker agents can solve '
      'them simultaneously and their outputs can be merged into one final answer.\n\n'
      'Worker nodes ($n):\n$labels\n'
      '$contextSection\n'
      'Rules:\n'
      '- Reply ONLY with a valid JSON array of exactly $n objects.\n'
      '- Each object must have keys "title" (short 2-6 word label) and "prompt" '
      '(self-contained actionable prompt for that worker).\n'
      '$modeGuidance'
      '- Keep the same language as the user request.\n'
      '- Do not wrap the JSON with extra commentary.\n\n'
      'User request:\n$userPrompt';
}

String buildSynthesisPrompt(String originalPrompt, List<HarnessSlice> slices) {
  final buf = StringBuffer()
    ..writeln(
      'You are the coordinator of a multi-account compute cluster. '
      'Below are the parallel worker outputs for the user request. '
      'Synthesize them into one clear, cohesive, non-redundant final answer '
      'in the same language as the original request.',
    )
    ..writeln()
    ..writeln('Original request:')
    ..writeln(originalPrompt)
    ..writeln();

  for (var i = 0; i < slices.length; i++) {
    final s = slices[i];
    final reassigned = s.reassignedFrom != null
        ? ' (reassigned from ${s.reassignedFrom})'
        : '';
    buf.writeln(
      '--- Worker ${i + 1}: ${s.accountLabel} (${s.title}) [${s.status.name}]$reassigned ---',
    );
    if (s.worktreeBranch != null && s.worktreeDiffStat != null) {
      buf.writeln('Git worktree branch: ${s.worktreeBranch}');
      buf.writeln('Diff summary:\n${s.worktreeDiffStat}');
    }
    if (s.status == HarnessNodeRunStatus.completed &&
        s.outputText.trim().isNotEmpty) {
      buf.writeln(s.outputText.trim());
    } else if (s.error != null && s.error!.isNotEmpty) {
      buf.writeln('(Failed: ${s.error})');
    } else {
      buf.writeln('(No output)');
    }
    buf.writeln();
  }
  return buf.toString();
}
