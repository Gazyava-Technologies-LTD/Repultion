import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ffi symbols match between dart and rust', () {
    final dartSource = File('lib/core/agy_ffi.dart').readAsStringSync();
    final rustSource = File('rust/src/lib.rs').readAsStringSync();

    final dartLookupRe = RegExp(
      r"""lookupFunction<.*?>\(\s*'(agy_core_[a-z0-9_]+)'\s*(?:,[^)]*)?\)""",
      dotAll: true,
    );
    final dartProvidesRe = RegExp(
      r"""providesSymbol\(\s*'(agy_core_[a-z0-9_]+)'\s*\)""",
    );
    final rustExportRe = RegExp(
      r'pub\s+(?:unsafe\s+)?extern\s+"C"\s+fn\s+(agy_core_[a-z0-9_]+)\s*\(',
    );

    final dartSymbols = {
      for (final match in dartLookupRe.allMatches(dartSource)) match.group(1)!,
      for (final match in dartProvidesRe.allMatches(dartSource))
        match.group(1)!,
    };
    final rustSymbols = {
      for (final match in rustExportRe.allMatches(rustSource)) match.group(1)!,
    };

    expect(dartSymbols, isNotEmpty);
    expect(rustSymbols, isNotEmpty);
    expect(
      dartSymbols,
      equals(rustSymbols),
      reason:
          'Only in Dart: ${dartSymbols.difference(rustSymbols)}\n'
          'Only in Rust: ${rustSymbols.difference(dartSymbols)}',
    );
  });
}
