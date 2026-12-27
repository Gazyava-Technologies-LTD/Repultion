import 'package:flutter/widgets.dart';

import 'messages.dart';

export 'messages.dart' show russianPlural, translate;

const supportedUiLocales = [Locale('en'), Locale('lv'), Locale('ru')];

extension LocalizedText on BuildContext {
  String get uiLanguage =>
      Localizations.maybeLocaleOf(this)?.languageCode ?? 'en';

  /// Only use for app-owned messages. Values are substituted after lookup so
  /// paths, user content and server output are never themselves translated.
  String tr(String message, [List<Object?> values = const []]) =>
      translate(uiLanguage, message, values);
}
