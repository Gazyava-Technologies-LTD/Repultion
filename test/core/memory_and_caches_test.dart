import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/main.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/inspector/files.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _mib = 1024 * 1024;

String _payload(int length, int marker) {
  final bytes = Uint8List(length)..[1] = marker;
  return base64Encode(bytes);
}

List<TextSpan> _highlight(String line) => highlightCodeLineCached(
  line,
  brightness: Brightness.light,
  baseStyle: const TextStyle(fontSize: 13),
);

void main() {
  setUp(() {
    clearBase64DecodeCache();
    clearSyntaxLineCache();
    clearMarkdownBlockCache();
  });

  test('image cache dimensions scale with DPR and clamp', () {
    expect(boundedImageCachePxForDpr(700, 1), 700);
    expect(boundedImageCachePxForDpr(700, 2), 1400);
    expect(boundedImageCachePxForDpr(700, 3), 1920);
    expect(boundedImageCachePxForDpr(700, 3, maxPx: 2560), 2100);
    expect(boundedImageCachePxForDpr(20.1, 2), 41);
    expect(boundedImageCachePxForDpr(0.01, 1), 1);
    expect(boundedImageCachePxForDpr(1e308, 3), 1920);
    expect(boundedImageCachePxForDpr(double.infinity, 2), isNull);
    expect(boundedImageCachePxForDpr(0, 2), isNull);
    expect(boundedImageCachePxForDpr(600, double.nan), isNull);
    expect(boundedImageCachePxForDpr(600, -1), isNull);
    expect(boundedImageCachePxForDpr(600, 1, maxPx: 0), isNull);
  });

  test('base64 cache uses compact keys and evicts by entry count', () {
    final first = _payload(24, 0);
    final second = _payload(24, 1);
    final firstHit = decodeBase64Cached(first);
    final secondHit = decodeBase64Cached(second);
    expect(decodeBase64Cached(_payload(24, 0)), same(firstHit));
    expect(secondHit, base64Decode(second));
    expect(secondHit, isNot(same(firstHit)));
    expect(
      base64DecodeCacheKeys,
      everyElement(
        isA<
          ({int length, int hash1, int hash2, int first, int middle, int last})
        >(),
      ),
    );
    for (var i = 2; i <= 64; i++) {
      decodeBase64Cached(_payload(24, i));
    }
    expect(base64DecodeCacheEntryCount, 64);
    expect(base64DecodeCacheBytes, 64 * 24);
    expect(decodeBase64Cached(first), same(firstHit));
    expect(decodeBase64Cached(second), isNot(same(secondHit)));
  });

  test('base64 cache evicts by bytes and skips oversized payloads', () {
    final first = _payload(3 * _mib, 1);
    final second = _payload(3 * _mib, 2);
    final firstHit = decodeBase64Cached(first);
    final secondHit = decodeBase64Cached(second);
    expect(decodeBase64Cached(first), same(firstHit));
    decodeBase64Cached(_payload(3 * _mib, 3));
    expect(base64DecodeCacheEntryCount, 2);
    expect(base64DecodeCacheBytes, 6 * _mib);
    expect(decodeBase64Cached(first), same(firstHit));
    expect(decodeBase64Cached(second), isNot(same(secondHit)));

    final oversized = _payload(3 * _mib + 1, 4);
    final bytes = decodeBase64Cached(oversized);
    expect(bytes, hasLength(3 * _mib + 1));
    expect(decodeBase64Cached(oversized), isNot(same(bytes)));
    expect(base64DecodeCacheEntryCount, 2);
    expect(base64DecodeCacheBytes, 6 * _mib);

    clearBase64DecodeCache();
    expect(base64DecodeCacheEntryCount, 0);
    expect(base64DecodeCacheBytes, 0);
  });

  test('syntax LRU respects entry count and estimated bytes', () {
    final first = _highlight('0');
    final second = _highlight('1');
    expect(_highlight('0'), same(first));
    for (var i = 2; i <= 2048; i++) {
      _highlight('$i');
    }
    expect(syntaxLineCacheEntryCount, 2048);
    expect(_highlight('0'), same(first));
    expect(_highlight('1'), isNot(same(second)));
    clearSyntaxLineCache();

    for (var i = 0; i < 2048; i++) {
      _highlight('// ${'x' * 480} $i');
    }
    expect(syntaxLineCacheEntryCount, lessThan(2048));
    expect(syntaxLineCacheBytes, inInclusiveRange(2 * _mib - 4096, 2 * _mib));
    clearSyntaxLineCache();
    expect(syntaxLineCacheEntryCount, 0);
    expect(syntaxLineCacheBytes, 0);
  });

  testWidgets('Markdown skips streaming text and respects both limits', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: AgyMarkdownView(data: 'Streaming reply', isStreaming: true),
      ),
    );
    expect(find.text('Streaming reply', findRichText: true), findsOneWidget);
    expect(markdownBlockCacheEntryCount, 0);
    expect(markdownBlockCacheBytes, 0);

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            for (var i = 0; i < 100; i++) {
              parseBlocksForTest('Reply $i');
            }
            expect(markdownBlockCacheEntryCount, 96);
            clearMarkdownBlockCache();
            for (var i = 0; i < 24; i++) {
              parseBlocksForTest('```text\n${'x' * 30000}$i\n```');
            }
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(markdownBlockCacheEntryCount, lessThan(24));
    expect(
      markdownBlockCacheBytes,
      inInclusiveRange(2 * _mib - 121000, 2 * _mib),
    );
    clearMarkdownBlockCache();
    expect(markdownBlockCacheEntryCount, 0);
    expect(markdownBlockCacheBytes, 0);
  });

  testWidgets(
    'app routes evict render caches on memory pressure and tray minimize',
    (tester) async {
      final controller = _CacheController();
      var evictions = 0;
      controller.cacheEvictionSignal.addListener(() => evictions++);
      await tester.pumpWidget(AgyClientApp(controller: controller));
      final navigator = Navigator.of(tester.element(find.byType(AgyAppShell)));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute(
            builder: (context) => Material(
              child: Column(
                children: [
                  const AgyMarkdownView(data: 'Completed reply'),
                  Expanded(child: _inspector(controller)),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final inspector = tester.state<State<InspectorPanel>>(
        find.byType(InspectorPanel),
      );
      void expectEvicted() {
        expect(base64DecodeCacheEntryCount, 0);
        expect(markdownBlockCacheEntryCount, 0);
        expect(syntaxLineCacheEntryCount, 0);
        expect(InspectorPanel.debugDiffCacheStats(inspector), (
          entries: 0,
          bytes: 0,
        ));
      }

      decodeBase64Cached('YWJj');
      _highlight('final value = 42;');
      expect(InspectorPanel.debugDiffCacheStats(inspector).entries, 1);
      expect(markdownBlockCacheEntryCount, 1);
      tester.binding.handleMemoryPressure();
      expect(evictions, 1);
      expectEvicted();

      controller.showDiffs([
        const FileDiffItem(
          uri: 'file:///new.txt',
          originalContent: 'a',
          modifiedContent: 'b\n',
        ),
      ]);
      await tester.pump();
      parseBlocksForTest('Another completed reply');
      decodeBase64Cached('ZGVm');
      _highlight('final value = 43;');
      expect(InspectorPanel.debugDiffCacheStats(inspector).entries, 1);
      expect(markdownBlockCacheEntryCount, 1);
      controller.setInTray(true);
      controller.setInTray(true);
      expect(evictions, 2);
      expectEvicted();
      await tester.pump();
      expectEvicted();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('pushed routes and dialogs inherit the tray ticker mode', (
    tester,
  ) async {
    final controller = _CacheController();
    await tester.pumpWidget(AgyClientApp(controller: controller));
    final shell = tester.element(find.byType(AgyAppShell));
    const route = Key('route');
    const dialog = Key('dialog');
    unawaited(
      Navigator.of(shell).push<void>(
        MaterialPageRoute(builder: (context) => const SizedBox(key: route)),
      ),
    );
    await tester.pumpAndSettle();
    bool tickerMode(Key key) =>
        TickerMode.valuesOf(tester.element(find.byKey(key))).enabled;
    expect(tickerMode(route), isTrue);
    controller.setInTray(true);
    await tester.pump();
    expect(tickerMode(route), isFalse);
    controller.setInTray(false);
    await tester.pump();
    expect(tickerMode(route), isTrue);

    unawaited(
      showDialog<void>(
        context: tester.element(find.byKey(route)),
        builder: (context) => const AlertDialog(key: dialog),
      ),
    );
    await tester.pumpAndSettle();
    expect(tickerMode(dialog), isTrue);
    controller.setInTray(true);
    await tester.pump();
    expect(tickerMode(dialog), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'chat and workspace changes evict; confirmed cloud drafts are pruned',
    (tester) async {
      final controller = _CacheController(running: true);
      try {
        await controller.initialize();
        await tester.pump();
        var evictions = 0;
        controller.cacheEvictionSignal.addListener(() => evictions++);
        await controller.selectConversation('one');
        expect(evictions, 1);
        await controller.reloadActiveConversation();
        expect(evictions, 1);
        await controller.openWorkspace('file:///other');
        expect(evictions, 2);
        controller.startNewDraft();
        expect(evictions, 3);

        controller.setExecutionMode('cloud');
        expect(await controller.createNewConversation(), 'cloud-draft');
        expect(controller.debugSessionCloudConversationCount, 1);
        expect(controller.conversations.single.isCloud, isTrue);
        await tester.pump();
        controller.cloudSummaries = {
          'cloud-draft': {
            'isCloud': true,
            'summary': 'Confirmed on the server',
          },
        };
        await controller.refreshConversations();
        expect(controller.debugSessionCloudConversationCount, 0);
        expect(
          controller.conversations.single.title,
          'Confirmed on the server',
        );
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets('Review evicts stale snapshots and caps retained diffs', (
    tester,
  ) async {
    final controller = _CacheController();
    addTearDown(controller.dispose);
    controller.showDiffs([
      for (var i = 0; i < 65; i++)
        FileDiffItem(
          uri: 'file:///change$i.txt',
          originalContent: 'a',
          modifiedContent: 'b',
        ),
    ]);
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: _inspector(controller))),
    );
    final inspector = tester.state<State<InspectorPanel>>(
      find.byType(InspectorPanel),
    );
    expect(InspectorPanel.debugDiffCacheStats(inspector).entries, 64);
    expect(find.text('change0.txt'), findsWidgets);

    controller.showDiffs([
      FileDiffItem(
        uri: 'file:///huge.txt',
        originalContent: '${'before\n' * 82000}old',
        modifiedContent: '${'before\n' * 82000}new',
      ),
    ]);
    await tester.pump();
    expect(InspectorPanel.debugDiffCacheStats(inspector), (
      entries: 0,
      bytes: 0,
    ));
    expect(find.text('huge.txt'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Files reloads discarded collapsed directories', (tester) async {
    // Test cache eviction independently of the per-directory watch policy:
    // unwatched folders now reload on every reopen, even with cached rows.
    // Recursive watch mode isolates the cache-hit/read-again assertions below.
    final previousWatchMode = debugForcePerDirectoryFileWatch;
    debugForcePerDirectoryFileWatch = false;
    addTearDown(() => debugForcePerDirectoryFileWatch = previousWatchMode);
    const root = 'file:///cache-root';
    const large = '$root/large';
    const small = '$root/small';
    final controller = _CacheController(running: true)
      ..directories = {
        root: [
          {'uri': large, 'fileType': 'DIRECTORY'},
          {'uri': small, 'fileType': 'DIRECTORY'},
        ],
        large: [
          for (var i = 0; i < 4097; i++) {'uri': '$large/item$i.txt'},
        ],
        small: [
          {'uri': '$small/small.txt'},
        ],
      };
    try {
      await controller.initialize();
      await controller.openWorkspace(root);
      await tester.pumpWidget(
        MaterialApp(home: _inspector(controller, tab: InspectorTab.files)),
      );
      Future<void> toggle(String label) async {
        await tester.tap(find.text(label));
        await tester.pump();
      }

      await toggle('large');
      await toggle('large');
      await toggle('large');
      expect(
        controller.directoryReads.where((uri) => uri == large),
        hasLength(2),
      );
      await toggle('large');
      await toggle('small');
      await toggle('small');
      await toggle('small');
      expect(
        controller.directoryReads.where((uri) => uri == small),
        hasLength(1),
      );
      await toggle('small');

      controller.handleMemoryPressure();
      await tester.pump();
      await toggle('small');
      expect(
        controller.directoryReads.where((uri) => uri == small),
        hasLength(2),
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    }
  });
}

Widget _inspector(
  AgyController controller, {
  InspectorTab tab = InspectorTab.diffs,
}) => InspectorPanel(
  controller: controller,
  activeTab: tab,
  onTabChanged: (_) {},
  onClose: () {},
);

class _CacheController extends HermeticTestController {
  _CacheController({bool running = false})
    : super(
        backend: FakeNativeBackend(
          nativeLoaded: false,
          serverState: running ? 'running' : 'stopped',
        ),
      );

  Map<String, dynamic> cloudSummaries = const {};
  Map<String, List<Map<String, dynamic>>> directories = const {};
  final directoryReads = <String>[];

  @override
  List<FileDiffItem> activeDiffs = const [
    FileDiffItem(
      uri: 'file:///initial.txt',
      originalContent: 'before',
      modifiedContent: 'after',
    ),
  ];

  void showDiffs(List<FileDiffItem> diffs) {
    activeDiffs = diffs;
    notifyListeners();
  }

  @override
  Future<void> loadGeminiUserSettings() async {}

  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'ReadDir') {
      final uri = body['uri'] as String;
      directoryReads.add(uri);
      return {'entries': directories[uri] ?? const []};
    }
    return switch (method) {
      'StartCascade' => {'cascadeId': 'cloud-draft'},
      'GetAllCascadeTrajectories' => {'trajectorySummaries': cloudSummaries},
      _ => {},
    };
  }
}
