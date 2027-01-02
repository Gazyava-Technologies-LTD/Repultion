part of '../chat_step_card.dart';

class AskQuestionOptionItem {
  const AskQuestionOptionItem({
    required this.payloadId,
    required this.label,
  });

  final String payloadId;
  final String label;
}

class AskQuestionItem {
  const AskQuestionItem({
    required this.question,
    required this.options,
    required this.isMultiSelect,
  });

  final String question;
  final List<AskQuestionOptionItem> options;
  final bool isMultiSelect;
}

class AskQuestionSpec {
  const AskQuestionSpec({required this.questions});

  final List<AskQuestionItem> questions;
}

String? _nonEmptyText(Object? value) {
  if (value == null) return null;
  final trimmed = value.toString().trim();
  return trimmed.isEmpty ? null : trimmed;
}

List<AskQuestionItem> _parseAskQuestions(Map<dynamic, dynamic> raw) {
  final rawList = raw['questions'];
  final Iterable<dynamic> items;
  if (rawList is List) {
    items = rawList;
  } else if (raw.containsKey('question') ||
      raw.containsKey('prompt') ||
      raw.containsKey('title') ||
      raw.containsKey('options')) {
    items = [raw];
  } else {
    return const [];
  }
  final parsed = <AskQuestionItem>[];
  for (final q in items) {
    if (q is! Map) continue;
    final question =
        _nonEmptyText(q['question']) ??
        _nonEmptyText(q['prompt']) ??
        _nonEmptyText(q['title']) ??
        '';
    final isMultiSelect =
        q['isMultiSelect'] == true || q['is_multi_select'] == true;
    final rawOptions = q['options'];
    final options = <AskQuestionOptionItem>[];
    if (rawOptions is List) {
      for (final rawOpt in rawOptions) {
        if (rawOpt is String) {
          final text = rawOpt.trim();
          if (text.isNotEmpty) {
            options.add(AskQuestionOptionItem(payloadId: text, label: text));
          }
        } else if (rawOpt is Map) {
          final rawId = _nonEmptyText(rawOpt['id']);
          final rawLabel =
              _nonEmptyText(rawOpt['text']) ??
              _nonEmptyText(rawOpt['label']) ??
              _nonEmptyText(rawOpt['title']) ??
              _nonEmptyText(rawOpt['value']);
          final label = rawLabel ?? rawId;
          if (label == null) continue;
          options.add(
            AskQuestionOptionItem(
              payloadId: rawId ?? label,
              label: label,
            ),
          );
        }
      }
    }
    if (question.isNotEmpty || options.isNotEmpty) {
      parsed.add(
        AskQuestionItem(
          question: question,
          options: options,
          isMultiSelect: isMultiSelect,
        ),
      );
    }
  }
  return parsed;
}

final _askQuestionSpecCache = Expando<Object>('askQuestionSpec');
const _noAskQuestionSpec = Object();

AskQuestionSpec? resolveAskQuestionSpec(ChatStep step) {
  final cached = _askQuestionSpecCache[step];
  if (cached != null) {
    return identical(cached, _noAskQuestionSpec)
        ? null
        : cached as AskQuestionSpec;
  }
  final resolved = _resolveAskQuestionSpecUncached(step);
  _askQuestionSpecCache[step] = resolved ?? _noAskQuestionSpec;
  return resolved;
}

AskQuestionSpec? _resolveAskQuestionSpecUncached(ChatStep step) {
  var hasAskMarker = step.rawType.toUpperCase().contains('ASK_QUESTION');

  final req = step.requestedInteraction;
  if (req != null) {
    final reqAsk = req['askQuestion'] ?? req['ask_question'];
    if (reqAsk is Map) {
      hasAskMarker = true;
      final questions = _parseAskQuestions(reqAsk);
      if (questions.isNotEmpty) {
        return AskQuestionSpec(questions: questions);
      }
    } else if (req.containsKey('askQuestion') || req.containsKey('ask_question')) {
      hasAskMarker = true;
    }
  }

  final rawAsk = step.raw['askQuestion'] ?? step.raw['ask_question'];
  if (rawAsk is Map) {
    hasAskMarker = true;
    final questions = _parseAskQuestions(rawAsk);
    if (questions.isNotEmpty) {
      return AskQuestionSpec(questions: questions);
    }
  }

  final meta = step.raw['metadata'];
  if (meta is Map) {
    final toolCall = meta['toolCall'];
    if (toolCall is Map) {
      final name = toolCall['name']?.toString().toLowerCase() ?? '';
      final isAskTool =
          hasAskMarker || name == 'ask_question' || name == 'askquestion';
      if (isAskTool) {
        final rawArgs = toolCall['arguments'];
        if (rawArgs is Map) {
          final questions = _parseAskQuestions(rawArgs);
          if (questions.isNotEmpty) {
            return AskQuestionSpec(questions: questions);
          }
        }
        final argsJson = toolCall['argumentsJson']?.toString() ?? '';
        if (argsJson.isNotEmpty) {
          try {
            final decoded = jsonDecode(argsJson);
            if (decoded is Map) {
              final questions = _parseAskQuestions(decoded);
              if (questions.isNotEmpty) {
                return AskQuestionSpec(questions: questions);
              }
            }
          } catch (e, st) {
            reportCaughtError('ASK_QUESTION_ARGS', e, st, 'DEBUG');
          }
        }
      }
    }
  }

  if (hasAskMarker) {
    return const AskQuestionSpec(questions: []);
  }
  return null;
}

class AskQuestionCard extends StatefulWidget {
  const AskQuestionCard({
    super.key,
    required this.spec,
    this.busy = false,
    this.answered = false,
    required this.onSubmit,
  });

  final AskQuestionSpec spec;
  final bool busy;
  final bool answered;
  final void Function(List<Map<String, dynamic>> responses, {bool cancelled}) onSubmit;

  @override
  State<AskQuestionCard> createState() => _AskQuestionCardState();
}

class _AskQuestionCardState extends State<AskQuestionCard> {
  final Map<int, Set<String>> _selectedIds = {};
  final Map<int, TextEditingController> _writeIns = {};
  final Map<int, bool> _writeInHasText = {};

  bool get _hasAnyAnswer {
    final qs = widget.spec.questions;
    for (var i = 0; i < qs.length; i++) {
      final q = qs[i];
      final sel = _selectedIds[i];
      if (sel != null && q.options.any((opt) => sel.contains(opt.payloadId))) {
        return true;
      }
      if ((_writeIns[i]?.text.trim() ?? '').isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  @override
  void didUpdateWidget(covariant AskQuestionCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final qs = widget.spec.questions;
    _selectedIds.removeWhere((qi, _) => qi < 0 || qi >= qs.length);
    for (final entry in _selectedIds.entries) {
      final validIds = qs[entry.key].options.map((o) => o.payloadId).toSet();
      entry.value.removeWhere((id) => !validIds.contains(id));
    }
    final staleControllers = _writeIns.keys
        .where((qi) => qi < 0 || qi >= qs.length)
        .toList();
    for (final qi in staleControllers) {
      _writeIns.remove(qi)?.dispose();
      _writeInHasText.remove(qi);
    }
  }

  @override
  void dispose() {
    for (final c in _writeIns.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _toggleOption(int qi, String payloadId, {required bool isMultiSelect}) {
    setState(() {
      final set = _selectedIds.putIfAbsent(qi, () => <String>{});
      final alreadySelected = set.contains(payloadId);
      if (isMultiSelect) {
        if (alreadySelected) {
          set.remove(payloadId);
        } else {
          set.add(payloadId);
        }
      } else {
        set.clear();
        if (!alreadySelected) {
          set.add(payloadId);
          _writeIns[qi]?.clear();
          _writeInHasText[qi] = false;
        }
      }
    });
  }

  void _onWriteInChanged(int qi, String value, {required bool isMultiSelect}) {
    final hasText = value.trim().isNotEmpty;
    final prevHasText = _writeInHasText[qi] ?? false;
    final clearSelection =
        !isMultiSelect && hasText && (_selectedIds[qi]?.isNotEmpty ?? false);
    if (clearSelection) {
      _selectedIds[qi]!.clear();
    }
    if (hasText != prevHasText || clearSelection) {
      setState(() {
        _writeInHasText[qi] = hasText;
      });
    }
  }

  void _submit({bool cancelled = false}) {
    final qs = widget.spec.questions;
    final responses = <Map<String, dynamic>>[];
    for (var i = 0; i < qs.length; i++) {
      final q = qs[i];
      final selected = _selectedIds[i] ?? const <String>{};
      final selIds = [
        for (final opt in q.options)
          if (selected.contains(opt.payloadId)) opt.payloadId,
      ];
      final custom = _writeIns[i]?.text.trim() ?? '';
      final effectiveWriteIn =
          !q.isMultiSelect && selIds.isNotEmpty ? '' : custom;
      responses.add({
        'question': q.question,
        'options': [
          for (final opt in q.options)
            {'id': opt.payloadId, 'text': opt.label},
        ],
        'isMultiSelect': q.isMultiSelect,
        'selectedOptionIds': selIds,
        if (effectiveWriteIn.isNotEmpty) 'writeInResponse': effectiveWriteIn,
        'skipped': cancelled || (selIds.isEmpty && effectiveWriteIn.isEmpty),
      });
    }
    widget.onSubmit(responses, cancelled: cancelled);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final qs = widget.spec.questions;
    final locked = widget.busy || widget.answered;
    final canSubmit = !locked && _hasAnyAnswer;
    final statusLabel = widget.busy
        ? context.tr('Sending response…')
        : widget.answered
        ? context.tr('Response sent…')
        : null;
    return ExpressiveCard(
      color: scheme.surfaceContainer,
      corner: 10,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (qs.isEmpty)
            Text(
              context.tr('Waiting for question details…'),
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            )
          else
            for (var qi = 0; qi < qs.length; qi++) ...[
              if (qi > 0) const SizedBox(height: 14),
              Text(
                qs[qi].question,
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var oi = 0; oi < qs[qi].options.length; oi++) ...[
                    if (oi > 0) const SizedBox(height: 6),
                    () {
                      final opt = qs[qi].options[oi];
                      final multi = qs[qi].isMultiSelect;
                      final isSel =
                          (_selectedIds[qi] ?? const <String>{}).contains(
                            opt.payloadId,
                          );
                      final icon = multi
                          ? (isSel
                                ? Symbols.check_box_rounded
                                : Symbols.check_box_outline_blank_rounded)
                          : (isSel
                                ? Symbols.radio_button_checked_rounded
                                : Symbols.radio_button_unchecked_rounded);
                      return Semantics(
                        inMutuallyExclusiveGroup: !multi,
                        checked: isSel,
                        selected: isSel,
                        button: true,
                        hint: qs[qi].question.isNotEmpty
                            ? qs[qi].question
                            : null,
                        child: Material(
                          color: isSel
                              ? scheme.secondaryContainer
                              : scheme.surfaceContainerLow,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                            side: BorderSide(
                              color: isSel
                                  ? scheme.primary
                                  : scheme.outlineVariant,
                              width: isSel ? 1.5 : 1,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            mouseCursor: locked
                                ? SystemMouseCursors.basic
                                : SystemMouseCursors.click,
                            onTap: locked
                                ? null
                                : () => _toggleOption(
                                    qi,
                                    opt.payloadId,
                                    isMultiSelect: multi,
                                  ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.only(top: 1),
                                    child: Icon(
                                      icon,
                                      size: 18,
                                      color: isSel
                                          ? scheme.primary
                                          : scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  ExcludeSemantics(
                                    child: Container(
                                      width: 20,
                                      height: 20,
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                        color: isSel
                                            ? scheme.primary.withValues(
                                                alpha: 0.16,
                                              )
                                            : scheme.surfaceContainerHigh,
                                        borderRadius: ExpressiveShape.radius(
                                          ExpressiveShape.full,
                                        ),
                                      ),
                                      child: Text(
                                        '${oi + 1}',
                                        style: textTheme.labelSmall?.copyWith(
                                          color: isSel
                                              ? scheme.primary
                                              : scheme.onSurfaceVariant,
                                          fontWeight: FontWeight.w700,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      opt.label,
                                      style: textTheme.bodyMedium?.copyWith(
                                        color: isSel
                                            ? scheme.onSecondaryContainer
                                            : scheme.onSurface,
                                        fontWeight: isSel
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    }(),
                  ],
                ],
              ),
              const SizedBox(height: 8),
              Material(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
                child: TextField(
                  controller: _writeIns.putIfAbsent(
                    qi,
                    () => TextEditingController(),
                  ),
                  enabled: !locked,
                  textInputAction: TextInputAction.send,
                  onChanged: (value) => _onWriteInChanged(
                    qi,
                    value,
                    isMultiSelect: qs[qi].isMultiSelect,
                  ),
                  onSubmitted: (_) {
                    if (canSubmit) _submit();
                  },
                  style: textTheme.bodySmall,
                  decoration: InputDecoration(
                    hintText: context.tr('Other (optional)…'),
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
                ),
              ),
            ],
          const SizedBox(height: 12),
          OverflowBar(
            alignment: statusLabel == null
                ? MainAxisAlignment.end
                : MainAxisAlignment.spaceBetween,
            spacing: 8,
            overflowSpacing: 8,
            overflowAlignment: OverflowBarAlignment.end,
            children: [
              if (statusLabel != null)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      widget.answered
                          ? Symbols.check_circle_rounded
                          : Symbols.verified_user_rounded,
                      size: 16,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        statusLabel,
                        style: textTheme.labelMedium?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.end,
                children: [
                  TextButton(
                    onPressed: locked ? null : () => _submit(cancelled: true),
                    child: Text(context.tr('Skip')),
                  ),
                  if (qs.isNotEmpty)
                    FilledButton(
                      onPressed: canSubmit ? () => _submit() : null,
                      child: Text(context.tr('Submit')),
                    ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}
