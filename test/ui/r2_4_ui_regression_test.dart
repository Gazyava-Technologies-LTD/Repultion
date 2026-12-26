import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/diag_reporter.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/models/terminal_output.dart';
import 'package:agy_client/core/services/git_process.dart';
import 'package:agy_client/ui/pages/chat/candidates.dart';
import 'package:agy_client/ui/pages/inspector/previews.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:agy_client/ui/widgets/app_update_dialog.dart';
import 'package:agy_client/ui/widgets/code/viewer.dart';
import 'package:agy_client/ui/widgets/dialog_lifecycle.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:agy_client/ui/widgets/plugin_chat_widgets.dart';
import 'package:agy_client/ui/widgets/rich_renderers.dart';
import 'package:agy_client/ui/widgets/swarm_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _TestController extends HermeticTestController {
  _TestController() : super(backend: FakeNativeBackend(nativeLoaded: false));

  @override
  String? activeCascadeId;

  @override
  TerminalSession? activeTerminal;
}

class _FakeHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  String? value(String name) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeResponse(this.statusCode, this._stream);

  @override
  final int statusCode;

  @override
  int get contentLength => -1;

  @override
  final HttpHeaders headers = _FakeHeaders();

  final Stream<List<int>> _stream;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this._close);

  @override
  final HttpHeaders headers = _FakeHeaders();

  @override
  bool followRedirects = true;

  final Future<HttpClientResponse> Function() _close;

  @override
  Future<HttpClientResponse> close() => _close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler);

  final Future<HttpClientResponse> Function(Uri uri) _handler;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest(() => _handler(url));

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockGrepProcess implements Process {
  final output = StreamController<List<int>>();
  final errors = StreamController<List<int>>();
  final exitCompleter = Completer<int>();
  ProcessSignal? killedWith;

  @override
  Stream<List<int>> get stdout => output.stream;

  @override
  Stream<List<int>> get stderr => errors.stream;

  @override
  Future<int> get exitCode => exitCompleter.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killedWith = signal;
    if (!exitCompleter.isCompleted) exitCompleter.complete(-9);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

void main() {
  setUp(() {
    clearMarkdownBlockCache();
    resetMarkdownParseDebugCounters();
    clearRichRendererCaches();
    resetMentionCandidatesCache();
    clearPluginLogoCache();
  });

  testWidgets(
    'R2-4-1: AnsiTerminalView indexes 16k lines in O(1) and jumps to end quickly',
    (tester) async {
      final lines = [for (var i = 0; i < 16384; i++) 'L$i'];
      final text = lines.join('\n');
      final scroll = ScrollController();
      addTearDown(scroll.dispose);

      final sw = Stopwatch()..start();
      await tester.pumpWidget(
        _wrap(
          SizedBox(
            height: 300,
            child: AnsiTerminalView(
              output: text,
              scrollController: scroll,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      sw.stop();

      expect(scroll.hasClients, isTrue);
      expect(scroll.position.extentAfter, lessThan(1));
      expect(find.text('L16383', findRichText: true), findsOneWidget);
      expect(sw.elapsedMilliseconds, lessThan(15000));
    },
  );

  testWidgets(
    'R2-4-2: AnsiTerminalView reuses buffer after trimTerminalBuffer instead of reparsing 80 KiB',
    (tester) async {
      final initial = [for (var i = 0; i < 2200; i++) 'row-$i-payload-abcdef0123456789abcdef0123456789'].join('\n');
      expect(initial.length, greaterThan(100000));
      final output = ValueNotifier(initial);
      addTearDown(output.dispose);

      await tester.pumpWidget(
        _wrap(
          ValueListenableBuilder<String>(
            valueListenable: output,
            builder: (_, text, _) => AnsiTerminalView(output: text),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state<State<AnsiTerminalView>>(
        find.byType(AnsiTerminalView),
      );
      final parsedBefore = AnsiTerminalView.debugParsedCodeUnits(state);

      const delta = '\ntrimmed-tail-marker';
      final trimmed = trimTerminalBuffer('$initial$delta');
      expect(trimmed.length, lessThan(initial.length));
      output.value = trimmed;
      await tester.pumpAndSettle();

      final parsedAfter = AnsiTerminalView.debugParsedCodeUnits(state);
      expect(parsedAfter - parsedBefore, delta.length);

      // Completely different replacement still resets and renders the new text.
      output.value = 'fresh-screen-only';
      await tester.pumpAndSettle();
      expect(find.text('fresh-screen-only', findRichText: true), findsOneWidget);
    },
  );

  testWidgets(
    'R2-4-3: unclosed \$\$ and \\[ followed by blank line do not pin safeOffset at 0',
    (tester) async {
      for (final prefix in [
        r'$$25 is my budget' '\n\n',
        r'\[info] start' '\n\n',
      ]) {
        clearMarkdownBlockCache();
        resetMarkdownParseDebugCounters();

        final doc = ValueNotifier(prefix);
        addTearDown(doc.dispose);
        await tester.pumpWidget(
          _wrap(
            ValueListenableBuilder<String>(
              valueListenable: doc,
              builder: (_, text, _) =>
                  AgyMarkdownView(data: text, isStreaming: true),
            ),
          ),
        );
        await tester.pump();

        // Append multiple paragraphs after the blank line.
        final base = StringBuffer(prefix);
        for (var i = 0; i < 12; i++) {
          base.writeln('Paragraph number $i with steady prose.\n');
          doc.value = base.toString();
          await tester.pump();
        }

        final parsedAtMid = markdownBlocksParsedCount;
        // Adding one more paragraph must only parse the tail, not restart from 0.
        base.writeln('Final trailing paragraph.\n');
        doc.value = base.toString();
        await tester.pump();

        final deltaParsed = markdownBlocksParsedCount - parsedAtMid;
        expect(deltaParsed, lessThanOrEqualTo(4), reason: 'prefix=$prefix');
        expect(markdownCompletedBlocksReusedCount, greaterThan(0));
      }

      // Real multiline $$ ... $$ and \[ ... \] still parse as math blocks.
      final dollarMath = parseBlocksForTest('\$\$\n\\frac{a}{b}\n\$\$');
      expect(dollarMath.single.kind, 'math');
      expect(dollarMath.single.text, r'\frac{a}{b}');

      final bracketMath = parseBlocksForTest('\\[\nE = mc^2\n\\]');
      expect(bracketMath.single.kind, 'math');
      expect(bracketMath.single.text, 'E = mc^2');
    },
  );

  test(
    'R2-4-4 & R2-4-5: Mermaid node/edge limits and LaTeX node budget fall back cleanly',
    () {
      final manyNodes = StringBuffer('flowchart TD\n');
      for (var i = 0; i < 140; i++) {
        manyNodes.writeln('N$i --> N${i + 1}');
      }
      final oversizedGraph = parseMermaidDiagram(manyNodes.toString());
      expect(oversizedGraph.isRenderable, isFalse);

      final manyEdges = StringBuffer('flowchart TD\n');
      for (var i = 0; i < 270; i++) {
        manyEdges.writeln('A --> B');
      }
      expect(parseMermaidDiagram(manyEdges.toString()).isRenderable, isFalse);

      final normal = parseLatexExpression(r'\frac{x_1 + 12.5}{y^2}');
      expect(normal, isA<LatexFrac>());

      final manyLatexNodes = List.filled(2500, 'x').join('+');
      expect(manyLatexNodes.length, lessThan(64 * 1024));
      final fallback = parseLatexExpression(manyLatexNodes);
      expect(fallback, isA<LatexText>());
      expect((fallback as LatexText).text, manyLatexNodes);
    },
  );

  test(
    'R2-4-7: @terminal snippet strips truncated long OSC (>16 KiB and >256 KiB) tails',
    () {
      final ctrl = _TestController();
      addTearDown(ctrl.dispose);

      String snippetFor(String output) {
        ctrl.activeTerminal = TerminalSession(
          terminalId: 't1',
          title: 'Shell',
          output: output,
        );
        final item = matchingMentions(ctrl, 'terminal').first;
        if (item.insertText == '@terminal') return '';
        return item.insertText.substring(
          '```terminal\n'.length,
          item.insertText.length - '\n```'.length,
        );
      }

      // 30 KiB OSC terminated by BEL before trailing output.
      final osc30k = '\x1b]8;;https://example.com/${'a' * 30000}\x07real-tail';
      expect(snippetFor(osc30k), 'real-tail');

      // 300 KiB OSC terminated by ST (ESC \) before trailing output.
      final osc300k = '\x1b]0;${'b' * 300000}\x1b\\after-st';
      expect(snippetFor(osc300k), 'after-st');

      // 300 KiB unterminated OSC returns empty instead of leaking garbage.
      final oscUnterm = '\x1b]0;${'c' * 300000}';
      expect(snippetFor(oscUnterm), '');

      // Large whitespace prefix completes quickly and preserves trailing line.
      final wsSw = Stopwatch()..start();
      final wsResult = snippetFor('${' ' * 600000}final-line');
      wsSw.stop();
      expect(wsResult, endsWith('final-line'));
      expect(wsSw.elapsedMilliseconds, lessThan(2000));
    },
  );

  test(
    'R2-5-2: grepWorkspaceFiles kills git process and cancels pipes on exception before stdout starts',
    () async {
      final tmp = await Directory.systemTemp.createTemp('r2_4_grep_');
      addTearDown(() => tmp.delete(recursive: true));

      final proc = _MockGrepProcess();
      var outListened = false;
      var outCancelled = false;
      var errListened = false;
      var errCancelled = false;
      proc.output.onListen = () => outListened = true;
      proc.output.onCancel = () => outCancelled = true;
      proc.errors.onListen = () => errListened = true;
      proc.errors.onCancel = () => errCancelled = true;

      var calls = 0;
      await expectLater(
        withGitProcessStarter(
          () => grepWorkspaceFiles(
            tmp.path,
            'needle',
            isCurrent: () {
              calls++;
              // First two checks happen before _grepWithGit spawns git.
              if (calls >= 3) throw StateError('cancelled-before-moveNext');
              return true;
            },
          ),
          (exe, args, {workingDirectory, environment}) async => proc,
        ),
        throwsA(isA<StateError>()),
      );

      expect(proc.killedWith, ProcessSignal.sigkill);
      expect(outListened, isTrue);
      expect(outCancelled, isTrue);
      expect(errListened, isTrue);
      expect(errCancelled, isTrue);
    },
  );

  testWidgets(
    'R2-1-6 & R2-4-12: SwarmPanel rejects traversal cascadeId and bounds board.jsonl/swarm.json reads',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('r2_4_swarm_root_');
      final outside = Directory.systemTemp.createTempSync('r2_4_swarm_out_');
      addTearDown(() {
        debugSwarmBrainRoot = null;
        if (root.existsSync()) root.deleteSync(recursive: true);
        if (outside.existsSync()) outside.deleteSync(recursive: true);
      });
      debugSwarmBrainRoot = root.path;

      // Put a swarm outside brainRoot and try to reach it via traversal / abs path.
      final outsideSwarm = Directory(p.join(outside.path, 'swarm'))
        ..createSync(recursive: true);
      File(p.join(outsideSwarm.path, 'plan.json'))
          .writeAsStringSync('{"goal":{"title":"SECRET ESCAPE"}}');

      final traversal = '../${p.basename(outside.path)}';
      final ctrl = _TestController()..activeCascadeId = traversal;
      addTearDown(ctrl.dispose);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          _wrap(SwarmPanel(key: const ValueKey('traversal'), controller: ctrl)),
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      });
      expect(find.text('SECRET ESCAPE'), findsNothing);

      // Absolute path in activeCascadeId is also rejected.
      ctrl.activeCascadeId = outside.path;
      await tester.runAsync(() async {
        await tester.pumpWidget(
          _wrap(SwarmPanel(key: const ValueKey('abs'), controller: ctrl)),
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      });
      expect(find.text('SECRET ESCAPE'), findsNothing);

      // Valid single-segment cascadeId with >2 MiB swarm.json and >2 MiB board.jsonl.
      final validDir = Directory(p.join(root.path, 'conv-ok', 'swarm'))
        ..createSync(recursive: true);
      File(p.join(validDir.path, 'swarm.json')).writeAsStringSync(
        '{"title":"${'X' * (2 * 1024 * 1024 + 100)}"}',
      );
      final board = File(p.join(validDir.path, 'board.jsonl'));
      final raf = board.openSync(mode: FileMode.write);
      try {
        raf.writeFromSync(
          utf8.encode(
            '${jsonEncode({'from': 'head-worker', 'body': 'dropped-head-marker'})}\n',
          ),
        );
        final filler = utf8.encode(
          '${jsonEncode({'from': 'old', 'body': '', 'pad': 'A' * 16384})}\n',
        );
        for (var i = 0; i < 140; i++) {
          raf.writeFromSync(filler);
        }
        raf.writeFromSync(
          utf8.encode(
            '${jsonEncode({'from': 'tail-worker', 'body': 'tail-message-visible'})}\n',
          ),
        );
      } finally {
        raf.closeSync();
      }

      ctrl.activeCascadeId = 'conv-ok';
      await tester.runAsync(() async {
        await tester.pumpWidget(
          _wrap(SwarmPanel(key: const ValueKey('valid'), controller: ctrl)),
        );
        final boardTab = find.text('Board (1)');
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (boardTab.evaluate().isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
        }
        expect(boardTab, findsOneWidget);
        await tester.tap(boardTab);
        await tester.pump();
      });
      // Swarm title from oversized >2 MiB swarm.json must be skipped (fallback title 'Swarm').
      expect(find.text('Swarm'), findsOneWidget);
      expect(find.textContaining('dropped-head-marker'), findsNothing);
      expect(find.textContaining('tail-message-visible'), findsOneWidget);
    },
  );

  testWidgets(
    'R2-5-5 & R2-5-8: popRouteOnce blocks same-frame double pop and AppUpdateDialog guards openInBrowser',
    (tester) async {
      // 1. Same-frame double popRouteOnce must pop only once.
      bool? dialogResult;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  dialogResult = await showDialog<bool>(
                    context: context,
                    builder: (dCtx) => AlertDialog(
                      actions: [
                        TextButton(
                          onPressed: () {
                            popRouteOnce(dCtx, true);
                            popRouteOnce(dCtx, false);
                          },
                          child: const Text('DoublePop'),
                        ),
                      ],
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('DoublePop'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(dialogResult, isTrue);

      // 2. AppUpdateDialog guards concurrent openReleasePage taps.
      var openCalls = 0;
      final openCompleter = Completer<bool>();
      final releasePayload = jsonEncode([
        {
          'tag_name': 'v9.9.9',
          'name': 'Repultion 9.9.9',
          'html_url': 'https://github.com/Gazyava-Technologies-LTD/Repultion/releases/tag/v9.9.9',
          'body': 'Notes',
          'assets': const [],
        },
      ]);
      final updater = AppUpdateController(
        currentVersion: '1.0.0',
        operatingSystem: 'linux',
        environment: const {'APPDIR': '/nix/store/test-app'},
        openUrl: (_) {
          openCalls++;
          return openCompleter.future;
        },
        httpClientFactory: () => _FakeHttpClient(
          (_) async => _FakeResponse(
            200,
            Stream.value(utf8.encode(releasePayload)),
          ),
        ),
      );
      addTearDown(updater.dispose);
      await tester.runAsync(() => updater.checkForUpdates(force: true));

      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(showAppUpdateDialog(context, updater)),
              child: const Text('ShowUpdate'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('ShowUpdate'));
      await tester.pumpAndSettle();

      final openBtn = find.text('Open release page');
      expect(openBtn, findsOneWidget);
      await tester.tap(openBtn);
      await tester.tap(openBtn, warnIfMissed: false);
      await tester.pump();
      expect(openCalls, 1);

      openCompleter.complete(true);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(AppUpdateDialog), findsNothing);
    },
  );

  testWidgets(
    'R2-4-10: PluginLogoAvatar negatively caches missing local logo across rebuilds',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('r2_4_logo_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final missingPath = p.join(tmp.path, 'missing.png');

      final checks = <String>[];
      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);

      await IOOverrides.runZoned(
        () async {
          await tester.pumpWidget(
            _wrap(
              ValueListenableBuilder<int>(
                valueListenable: tick,
                builder: (_, _, _) => PluginLogoAvatar(
                  name: 'Demo',
                  localPath: missingPath,
                  trustedRootPath: tmp.path,
                ),
              ),
            ),
          );
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          });
          await tester.pump();
          final afterFirstLoad = checks.length;
          expect(afterFirstLoad, 1);

          // Rebuilds must hit the negative cache without issuing new FS type checks.
          tick.value = 1;
          await tester.pump();
          tick.value = 2;
          await tester.pump();
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 30));
          });
          expect(checks.length, afterFirstLoad);
        },
        fseGetType: (path, followLinks) {
          if (path == missingPath) {
            checks.add(path);
            return Future.value(FileSystemEntityType.notFound);
          }
          return FileSystemEntity.type(path, followLinks: followLinks);
        },
      );
    },
  );

  test(
    'Review R2.4 #1: stray closing braces and empty matrix cells enforce _latexMaxNodes',
    () {
      final strayBraces = '}' * 60000;
      final braceNode = parseLatexExpression(strayBraces);
      expect(braceNode, isA<LatexText>());
      expect((braceNode as LatexText).text, strayBraces);

      final hugeMatrix = '\\begin{matrix}${r'&\\' * 15000}\\end{matrix}';
      final matrixNode = parseLatexExpression(hugeMatrix);
      expect(matrixNode, isA<LatexText>());
      expect((matrixNode as LatexText).text, hugeMatrix);
    },
  );

  testWidgets(
    'Review R2.4 #2: empty interactive AnsiTerminalView disables fixed itemExtent on narrow width',
    (tester) async {
      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 140,
            height: 200,
            child: AnsiTerminalView(output: '', onSendInput: (_) {}),
          ),
        ),
      );
      await tester.pump();

      final listView = tester.widget<ListView>(find.byType(ListView));
      expect(listView.itemExtent, isNull);
      final hint = find.text('Type directly. Ctrl+Shift+Tab moves focus out.');
      expect(hint, findsOneWidget);
      final hintSize = tester.getSize(hint);
      expect(hintSize.height, greaterThan(12 * 1.4 * 1.5));
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'Review R2.4 #3: _isSafeCascadeSegment rejects trailing dot/space and colon',
    () {
      expect(debugIsSafeCascadeSegment('.. '), isFalse);
      expect(debugIsSafeCascadeSegment('foo.'), isFalse);
      expect(debugIsSafeCascadeSegment('foo '), isFalse);
      expect(debugIsSafeCascadeSegment('a:b'), isFalse);
      expect(debugIsSafeCascadeSegment('conv-ok'), isTrue);
    },
  );

  test(
    'Review R2.4 #4: logo cache retries after transient error and ignores stale generation cleanup',
    () async {
      final tmp = await Directory.systemTemp.createTemp('r2_4_logo_gen_');
      addTearDown(() => tmp.delete(recursive: true));
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      final logoPath = p.join(tmp.path, 'logo.png');
      await File(logoPath).writeAsBytes(pngBytes);

      // 1. Transient FileSystemException must not poison _logoMissingCache.
      var failOnce = true;
      await IOOverrides.runZoned(
        () async {
          final first = await debugLoadLocalLogoBytes(
            logoPath,
            trustedRootPath: tmp.path,
          );
          expect(first, isNull);
          final second = await debugLoadLocalLogoBytes(
            logoPath,
            trustedRootPath: tmp.path,
          );
          expect(second, pngBytes);
        },
        fseGetType: (path, followLinks) {
          if (path == logoPath && failOnce) {
            failOnce = false;
            return Future.error(
              const FileSystemException('EMFILE', '', OSError('EMFILE', 24)),
            );
          }
          if (path == logoPath) return Future.value(FileSystemEntityType.file);
          return Future.value(FileSystemEntityType.directory);
        },
      );

      // 2. Stale generation finishing after clearPluginLogoCache must not remove new active future.
      clearPluginLogoCache();
      final gen1Completer = Completer<FileSystemEntityType>();
      final gen2Completer = Completer<FileSystemEntityType>();
      var typeCalls = 0;

      await IOOverrides.runZoned(
        () async {
          final gen1Future = debugLoadLocalLogoBytes(
            logoPath,
            trustedRootPath: tmp.path,
          );
          clearPluginLogoCache();
          final gen2FutureA = debugLoadLocalLogoBytes(
            logoPath,
            trustedRootPath: tmp.path,
          );
          gen1Completer.complete(FileSystemEntityType.notFound);
          await gen1Future;

          // After gen1 finishes, gen2's in-flight future must still be deduplicated.
          final gen2FutureB = debugLoadLocalLogoBytes(
            logoPath,
            trustedRootPath: tmp.path,
          );
          expect(identical(gen2FutureA, gen2FutureB), isTrue);

          gen2Completer.complete(FileSystemEntityType.file);
          expect(await gen2FutureA, pngBytes);
          expect(typeCalls, 2);
        },
        fseGetType: (path, followLinks) {
          if (path == logoPath) {
            typeCalls++;
            if (typeCalls == 1) return gen1Completer.future;
            if (typeCalls == 2) return gen2Completer.future;
            return Future.value(FileSystemEntityType.file);
          }
          return Future.value(FileSystemEntityType.directory);
        },
      );
    },
  );

  test(
    'Review R2.4 #5: _readBoundedSwarmJson rejects files > 2 MiB and non-files',
    () async {
      final tmp = await Directory.systemTemp.createTemp('r2_4_swarm_json_');
      addTearDown(() => tmp.delete(recursive: true));

      final bigFile = File(p.join(tmp.path, 'big.json'));
      await bigFile.writeAsString('{"title":"${'X' * (2 * 1024 * 1024)}"}');
      expect(await debugReadBoundedSwarmJson(bigFile), isNull);

      final okFile = File(p.join(tmp.path, 'ok.json'));
      await okFile.writeAsString('{"title":"small-ok"}');
      expect((await debugReadBoundedSwarmJson(okFile))?['title'], 'small-ok');

      final link = Link(p.join(tmp.path, 'link.json'));
      await link.create(okFile.path);
      expect(await debugReadBoundedSwarmJson(File(link.path)), isNull);
    },
  );

  testWidgets(
    'Review R2.4 #8: large notebook parses in Isolate.run, summarizes >32 image errors, and handles switch/unmount',
    (tester) async {
      final ctrl = _TestController();
      addTearDown(ctrl.dispose);
      final previews = FilePreviews(() => ctrl);
      const tinyPng =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

      final bigNotebook1 = jsonEncode({
        'cells': [
          {
            'cell_type': 'code',
            'execution_count': 1,
            'source': ['print("nb1")'],
            'outputs': [
              {
                'output_type': 'stream',
                'text': 'NB1_START ${'x' * 20000}',
              },
              for (var i = 0; i < 45; i++)
                {
                  'output_type': 'display_data',
                  'data': {'image/png': tinyPng},
                },
            ],
          },
        ],
      });
      final bigNotebook2 = jsonEncode({
        'cells': [
          {
            'cell_type': 'code',
            'execution_count': 2,
            'source': ['print("nb2_final")'],
            'outputs': [
              {
                'output_type': 'stream',
                'text': 'NB2_MARKER ${'y' * 20000}',
              },
            ],
          },
        ],
      });

      final diagLogs = <(String, String, String)>[];
      void sink(String level, String tag, String msg) {
        if (tag == 'NOTEBOOK_IMAGE') diagLogs.add((level, tag, msg));
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      final content = ValueNotifier(bigNotebook1);
      addTearDown(content.dispose);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          _wrap(
            ValueListenableBuilder<String>(
              valueListenable: content,
              builder: (context, json, _) => previews.buildRichFilePreview(
                context,
                'file:///workspace/big.ipynb',
                json,
                13,
              ),
            ),
          ),
        );
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (find.textContaining('NB1_START').evaluate().isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
        }
        expect(find.textContaining('NB1_START'), findsOneWidget);
        expect(diagLogs, hasLength(1));
        expect(diagLogs.single.$3, contains('Skipped 13 image(s)'));

        // Rapidly switch rawJson and unmount mid-parse without throwing.
        content.value = bigNotebook2;
        await tester.pump();
        await tester.pumpWidget(_wrap(const SizedBox.shrink()));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Review R2.4 #8 (R2-4-6): HighlightedCodeViewer fast path handles ASCII, tabs, and wide CJK lines',
    (tester) async {
      final content = [
        'short',
        'a' * 220,
        '\t' * 20 + 'tabbed',
        '日本語テストワイド文字' * 8,
      ].join('\n');
      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 300,
            height: 240,
            child: HighlightedCodeViewer(
              content: content,
              filePath: 'sample.dart',
              fontSize: 12,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('日本語テスト', findRichText: true), findsOneWidget);
    },
  );

  testWidgets(
    'Review R2.4 #8 (R2-5-9): InspectorFilesTab evicts _WorkspaceFileTree without disposed notifier errors',
    (tester) async {
      final ctrl = _TestController();
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 400,
            height: 500,
            child: InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.files,
              onTabChanged: (_) {},
              onClose: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      ctrl.cacheEvictionSignal.notifyListeners();
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );
}
