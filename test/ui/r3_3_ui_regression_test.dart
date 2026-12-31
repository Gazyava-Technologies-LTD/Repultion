import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/diag_reporter.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/candidates.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/plugin_detail_view.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:agy_client/ui/widgets/command_palette_dialog.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/rich_renderers.dart';
import 'package:agy_client/ui/widgets/ssh_host_dialog.dart';
import 'package:agy_client/ui/widgets/swarm_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _kTinyPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==';

Widget _wrap(Widget child) => MaterialApp(
  home: Scaffold(body: child),
);

void main() {
  testWidgets(
    'R3-4-1: PluginDetailView clears loading spinners when pluginKey changes to missing or stopped server',
    (tester) async {
      final pendingDetails = Completer<PluginItem?>();
      final pendingAuth = Completer<List<PluginAuthProviderInfo>>();
      final pendingGrants = Completer<List<PluginPermissionGrantInfo>>();
      final pendingKey = const PluginKey(
        PluginKey.globalScope,
        'pending-plugin',
      ).encode();
      final ctrl = _R33PluginController(
        plugins: const [],
        onFetchDetails: (_) => pendingDetails.future,
        onRefreshAuth: (_) => pendingAuth.future,
        onRefreshGrants: (_) => pendingGrants.future,
      );
      addTearDown(ctrl.dispose);

      // Start on an uncached pluginKey while fetchPluginDetails is in flight.
      await tester.pumpWidget(
        _wrap(
          PluginDetailView(
            controller: ctrl,
            pluginKey: pendingKey,
            onBack: () {},
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      // Stop server and switch to a missing plugin key: spinners must clear.
      ctrl.setServerRunning(false);
      await tester.pumpWidget(
        _wrap(
          PluginDetailView(
            controller: ctrl,
            pluginKey: const PluginKey(PluginKey.globalScope, 'missing').encode(),
            onBack: () {},
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);

      // Restart server, switch back to pendingKey, verify spinner returns,
      // then stop server without changing pluginKey.
      ctrl.setServerRunning(true);
      await tester.pumpWidget(
        _wrap(
          PluginDetailView(
            controller: ctrl,
            pluginKey: pendingKey,
            onBack: () {},
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      ctrl.setServerRunning(false);
      ctrl.notifyServerChanges();
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);

      // Clean up pending completers without throwing.
      pendingDetails.complete(null);
      pendingAuth.complete(const []);
      pendingGrants.complete(const []);
      await tester.pump();
    },
  );

  testWidgets(
    'R3-4-2: revert hunk guards against double-click and stale workspace/diff state',
    (tester) async {
      final initialDiff = const FileDiffItem(
        uri: 'file:///ws/a.txt',
        originalContent: 'line1\nold\nline3\n',
        modifiedContent: 'line1\nnew\nline3\n',
      );
      final ctrl = _R33ReviewController()..activeDiffs = [initialDiff];
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 600,
              height: 500,
              child: InspectorPanel(
                controller: ctrl,
                activeTab: InspectorTab.diffs,
                onTabChanged: (_) {},
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open revert hunk confirmation dialog twice synchronously (double-click).
      final list = tester.widget<VirtualizedReviewDiffList>(
        find.byType(VirtualizedReviewDiffList),
      );
      list.onRevertHunk!(initialDiff.uri, 0);
      list.onRevertHunk!(initialDiff.uri, 0);
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsOneWidget);

      // Mutate the diff while the dialog is open; confirming must NOT revert.
      ctrl.activeDiffs = const [
        FileDiffItem(
          uri: 'file:///ws/a.txt',
          originalContent: 'line1\nold\nline3\n',
          modifiedContent: 'line1\nDIFFERENT\nline3\n',
        ),
      ];
      ctrl.notifyAll();
      await tester.pump();

      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Revert'),
        ),
      );
      await tester.pumpAndSettle();
      expect(ctrl.revertCalls, 0);

      // Re-open and change workspaceGeneration while dialog is open.
      tester
          .widget<VirtualizedReviewDiffList>(
            find.byType(VirtualizedReviewDiffList),
          )
          .onRevertHunk!(initialDiff.uri, 0);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);

      ctrl.bumpWorkspaceGeneration();
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Revert'),
        ),
      );
      await tester.pumpAndSettle();
      expect(ctrl.revertCalls, 0);
    },
  );

  test(
    'R3-4-3: _skipTruncatedOscTail treats CSI as OSC terminator so output is preserved',
    () {
      final ctrl = _R33TerminalController();
      addTearDown(ctrl.dispose);

      String bodyOf(String insertText) {
        final match = RegExp(
          r'```[^\n]*\n([\s\S]*)\n```$',
        ).firstMatch(insertText);
        return match?.group(1) ?? '';
      }

      ctrl.activeTerminal = TerminalSession(
        terminalId: 't1',
        title: 'Build',
        output: '\x1B]0;t\x1B[0m${'a' * 20000}IMPORTANT${'b' * 260000}',
      );
      final body1 = bodyOf(
        matchingMentions(ctrl, 'terminal').first.insertText,
      );
      expect(body1, isNotEmpty);
      expect(body1.endsWith('b' * 100), isTrue);

      ctrl.activeTerminal = TerminalSession(
        terminalId: 't2',
        title: 'Build',
        output: '\x1B]0;t\x1B[0m${'a' * 265000}IMPORTANT',
      );
      final body2 = bodyOf(
        matchingMentions(ctrl, 'terminal').first.insertText,
      );
      expect(body2.endsWith('IMPORTANT'), isTrue);

      // > 768 KiB with no boundary in the 512 KiB lookback before scanStart,
      // so _skipTruncatedOscTail enters the forward scan (minBack > 0 &&
      // !sawBoundary). ESC [ before IMPORTANT must stop the forward scan
      // before the later BEL so IMPORTANT is not swallowed.
      final forwardOscCsi =
          '${'a' * (540 * 1024)}'
          '${'p' * 20}'
          '\x1B[0m'
          'IMPORTANT'
          '${'b' * 100}'
          '\x07'
          '${'\x1B[0m' * 65500}'
          'TAIL';
      ctrl.activeTerminal = TerminalSession(
        terminalId: 't3',
        title: 'Build',
        output: forwardOscCsi,
      );
      final body3 = bodyOf(
        matchingMentions(ctrl, 'terminal').first.insertText,
      );
      expect(body3.contains('IMPORTANT'), isTrue);
      expect(body3.endsWith('TAIL'), isTrue);
    },
  );

  test('R3-5-2: debugReadBoardTail rejects symlinks and directories', () async {
    final tmp = await Directory.systemTemp.createTemp('r3_5_2_board_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final realFile = File(p.join(tmp.path, 'real.jsonl'));
    await realFile.writeAsString('{"body":"hello"}\n');
    final linkFile = Link(p.join(tmp.path, 'link.jsonl'));
    await linkFile.create(realFile.path);
    final dir = Directory(p.join(tmp.path, 'subdir'));
    await dir.create();

    expect(await debugReadBoardTail(realFile), '{"body":"hello"}\n');
    expect(await debugReadBoardTail(File(linkFile.path)), isNull);
    expect(await debugReadBoardTail(File(dir.path)), isNull);
  });

  test(
    'R3-5-3: debugResolveContainedScreenshotFile fails closed without baseDir and enforces 15 MiB limit',
    () async {
      final tmp = await Directory.systemTemp.createTemp('r3_5_3_shot_');
      final baseDir = Directory(p.join(tmp.path, 'swarm'));
      final outsideDir = Directory(p.join(tmp.path, 'outside'));
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      await baseDir.create(recursive: true);
      await outsideDir.create(recursive: true);

      final valid = File(p.join(baseDir.path, 'ok.png'));
      await valid.writeAsBytes(base64Decode(_kTinyPngBase64));

      final oversized = File(p.join(baseDir.path, 'huge.png'));
      final raf = await oversized.open(mode: FileMode.write);
      try {
        await raf.truncate(15 * 1024 * 1024 + 1);
      } finally {
        await raf.close();
      }

      final outside = File(p.join(outsideDir.path, 'secret.png'));
      await outside.writeAsBytes(base64Decode(_kTinyPngBase64));
      final escapeLink = Link(p.join(baseDir.path, 'escape.png'));
      await escapeLink.create(outside.path);

      expect(await debugResolveContainedScreenshotFile(valid.path, null), isNull);
      expect(await debugResolveContainedScreenshotFile(valid.path, ''), isNull);
      expect(
        await debugResolveContainedScreenshotFile(oversized.path, baseDir.path),
        isNull,
      );
      expect(
        await debugResolveContainedScreenshotFile(escapeLink.path, baseDir.path),
        isNull,
      );
      expect(
        await debugResolveContainedScreenshotFile(baseDir.path, baseDir.path),
        isNull,
      );

      final resolved = await debugResolveContainedScreenshotFile(
        valid.path,
        baseDir.path,
      );
      expect(resolved, isNotNull);
      expect(resolved!.path, await valid.resolveSymbolicLinks());
    },
  );

  testWidgets(
    'R3-5-4: command palette catches and reports queryWorkspaceFiles errors',
    (tester) async {
      final reported = <({String level, String tag, String message})>[];
      void sink(String level, String tag, String message) {
        reported.add((level: level, tag: tag, message: message));
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      final ctrl = _R33PaletteController();
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                onPressed: () => showAgyCommandPalette(
                  context: context,
                  controller: ctrl,
                  onNewConversation: () {},
                  onOpenSettings: () {},
                  onOpenPlugins: () {},
                  onOpenOverview: () {},
                  onToggleSidebar: () {},
                  onSelectConversation: (_) {},
                  onOpenFile: (_) {},
                  onSelectProject: (_) {},
                ),
                child: const Text('Palette'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Palette'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'boom');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
        reported.any(
          (entry) =>
              entry.tag == 'COMMAND_PALETTE' &&
              entry.message.contains('palette-query-failed'),
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'R3-5-5: ssh host dialog does not pop a route pushed on top after connectRemote completes',
    (tester) async {
      final connectCompleter = Completer<({bool ok, String? remoteId, String? error})>();
      final ctrl = _R33SshController(connectCompleter.future);
      addTearDown(ctrl.dispose);

      String? dialogResult;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  dialogResult = await showSshHostConnectDialog(
                    context,
                    ctrl,
                    initialHost: 'devbox',
                  );
                },
                child: const Text('Open SSH'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open SSH'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect'));
      await tester.pump();

      // Push a route above the SSH dialog while connectRemote is still pending.
      final nav = Navigator.of(tester.element(find.text('Connect to SSH Host')));
      nav.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Overlay Route')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Overlay Route'), findsOneWidget);

      // Complete connectRemote: popRouteOnce must NOT pop Overlay Route.
      connectCompleter.complete((ok: true, remoteId: 'r-1', error: null));
      await tester.pumpAndSettle();
      expect(find.text('Overlay Route'), findsOneWidget);
      expect(dialogResult, isNull);

      // Pop Overlay Route manually; the SSH dialog underneath should still be present.
      nav.pop();
      await tester.pumpAndSettle();
      expect(find.text('Connect to SSH Host'), findsOneWidget);
    },
  );

  test(
    'R3-5-6: parseMermaidDiagram bounds oversized input and line count before splitting',
    () {
      final hugeComments = '${'%% x\n' * 200000}graph TD\nA --> B\n';
      final hugeGraph = parseMermaidDiagram(hugeComments);
      expect(hugeGraph.isRenderable, isFalse);
      expect(hugeGraph.nodes, isEmpty);
      expect(hugeGraph.edges, isEmpty);

      // Also under 64 KiB but far above _mermaidMaxLines (2048).
      final manyLines = '${'%% x\n' * 5000}graph TD\nA --> B\n';
      final manyLinesGraph = parseMermaidDiagram(manyLines);
      expect(manyLinesGraph.isRenderable, isFalse);
      expect(manyLinesGraph.nodes, isEmpty);
      expect(manyLinesGraph.edges, isEmpty);

      // CRLF line whose content without '\r' is exactly 4096 chars must be kept.
      final atLimitCrlf = 'A --> ${'B' * (4096 - 6)}';
      final crlfGraph = parseMermaidDiagram('graph TD\r\n$atLimitCrlf\r\n');
      expect(crlfGraph.isRenderable, isTrue);
      expect(crlfGraph.edges.single.to.length, 4096 - 6);
    },
  );

  testWidgets(
    'R3-5-9: untrustedReadme passes null onOpenFile to _MarkdownImageCard',
    (tester) async {
      final tmp = await tester.runAsync(
        () => Directory.systemTemp.createTemp('r3_5_9_img_'),
      );
      final imgFile = File(p.join(tmp!.path, 'shot.png'));
      await tester.runAsync(() async {
        await imgFile.writeAsBytes(base64Decode(_kTinyPngBase64));
      });
      addTearDown(() async {
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      var opened = false;
      await tester.pumpWidget(
        _wrap(
          AgyMarkdownView(
            data: '![Shot](shot.png)',
            untrustedReadme: true,
            baseDirectory: tmp.path,
            allowedImageBaseDir: tmp.path,
            onOpenFile: (_) => opened = true,
          ),
        ),
      );
      await tester.runAsync(() async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (find.byType(Image).evaluate().isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();

      final preview = tester.widget<ChatImagePreview>(
        find.byType(ChatImagePreview),
      );
      expect(preview.onTap, isNotNull);
      await tester.runAsync(() async {
        preview.onTap!();
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (find.byType(Dialog).evaluate().isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
      expect(find.text('Open in Inspector'), findsNothing);
      expect(opened, isFalse);

      // Positive control: trusted markdown shows 'Open in Inspector'.
      Navigator.of(tester.element(find.byType(Dialog))).pop();
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        _wrap(
          AgyMarkdownView(
            key: const ValueKey('trusted'),
            data: '![Shot](shot.png)',
            untrustedReadme: false,
            baseDirectory: tmp.path,
            allowedImageBaseDir: tmp.path,
            onOpenFile: (_) => opened = true,
          ),
        ),
      );
      await tester.runAsync(() async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (find.byType(Image).evaluate().isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();
      final trustedPreview = tester.widget<ChatImagePreview>(
        find.byType(ChatImagePreview),
      );
      await tester.runAsync(() async {
        trustedPreview.onTap!();
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (find.byType(Dialog).evaluate().isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
      expect(find.text('Open in Inspector'), findsOneWidget);
    },
  );
}

class _R33PluginController extends HermeticTestController {
  _R33PluginController({
    required this.plugins,
    required this.onFetchDetails,
    required this.onRefreshAuth,
    required this.onRefreshGrants,
  }) : super(backend: FakeNativeBackend(serverState: 'running'));

  @override
  final List<PluginItem> plugins;
  final Future<PluginItem?> Function(String key) onFetchDetails;
  final Future<List<PluginAuthProviderInfo>> Function(String key) onRefreshAuth;
  final Future<List<PluginPermissionGrantInfo>> Function(String key)
  onRefreshGrants;
  bool _running = true;

  void setServerRunning(bool running) {
    _running = running;
  }

  void notifyServerChanges() => notifyListeners();

  @override
  ServerStatus get serverStatus => ServerStatus(
    state: _running ? 'running' : 'stopped',
    port: _running ? 4242 : 0,
  );

  @override
  PluginItem? findPluginByKey(String key) {
    for (final p in plugins) {
      if (p.pluginKey.encode() == key || p.id == key) return p;
    }
    return null;
  }

  @override
  Future<PluginItem?> fetchPluginDetails(String pluginKey) =>
      onFetchDetails(pluginKey);

  @override
  Future<List<PluginAuthProviderInfo>> refreshPluginAuthProviders(
    String pluginKey,
  ) => onRefreshAuth(pluginKey);

  @override
  Future<List<PluginPermissionGrantInfo>> refreshPluginPermissionGrants(
    String pluginKey,
  ) => onRefreshGrants(pluginKey);
}

class _R33ReviewController extends HermeticTestController {
  _R33ReviewController() : super(backend: FakeNativeBackend(nativeLoaded: false));

  @override
  List<FileDiffItem> activeDiffs = const [];

  int _gen = 1;
  int revertCalls = 0;

  @override
  int get workspaceGeneration => _gen;

  void bumpWorkspaceGeneration() {
    _gen++;
    notifyListeners();
  }

  void notifyAll() => notifyListeners();

  @override
  Future<bool> revertFileDiff(
    FileDiffItem diff, {
    String? patched,
  }) async {
    revertCalls++;
    return true;
  }
}

class _R33TerminalController extends HermeticTestController {
  _R33TerminalController()
    : super(backend: FakeNativeBackend(nativeLoaded: false));

  @override
  TerminalSession? activeTerminal;
}

class _R33PaletteController extends HermeticTestController {
  _R33PaletteController()
    : super(backend: FakeNativeBackend(serverState: 'running'));

  @override
  ServerStatus get serverStatus =>
      const ServerStatus(state: 'running', port: 4242);

  @override
  ClientSettings get settings =>
      const ClientSettings(activeWorkspaceUri: 'file:///ws');

  @override
  Future<List<String>> queryWorkspaceFiles(String query) async {
    throw StateError('palette-query-failed');
  }
}

class _R33SshController extends HermeticTestController {
  _R33SshController(this._result)
    : super(backend: FakeNativeBackend(serverState: 'running'));

  final Future<({bool ok, String? remoteId, String? error})> _result;

  @override
  Future<void> refreshRemotes() async {}

  @override
  Future<({bool ok, String? remoteId, String? error})> connectRemote(
    String host, {
    String? name,
    String? identityFile,
    bool clearIdentityFile = false,
    bool save = true,
  }) => _result;
}
