import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ArtifactController extends HermeticTestController {
  _ArtifactController()
    : super(
        backend: FakeNativeBackend(
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
      );

  String? openedUrl;
  Future<String?>? pendingResolution;
  String? resolvedOverride;

  @override
  Future<String?> resolveUrlArtifact(String fileUri, {String? knownUrl}) =>
      pendingResolution ??
      (resolvedOverride == null
          ? super.resolveUrlArtifact(fileUri, knownUrl: knownUrl)
          : Future.value(resolvedOverride));

  @override
  Future<bool> openUrlArtifact(String fileUri, {String? knownUrl}) async {
    openedUrl = await resolveUrlArtifact(fileUri, knownUrl: knownUrl);
    return openedUrl != null;
  }

  bool setSnapshots(String cascadeId, List<Map<String, dynamic>> snapshots) {
    conversationState.activeCascadeId = cascadeId;
    return conversationState.applyArtifactSnapshotsUpdate(cascadeId, {
      'artifactSnapshots': snapshots,
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('artifact snapshots preserve case-sensitive path identities', () async {
    final ctrl = _ArtifactController();
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    const upper = 'file:///home/antigravity/.brain/Build.url.json';
    const lower = 'file:///home/antigravity/.brain/build.url.json';
    expect(
      ctrl.setSnapshots('demo', [
        {
          'artifactAbsoluteUri': upper,
          'urlArtifactPayload': {'url': 'https://example.org/Build'},
        },
        {
          'artifactAbsoluteUri': lower,
          'urlArtifactPayload': {'url': 'https://example.org/build'},
        },
      ]),
      isTrue,
    );
    expect(await ctrl.resolveUrlArtifact(upper), 'https://example.org/Build');
    expect(await ctrl.resolveUrlArtifact(lower), 'https://example.org/build');
    expect(
      await ctrl.resolveUrlArtifact('$upper#L1'),
      'https://example.org/Build',
    );
  });

  test('local URL artifact is reread on resolve after edits', () async {
    final dir = await Directory.systemTemp.createTemp('agy_url_artifact_');
    addTearDown(() => deleteTempDirWithRetry(dir));
    final file = File(p.join(dir.path, 'report.url.json'));
    final ctrl = _ArtifactController();
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    final uri = file.uri.toString();
    await file.writeAsString(
      '{"url":"https://example.org/first"}',
      flush: true,
    );
    expect(await ctrl.resolveUrlArtifact(uri), 'https://example.org/first');

    // Keep length unchanged to catch caches that only compare filesize.
    await file.writeAsString(
      '{"url":"https://example.org/other"}',
      flush: true,
    );
    expect(await ctrl.resolveUrlArtifact(uri), 'https://example.org/other');

    final fresh = _ArtifactController();
    addTearDown(fresh.dispose);
    await fresh.initialize();
    expect(await fresh.resolveUrlArtifact(uri), 'https://example.org/other');

    await file.writeAsString('{"url":"file:///invalid"}', flush: true);
    expect(await ctrl.resolveUrlArtifact(uri), isNull);
  });

  testWidgets('artifact card Copy and Open resolve the current local file', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('agy_url_artifact_card_');
    addTearDown(() => deleteTempDirWithRetry(dir));
    final file = File(p.join(dir.path, 'report.url.json'));
    file.writeAsStringSync('{"url":"https://first.example.org/report"}');
    final ctrl = _ArtifactController();
    addTearDown(ctrl.dispose);
    await tester.runAsync(ctrl.initialize);

    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final step = ChatStep.fromJson(1, {
      'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'codeAction': {
        'isArtifactFile': true,
        'actionSpec': {'targetFileUri': file.uri.toString()},
      },
    });
    expect(step.isUrlArtifact, isTrue);
    expect(step.artifactUrl, isEmpty);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          seedColor: Colors.blue,
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ChatStepCard(
            step: step,
            showThinking: false,
            codeFontSize: 13,
            controller: ctrl,
          ),
        ),
      ),
    );
    await pumpWidgetUntil(
      tester,
      () => find.text('first.example.org').evaluate().isNotEmpty,
    );

    file.writeAsStringSync(
      '{"url":"https://other.example.org/report"}',
      flush: true,
    );
    await tester.tap(find.byTooltip('Copy link'));
    await pumpWidgetUntil(tester, () => copied != null);
    expect(copied, 'https://other.example.org/report');

    file.writeAsStringSync(
      '{"url":"https://final.example.org/report"}',
      flush: true,
    );
    await tester.tap(find.byTooltip('Open'));
    await pumpWidgetUntil(tester, () => ctrl.openedUrl != null);
    expect(ctrl.openedUrl, 'https://final.example.org/report');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'artifact card ignores old pending copy after inline URL update',
    (tester) async {
      final ctrl = _ArtifactController()
        ..resolvedOverride = 'https://old.example.org';
      addTearDown(ctrl.dispose);
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      Widget card(String inline) => MaterialApp(
        theme: buildAgyTheme(
          seedColor: Colors.blue,
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ChatStepCard(
            step: ChatStep(
              index: 1,
              kind: ChatStepKind.codeAction,
              rawType: 'CORTEX_STEP_TYPE_CODE_ACTION',
              status: 'CORTEX_STEP_STATUS_DONE',
              isArtifact: true,
              text: 'report',
              fileUri: 'file:///tmp/report.url.json',
              artifactUrl: inline,
            ),
            showThinking: false,
            codeFontSize: 13,
            controller: ctrl,
          ),
        ),
      );
      await tester.pumpWidget(card(''));
      await tester.pump();
      expect(find.text('old.example.org'), findsOneWidget);
      final pending = Completer<String?>();
      ctrl.pendingResolution = pending.future;
      await tester.tap(find.byTooltip('Copy link'));
      await tester.pump();
      expect(copied, isNull);

      await tester.pumpWidget(card('https://new.example.org'));
      expect(find.text('new.example.org'), findsOneWidget);
      pending.complete('https://old.example.org');
      await tester.pump();
      expect(copied, isNull);
      expect(find.text('old.example.org'), findsNothing);
      expect(find.text('new.example.org'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
