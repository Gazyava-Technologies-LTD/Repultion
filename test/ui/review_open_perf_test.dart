import 'package:agy_client/core/models.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/inspector/review.dart';
import 'package:agy_client/ui/pages/inspector/review_cache.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _PerfReviewController extends HermeticTestController {
  _PerfReviewController()
    : super(
        backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
      );

  @override
  String? get activeCascadeId => 'perf-conv';

  List<FileDiffItem> _diffs = const [];

  @override
  List<FileDiffItem> get activeDiffs => _diffs;

  List<ChatStep> _steps = const [];

  @override
  List<ChatStep> get activeSteps => _steps;

  @override
  List<ChatStep> get activeVisibleSteps => _steps;

  void seed(List<ChatStep> steps, List<FileDiffItem> diffs) {
    _steps = steps;
    _diffs = diffs;
    notifyListeners();
  }

  @override
  Future<void> refreshActiveDiffs() async {}
}

String _makeLargeDartFile(
  int fileIndex,
  int lineCount, {
  required bool modified,
}) {
  final buf = StringBuffer();
  for (var i = 0; i < lineCount; i++) {
    if (modified && (i == 40 || i == 41 || i == 250 || i == 700)) {
      buf.writeln(
        '  final updatedValue$fileIndex = computeResult($i, "$fileIndex"); // edited',
      );
    } else {
      buf.writeln(
        '  final value_${fileIndex}_$i = someFunctionCall($i, "payload_$fileIndex");',
      );
    }
  }
  return buf.toString();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Review uses single-sliver lazy virtualization and reopens instantly from shared diff cache',
    (tester) async {
      clearReviewDiffSharedCache();
      addTearDown(clearReviewDiffSharedCache);
      addTearDown(disposeReviewDiffWorkers);
      tester.view.physicalSize = const Size(1440, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = _PerfReviewController();
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final steps = <ChatStep>[
        for (var i = 0; i < 30; i++) ...[
          ChatStep(
            index: i * 3,
            kind: ChatStepKind.userInput,
            rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
            status: 'CORTEX_STEP_STATUS_DONE',
            text: 'User prompt turn $i',
          ),
          ChatStep(
            index: i * 3 + 1,
            kind: ChatStepKind.codeAction,
            rawType: 'CORTEX_STEP_TYPE_CODE_ACTION',
            status: 'CORTEX_STEP_STATUS_DONE',
            text: 'lib/file_${i % 25}.dart',
            fileUri: 'file:///D:/repo/lib/file_${i % 25}.dart',
            subtitle: '+4 -4',
          ),
          ChatStep(
            index: i * 3 + 2,
            kind: ChatStepKind.plannerResponse,
            rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            status: 'CORTEX_STEP_STATUS_DONE',
            text: 'Updated `lib/file_${i % 25}.dart`.',
          ),
        ],
      ];

      final diffs = <FileDiffItem>[
        for (var i = 0; i < 25; i++)
          FileDiffItem(
            uri: 'file:///D:/repo/lib/file_$i.dart',
            originalContent: _makeLargeDartFile(i, 900, modified: false),
            modifiedContent: _makeLargeDartFile(i, 900, modified: true),
          ),
      ];
      ctrl.seed(steps, diffs);

      await tester.pumpWidget(
        MaterialApp(
          supportedLocales: supportedUiLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: AgyAppShell(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      final shellState = tester.state(find.byType(AgyAppShell)) as dynamic;
      shellState.openInspectorTab(InspectorTab.diffs);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));

      expect(find.byType(InspectorReviewTab), findsOneWidget);
      // Single flat lazy sliver instead of N*4 eager slivers.
      expect(
        find.descendant(
          of: find.byType(VirtualizedReviewDiffList),
          matching: find.byWidgetPredicate(
            (w) => w is SliverList || w is SliverVariedExtentList,
          ),
        ),
        findsOneWidget,
      );
      // Offscreen file #24 must not be eagerly mounted on Frame 1.
      expect(
        find.descendant(
          of: find.byType(VirtualizedReviewDiffList),
          matching: find.text('file_24.dart'),
        ),
        findsNothing,
      );

      // Wait for background worker pool to populate the shared diff cache.
      await tester.runAsync(() async {
        for (var i = 0; i < 80; i++) {
          if (lookupSharedInspectorDiff(
                diffs.first.originalContent,
                diffs.first.modifiedContent,
              ) !=
              null) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      });
      await tester.pump();

      final cachedFirst = lookupSharedInspectorDiff(
        diffs.first.originalContent,
        diffs.first.modifiedContent,
      );
      expect(cachedFirst, isNotNull);
      expect(cachedFirst!.addedCount, 4);
      expect(cachedFirst.removedCount, 4);

      // Close and reopen Review: first file must render immediately from cache.
      shellState.updateShell(() => shellState.inspectorOpen = false);
      await tester.pumpAndSettle();
      shellState.openInspectorTab(InspectorTab.diffs);
      await tester.pump();

      final reviewList = tester.widget<VirtualizedReviewDiffList>(
        find.byType(VirtualizedReviewDiffList),
      );
      expect(reviewList.files.first.loading, isFalse);
      expect(reviewList.files.first.diff.addedCount, 4);
      expect(reviewList.files.first.diff.removedCount, 4);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  test(
    'in-flight computeInspectorDiff does not repopulate shared cache after clear',
    () async {
      clearReviewDiffSharedCache();
      addTearDown(clearReviewDiffSharedCache);
      addTearDown(disposeReviewDiffWorkers);

      final orig = _makeLargeDartFile(99, 900, modified: false);
      final mod = _makeLargeDartFile(99, 900, modified: true);

      final future = computeInspectorDiff(orig, mod);
      // Simulate memory-pressure eviction while the worker isolate is running.
      clearReviewDiffSharedCache();

      final diff = await future;
      expect(diff.addedCount, 4);
      expect(diff.removedCount, 4);
      expect(lookupSharedInspectorDiff(orig, mod), isNull);
    },
  );
}
