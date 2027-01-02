part of '../chat_step_card.dart';

class ElicitationField {
  const ElicitationField({
    required this.name,
    required this.label,
    required this.description,
    required this.type,
    required this.requiredField,
    this.enumValues = const [],
    this.minimum,
    this.maximum,
    this.minLength,
    this.maxLength,
  });

  final String name;
  final String label;
  final String description;
  final String type;
  final bool requiredField;
  final List<String> enumValues;
  final num? minimum;
  final num? maximum;
  final int? minLength;
  final int? maxLength;
}

class ElicitationSpec {
  const ElicitationSpec({
    this.serverName = '',
    this.message = '',
    this.url = '',
    this.fields = const [],
  });

  final String serverName;
  final String message;
  final String url;
  final List<ElicitationField> fields;
}

final _elicitationSpecCache = Expando<ElicitationSpec>('elicitationSpec');

ElicitationSpec _resolveElicitationSpec(ChatStep step) {
  final cached = _elicitationSpecCache[step];
  if (cached != null) return cached;
  final raw = step.requestedInteraction?['elicitation'];
  if (raw is! Map) {
    _elicitationSpecCache[step] = const ElicitationSpec();
    return const ElicitationSpec();
  }
  final serverName =
      (raw['serverName'] ?? raw['server_name'] ?? '').toString().trim();
  final message = (raw['message'] ?? '').toString().trim();
  final url = (raw['url'] ?? '').toString().trim();
  final schemaRaw =
      (raw['requestedSchemaJson'] ?? raw['requested_schema_json'] ?? '')
          .toString()
          .trim();
  final fields = <ElicitationField>[];
  if (schemaRaw.isNotEmpty) {
    try {
      final decoded = jsonDecode(schemaRaw);
      if (decoded is Map) {
        final reqList = decoded['required'] is List
            ? (decoded['required'] as List).map((e) => e.toString()).toSet()
            : const <String>{};
        final props = decoded['properties'];
        if (props is Map) {
          for (final entry in props.entries) {
            final key = entry.key.toString();
            final val = entry.value;
            if (val is! Map) continue;
            final title = (val['title'] ?? key).toString().trim();
            final desc = (val['description'] ?? '').toString().trim();
            final type = (val['type'] ?? 'string').toString().trim();
            final rawEnum = val['enum'];
            final enumValues = rawEnum is List
                ? rawEnum.map((e) => e.toString()).toList()
                : const <String>[];
            final minimum = val['minimum'] is num ? val['minimum'] as num : null;
            final maximum = val['maximum'] is num ? val['maximum'] as num : null;
            final minLength =
                val['minLength'] is num ? (val['minLength'] as num).toInt() : null;
            final maxLength =
                val['maxLength'] is num ? (val['maxLength'] as num).toInt() : null;
            fields.add(
              ElicitationField(
                name: key,
                label: title.isEmpty ? key : title,
                description: desc,
                type: type,
                requiredField: reqList.contains(key),
                enumValues: enumValues,
                minimum: minimum,
                maximum: maximum,
                minLength: minLength,
                maxLength: maxLength,
              ),
            );
          }
        }
      }
    } catch (e, st) {
      reportCaughtError('ELICITATION_SCHEMA', e, st, 'DEBUG');
    }
  }
  final spec = ElicitationSpec(
    serverName: serverName,
    message: message,
    url: url,
    fields: fields,
  );
  _elicitationSpecCache[step] = spec;
  return spec;
}

class ElicitationCard extends StatefulWidget {
  const ElicitationCard({
    super.key,
    required this.spec,
    this.busy = false,
    this.answered = false,
    required this.onSubmit,
  });

  final ElicitationSpec spec;
  final bool busy;
  final bool answered;
  final void Function({required String action, String? contentJson}) onSubmit;

  @override
  State<ElicitationCard> createState() => _ElicitationCardState();
}

class _ElicitationCardState extends State<ElicitationCard> {
  final Map<String, TextEditingController> _textCtrls = {};
  final Map<String, bool?> _boolValues = {};
  final Map<String, String> _enumValues = {};
  final Map<String, String> _fieldErrors = {};

  @override
  void dispose() {
    for (final c in _textCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _accept() {
    if (widget.spec.fields.isEmpty) {
      widget.onSubmit(action: 'accept', contentJson: '{}');
      return;
    }
    final payload = <String, dynamic>{};
    final errors = <String, String>{};
    for (final f in widget.spec.fields) {
      if (f.type == 'boolean') {
        final v = _boolValues[f.name];
        if (v == null) {
          if (f.requiredField) {
            errors[f.name] = context.tr('This field is required');
          }
          continue;
        }
        payload[f.name] = v;
      } else if (f.enumValues.isNotEmpty) {
        final selected = _enumValues[f.name];
        if (selected == null || selected.isEmpty) {
          if (f.requiredField) {
            errors[f.name] = context.tr('Please select an option');
          }
          continue;
        }
        if (!f.enumValues.contains(selected)) {
          errors[f.name] = context.tr('Invalid option');
          continue;
        }
        payload[f.name] = selected;
      } else {
        final text = _textCtrls[f.name]?.text.trim() ?? '';
        if (text.isEmpty) {
          if (f.requiredField) {
            errors[f.name] = context.tr('This field is required');
          }
          continue;
        }
        if (f.type == 'integer') {
          final parsed = int.tryParse(text);
          if (parsed == null) {
            errors[f.name] = context.tr('Enter a valid integer');
            continue;
          }
          if (f.minimum != null && parsed < f.minimum!) {
            errors[f.name] = context.tr('Must be at least {0}', [f.minimum]);
            continue;
          }
          if (f.maximum != null && parsed > f.maximum!) {
            errors[f.name] = context.tr('Must be at most {0}', [f.maximum]);
            continue;
          }
          payload[f.name] = parsed;
        } else if (f.type == 'number') {
          final parsed = double.tryParse(text);
          if (parsed == null || !parsed.isFinite) {
            errors[f.name] = context.tr('Enter a valid number');
            continue;
          }
          if (f.minimum != null && parsed < f.minimum!) {
            errors[f.name] = context.tr('Must be at least {0}', [f.minimum]);
            continue;
          }
          if (f.maximum != null && parsed > f.maximum!) {
            errors[f.name] = context.tr('Must be at most {0}', [f.maximum]);
            continue;
          }
          payload[f.name] = parsed;
        } else {
          if (f.minLength != null && text.length < f.minLength!) {
            errors[f.name] = context.tr('Must be at least {0} characters', [
              f.minLength,
            ]);
            continue;
          }
          if (f.maxLength != null && text.length > f.maxLength!) {
            errors[f.name] = context.tr('Must be at most {0} characters', [
              f.maxLength,
            ]);
            continue;
          }
          payload[f.name] = text;
        }
      }
    }
    if (errors.isNotEmpty) {
      setState(() {
        _fieldErrors
          ..clear()
          ..addAll(errors);
      });
      return;
    }
    if (_fieldErrors.isNotEmpty) {
      setState(() => _fieldErrors.clear());
    }
    widget.onSubmit(action: 'accept', contentJson: jsonEncode(payload));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final locked = widget.busy || widget.answered;
    final statusLabel = widget.busy
        ? context.tr('Sending response…')
        : widget.answered
        ? context.tr('Response sent…')
        : null;

    return ExpressiveCard(
      color: scheme.surfaceContainer,
      corner: ExpressiveShape.large,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.spec.serverName.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                widget.spec.serverName,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          if (widget.spec.message.isNotEmpty)
            Text(
              widget.spec.message,
              style: textTheme.bodyMedium?.copyWith(color: scheme.onSurface),
            ),
          if (widget.spec.url.isNotEmpty) ...[
            const SizedBox(height: 6),
            SelectableText(
              widget.spec.url,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.primary,
                fontFamily: kCodeFontFamily,
              ),
            ),
          ],
          for (final field in widget.spec.fields) ...[
            const SizedBox(height: 10),
            if (field.type == 'boolean')
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Checkbox(
                        tristate: true,
                        value: _boolValues[field.name],
                        onChanged: locked
                            ? null
                            : (v) => setState(() {
                                _boolValues[field.name] = v;
                                _fieldErrors.remove(field.name);
                              }),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          field.description.isNotEmpty
                              ? '${field.label}${field.requiredField ? ' *' : ''} — ${field.description}'
                              : '${field.label}${field.requiredField ? ' *' : ''}',
                          style: textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ),
                  if (_fieldErrors[field.name] case final err?)
                    Padding(
                      padding: const EdgeInsets.only(left: 12, top: 2),
                      child: Text(
                        err,
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.error,
                        ),
                      ),
                    ),
                ],
              )
            else if (field.enumValues.isNotEmpty)
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    field.requiredField ? '${field.label} *' : field.label,
                    style: textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final opt in field.enumValues)
                        ChoiceChip(
                          label: Text(opt),
                          selected: _enumValues[field.name] == opt,
                          onSelected: locked
                              ? null
                              : (sel) => setState(() {
                                  if (sel) {
                                    _enumValues[field.name] = opt;
                                  } else {
                                    _enumValues.remove(field.name);
                                  }
                                  _fieldErrors.remove(field.name);
                                }),
                        ),
                    ],
                  ),
                  if (_fieldErrors[field.name] case final err?)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        err,
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.error,
                        ),
                      ),
                    ),
                ],
              )
            else
              TextField(
                controller: _textCtrls.putIfAbsent(
                  field.name,
                  () => TextEditingController(),
                ),
                enabled: !locked,
                onChanged: (_) {
                  if (_fieldErrors.containsKey(field.name)) {
                    setState(() => _fieldErrors.remove(field.name));
                  }
                },
                style: textTheme.bodySmall,
                decoration: InputDecoration(
                  labelText: field.requiredField
                      ? '${field.label} *'
                      : field.label,
                  hintText: field.description.isNotEmpty
                      ? field.description
                      : null,
                  errorText: _fieldErrors[field.name],
                  filled: true,
                  fillColor: scheme.surfaceContainerLow,
                  border: OutlineInputBorder(
                    borderRadius: ExpressiveShape.radius(
                      ExpressiveShape.medium,
                    ),
                    borderSide: BorderSide(color: scheme.outlineVariant),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: ExpressiveShape.radius(
                      ExpressiveShape.medium,
                    ),
                    borderSide: BorderSide(color: scheme.outlineVariant),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: ExpressiveShape.radius(
                      ExpressiveShape.medium,
                    ),
                    borderSide: BorderSide(color: scheme.primary, width: 1.5),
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
                runSpacing: 6,
                alignment: WrapAlignment.end,
                children: [
                  TextButton(
                    onPressed: locked
                        ? null
                        : () => widget.onSubmit(action: 'cancel'),
                    child: Text(context.tr('Cancel')),
                  ),
                  OutlinedButton(
                    onPressed: locked
                        ? null
                        : () => widget.onSubmit(action: 'decline'),
                    child: Text(context.tr('Decline')),
                  ),
                  FilledButton(
                    onPressed: locked ? null : _accept,
                    child: Text(context.tr('Accept')),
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
