import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _AuditLogBackend extends FakeNativeBackend {
  _AuditLogBackend(this.lines)
    : super(
        nativeLoaded: false,
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final List<String> lines;
  final List<(String level, String tag, String message)> diagCalls = [];

  @override
  List<String> getServerLogs() => lines;

  @override
  void logDiag(String level, String tag, String message) {
    diagCalls.add((level, tag, message));
  }
}

void main() {
  test(
    'redacted export masks passwords, cookies, oauth codes, google refresh tokens and emails',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('agy-audit-redact-');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      const rawLines = [
        'user=jane.doe@example.com logged in',
        'password=hunter2 passphrase=correcthorse pass=1234pwd pwd=topsecret',
        'Cookie: SID=abc123; HSID=def456; APISID=ghi789',
        'Set-Cookie: session_id=xyz987; HttpOnly; Secure',
        'GET /oauth/callback?code=4/0AeanS0xyz123&state=csrfStateVal&code_challenge=chalVal99&access_token=ya29.accTokVal&refresh_token=1//0gAbCrefresh99',
        '{"refresh_token":"1//0gAbCquotedToken42"}',
        'standalone "1//0gAbCstandaloneToken77"',
        'key=AIzaSyD12345678901234567890123456789012',
        'Authorization: Bearer secretBearerToken123',
        'csrf_token=csrfRawSecret99',
      ];

      final ctrl = createHermeticController(
        backend: _AuditLogBackend(rawLines),
        geminiConfigFile: File('${tempDir.path}${Platform.pathSeparator}gemini.json'),
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final exported = formatSupportDiagnostics(
        ctrl,
        now: DateTime.utc(2026, 12, 23, 9, 0, 0),
      );

      for (final secret in [
        'jane.doe@example.com',
        'hunter2',
        'correcthorse',
        '1234pwd',
        'topsecret',
        'SID=abc123',
        'HSID=def456',
        'APISID=ghi789',
        'session_id=xyz987',
        '4/0AeanS0xyz123',
        'csrfStateVal',
        'chalVal99',
        'ya29.accTokVal',
        '1//0gAbCrefresh99',
        '1//0gAbCquotedToken42',
        '1//0gAbCstandaloneToken77',
        'AIzaSyD12345678901234567890123456789012',
        'secretBearerToken123',
        'csrfRawSecret99',
      ]) {
        expect(
          exported,
          isNot(contains(secret)),
          reason: 'Expected exported diagnostics to mask "$secret"',
        );
      }

      // Redaction must be idempotent.
      for (final line in rawLines) {
        final once = redactSupportLogLine(line);
        expect(redactSupportLogLine(once), once);
      }
      // Benign non-query state field in logs remains readable.
      expect(
        redactSupportLogLine('server: state=running port=1234'),
        'server: state=running port=1234',
      );
      // Cookie prefix [REDACTED] must still mask the remaining header value.
      expect(
        redactSupportLogLine('Cookie: [REDACTED]; SID=secret123'),
        'Cookie: [REDACTED]',
      );
      expect(
        redactSupportLogLine('Cookie: [REDACTED]'),
        'Cookie: [REDACTED]',
      );
      // Multi-word quoted passwords/passphrases must be masked completely.
      expect(
        redactSupportLogLine('{"password":"my secret passphrase"}'),
        '{"password":"[REDACTED]"}',
      );
      expect(
        redactSupportLogLine(r'payload="{\"passphrase\":\"one two three\"}"'),
        r'payload="{\"passphrase\":\"[REDACTED]\"}"',
      );
      expect(
        redactSupportLogLine("{'pwd': 'alpha beta'}"),
        "{'pwd': '[REDACTED]'}",
      );
      expect(
        redactSupportLogLine('password="unclosed secret words'),
        'password="[REDACTED]',
      );
      // SSH git remotes must not be treated as email addresses.
      expect(
        redactSupportLogLine('git@github.com:org/repo.git'),
        'git@github.com:org/repo.git',
      );
      expect(
        redactSupportLogLine(
          'git@github.com:org/repo.git author=jane.doe@example.com',
        ),
        'git@github.com:org/repo.git author=[REDACTED_EMAIL]',
      );
    },
  );

  test('redactSupportLogLine email pattern resists ReDoS', () {
    for (final input in [
      'a@${'b.' * 8000}!',
      '${'a.' * 8000}@x',
      '${'a.' * 8000}!',
    ]) {
      final sw = Stopwatch()..start();
      redactSupportLogLine(input);
      sw.stop();
      expect(
        sw.elapsedMilliseconds,
        lessThan(500),
        reason: 'Email redaction took ${sw.elapsedMilliseconds}ms on len=${input.length}',
      );
    }
  });

  test('_reportCaught goes through deduplication', () async {
    final backend = _AuditLogBackend(const []);
    final ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    backend.diagCalls.clear();

    ctrl.reportCaughtForTest('DB16_DEDUPE', StateError('repeated-failure'));
    ctrl.reportCaughtForTest('DB16_DEDUPE', StateError('repeated-failure'));
    ctrl.reportCaughtForTest('DB16_DEDUPE', StateError('different-failure'));
    ctrl.reportCaughtForTest(
      'DB16_DEDUPE',
      StateError('repeated-failure'),
      null,
      'ERROR',
    );

    final matching = backend.diagCalls
        .where((entry) => entry.$2 == 'DB16_DEDUPE')
        .toList();
    expect(
      matching,
      hasLength(3),
      reason: 'Expected duplicate (WARN, DB16_DEDUPE, repeated-failure) to be deduplicated',
    );
    expect(matching[0].$1, 'WARN');
    expect(matching[0].$3, contains('repeated-failure'));
    expect(matching[1].$1, 'WARN');
    expect(matching[1].$3, contains('different-failure'));
    expect(matching[2].$1, 'ERROR');
    expect(matching[2].$3, contains('repeated-failure'));
  });
}
