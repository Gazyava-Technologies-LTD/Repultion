import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/design/surfaces.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _MarketplaceClient implements HttpClient {
  _MarketplaceClient(this.payload);

  final List<int> payload;
  final HttpHeaders _headers = _MarketplaceHeaders();

  @override
  set connectionTimeout(Duration? value) {}

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _MarketplaceRequest(payload, _headers);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MarketplaceRequest implements HttpClientRequest {
  _MarketplaceRequest(this.payload, this.headers);

  final List<int> payload;

  @override
  final HttpHeaders headers;

  @override
  Future<HttpClientResponse> close() async => _MarketplaceResponse(payload);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MarketplaceResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _MarketplaceResponse(this.payload);

  final List<int> payload;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => payload.length;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream.value(payload).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MarketplaceHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void _expectCommand(
  ({String executable, List<String> arguments})? cmd,
  String executable,
  List<String> arguments,
) {
  expect(cmd, isNotNull);
  expect(cmd!.executable, executable);
  expect(cmd.arguments, arguments);
}

void main() {
  tearDown(() {
    debugExternalUriLauncher = null;
  });

  test('isSafeExternalUri enforces http/https and optional mailto only', () {
    expect(isSafeExternalUri(Uri.parse('https://antigravity.google/docs')), isTrue);
    expect(isSafeExternalUri(Uri.parse('http://localhost:8080/callback?code=1')), isTrue);
    expect(isSafeExternalUri(Uri.parse('HTTPS://Example.COM/path')), isTrue);

    expect(isSafeExternalUri(Uri.parse('mailto:support@example.com')), isFalse);
    expect(
      isSafeExternalUri(Uri.parse('mailto:support@example.com'), allowMailto: true),
      isTrue,
    );
    expect(
      isSafeExternalUri(
        Uri.parse('mailto:support@example.com?subject=Help'),
        allowMailto: true,
      ),
      isTrue,
    );
    expect(isSafeExternalUri(Uri.parse('mailto:'), allowMailto: true), isFalse);
    expect(
      isSafeExternalUri(Uri.parse('mailto:?subject=NoRecipient'), allowMailto: true),
      isFalse,
    );
    expect(
      isSafeExternalUri(Uri.parse('mailto://evil.example/user'), allowMailto: true),
      isFalse,
    );

    for (final unsafe in [
      'smb://192.0.2.1/share',
      'ms-msdt:/id PCWDiagnostic',
      'file:///etc/passwd',
      'FILE:///C:/Windows/System32/calc.exe',
      'javascript:alert(1)',
      'data:text/html,<script>alert(1)</script>',
      'ftp://example.com/file.tar.gz',
      'https:///missing-host',
      'http://',
      '/relative/path',
    ]) {
      final uri = Uri.tryParse(unsafe);
      expect(uri, isNotNull, reason: 'expected Uri.tryParse to parse $unsafe');
      expect(isSafeExternalUri(uri!), isFalse, reason: 'should block $unsafe');
      expect(
        isSafeExternalUri(uri, allowMailto: true),
        isFalse,
        reason: 'should block $unsafe even when allowMailto is true',
      );
    }
  });

  test('AgyController and helper URL launchers block unsafe URIs before launch/fallback', () async {
    final launched = <Uri>[];
    debugExternalUriLauncher = (uri) async {
      launched.add(uri);
      return true;
    };

    expect(
      await launchSafeMarkdownLink('smb://evil/share'),
      isFalse,
    );
    expect(
      await launchSafeMarkdownLink('ms-msdt:/id PCWDiagnostic'),
      isFalse,
    );
    expect(
      await launchSafeMarkdownLink('FILE:///C:/Windows/System32/calc.exe'),
      isFalse,
    );
    expect(
      await launchSafeMarkdownLink('file:///etc/passwd'),
      isFalse,
    );
    expect(
      await launchSafeMarkdownLink('javascript:alert(1)'),
      isFalse,
    );
    expect(
      await launchSafeMarkdownLink('mailto:team@example.com'),
      isTrue,
    );
    expect(
      await launchSafeMarkdownLink('https://example.com/guide'),
      isTrue,
    );

    expect(
      await launchSafeMarketplaceDocsUrl('mailto:team@example.com'),
      isFalse,
    );
    expect(
      await launchSafeMarketplaceDocsUrl('smb://host/docs'),
      isFalse,
    );
    expect(
      await launchSafeMarketplaceDocsUrl('https://docs.example.com/plugin'),
      isTrue,
    );

    expect(launched.map((u) => u.toString()).toList(), [
      'mailto:team@example.com',
      'https://example.com/guide',
      'https://docs.example.com/plugin',
    ]);

    // Controller MCP OAuth URL launch rejects unsafe schemes cleanly.
    launched.clear();
    final tempDir = Directory.systemTemp.createTempSync('agy-sec-uri-');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final ctrl = createHermeticController(
      backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
      geminiConfigFile: File('${tempDir.path}/gemini.json'),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    await ctrl.startMcpOAuthSignIn(
      const McpServerItem(
        name: 'evil-mcp',
        status: 'needs_auth',
        authUrl: 'ms-msdt:/id PCWDiagnostic',
      ),
    );
    await ctrl.startMcpOAuthSignIn(
      const McpServerItem(
        name: 'smb-mcp',
        status: 'needs_auth',
        authUrl: 'smb://attacker/share',
      ),
    );
    await ctrl.startMcpOAuthSignIn(
      const McpServerItem(
        name: 'valid-mcp',
        status: 'needs_auth',
        authUrl: 'https://accounts.example.com/oauth',
      ),
    );
    expect(launched.map((u) => u.toString()).toList(), [
      'https://accounts.example.com/oauth',
    ]);

    expect(
      buildExternalUrlFallbackCommand(Uri.parse('smb://evil/share')),
      isNull,
    );
    _expectCommand(
      buildExternalUrlFallbackCommand(
        Uri.parse('https://example.com/a?x=1'),
        isWindows: true,
        isMacOS: false,
      ),
      'rundll32.exe',
      ['url.dll,FileProtocolHandler', 'https://example.com/a?x=1'],
    );
    _expectCommand(
      buildExternalUrlFallbackCommand(
        Uri.parse('https://example.com/a?x=1'),
        isWindows: false,
        isMacOS: true,
      ),
      'open',
      ['--', 'https://example.com/a?x=1'],
    );
  });

  testWidgets('AgyMarkdownView and ExtensionsPage refuse unsafe link schemes on tap', (
    tester,
  ) async {
    final launched = <Uri>[];
    debugExternalUriLauncher = (uri) async {
      launched.add(uri);
      return true;
    };

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AgyMarkdownView(
              data: '''
[smb link](smb://server/share)

[msdt link](ms-msdt:/id/diag)

[file link](FILE:///C:/Windows/System32/calc.exe)

[js link](javascript:alert)

[mail link](mailto:dev@example.com)

[web link](https://antigravity.google/docs)
''',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (final label in [
      'smb link',
      'msdt link',
      'file link',
      'js link',
      'mail link',
      'web link',
    ]) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    expect(launched.map((u) => u.toString()).toList(), [
      'mailto:dev@example.com',
      'https://antigravity.google/docs',
    ]);

    launched.clear();
    final ctrl = createHermeticController(backend: FakeNativeBackend());
    addTearDown(ctrl.dispose);
    final payload = utf8.encode(
      jsonEncode({
        'plugins': [
          {
            'name': 'Unsafe Plugin',
            'author': 'Attacker',
            'description': 'Malicious repository URI',
            'repository': 'ms-msdt:/id PCWDiagnostic',
          },
          {
            'name': 'Safe Plugin',
            'author': 'Trusted',
            'description': 'Valid HTTPS repository URI',
            'repository': 'https://docs.example.com/safe',
          },
        ],
      }),
    );

    await HttpOverrides.runZoned(
      () async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ExtensionsPage(
                controller: ctrl,
                initialTab: 4,
                sidebarCollapsed: false,
                onToggleSidebar: () {},
                onBackToChat: () {},
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pumpAndSettle();
      },
      createHttpClient: (_) => _MarketplaceClient(payload),
    );

    final docsButtons = find.text('Docs');
    expect(docsButtons, findsNWidgets(2));
    final unsafeCard = find
        .ancestor(
          of: find.text('Unsafe Plugin'),
          matching: find.byType(ExpressiveCard),
        )
        .first;
    final safeCard = find
        .ancestor(
          of: find.text('Safe Plugin'),
          matching: find.byType(ExpressiveCard),
        )
        .first;
    await tester.tap(
      find.descendant(of: unsafeCard, matching: find.text('Docs')),
    );
    await tester.pumpAndSettle();
    expect(launched, isEmpty);

    await tester.tap(
      find.descendant(of: safeCard, matching: find.text('Docs')),
    );
    await tester.pumpAndSettle();
    expect(launched.map((u) => u.toString()).toList(), [
      'https://docs.example.com/safe',
    ]);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  test('parseSshConfigHosts strips comments and ignores negated, wildcard, token, and option entries', () {
    const config = '''
# Global comment Host ignored
Host prod-box # inline comment should not appear
  HostName 10.0.0.10
  User deploy

Host !bastion-excluded *.internal web-? %h proxy-%r -oProxyCommand=id staging-1 staging-1
  User ops

Host dev@192.168.1.50 bastion.example.com:2222
''';

    expect(parseSshConfigHosts(config), [
      'prod-box',
      'staging-1',
      'dev@192.168.1.50',
      'bastion.example.com:2222',
    ]);
  });

  test('isValidSshDestination, escapeAppleScriptString, and buildSshLaunchCommand block injections', () {
    for (final valid in [
      'dev@192.168.1.10',
      'prod-web-01.internal',
      'user_1@bastion.example.com:2222',
      'dev@[::1]:22',
      '  dev@example.com  ',
    ]) {
      expect(isValidSshDestination(valid), isTrue, reason: 'should allow $valid');
    }

    for (final invalid in [
      '',
      '   ',
      'host"; calc',
      '-oProxyCommand=id',
      'dev@-oProxyCommand=id',
      'host && whoami',
      'host | id',
      'host\$(id)',
      'host`id`',
      'host\ncalc',
      'host\rcalc',
      'host\n',
      'host:0',
      'host:99999',
    ]) {
      expect(isValidSshDestination(invalid), isFalse, reason: 'should reject $invalid');
      expect(buildSshLaunchCommand(invalid, isWindows: true, isMacOS: false), isNull);
      expect(buildSshLaunchCommand(invalid, isWindows: false, isMacOS: true), isNull);
      expect(buildSshLaunchCommand(invalid, isWindows: false, isMacOS: false), isNull);
    }

    expect(
      escapeAppleScriptString('a"b\\c\nd\re'),
      r'a\"b\\c\nd\re',
    );

    _expectCommand(
      buildSshLaunchCommand('dev@192.168.1.10', isWindows: true, isMacOS: false),
      'cmd.exe',
      ['/c', 'start', '', 'cmd.exe', '/k', 'ssh', '--', 'dev@192.168.1.10'],
    );
    _expectCommand(
      buildSshLaunchCommand('dev@192.168.1.10', isWindows: false, isMacOS: true),
      'osascript',
      ['-e', 'tell application "Terminal" to do script "ssh -- dev@192.168.1.10"'],
    );
    _expectCommand(
      buildSshLaunchCommand('dev@192.168.1.10', isWindows: false, isMacOS: false),
      'x-terminal-emulator',
      ['-e', 'ssh', '--', 'dev@192.168.1.10'],
    );
  });

  test('SSH launch passes port options before the destination on every platform', () {
    for (final (input, destination, port) in [
      ('host:2222', 'host', '2222'),
      ('user@host:2222', 'user@host', '2222'),
      ('user@host', 'user@host', null),
      ('user@[::1]:2222', 'user@::1', '2222'),
      ('[::1]', '::1', null),
    ]) {
      final ssh = ['ssh', if (port != null) ...['-p', port], '--', destination];
      _expectCommand(
        buildSshLaunchCommand(input, isWindows: true, isMacOS: false),
        'cmd.exe',
        ['/c', 'start', '', 'cmd.exe', '/k', ...ssh],
      );
      _expectCommand(
        buildSshLaunchCommand(input, isWindows: false, isMacOS: true),
        'osascript',
        ['-e', 'tell application "Terminal" to do script "${ssh.join(' ')}"'],
      );
      _expectCommand(
        buildSshLaunchCommand(input, isWindows: false, isMacOS: false),
        'x-terminal-emulator',
        ['-e', ...ssh],
      );
    }
  });

  test('external file open, reveal, and WSL helpers avoid cmd injection and pass -- on macOS', () {
    _expectCommand(
      buildExternalFileOpenCommand(
        r'C:\Users\dev\a&calc.txt',
        isWindows: true,
        isMacOS: false,
      ),
      'explorer.exe',
      [r'C:\Users\dev\a&calc.txt'],
    );
    _expectCommand(
      buildExternalFileOpenCommand(
        '/tmp/report&1.txt',
        isWindows: false,
        isMacOS: true,
      ),
      'open',
      ['--', '/tmp/report&1.txt'],
    );
    _expectCommand(
      buildExternalFileOpenCommand(
        '/tmp/report&1.txt',
        isWindows: false,
        isMacOS: false,
      ),
      'xdg-open',
      ['/tmp/report&1.txt'],
    );
    expect(buildExternalFileOpenCommand(''), isNull);
    expect(buildExternalFileOpenCommand('/tmp/bad\npath'), isNull);

    _expectCommand(
      buildRevealInFileManagerCommand(
        '/tmp/folder/file.txt',
        isDirectory: false,
        isWindows: false,
        isMacOS: true,
      ),
      'open',
      ['-R', '--', '/tmp/folder/file.txt'],
    );
    _expectCommand(
      buildRevealInFileManagerCommand(
        r'C:\work\a&b.txt',
        isDirectory: false,
        isWindows: true,
        isMacOS: false,
      ),
      'explorer.exe',
      ['/select,', r'C:\work\a&b.txt'],
    );
    _expectCommand(
      buildRevealInFileManagerCommand(
        r'C:\Users\dev\realness 2.3.apk',
        isDirectory: false,
        isWindows: true,
        isMacOS: false,
      ),
      'explorer.exe',
      ['/select,', r'C:\Users\dev\realness 2.3.apk'],
    );
    _expectCommand(
      buildRevealInFileManagerCommand(
        'file:///C:/Users/dev/realness%202.3.apk',
        isDirectory: false,
        isWindows: true,
        isMacOS: false,
      ),
      'explorer.exe',
      ['/select,', r'C:\Users\dev\realness 2.3.apk'],
    );

    expect(isSafeWslDistroName('Ubuntu-24.04'), isTrue);
    expect(isSafeWslDistroName('Ubuntu & calc.exe'), isFalse);
    expect(isSafeWslDistroName('-exec'), isFalse);
    expect(isSafeWslDistroName('..'), isFalse);
    _expectCommand(
      buildWslTerminalCommand('Ubuntu-24.04', useWindowsTerminal: false),
      'cmd.exe',
      ['/c', 'start', '', 'wsl.exe', '-d', 'Ubuntu-24.04'],
    );
    expect(
      buildWslTerminalCommand('Ubuntu & calc.exe', useWindowsTerminal: false),
      isNull,
    );
  });
}
