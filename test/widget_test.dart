import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:agy_client/main.dart';
import 'package:agy_client/ui/pages/inspector/review_cache.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/rich_renderers.dart';
import 'package:agy_client/ui/widgets/swarm_panel.dart';

import 'helpers/test_controller.dart';

void main() {
  testWidgets('AgyClient renders Antigravity 2.0 shell and switches sections',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final controller = createTestController();
    await controller.initialize();

    await tester.pumpWidget(AgyClientApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('New Conversation'), findsOneWidget);
    expect(find.text('Automations'), findsOneWidget);
    expect(find.text('Plugins'), findsOneWidget);
    expect(find.text('Settings'), findsOneWidget);

    await tester.tap(find.text('Settings'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Interface Layout'), findsNothing);
    expect(find.text('Knowledge Work'), findsNothing);
    expect(find.text('Permissions'), findsOneWidget);
    expect(find.text('Application'), findsOneWidget);

    await tester.tap(find.text('Application'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Auto-start language_server'), findsOneWidget);

    await tester.tap(find.byTooltip('Close settings (Esc)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Auto-start language_server'), findsNothing);

    await tester.tap(find.text('Plugins'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Plugins & Tools'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  test('ChatStep parses plannerResponse, runCommand, and userInput JSON', () {
    final userStep = ChatStep.fromJson(0, {
      'type': 'CORTEX_STEP_TYPE_USER_INPUT',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'userInput': {
        'items': [
          {'text': 'Hello Agy'},
        ],
      },
    });
    expect(userStep.kind, ChatStepKind.userInput);
    expect(userStep.text, 'Hello Agy');

    final cmdStep = ChatStep.fromJson(1, {
      'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'runCommand': {
        'commandLine': 'cargo test',
        'exitCode': 0,
        'stdout': 'ok',
      },
    });
    expect(cmdStep.kind, ChatStepKind.runCommand);
    expect(cmdStep.text, 'cargo test');
    expect(cmdStep.exitCode, 0);
    expect(cmdStep.codeOrOutput, 'ok');
  });

  test('ModelFamilyGroup collapses effort variants into ordered family groups', () {
    final models = [
      const ModelOption(label: 'Gemini 4 Neon (High)', id: 'g4n-h', tagTitle: 'New'),
      const ModelOption(label: 'Gemini 4 Neon (Low)', id: 'g4n-l'),
      const ModelOption(label: 'Gemini 4 Neon (XHigh)', id: 'g4n-xh'),
      const ModelOption(label: 'Gemini 4 Neon (Medium)', id: 'g4n-m'),
      const ModelOption(label: 'Claude Opus 5.5 (High)', id: 'c55-h'),
      const ModelOption(label: 'Claude Opus 5.5 (Low)', id: 'c55-l'),
    ];
    final groups = ModelFamilyGroup.fromModels(models);
    expect(groups.length, 2);
    expect(groups[0].familyName, 'Gemini 4 Neon');
    expect(groups[0].tagTitle, 'New');
    expect(
      groups[0].variants.map((v) => v.variantLabel).toList(),
      ['Low', 'Medium', 'High', 'XHigh'],
    );
    expect(groups[1].familyName, 'Claude Opus 5.5');
    expect(
      groups[1].variants.map((v) => v.variantLabel).toList(),
      ['Low', 'High'],
    );
  });

  test('ChatStep parses thinkingDuration and formats Thought durations', () {
    final step = ChatStep.fromJson(2, {
      'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'plannerResponse': {
        'thinking': 'Considering options',
        'response': 'Done.',
        'thinkingDuration': '3.45s',
        'messageId': 'msg-1',
      },
      'metadata': {
        'modelInfo': {'displayName': 'Gemini 4 Neon'},
      },
    });
    expect(step.thinkingDuration?.inMilliseconds, 3450);
    expect(formatThoughtDuration(step.effectiveThinkingDuration!), '3s');
    expect(formatThoughtDuration(const Duration(milliseconds: 400)), '<1s');
    expect(formatThoughtDuration(const Duration(seconds: 75)), '1m 15s');
    expect(step.messageId, 'msg-1');
    expect(step.modelLabel, 'Gemini 4 Neon');
  });

  test('BackendUpdateStatus and update checker compare releases accurately', () {
    final empty = BackendUpdateStatus.fromJson(const {});
    expect(empty.checked, isFalse);
    expect(empty.isUpToDate, isFalse);
    expect(empty.updateAvailable, isFalse);

    expect(compareSemver('2.9.0', '2.10.0'), lessThan(0));
    expect(compareSemver('2.41.1', '2.39.0'), greaterThan(0));
    expect(compareSemver('v2.41.1', '2.41.1'), 0);

    final feed = <String, dynamic>{
      'latest': {
        'hub': {
          'version': '2.41.1',
          'date': '2026-12-15',
          'url': '/docs/changelog/?tab=hub#rel-hub-2.41.1',
          'highlights': <String>[],
        },
      },
    };

    final outdated = parseHubReleaseFromApi(feed, currentVersion: '2.39.0');
    expect(outdated.checked, isTrue);
    expect(outdated.updateAvailable, isTrue);
    expect(outdated.isUpToDate, isFalse);
    expect(outdated.currentVersion, '2.39.0');
    expect(outdated.latestVersion, '2.41.1');
    expect(outdated.releaseDate, '2026-12-15');
    expect(
      outdated.changelogUrl,
      'https://antigravity.google/docs/changelog/?tab=hub#rel-hub-2.41.1',
    );

    final upToDate = parseHubReleaseFromApi(feed, currentVersion: '2.41.1');
    expect(upToDate.checked, isTrue);
    expect(upToDate.updateAvailable, isFalse);
    expect(upToDate.isUpToDate, isTrue);

    final unknownLocal = parseHubReleaseFromApi(feed, currentVersion: '');
    expect(unknownLocal.checked, isTrue);
    expect(unknownLocal.updateAvailable, isFalse);
    expect(unknownLocal.isUpToDate, isFalse);
    expect(unknownLocal.latestVersion, '2.41.1');
    expect(unknownLocal.message, contains('2.41.1'));
  });

  test('detectInstalledAntigravityVersion reads version from resources/app.asar', () {
    final tmpDir = Directory.systemTemp.createTempSync('agy_asar_test_');
    try {
      final resourcesDir = Directory(p.join(tmpDir.path, 'resources'))..createSync();
      final binDir = Directory(p.join(resourcesDir.path, 'bin'))..createSync();
      final lsBinary = File(p.join(binDir.path, 'language_server.exe'))
        ..writeAsBytesSync(const [0]);

      final pkgBytes = utf8.encode('{"name":"antigravity","version":"2.39.0"}');
      final headerJson = jsonEncode({
        'files': {
          'package.json': {'size': pkgBytes.length, 'offset': '0'},
        },
      });
      final headerBytes = utf8.encode(headerJson);
      final paddedHeaderLen = (headerBytes.length + 3) & ~3;
      final headerStringPickleSize = 4 + paddedHeaderLen;
      final headerTotalSize = 4 + headerStringPickleSize;

      final prefix = ByteData(16)
        ..setUint32(0, 4, Endian.little)
        ..setUint32(4, headerTotalSize, Endian.little)
        ..setUint32(8, headerStringPickleSize, Endian.little)
        ..setUint32(12, headerBytes.length, Endian.little);

      final asarBytes = BytesBuilder()
        ..add(prefix.buffer.asUint8List())
        ..add(headerBytes)
        ..add(List<int>.filled(paddedHeaderLen - headerBytes.length, 0))
        ..add(pkgBytes);
      File(p.join(resourcesDir.path, 'app.asar')).writeAsBytesSync(asarBytes.toBytes());

      expect(detectInstalledAntigravityVersion(lsBinary.path), '2.39.0');
    } finally {
      tmpDir.deleteSync(recursive: true);
    }
  });

  test('parseAppChangelogMarkdown and changelogBetweenVersions build version-to-version diff', () {
    const sampleMd = '''
# Changelog

## Antigravity App

### [v2.41.1](/releases?tab=hub&version=2.41.1 "View release 2.41.1")

Latest

December 15, 2026

### Reduced background disk writes

This release reduces background disk I/O.

**Fixes:**

*   Fixed background command logs rewriting.
*   Fixed redundant local database writes.

---

### [v2.41.0](/releases?tab=hub&version=2.41.0 "View release 2.41.0")

December 15, 2026

### Manual plan refresh

**Improvements:**

*   Added manual plan refresh controls.

**Fixes:**

*   Fixed streaming tool calls stall.

---

### [v2.39.0](/releases?tab=hub&version=2.39.0 "View release 2.39.0")

December 8, 2026

### Conversation forking

**Improvements:**

*   Added conversation forking.

## Antigravity CLI

### [v1.5.30](/releases?tab=cli&version=1.5.30)

*   CLI only item that must not leak into App changelog.
''';

    final parsed = parseAppChangelogMarkdown(sampleMd);
    expect(parsed.keys, containsAll(['2.41.1', '2.41.0', '2.39.0']));
    expect(parsed.containsKey('1.5.30'), isFalse);
    expect(parsed['2.41.1']!.fixes.length, 2);
    expect(parsed['2.41.0']!.improvements, ['Added manual plan refresh controls.']);
    expect(parsed['2.41.0']!.fixes, ['Fixed streaming tool calls stall.']);

    final feed = <String, dynamic>{
      'latest': {
        'hub': {
          'version': '2.41.1',
          'date': '2026-12-15',
          'url': '/docs/changelog/?tab=hub#rel-hub-2.41.1',
        },
      },
      'releases': [
        {
          'product': 'hub',
          'version': '2.41.1',
          'date': '2026-12-15',
          'description': 'Reduced background disk writes',
          'changes': {'improvements': 0, 'fixes': 2, 'patches': 0},
          'url': '/docs/changelog/?tab=hub#rel-hub-2.41.1',
        },
        {
          'product': 'hub',
          'version': '2.41.0',
          'date': '2026-12-15',
          'description': 'Manual plan refresh',
          'changes': {'improvements': 1, 'fixes': 1, 'patches': 0},
          'url': '/docs/changelog/?tab=hub#rel-hub-2.41.0',
        },
        {
          'product': 'hub',
          'version': '2.39.0',
          'date': '2026-12-08',
          'description': 'Conversation forking',
          'changes': {'improvements': 1, 'fixes': 0, 'patches': 0},
          'url': '/docs/changelog/?tab=hub#rel-hub-2.39.0',
        },
      ],
    };

    final status = parseHubReleaseFromApi(
      feed,
      currentVersion: '2.39.0',
      executionIds: const {'2.41.1': '6030960702128128'},
      changelogNotes: parsed,
    );
    expect(status.releases.length, 3);
    expect(status.releaseByVersion('2.41.1')!.canDirectInstall, isTrue);

    final diff = changelogBetweenVersions(status.releases, '2.39.0', '2.41.1');
    expect(diff.map((r) => r.version).toList(), ['2.41.1', '2.41.0']);
    expect(diff.first.fixes.length, 2);

    final url = hubPackageDownloadUrl('2.41.1', '6030960702128128');
    expect(url, contains('antigravity-hub/2.41.1-6030960702128128/'));
  });

  test('scanInstalledBackends discovers managed standalone language_server versions', () {
    final tmpDir = Directory.systemTemp.createTempSync('agy_managed_ls_');
    try {
      final v241 = Directory(p.join(tmpDir.path, '2.41.1'))..createSync();
      File(p.join(v241.path, languageServerBinaryName())).writeAsBytesSync(const [1, 2, 3]);
      File(p.join(v241.path, 'version.txt')).writeAsStringSync('2.41.1');

      final v239 = Directory(p.join(tmpDir.path, '2.39.0'))..createSync();
      File(p.join(v239.path, languageServerBinaryName())).writeAsBytesSync(const [4, 5, 6]);
      File(p.join(v239.path, 'version.txt')).writeAsStringSync('2.39.0');

      final found = scanInstalledBackends(managedRootOverride: tmpDir);
      expect(found.map((b) => b.version).toList(), ['2.41.1', '2.39.0']);
      expect(found.every((b) => b.source == 'managed'), isTrue);
      expect(detectInstalledAntigravityVersion(found.first.binaryPath), '2.41.1');
    } finally {
      tmpDir.deleteSync(recursive: true);
    }
  });

  test('McpServerItem parses prompts, version, statusLabel, and SlashCommandItem normalizes names', () {
    final srv = McpServerItem.fromJson({
      'spec': {'serverName': 'rea'},
      'serverInfo': {'name': 'rea-agents', 'version': '7.2.0'},
      'status': 'MCP_SERVER_STATUS_READY',
      'prompts': [
        {
          'name': 'investigate_feature',
          'description': 'Trace a feature through relevant artifact evidence',
        },
      ],
    });
    expect(srv.name, 'rea');
    expect(srv.version, '7.2.0');
    expect(srv.displayVersion, 'v7.2.0');
    expect(srv.statusLabel, 'Ready');
    expect(srv.isReady, isTrue);
    expect(srv.prompts.length, 1);
    expect(srv.prompts.first.name, 'investigate_feature');
    expect(
      const McpServerItem(
        name: 'pending_srv',
        status: 'MCP_SERVER_STATUS_PENDING',
      ).statusLabel,
      'Connecting…',
    );
    expect(
      const McpServerItem(
        name: 'disabled_srv',
        status: 'MCP_SERVER_STATUS_READY',
        disabled: true,
      ).statusLabel,
      'Disabled',
    );

    final cmd = SlashCommandItem.fromJson({
      'name': 'btw',
      'description': 'Ask a quick side question',
    });
    expect(cmd.name, '/btw');
    expect(cmd.displayName, 'btw');
  });

  test('ChatStep parses real codeAction file URI, diff lines, internal filter, and token usage', () {
    final editStep = ChatStep.fromJson(5, {
      'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'codeAction': {
        'actionSpec': {
          'command': {
            'file': {'absoluteUri': 'file:///d:/workspace/sample/rust/src/service.rs'},
            'isEdit': true,
          },
        },
        'actionResult': {
          'edit': {
            'diff': {
              'unifiedDiff': {
                'lines': [
                  {'text': 'let old = 1;', 'type': 'UNIFIED_DIFF_LINE_TYPE_DELETE'},
                  {'text': 'let next = 2;', 'type': 'UNIFIED_DIFF_LINE_TYPE_INSERT'},
                  {'text': 'let extra = 3;', 'type': 'UNIFIED_DIFF_LINE_TYPE_INSERT'},
                ],
              },
            },
          },
        },
      },
    });
    expect(editStep.title, 'Edited');
    expect(editStep.text, 'service.rs');
    expect(editStep.subtitle, '+2 -1');
    expect(editStep.codeOrOutput, contains('+ let next = 2;'));
    expect(editStep.codeOrOutput, contains('- let old = 1;'));
    expect(editStep.isWorkStep, isTrue);
    expect(editStep.isInternalStep, isFalse);

    final sysStep = ChatStep.fromJson(6, {
      'type': 'CORTEX_STEP_TYPE_SYSTEM_MESSAGE',
      'status': 'CORTEX_STEP_STATUS_DONE',
    });
    expect(sysStep.isInternalStep, isTrue);

    final genericStep = ChatStep.fromJson(7, {
      'type': 'CORTEX_STEP_TYPE_GENERIC',
      'status': 'CORTEX_STEP_STATUS_DONE',
    });
    expect(genericStep.isInternalStep, isTrue);

    final usage = StepTokenUsage.fromUsageJson({
      'inputTokens': 1000,
      'cacheReadTokens': 280000,
      'outputTokens': 66,
      'thinkingOutputTokens': 4200,
      'responseOutputTokens': 66,
    });
    expect(usage.effectiveOutputTokens, 4266);
    expect(usage.compactLabel, '281k in · 4.3k out');
  });

  test('ConversationSummary hides subagent and internal trajectories from sidebar', () {
    final mainConv = ConversationSummary.fromMapEntry('c1', {
      'summary': 'Full Save Management For Eclipse',
      'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_CASCADE',
    });
    expect(mainConv.isHiddenFromSidebar, isFalse);

    final subagentConv = ConversationSummary.fromMapEntry('c2', {
      'trajectoryMetadata': {
        'parentConversationId': 'c1',
        'subagentSpec': {'name': 'image-generator'},
      },
    });
    expect(subagentConv.isSubagent, isTrue);
    expect(subagentConv.isHiddenFromSidebar, isTrue);

    final sideQuestion = ConversationSummary.fromMapEntry('c3', {
      'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION',
    });
    expect(sideQuestion.isHiddenFromSidebar, isTrue);
  });

  test('GeminiUserSettings and ClientSettings round-trip allowlist, denylist, and width', () {
    final gus = GeminiUserSettings.fromJson({
      'internetAccessPolicy': 'AGENT_SETTING_POLICY_DENY',
      'commandAllowlist': ['git status', 'cargo test'],
      'commandDenylist': ['rm -rf'],
    });
    expect(gus.internetAccessPolicy, 'AGENT_SETTING_POLICY_DENY');
    expect(gus.commandAllowlist, ['git status', 'cargo test']);
    expect(gus.commandDenylist, ['rm -rf']);
    final patch = gus.toJsonPatch();
    expect(patch['internetAccessPolicy'], 'AGENT_SETTING_POLICY_DENY');
    expect(patch['commandAllowlist'], ['git status', 'cargo test']);

    const wide = ClientSettings(conversationWidth: 'wide', showContextWindow: false);
    expect(wide.conversationMaxWidth, 1040.0);
    expect(ClientSettings.fromJson(wide.toJson()).showContextWindow, isFalse);
  });

  test('AgyController.parseOpenElsewhereUpdate handles proto3 bools and incremental updates', () {
    expect(
      AgyController.parseOpenElsewhereUpdate({'openElsewhere': true}, current: false),
      isTrue,
    );
    expect(
      AgyController.parseOpenElsewhereUpdate({'open_elsewhere': true}, current: false),
      isTrue,
    );
    expect(
      AgyController.parseOpenElsewhereUpdate({'openElsewhere': false}, current: true),
      isFalse,
    );
    // Incremental update without `status` keeps previous true state.
    expect(
      AgyController.parseOpenElsewhereUpdate({'mainTrajectoryUpdate': {}}, current: true),
      isTrue,
    );
    // Full state update with `status` and omitted `openElsewhere` resets to false (proto3).
    expect(
      AgyController.parseOpenElsewhereUpdate(
        {'status': 'CASCADE_RUN_STATUS_IDLE'},
        current: true,
      ),
      isFalse,
    );
  });

  test('SwarmSnapshot parses plan, roster, board messages, and screenshot timeline', () {
    final snap = SwarmSnapshot.parse(
      swarmJson: {
        'title': 'UI Polish Swarm',
        'members': [
          {
            'name': 'fixer',
            'model': 'Gemini 4',
            'state': 'working',
            'conversationId': 'conv-fixer',
          },
        ],
      },
      planJson: {
        'goal': {'title': 'Fix split panes', 'line': 'Audit and verify in both themes.'},
        'tasks': {'fixer': 'Fix layout', 'auditor': 'Audit screenshots'},
        'threads': [
          {
            'id': 't1',
            'title': 'Layout',
            'goal': 'Unified card',
            'tasks': ['fixer', 'auditor'],
          },
        ],
      },
      boardJsonl: '''
{"from":"fixer","body":"Done @auditor\\nScreenshot: C:/tmp/shot.png | Fixed header alignment","timestamp":"12:00"}
''',
    );
    expect(snap.title, 'UI Polish Swarm');
    expect(snap.goalTitle, 'Fix split panes');
    expect(snap.workers.length, 2);
    expect(snap.workers.first.state, 'working');
    expect(snap.threads.length, 1);
    expect(snap.messages.length, 1);
    expect(snap.messages.first.mentions, contains('auditor'));
    expect(snap.screenshots.length, 1);
    expect(snap.screenshots.first.caption, 'Fixed header alignment');
  });

  test('parseLatexExpression and parseMermaidDiagram produce structured ASTs', () {
    final frac = parseLatexExpression(r'\frac{a^2 + b^2}{\sqrt{c}}');
    expect(frac, isA<LatexFrac>());

    final sum = parseLatexExpression(r'\sum_{i=1}^{n} x_i');
    expect(sum, isA<LatexSeq>());
    expect((sum as LatexSeq).children.first, isA<LatexBigOp>());

    final flow = parseMermaidDiagram('flowchart LR\nA[Start] --> |ok| B{Check}\nB -.-> C((Done))');
    expect(flow.kind, MermaidDiagramKind.flowchart);
    expect(flow.horizontal, isTrue);
    expect(flow.nodes.length, 3);
    expect(flow.edges.length, 2);
    expect(flow.edges.first.label, 'ok');
    expect(flow.edges.last.dashed, isTrue);

    final seq = parseMermaidDiagram('sequenceDiagram\nClient->>Server: RPC\nServer-->>Client: OK');
    expect(seq.kind, MermaidDiagramKind.sequence);
    expect(seq.nodes.length, 2);
    expect(seq.edges.length, 2);
    expect(seq.edges.last.dashed, isTrue);

    final mcp = McpServerItem.fromJson({
      'spec': {'serverName': 'notion'},
      'status': 'MCP_SERVER_STATUS_NEEDS_AUTH',
      'needsPluginSignIn': true,
    });
    expect(mcp.needsAuth, isTrue);
  });

  test('computeUnifiedDiff collapses unchanged context and highlightCodeLine tokenizes syntax', () {
    final original = List.generate(30, (i) => 'line_$i').join('\n');
    final modLines = List.generate(30, (i) => 'line_$i');
    modLines[25] = 'modified_25';
    modLines.insert(26, 'inserted_26');
    final diff = computeUnifiedDiff(original, modLines.join('\n'));
    expect(diff.addedCount, 2);
    expect(diff.removedCount, 1);
    final visible = diff.buildVisibleRows();
    expect(visible.any((r) => r.kind == DiffRowKind.collapsed), isTrue);

    final spans = highlightCodeLine(
      '#include "win32_window.h" // header',
      brightness: Brightness.dark,
      language: 'cpp',
    );
    expect(spans.length, greaterThan(3));

    final trayIdle = AgyController.computePollInterval(
      inTray: true,
      activeIsRunning: false,
      hasPendingRpcs: false,
      isStarting: false,
      loadingConversation: false,
      hasTerminals: false,
    );
    expect(trayIdle.inMilliseconds, greaterThanOrEqualTo(1500));
  });

  test('File preview classification, binary detection, and Markdown image path resolution', () {
    expect(AgyController.classifyFilePreviewKind('shot.png'), FilePreviewKind.image);
    expect(AgyController.classifyFilePreviewKind('photo.WEBP'), FilePreviewKind.image);
    expect(AgyController.classifyFilePreviewKind('walkthrough.md'), FilePreviewKind.markdown);
    expect(AgyController.classifyFilePreviewKind('analysis.ipynb'), FilePreviewKind.notebook);
    expect(AgyController.classifyFilePreviewKind('report.pdf'), FilePreviewKind.binary);
    expect(AgyController.classifyFilePreviewKind('archive.zip'), FilePreviewKind.binary);
    expect(AgyController.classifyFilePreviewKind('main.dart'), FilePreviewKind.text);

    expect(AgyController.isLikelyBinaryBytes([0x48, 0x65, 0x6C, 0x6C, 0x6F]), isFalse);
    expect(AgyController.isLikelyBinaryBytes([0x89, 0x50, 0x4E, 0x47, 0x00, 0x1A]), isTrue);

    expect(resolveMarkdownImagePath('https://example.com/a.png'), isNull);
    final local = resolveMarkdownImagePath('file:///C:/Users/Test/a.png');
    expect(local, isNotNull);
    expect(local!.toLowerCase(), contains('a.png'));
  });

  test('ComputedDiff supports incremental +10 top/bottom hunk expansion', () {
    final orig = List.generate(60, (i) => 'line_$i');
    final mod = List<String>.from(orig);
    mod[2] = 'edited_2';
    mod[55] = 'edited_55';
    final diff = computeUnifiedDiff(orig.join('\n'), mod.join('\n'));
    final collapsed = diff.buildVisibleRows();
    final hunk = collapsed.firstWhere((r) => r.kind == DiffRowKind.collapsed);
    expect(hunk.collapsedCount, greaterThan(20));
    expect(hunk.hasUpperContext, isTrue);
    expect(hunk.hasLowerContext, isTrue);

    final partial = diff.buildVisibleRows(
      partialHunkExpansions: {hunk.hunkId: (top: 10, bottom: 10)},
    );
    final shrunk = partial.firstWhere((r) => r.kind == DiffRowKind.collapsed);
    expect(shrunk.collapsedCount, hunk.collapsedCount - 20);
    expect(partial.length, collapsed.length + 20);
  });

  test('Internal plugin/sidecar projects and conversations are hidden from sidebar', () {
    const devHub = ProjectItem(
      id: 'p1',
      name: 'android-cli-plugin/device-hub',
      workspaceUris: ['file:///C:/Users/Test/.gemini/config/plugins/android-cli-plugin/device-hub'],
    );
    const swarmBoard = ProjectItem(
      id: 'p2',
      name: 'swarm/swarm_board',
    );
    const composePrev = ProjectItem(
      id: 'p3',
      name: 'android-cli-plugin/compose-preview',
    );
    const userProj = ProjectItem(
      id: 'p4',
      name: 'AgyClient',
      workspaceUris: ['file:///d:/workspace/AgyClient'],
    );
    expect(devHub.isInternalProject, isTrue);
    expect(swarmBoard.isInternalProject, isTrue);
    expect(composePrev.isInternalProject, isTrue);
    expect(userProj.isInternalProject, isFalse);

    const internalConv = ConversationSummary(
      cascadeId: 'c_int',
      trajectoryId: 'c_int',
      title: 'Device Hub',
      workspaceUris: ['file:///C:/Users/Test/.gemini/config/plugins/android-cli-plugin/device-hub'],
    );
    const userConv = ConversationSummary(
      cascadeId: 'c_usr',
      trajectoryId: 'c_usr',
      title: 'Fixing Update Check Bug',
      workspaceUris: ['file:///d:/workspace/AgyClient'],
    );
    expect(internalConv.isHiddenFromSidebar, isTrue);
    expect(userConv.isHiddenFromSidebar, isFalse);
  });

  testWidgets(
    'VirtualizedReviewDiffList renders 10 large files with cached syntax spans and zero per-line ScrollViews',
    (tester) async {
      final files = List.generate(10, (fi) {
        final orig = List.generate(250, (i) => 'final value_$i = $i + 1;');
        final mod = List<String>.from(orig);
        mod[10] = 'final updated_10 = 42; // changed';
        mod[120] = 'final updated_120 = 99; // changed';
        mod.insert(121, 'final added_121 = "hello";');
        return ReviewDiffFile(
          uri: 'file:///d:/repo/lib/file_$fi.dart',
          filePath: 'd:/repo/lib/file_$fi.dart',
          fileName: 'file_$fi.dart',
          displayDir: 'lib',
          diff: computeUnifiedDiff(orig.join('\n'), mod.join('\n')),
          collapsed: false,
        );
      });

      final listKey = GlobalKey<VirtualizedReviewDiffListState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 720,
              height: 540,
              child: VirtualizedReviewDiffList(
                key: listKey,
                files: files,
                fontSize: 12.5,
                expandAllHunks: false,
                onToggleFileCollapse: (_) {},
                onOpenFile: (_) {},
                onCopyPath: (_) {},
                onAddLineComment: (_, _, _, _) {},
              ),
            ),
          ),
        ),
      );

      expect(find.text('file_0.dart'), findsOneWidget);
      // Confirm zero nested SingleChildScrollView widgets inside the diff list.
      expect(find.byType(SingleChildScrollView), findsNothing);
      // Scroll smoothly to file 8 (offscreen, not yet mounted).
      listKey.currentState!.scrollToFile(files[8].uri);
      await tester.pumpAndSettle();
      expect(find.text('file_8.dart'), findsOneWidget);

      // Confirm syntax line cache and base64 decode cache return identical instances.
      const baseStyle = TextStyle(fontFamily: 'Consolas', fontSize: 12.5);
      final s1 = highlightCodeLineCached(
        'final x = 42;',
        brightness: Brightness.dark,
        baseStyle: baseStyle,
        language: 'dart',
      );
      final s2 = highlightCodeLineCached(
        'final x = 42;',
        brightness: Brightness.dark,
        baseStyle: baseStyle,
        language: 'dart',
      );
      expect(identical(s1, s2), isTrue);

      final b1 = decodeBase64Cached('AQIDBA==');
      final b2 = decodeBase64Cached('AQIDBA==');
      expect(b1, isNotNull);
      expect(identical(b1, b2), isTrue);
    },
  );

  test('Media inlineData wire format, update_steps checklist, update_focus, and runCommand toolSummary parse 1:1', () {
    const att = PendingAttachment(
      name: 'shot.png',
      mimeType: 'image/png',
      base64Data: 'AQID',
    );
    final mediaJson = att.toMediaJson();
    expect(mediaJson['mimeType'], 'image/png');
    expect(mediaJson['inlineData'], 'AQID');
    expect(mediaJson.containsKey('data'), isFalse);

    final userStep = ChatStep.fromJson(1, {
      'type': 'CORTEX_STEP_TYPE_USER_INPUT',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'userInput': {
        'items': [
          {'text': 'check this image'},
        ],
        'media': [
          {'mimeType': 'image/png', 'inlineData': 'AQID', 'description': 'shot.png'},
        ],
      },
    });
    expect(userStep.mediaBase64.length, 1);
    expect(userStep.mediaBase64.first.base64Data, 'AQID');
    expect(userStep.mediaBase64.first.name, 'shot.png');

    final stepsStep = ChatStep.fromJson(2, {
      'type': 'CORTEX_STEP_TYPE_GENERIC',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'metadata': {
        'toolCall': {
          'name': 'update_steps',
          'argumentsJson': jsonEncode({
            'steps': [
              {'title': 'Init repo', 'status': 'done'},
              {'title': 'Build bridge', 'status': 'in_progress'},
            ],
          }),
        },
      },
    });
    expect(stepsStep.kind, ChatStepKind.updateSteps);
    expect(stepsStep.isInternalStep, isFalse);
    expect(stepsStep.checklistItems.length, 2);
    expect(stepsStep.checklistItems.first.status, 'done');
    expect(stepsStep.checklistItems.last.status, 'in_progress');

    final focusStep = ChatStep.fromJson(3, {
      'type': 'CORTEX_STEP_TYPE_GENERIC',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'metadata': {
        'toolCall': {
          'name': 'update_focus',
          'argumentsJson': jsonEncode({
            'focus': 'Expanding vitter_bridge to inspect QML rootObjects',
          }),
        },
      },
    });
    expect(focusStep.kind, ChatStepKind.updateFocus);
    expect(focusStep.isInternalStep, isFalse);
    expect(focusStep.text, 'Expanding vitter_bridge to inspect QML rootObjects');

    final cmdStep = ChatStep.fromJson(4, {
      'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
      'status': 'CORTEX_STEP_STATUS_DONE',
      'metadata': {
        'toolCall': {
          'name': 'run_command',
          'argumentsJson': jsonEncode({
            'toolSummary': 'Rebuild vitter_bridge with eval_qml support',
          }),
        },
      },
      'runCommand': {
        'commandLine': 'cargo build --release',
        'exitCode': 1,
      },
    });
    expect(cmdStep.title, 'Rebuild vitter_bridge with eval_qml support');
    expect(cmdStep.exitCode, 1);
  });

  test('Word-level diff highlights changed substring and parseFileLineFragment extracts #L123-L145', () {
    final diff = computeUnifiedDiff(
      'final count = 10;\n',
      'final count = 42;\n',
    );
    final rem = diff.rawRows.firstWhere((r) => r.kind == DiffRowKind.removed);
    final add = diff.rawRows.firstWhere((r) => r.kind == DiffRowKind.added);
    expect(rem.changedStart, 14);
    expect(rem.changedEnd, 16);
    expect(rem.text.substring(rem.changedStart!, rem.changedEnd!), '10');
    expect(add.changedStart, 14);
    expect(add.changedEnd, 16);
    expect(add.text.substring(add.changedStart!, add.changedEnd!), '42');

    final single = AgyController.parseFileLineFragment('file:///d:/a/b.dart#L42');
    expect(single.cleanUri, 'file:///d:/a/b.dart');
    expect(single.startLine, 42);
    expect(single.endLine, 42);

    final range = AgyController.parseFileLineFragment('file:///d:/a/b.dart#L10-L25');
    expect(range.cleanUri, 'file:///d:/a/b.dart');
    expect(range.startLine, 10);
    expect(range.endLine, 25);

    final plain = AgyController.parseFileLineFragment('file:///d:/a/b.dart');
    expect(plain.cleanUri, 'file:///d:/a/b.dart');
    expect(plain.startLine, isNull);
    expect(plain.endLine, isNull);
  });

  test('CodeEditingController auto-indent/pairs, revertReviewHunkContent, ANSI parser, and workspace grep work accurately', () async {
    // 1. CodeEditingController Tab, auto-indent, and auto-close pairs
    final ed = CodeEditingController(text: 'void main() {', language: 'dart');
    ed.selection = const TextSelection.collapsed(offset: 13);
    ed.insertNewlineWithAutoIndent();
    expect(ed.text, 'void main() {\n  ');
    expect(ed.tryAutoClosePair('('), isTrue);
    expect(ed.text, 'void main() {\n  ()');
    ed.dispose();

    // 2. Granular single-hunk revert preserves other hunks
    final orig = 'a\nb\nc\nd\ne\nf\ng\nh\ni\nj';
    final mod = 'a\nB_EDIT\nc\nd\ne\nf\ng\nh\nI_EDIT\nj';
    final diffItem = FileDiffItem(
      uri: 'file:///workspace/hunks.txt',
      originalContent: orig,
      modifiedContent: mod,
    );
    final revertedFirst = revertReviewHunkContent(diffItem, 0);
    expect(revertedFirst, 'a\nb\nc\nd\ne\nf\ng\nh\nI_EDIT\nj');
    final revertedSecond = revertReviewHunkContent(diffItem, 1);
    expect(revertedSecond, 'a\nB_EDIT\nc\nd\ne\nf\ng\nh\ni\nj');

    // 3. ANSI SGR color + VT100 CR/clear parser
    final spans = parseAnsiToTextSpans(
      'old\x1B[2J\x1B[1;32mPASS\x1B[0m \x1B[38;5;208m256\x1B[0m\rDONE',
      baseStyle: const TextStyle(fontFamily: 'Consolas', fontSize: 12),
      isDark: true,
    );
    final plainOut = spans.map((s) => s.text ?? '').join();
    expect(plainOut, 'DONE');

    final colorSpans = parseAnsiToTextSpans(
      '\x1B[1;32mOK\x1B[0m plain',
      baseStyle: const TextStyle(fontFamily: 'Consolas', fontSize: 12),
      isDark: true,
    );
    expect(colorSpans.first.text, 'OK');
    expect(colorSpans.first.style?.fontWeight, FontWeight.w700);
    expect(colorSpans.last.text, ' plain');

    // 4. Workspace full-text grep & definition lookup
    final tmp = Directory.systemTemp.createTempSync('agy_grep_test_');
    try {
      File(p.join(tmp.path, 'sample.dart')).writeAsStringSync(
        'class AlphaWidget {\n  void build() => AlphaWidget();\n}\n',
      );
      final allHits = await grepWorkspaceFiles(tmp.path, 'AlphaWidget');
      expect(allHits.length, 2);
      final defs = await grepWorkspaceFiles(
        tmp.path,
        'AlphaWidget',
        definitionsOnly: true,
      );
      expect(defs.length, 1);
      expect(defs.first.lineNumber, 1);
      expect(defs.first.isDefinition, isTrue);
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  test('Patience-anchored computeInspectorDiff handles 3000-line files fast without full-file red walls', () async {
    final orig = List.generate(3000, (i) => 'final line_$i = $i * 2;');
    final mod = List<String>.from(orig);
    mod[15] = 'final line_15 = 999; // top edit';
    mod[1500] = 'final line_1500 = 888; // mid edit';
    mod[2980] = 'final line_2980 = 777; // bottom edit';

    final diff = await computeInspectorDiff(orig.join('\n'), mod.join('\n'));

    expect(diff.addedCount, 3);
    expect(diff.removedCount, 3);
    final visible = diff.buildVisibleRows();
    expect(visible.length, lessThan(40));
  });
}
