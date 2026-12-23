import 'dart:io';
import 'dart:typed_data';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _SupportLogBackend extends FakeNativeBackend {
  _SupportLogBackend(this.lines)
    : super(
        nativeLoaded: false,
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final List<String> lines;

  @override
  List<String> getServerLogs() => lines;
}

class _NoWriteSavePicker extends FilePickerPlatform {
  _NoWriteSavePicker(this.saveUri);

  final Uri? saveUri;
  int calls = 0;
  String? lastFileName;

  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    calls++;
    lastFileName = fileName;
    return saveUri;
  }
}

void main() {
  test('redactSupportLogLine scrubs bearer, ya29, csrf, JSON/query, and GitHub tokens without literal \$1', () {
    const rawLines = [
      r'Authorization: bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ==.sig+abc/def=',
      'lowercase bearer tok+123/456== inside line',
      'url=https://api.example.com/v1?auth=bearer%20abc%2B123%2F456%3D%3D&ok=true',
      'oauth token ya29.a0AfB_byC123+abc/def== expired',
      'x-codeium-csrf-token: 550e8400-e29b-41d4-a716-446655440000',
      r'csrf_token=secret$1_plus+slash/eq==',
      '{"access_token":"ya29.json+1/2=","refresh_token":"1//0gAbC+123/456=","api_key":"key+1/2=","token":"tok+1/2=","authorization":"Basic dXNlcjpwYXNz","token_type":"bearer","expires_in":3600}',
      'GET /cb?access_token=ya29.q+1/2=&refresh_token=1//q+1/2=&api_key=AIzaSyAbCdEfGhIjKlMnOpQrStUvWxYz&token=raw+1/2=&authorization=Bearer+abc%2B123&state=ok#done',
      r'payload="{\"access_token\":\"esc+1/2=\",\"csrf-token\":\"csrf+1/2=\"}"',
      'remote https://x-access-token:ghp_AbCdEf1234567890@github.com/org/repo.git',
      'pat=github_pat_11AAAAAA0123_456789ABCDEF',
    ];

    final redacted = rawLines.map(redactSupportLogLine).toList();

    expect(redacted[0], 'Authorization: Bearer [REDACTED]');
    expect(redacted[1], 'lowercase Bearer [REDACTED] inside line');
    expect(redacted[2], 'url=https://api.example.com/v1?auth=Bearer [REDACTED]&ok=true');
    expect(redacted[3], 'oauth token [REDACTED] expired');
    expect(redacted[4], 'x-codeium-csrf-token: [REDACTED]');
    expect(redacted[5], 'csrf_token=[REDACTED]');
    expect(
      redacted[6],
      '{"access_token":"[REDACTED]","refresh_token":"[REDACTED]","api_key":"[REDACTED]","token":"[REDACTED]","authorization":"Basic [REDACTED]","token_type":"bearer","expires_in":3600}',
    );
    expect(
      redacted[7],
      'GET /cb?access_token=[REDACTED]&refresh_token=[REDACTED]&api_key=[REDACTED_API_KEY]&token=[REDACTED]&authorization=[REDACTED]&state=[REDACTED]#done',
    );
    expect(
      redacted[8],
      r'payload="{\"access_token\":\"[REDACTED]\",\"csrf-token\":\"[REDACTED]\"}"',
    );
    expect(
      redacted[9],
      'remote https://x-access-token:[REDACTED]@github.com/org/repo.git',
    );
    expect(redacted[10], 'pat=[REDACTED]');

    for (final line in redacted) {
      expect(line, isNot(contains(r'$1')));
      expect(redactSupportLogLine(line), line);
    }

    const multiline = 'Authorization:\nUser-Agent: AgyClient\ntoken=\nhealthy_key=ok';
    expect(redactSupportLogLine(multiline), multiline);
  });

  test('exportSupportDiagnostics overwrites existing non-empty file and handles cancel/non-file URI', () async {
    final tempDir = Directory.systemTemp.createTempSync('agy-support-export-unit-');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final targetFile = File('${tempDir.path}${Platform.pathSeparator}diagnostics.txt')
      ..writeAsStringSync('OLD_STALE_DIAGNOSTICS_DATA\n' * 150);
    final ctrl = createHermeticController(
      backend: _SupportLogBackend(const [
        'Authorization: bearer header+base64/token==',
        'token ya29.a0AfB_byC+123/456= refreshed',
        'csrf_token=csrf-secret-value',
        'ghp_1234567890abcdef and github_pat_11AA_22BB',
      ]),
      geminiConfigFile: File('${tempDir.path}${Platform.pathSeparator}gemini.json'),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    final outPath = await exportSupportDiagnostics(
      ctrl,
      now: DateTime.utc(2026, 12, 17, 22, 0, 0),
      saveFilePicker: ({
        required String dialogTitle,
        required String fileName,
        required Uint8List bytes,
      }) async {
        expect(fileName, 'agy_client_diagnostics.txt');
        // Simulate a platform/picker returning an existing file URI without writing bytes.
        return Uri.file(targetFile.path);
      },
    );

    expect(outPath, targetFile.path);
    final written = targetFile.readAsStringSync();
    expect(written, isNot(contains('OLD_STALE_DIAGNOSTICS_DATA')));
    expect(written, contains('Timestamp: 2026-12-17T22:00:00.000Z'));
    expect(written, contains('Authorization: Bearer [REDACTED]'));
    expect(written, contains('token [REDACTED] refreshed'));
    expect(written, contains('csrf_token=[REDACTED]'));
    expect(written, isNot(contains(r'$1')));
    expect(written, isNot(contains('header+base64/token==')));
    expect(written, isNot(contains('ya29.a0AfB_byC+123/456=')));
    expect(written, isNot(contains('csrf-secret-value')));
    expect(written, isNot(contains('ghp_1234567890abcdef')));
    expect(written, isNot(contains('github_pat_11AA_22BB')));

    // Canceling save leaves the newly written file untouched.
    final canceled = await exportSupportDiagnostics(
      ctrl,
      saveFilePicker: ({
        required String dialogTitle,
        required String fileName,
        required Uint8List bytes,
      }) async =>
          null,
    );
    expect(canceled, isNull);
    expect(targetFile.readAsStringSync(), written);

    // Non-file URIs return their URI string without attempting local File I/O.
    final contentUriResult = await exportSupportDiagnostics(
      ctrl,
      saveFilePicker: ({
        required String dialogTitle,
        required String fileName,
        required Uint8List bytes,
      }) async =>
          Uri.parse('content://com.example.provider/doc/1'),
    );
    expect(contentUriResult, 'content://com.example.provider/doc/1');
  });

  testWidgets('Download Logs for Support overwrites existing non-empty file with redacted output', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final tempDir = Directory.systemTemp.createTempSync('agy-support-export-ui-');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final targetFile = File('${tempDir.path}${Platform.pathSeparator}existing_support_logs.txt')
      ..writeAsStringSync('STALE_EXISTING_LINE\n' * 120);

    final ctrl = createHermeticController(
      backend: _SupportLogBackend(const [
        'GET /api?access_token=ya29.uiToken+abc/def==&refresh_token=1//ref+1/2=',
        'header: bearer uiJwt.body+123/456==',
        'x-codeium-csrf-token: ui-csrf-secret',
        '{"api_key":"ui-api-key","token":"ghp_uiSecretToken123"}',
        'safe-tail-marker',
      ]),
      geminiConfigFile: File('${tempDir.path}${Platform.pathSeparator}gemini.json'),
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    final oldPicker = FilePickerPlatform.instance;
    final picker = _NoWriteSavePicker(Uri.file(targetFile.path));
    FilePickerPlatform.instance = picker;
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsPage(
              controller: ctrl,
              onBackToChat: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('Environment'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final exportButton = find.text('Download Logs for Support');
      expect(exportButton, findsOneWidget);
      await tester.ensureVisible(exportButton);
      await tester.tap(exportButton);
      await tester.pump();

      final snackFinder = find.textContaining('Saved diagnostics to');
      for (var i = 0; i < 200 && snackFinder.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 250));

      expect(picker.calls, 1);
      expect(picker.lastFileName, 'agy_client_diagnostics.txt');

      final content = targetFile.readAsStringSync();
      expect(content, isNot(contains('STALE_EXISTING_LINE')));
      expect(content, contains('safe-tail-marker'));
      expect(content, contains('Bearer [REDACTED]'));
      expect(content, contains('x-codeium-csrf-token: [REDACTED]'));
      expect(content, isNot(contains(r'$1')));
      expect(content, isNot(contains('ya29.uiToken+abc/def==')));
      expect(content, isNot(contains('uiJwt.body+123/456==')));
      expect(content, isNot(contains('ui-csrf-secret')));
      expect(content, isNot(contains('ui-api-key')));
      expect(content, isNot(contains('ghp_uiSecretToken123')));
      expect(content, isNot(contains('1//ref+1/2=')));
      expect(snackFinder, findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      FilePickerPlatform.instance = oldPicker;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });
}
