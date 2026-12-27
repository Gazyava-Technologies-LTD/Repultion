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
        estimatedTokensUsed: parseInt64(json['estimatedTokensUsed']),
        maxContextTokens: parseInt64(json['maxContextTokens']),
        estimatedAfterCompaction: json['estimatedAfterCompaction'] == true,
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
        outputTokens: outputTokens + other.outputTokens,
        thinkingOutputTokens: thinkingOutputTokens + other.thinkingOutputTokens,
        responseOutputTokens: responseOutputTokens + other.responseOutputTokens,
        toolCallOutputTokens: toolCallOutputTokens + other.toolCallOutputTokens,
        cacheReadTokens: cacheReadTokens + other.cacheReadTokens,
        cacheWriteTokens: cacheWriteTokens + other.cacheWriteTokens,
        llmCalls: llmCalls + other.llmCalls,
      );

  String get compactLabel {
    final parts = <String>[
      if (totalInputTokens > 0) '${formatTokenCount(totalInputTokens)} in',
      if (effectiveOutputTokens > 0)
        '${formatTokenCount(effectiveOutputTokens)} out',
    ];
    final base = parts.join(' · ');
    if (llmCalls > 1 && base.isNotEmpty) {
      return '$base · $llmCalls calls';
    }
    return base;
  }

  String get tooltipText {
    final lines = <String>[
      if (llmCalls > 1) 'Full turn ($llmCalls LLM calls):' else 'LLM call:',
      'Input (new): ${formatTokenCount(inputTokens)} ($inputTokens)',
      if (cacheReadTokens > 0)
        'Input (cached): ${formatTokenCount(cacheReadTokens)} ($cacheReadTokens)',
      if (cacheWriteTokens > 0)
        'Cache write: ${formatTokenCount(cacheWriteTokens)} ($cacheWriteTokens)',
      'Output: ${formatTokenCount(effectiveOutputTokens)} ($effectiveOutputTokens)',
      if (thinkingOutputTokens > 0)
        'Thinking: ${formatTokenCount(thinkingOutputTokens)} ($thinkingOutputTokens)',
      if (responseOutputTokens > 0 &&
          responseOutputTokens != effectiveOutputTokens)
        'Response: ${formatTokenCount(responseOutputTokens)} ($responseOutputTokens)',
      if (toolCallOutputTokens > 0)
        'Tool calls: ${formatTokenCount(toolCallOutputTokens)} ($toolCallOutputTokens)',
      'Total (in + cached + out): ${formatTokenCount(totalTokens)} ($totalTokens)',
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
