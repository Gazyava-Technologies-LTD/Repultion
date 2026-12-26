import 'dart:io';
import 'dart:typed_data';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/settings/controls.dart';
import 'package:agy_client/ui/pages/settings/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _LogBackend extends FakeNativeBackend {
  _LogBackend(this.lines)
    : super(
        nativeLoaded: false,
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final List<String> lines;

  @override
  List<String> getServerLogs() => lines;
}

void main() {
  test(
    'redactSupportLogLine matches R2-1-1 parity cases and resists ReDoS',
    () {
      const cases = <(String, String)>[
        (r'password=\"my secret\"', r'password=\"[REDACTED]\"'),
        (r'password=\"abc\\\"def\"', r'password=\"[REDACTED]\"'),
        ('api_key="my secret key"', 'api_key="[REDACTED]"'),
        ('token="my secret token"', 'token="[REDACTED]"'),
        ('client_secret="my secret value"', 'client_secret="[REDACTED]"'),
        (
          'authorization="Bearer tok extra"',
          'authorization="Bearer [REDACTED]"',
        ),
        (
          r'payload="{\"authorization\":\"Bearer tok extra\"}"',
          r'payload="{\"authorization\":\"Bearer [REDACTED]\"}"',
        ),
        ('OPENAI_API_KEY=sk-live-12345', 'OPENAI_API_KEY=[REDACTED]'),
        ('voiceApiKey=vk-secret', 'voiceApiKey=[REDACTED]'),
        ('voice_api_key=vk-secret', 'voice_api_key=[REDACTED]'),
        ('DB_PASSWORD=supersecret', 'DB_PASSWORD=[REDACTED]'),
        (
          '{"Cookie":"SID=secret; HSID=def"}',
          '{"Cookie":"[REDACTED]"}',
        ),
        (
          '{"Set-Cookie":"session=abc; HttpOnly"}',
          '{"Set-Cookie":"[REDACTED]"}',
        ),
        (r'password=foo\bar', 'password=[REDACTED]'),
        (r'password=foo\bar next=ok', 'password=[REDACTED] next=ok'),
        ('Cookie: SID=abc\rHSID=def', 'Cookie: [REDACTED]'),
        ('Cookie: [REDACTED]\rHSID=def', 'Cookie: [REDACTED]'),
        ('Cookie: SID=abc\r\n', 'Cookie: [REDACTED]\r\n'),
        ('Cookie: [REDACTED]\r\n', 'Cookie: [REDACTED]\r\n'),
        (
          'max_tokens=4096 token_count=12 tokenizer=cl100k',
          'max_tokens=4096 token_count=12 tokenizer=cl100k',
        ),
      ];

      for (final (input, expected) in cases) {
        final actual = redactSupportLogLine(input);
        expect(actual, expected, reason: 'input=$input');
        expect(
          redactSupportLogLine(actual),
          actual,
          reason: 'not idempotent for $input -> $actual',
        );
      }

      // Guard against backtracking ReDoS on repeated backslashes inside escaped quotes.
      final redosInput = 'password=\\"${r'\\' * 40}"x';
      final sw = Stopwatch()..start();
      redactSupportLogLine(redosInput);
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(500));
    },
  );

  testWidgets('logsCard masks secrets before rendering', (tester) async {
    final ctrl = createHermeticController(
      backend: _LogBackend(const [
        'OPENAI_API_KEY=sk-ui-secret-999',
        'Cookie: SID=uiSecretCookie; HSID=uiHsid',
        'server: state=running port=1234',
      ]),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                logsCard(context, ctrl, SettingsPageId.environment),
          ),
        ),
      ),
    );
    await tester.pump();

    final rendered = tester
        .widget<SelectableText>(find.byType(SelectableText))
        .data!;
    expect(rendered, contains('OPENAI_API_KEY=[REDACTED]'));
    expect(rendered, contains('Cookie: [REDACTED]'));
    expect(rendered, contains('server: state=running port=1234'));
    expect(rendered, isNot(contains('sk-ui-secret-999')));
    expect(rendered, isNot(contains('uiSecretCookie')));
    expect(rendered, isNot(contains('uiHsid')));
  });

  test(
    'exportSupportDiagnostics handles large logs via Isolate.run and redacts secrets',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('agy-r2-1-diag-');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final target = File(
        '${tempDir.path}${Platform.pathSeparator}diag_large.txt',
      );
      final lines = List<String>.generate(
        100,
        (i) => i == 50
            ? 'DB_PASSWORD=isolate-secret-pass api_key="isolate secret key"'
            : 'info line $i state=ok',
      );
      final ctrl = createHermeticController(
        backend: _LogBackend(lines),
        geminiConfigFile: File(
          '${tempDir.path}${Platform.pathSeparator}gemini.json',
        ),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final outPath = await exportSupportDiagnostics(
        ctrl,
        now: DateTime.utc(2026, 12, 26, 6, 0, 0),
        saveFilePicker: ({
          required String dialogTitle,
          required String fileName,
          required Uint8List bytes,
        }) async =>
            Uri.file(target.path),
      );

      expect(outPath, target.path);
      final content = target.readAsStringSync();
      expect(content, contains('Language Server Logs (100 lines)'));
      expect(content, contains('DB_PASSWORD=[REDACTED] api_key="[REDACTED]"'));
      expect(content, isNot(contains('isolate-secret-pass')));
      expect(content, isNot(contains('isolate secret key')));
    },
  );
}
