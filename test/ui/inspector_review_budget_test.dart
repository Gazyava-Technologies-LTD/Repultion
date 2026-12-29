import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector/diff_store.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _result = ComputedDiff(rawRows: [], addedCount: 1, removedCount: 1);
const _mib = 1024 * 1024;

class _ReviewController extends HermeticTestController {
  _ReviewController() : super(backend: FakeNativeBackend(nativeLoaded: false));

  @override
  String activeCascadeId = 'initial';

  @override
  List<FileDiffItem> activeDiffs = const [];

  void show(List<FileDiffItem> diffs, {String? conversation}) {
    if (conversation != null) activeCascadeId = conversation;
    activeDiffs = diffs;
    notifyListeners();
  }
}

class _DiffWorkers {
  final started = <String>[];
  final pending = <String, Completer<ComputedDiff>>{};
  int peak = 0;

  Future<ComputedDiff> compute(String original, String modified) {
    final name = original.substring(0, original.indexOf('\n'));
    expect(pending, isNot(contains(name)));
    started.add(name);
    final completer = pending[name] = Completer<ComputedDiff>();
    if (pending.length > peak) peak = pending.length;
    return completer.future;
  }

  void finish(String name) => pending.remove(name)!.complete(_result);
}

FileDiffItem _file(String name, {int size = 4200}) => FileDiffItem(
  uri: 'file:///$name.txt',
  originalContent: '$name\n${'a' * size}',
  modifiedContent: '$name\nchanged',
);

Widget _review(
  _ReviewController controller,
  _DiffWorkers workers, {
  String? focus,
}) => MaterialApp(
  home: Scaffold(
    body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: 480,
        child: InspectorPanel(
          controller: controller,
          activeTab: InspectorTab.diffs,
          onTabChanged: (_) {},
          onClose: () {},
          focusDiffUri: focus,
          debugComputeReviewDiff: workers.compute,
        ),
      ),
    ),
  ),
);

State<InspectorPanel> _state(WidgetTester tester) =>
    tester.state<State<InspectorPanel>>(find.byType(InspectorPanel));

VirtualizedReviewDiffList _list(WidgetTester tester) => tester
    .widget<VirtualizedReviewDiffList>(find.byType(VirtualizedReviewDiffList));

Future<void> _drain(WidgetTester tester, _DiffWorkers workers) async {
  var idleFrames = 0;
  for (var i = 0; i < 80; i++) {
    for (final name in workers.pending.keys.toList()) {
      workers.finish(name);
    }
    await tester.pump();
    final stats = InspectorPanel.debugReviewDiffStats(_state(tester));
    if (stats.queued == 0 && stats.running == 0) {
      if (++idleFrames == 2) return;
    } else {
      idleFrames = 0;
    }
  }
  fail('Review diff jobs did not drain');
}

void main() {
  testWidgets(
    'collapsed large files recompute summary stats without hydrating visible diff rows until expanded',
    (tester) async {
      final controller = _ReviewController()
        ..show([_file('first', size: 2), _file('second', size: 2)]);
      addTearDown(controller.dispose);
      final workers = _DiffWorkers();
      await tester.pumpWidget(_review(controller, workers));
      await tester.tap(find.byTooltip('Collapse all files'));
      await tester.pump();

      controller.show([_file('first'), _file('second')]);
      await tester.pump();
      expect(_list(tester).files.every((file) => file.collapsed), isTrue);
      // Collapsed files compute lightweight summary stats without caching full
      // visible diff rows until expanded.
      await _drain(tester, workers);
      expect(InspectorPanel.debugReviewDiffStats(_state(tester)).entries, 0);

      await tester.tap(find.text('first.txt'));
      await tester.pump();
      await _drain(tester, workers);
      await tester.tap(find.text('first.txt'));
      await tester.pump();
      expect(_list(tester).files.first.collapsed, isTrue);
      expect(_list(tester).files.first.diff.addedCount, 1);
    },
  );

  testWidgets(
    'overflow obeys entry and byte caps and retains the focused diff',
    (tester) async {
      final controller = _ReviewController();
      addTearDown(controller.dispose);
      final workers = _DiffWorkers();
      for (final (label, size, count) in [
        ('entries', 4200, 65),
        ('bytes', 600000, 20),
      ]) {
        final files = [
          for (var i = 0; i < count; i++) _file('$label$i', size: size),
        ];
        if (label == 'bytes') files.add(_file('oversized', size: 2200000));
        controller.show(files, conversation: label);
        await tester.pumpWidget(
          _review(controller, workers, focus: files.first.uri),
        );
        await _drain(tester, workers);
        for (final file in files.take(22).skip(1)) {
          await tester.ensureVisible(find.text(file.displayName));
          await tester.pump();
          await _drain(tester, workers);
          final stats = InspectorPanel.debugReviewDiffStats(_state(tester));
          expect(stats.entries, lessThanOrEqualTo(16));
          expect(stats.bytes, lessThanOrEqualTo(8 * _mib));
        }
        final stats = InspectorPanel.debugReviewDiffStats(_state(tester));
        expect(stats.entries, label == 'entries' ? 16 : 3);
        expect(_list(tester).files.first.diff.addedCount, 1);
        if (label == 'bytes') {
          expect(workers.started, isNot(contains('oversized')));
          expect(
            _list(tester).files.last.diff.rawRows.first.text,
            'Diff exceeds the Review size limit. Showing file excerpts.',
          );
        }
      }
    },
  );

  testWidgets('only two visible jobs run at once and stale work drains', (
    tester,
  ) async {
    final controller = _ReviewController()
      ..show([for (var i = 0; i < 40; i++) _file('old$i')]);
    addTearDown(controller.dispose);
    final workers = _DiffWorkers();
    await tester.pumpWidget(_review(controller, workers));
    final inspector = _state(tester);
    expect(workers.started, ['old0', 'old1']);
    expect(
      InspectorPanel.debugReviewDiffStats(inspector).queued,
      greaterThan(0),
    );
    expect(InspectorPanel.debugReviewDiffStats(inspector).queued, lessThan(38));

    workers.finish('old0');
    await tester.pump();
    expect(workers.started, ['old0', 'old1', 'old2']);
    await tester.tap(find.byTooltip('Collapse all files'));
    await tester.pump();
    expect(InspectorPanel.debugReviewDiffStats(inspector).queued, 0);

    await tester.tap(find.byTooltip('Expand all files'));
    await tester.pump();
    expect(InspectorPanel.debugReviewDiffStats(inspector).queued, greaterThan(0));

    controller.show([
      for (var i = 0; i < 40; i++) _file('new$i'),
    ], conversation: 'next');
    await tester.pump();
    expect(workers.started, ['old0', 'old1', 'old2']);
    workers.finish('old1');
    await tester.pump();
    expect(workers.started.last, 'new0');
    expect(_list(tester).files.first.diff.addedCount, 0);
    expect(
      InspectorPanel.debugReviewDiffStats(inspector).queued,
      greaterThan(0),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    for (final name in workers.pending.keys.toList()) {
      workers.finish(name);
    }
    await tester.pump();
    expect(workers.started, ['old0', 'old1', 'old2', 'new0']);
    expect(workers.peak, 2);
    expect(InspectorPanel.debugReviewDiffStats(inspector), (
      entries: 0,
      bytes: 0,
      queued: 0,
      running: 0,
    ));
    expect(tester.takeException(), isNull);
  });

  test('oversized diff stats return null instead of (0, 0) on repeat lookup', () {
    final controller = _ReviewController();
    addTearDown(controller.dispose);
    final store = ReviewDiffStore(
      readController: () => controller,
      isMounted: () => true,
      showsDiffs: () => true,
      showsOverview: () => true,
      readDiffComputer: () => null,
      onChanged: () {},
    );
    final huge = List.generate(60000, (i) => 'line_$i = $i').join('\n');
    final oversized = FileDiffItem(
      uri: 'file:///huge.txt',
      originalContent: huge,
      modifiedContent: '$huge\nextra',
    );
    // First call records the snapshot in _oversizedStatsSnapshots.
    expect(store.diffStatsOrScheduleAsync(oversized), isNull);
    expect(store.isStatsOversized(oversized.uri), isTrue);
    // Second call hits the _oversizedStatsSnapshots cache and must still return null.
    final cached = store.diffStatsOrScheduleAsync(oversized);
    expect(cached, isNull);
    expect(cached, isNot((added: 0, removed: 0)));
    expect(store.isStatsOversized(oversized.uri), isTrue);
  });
}
