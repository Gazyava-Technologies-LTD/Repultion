import '../../l10n/messages.dart';

String formatTokenCount(int n) {
  if (n >= 999500) {
    return '${(n / 1000000).toStringAsFixed(1)}M';
  }
  if (n >= 99950) {
    return '${(n / 1000).round()}k';
  }
  if (n >= 1000) {
    return '${(n / 1000).toStringAsFixed(1)}k';
  }
  return '$n';
}

int parseInt64(dynamic value) {
  if (value is num && value.isFinite) return value.toInt();
  if (value is String) return int.tryParse(value) ?? 0;
  return 0;
}

class ContextUsage {
  const ContextUsage({
    this.estimatedTokensUsed = 0,
    this.maxContextTokens = 0,
    this.estimatedAfterCompaction = false,
  });

  final int estimatedTokensUsed;
  final int maxContextTokens;
  final bool estimatedAfterCompaction;

  int get remainingTokens => maxContextTokens <= 0
      ? 0
      : (maxContextTokens - estimatedTokensUsed).clamp(0, maxContextTokens);

  double get fraction => maxContextTokens > 0
      ? (estimatedTokensUsed / maxContextTokens).clamp(0.0, 1.0)
      : 0.0;

  factory ContextUsage.fromJson(Map<String, dynamic> json) => ContextUsage(
        estimatedTokensUsed: parseInt64(
          json['estimatedTokensUsed'] ?? json['estimated_tokens_used'],
        ),
        maxContextTokens: parseInt64(
          json['maxContextTokens'] ?? json['max_context_tokens'],
        ),
        estimatedAfterCompaction:
            (json['estimatedAfterCompaction'] ??
                json['estimated_after_compaction']) ==
            true,
      );
}

class StepTokenUsage {
  const StepTokenUsage({
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.thinkingOutputTokens = 0,
    this.responseOutputTokens = 0,
    this.toolCallOutputTokens = 0,
    this.cacheReadTokens = 0,
    this.cacheWriteTokens = 0,
    this.llmCalls = 1,
  });

  final int inputTokens;
  final int outputTokens;
  final int thinkingOutputTokens;
  final int responseOutputTokens;
  final int toolCallOutputTokens;
  final int cacheReadTokens;
  final int cacheWriteTokens;
  final int llmCalls;

  int get totalInputTokens => inputTokens + cacheReadTokens;
  int get effectiveOutputTokens {
    final splitSum =
        thinkingOutputTokens + responseOutputTokens + toolCallOutputTokens;
    return outputTokens >= splitSum ? outputTokens : splitSum;
  }

  int get totalTokens => totalInputTokens + effectiveOutputTokens;
  bool get hasData =>
      inputTokens > 0 ||
      effectiveOutputTokens > 0 ||
      cacheReadTokens > 0 ||
      cacheWriteTokens > 0;

  StepTokenUsage operator +(StepTokenUsage other) => StepTokenUsage(
        inputTokens: inputTokens + other.inputTokens,
        // Normalize each call before summing: providers may report either a
        // total, a breakdown, or both for a single call.
        outputTokens: effectiveOutputTokens + other.effectiveOutputTokens,
        thinkingOutputTokens: thinkingOutputTokens + other.thinkingOutputTokens,
        responseOutputTokens: responseOutputTokens + other.responseOutputTokens,
        toolCallOutputTokens: toolCallOutputTokens + other.toolCallOutputTokens,
        cacheReadTokens: cacheReadTokens + other.cacheReadTokens,
        cacheWriteTokens: cacheWriteTokens + other.cacheWriteTokens,
        llmCalls: llmCalls + other.llmCalls,
      );

  String get compactLabel => compactLabelFor('en');

  String compactLabelFor(String language) {
    final inUnit = switch (language) {
      'ru' => 'вх',
      'lv' => 'iev',
      _ => 'in',
    };
    final outUnit = switch (language) {
      'ru' => 'исх',
      'lv' => 'izv',
      _ => 'out',
    };
    final parts = <String>[
      if (totalInputTokens > 0) '${formatTokenCount(totalInputTokens)} $inUnit',
      if (effectiveOutputTokens > 0)
        '${formatTokenCount(effectiveOutputTokens)} $outUnit',
    ];
    final base = parts.join(' · ');
    if (llmCalls > 1 && base.isNotEmpty) {
      final callsLabel = switch (language) {
        'ru' =>
          '$llmCalls ${russianPlural(llmCalls, one: 'вызов', few: 'вызова', many: 'вызовов')}',
        'lv' => '$llmCalls izs.',
        _ => '$llmCalls calls',
      };
      return '$base · $callsLabel';
    }
    return base;
  }

  String get tooltipText => tooltipTextFor('en');

  String tooltipTextFor(String language) {
    final lines = <String>[
      if (llmCalls > 1)
        translate(language, 'Full turn ({0} LLM calls):', [llmCalls])
      else
        translate(language, 'LLM call:'),
      translate(language, 'Input (new): {0} ({1})', [
        formatTokenCount(inputTokens),
        inputTokens,
      ]),
      if (cacheReadTokens > 0)
        translate(language, 'Input (cached): {0} ({1})', [
          formatTokenCount(cacheReadTokens),
          cacheReadTokens,
        ]),
      if (cacheWriteTokens > 0)
        translate(language, 'Cache write: {0} ({1})', [
          formatTokenCount(cacheWriteTokens),
          cacheWriteTokens,
        ]),
      translate(language, 'Output: {0} ({1})', [
        formatTokenCount(effectiveOutputTokens),
        effectiveOutputTokens,
      ]),
      if (thinkingOutputTokens > 0)
        translate(language, 'Thinking: {0} ({1})', [
          formatTokenCount(thinkingOutputTokens),
          thinkingOutputTokens,
        ]),
      if (responseOutputTokens > 0 &&
          responseOutputTokens != effectiveOutputTokens)
        translate(language, 'Response: {0} ({1})', [
          formatTokenCount(responseOutputTokens),
          responseOutputTokens,
        ]),
      if (toolCallOutputTokens > 0)
        translate(language, 'Tool calls: {0} ({1})', [
          formatTokenCount(toolCallOutputTokens),
          toolCallOutputTokens,
        ]),
      translate(language, 'Total (in + cached + out): {0} ({1})', [
        formatTokenCount(totalTokens),
        totalTokens,
      ]),
    ];
    return lines.join('\n');
  }

  factory StepTokenUsage.fromUsageJson(Map<String, dynamic> json) {
    int read(String camel, [String? snake]) =>
        parseInt64(json[camel] ?? (snake != null ? json[snake] : null));

    final rawOutput = read('outputTokens', 'output_tokens');
    final candidatesOutput =
        read('candidatesTokenCount', 'candidates_token_count');
    return StepTokenUsage(
      inputTokens: read('inputTokens', 'input_tokens'),
      outputTokens: rawOutput > 0 ? rawOutput : candidatesOutput,
      thinkingOutputTokens:
          read('thinkingOutputTokens', 'thinking_output_tokens'),
      responseOutputTokens:
          read('responseOutputTokens', 'response_output_tokens'),
      toolCallOutputTokens:
          read('toolCallOutputTokens', 'tool_call_output_tokens'),
      cacheReadTokens: read('cacheReadTokens', 'cache_read_tokens'),
      cacheWriteTokens: read('cacheWriteTokens', 'cache_write_tokens'),
    );
  }
}
