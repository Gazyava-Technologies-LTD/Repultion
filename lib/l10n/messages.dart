import 'lv.dart';

final _slot = RegExp(r'\{(\d+)\}');

String translate(
  String language,
  String message, [
  List<Object?> values = const [],
]) {
  final template = language == 'lv' ? latvian[message] ?? message : message;
  if (values.isEmpty) return template;
  return template.replaceAllMapped(_slot, (match) {
    final index = int.parse(match[1]!);
    return values[index].toString();
  });
}
