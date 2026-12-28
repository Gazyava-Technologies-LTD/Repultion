import 'lv.dart';
import 'ru.dart';

export 'ru.dart' show russianPlural;

final _slot = RegExp(r'\{(\d+)\}');

String translate(
  String language,
  String message, [
  List<Object?> values = const [],
]) {
  if (language == 'ru' && values.isNotEmpty) {
    final plural = translateRussianPlural(message, values);
    if (plural != null) return plural;
  }
  final template = switch (language) {
    'lv' => latvian[message] ?? message,
    'ru' => russian[message] ?? message,
    _ => message,
  };
  if (values.isEmpty) return template;
  return template.replaceAllMapped(_slot, (match) {
    final index = int.parse(match[1]!);
    return values[index].toString();
  });
}
