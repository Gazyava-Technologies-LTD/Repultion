import 'package:agy_client/core/models.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/code_syntax.dart';
import 'package:agy_client/ui/widgets/file_icon.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _UxTestController extends HermeticTestController {
  _UxTestController() : super(backend: FakeNativeBackend());

  @override
  String? activeCascadeId = 'main-chat';

  @override
  ServerStatus get serverStatus =>
      const ServerStatus(state: 'running', port: 9123);

  @override
  List<ChatStep> activeSteps = const [];

  @override
  List<FileDiffItem> activeDiffs = const [];

  @override
  List<ConversationSummary> conversations = const [];

  @override
  List<({String cascadeId, String title})> sideQuestions = const [];

  @override
  String? splitCascadeId;

  @override
  bool splitIsSideQuestion = false;

  @override
  List<ChatStep> splitVisibleSteps = const [];

  final List<String> openedSplits = [];

  @override
  Future<void> openSplitConversation(
    String cascadeId, {
    bool isSideQuestion = false,
  }) async {
    openedSplits.add(cascadeId);
    splitCascadeId = cascadeId;
    splitIsSideQuestion = isSideQuestion;
    notifyListeners();
  }
}

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

void main() {
  testWidgets(
    'Overview Review totals stay stable across 70 large diffs without eviction loops',
    (tester) async {
      final ctrl = _UxTestController();
      addTearDown(ctrl.dispose);

      // 70 large diffs exceed _diffCacheMaxEntries (64), previously causing
      // infinite eviction-recompute oscillations on Overview.
      ctrl.activeDiffs = [
        for (var i = 0; i < 70; i++)
          FileDiffItem(
            uri: 'file:///workspace/file_$i.dart',
            originalContent: 'file_$i\n${'a' * 4500}',
            modifiedContent: 'file_$i\nchanged',
          ),
      ];

      final callsByName = <String, int>{};
      Future<ComputedDiff> compute(String original, String modified) async {
        final name = original.substring(0, original.indexOf('\n'));
        callsByName[name] = (callsByName[name] ?? 0) + 1;
        return const ComputedDiff(rawRows: [], addedCount: 2, removedCount: 1);
      }

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 360,
            child: InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.overview,
              onTabChanged: (_) {},
              onClose: () {},
              debugComputeReviewDiff: compute,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('+140'), findsOneWidget);
      expect(find.text('-70'), findsOneWidget);
      // Each file must be computed exactly once — zero re-queuing loops.
      expect(callsByName.length, 70);
      expect(callsByName.values.every((c) => c == 1), isTrue);

      final state = tester.state<State<InspectorPanel>>(
        find.byType(InspectorPanel),
      );
      // Overview must render as a compact floating card sized to its content,
      // NOT a monolithic full-height slab stretching to the bottom of the window.
      final cardHeight = tester
          .getSize(find.byKey(const ValueKey('overview-floating-card')))
          .height;
      expect(cardHeight, lessThan(600));

      // Overview must not retain heavy visible diff rows.
      expect(InspectorPanel.debugReviewDiffStats(state).entries, 0);
    },
  );

  testWidgets(
    'Overview deduplicates and collapses Artifacts, shows Subagents & Side Questions See all, and supports Insert to main conversation',
    (tester) async {
      final ctrl = _UxTestController();
      addTearDown(ctrl.dispose);

      ctrl.activeSteps = [
        for (var i = 0; i < 12; i++)
          ChatStep(
            index: i,
            kind: ChatStepKind.codeAction,
            rawType: 'CODE_ACTION',
            status: 'DONE',
            title: 'Artifact',
            text: 'dump_schema.py',
            fileUri: 'file:///workspace/dump_schema.py',
            isArtifact: true,
          ),
        const ChatStep(
          index: 12,
          kind: ChatStepKind.codeAction,
          rawType: 'CODE_ACTION',
          status: 'DONE',
          title: 'Artifact',
          text: 'dump_opcodes.py',
          fileUri: 'file:///workspace/dump_opcodes.py',
          isArtifact: true,
        ),
      ];

      ctrl.conversations = const [
        ConversationSummary(
          cascadeId: 'sub-1',
          trajectoryId: 'sub-1',
          title: 'Codebase Researcher',
          parentConversationId: 'main-chat',
          isSubagent: true,
        ),
        ConversationSummary(
          cascadeId: 'sub-2',
          trajectoryId: 'sub-2',
          title: 'Icon Designer',
          parentConversationId: 'main-chat',
          isSubagent: true,
        ),
      ];

      ctrl.sideQuestions = [
        for (var i = 1; i <= 6; i++)
          (cascadeId: 'sq-$i', title: 'Side question topic $i'),
      ];

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 360,
            height: 760,
            child: InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.overview,
              onTabChanged: (_) {},
              onClose: () {},
              onOpenPlugins: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Subagents section collapsed by default with count 2.
      expect(find.text('Subagents'), findsOneWidget);
      expect(find.text('Codebase Researcher'), findsNothing);
      await tester.tap(find.text('Subagents'));
      await tester.pumpAndSettle();
      expect(find.text('Codebase Researcher'), findsOneWidget);
      await tester.tap(find.text('Subagents'));
      await tester.pumpAndSettle();

      // Side Questions shows first 4 + "See all".
      expect(find.text('Side question topic 1'), findsOneWidget);
      expect(find.text('Side question topic 4'), findsOneWidget);
      expect(find.text('Side question topic 5'), findsNothing);
      expect(find.text('See all'), findsOneWidget);

      await tester.tap(find.text('See all'));
      await tester.pumpAndSettle();
      expect(find.text('Side question topic 6'), findsOneWidget);

      // Insert first Side Question directly into main conversation draft.
      await tester.tap(find.byTooltip('Insert to main conversation').first);
      await tester.pumpAndSettle();
      expect(
        ctrl.getDraftText('main-chat'),
        contains('@[Side question topic 1](conversation://sq-1)'),
      );
      // Dismiss the confirmation SnackBar before tapping rows near the bottom.
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      // Artifacts deduplicated from 13 steps down to 2 unique files and collapsed by default.
      await tester.scrollUntilVisible(
        find.text('Artifacts'),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Artifacts'), findsOneWidget);
      expect(find.text('dump_schema.py'), findsNothing);
      await tester.tap(find.text('Artifacts'));
      await tester.pumpAndSettle();
      expect(find.text('dump_schema.py'), findsOneWidget);
      expect(find.text('dump_opcodes.py'), findsOneWidget);
    },
  );

  testWidgets('SplitChatPane inserts Side Question into main conversation', (
    tester,
  ) async {
    final ctrl = _UxTestController()
      ..splitCascadeId = 'sq-42'
      ..splitIsSideQuestion = true
      ..sideQuestions = const [
        (cascadeId: 'sq-42', title: 'Cluster Architecture'),
      ]
      ..splitVisibleSteps = const [
        ChatStep(
          index: 0,
          kind: ChatStepKind.plannerResponse,
          rawType: 'PLANNER_RESPONSE',
          status: 'DONE',
          text: 'Here is the analysis.',
        ),
      ];
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 400,
          height: 600,
          child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Header insert button inserts one conversation:// link into main draft.
    final headerInsert = find.byKey(const ValueKey('split_header_insert_to_main'));
    expect(headerInsert, findsOneWidget);
    await tester.tap(headerInsert);
    await tester.pumpAndSettle();
    expect(
      ctrl.getDraftText('main-chat'),
      '@[Cluster Architecture](conversation://sq-42) ',
    );

    // Reply action bar insert button also inserts one conversation:// link.
    final stepInsert = find.byKey(const ValueKey('step_insert_to_main'));
    expect(stepInsert, findsOneWidget);
    await tester.tap(stepInsert);
    await tester.pumpAndSettle();
    expect(
      ctrl.getDraftText('main-chat'),
      '@[Cluster Architecture](conversation://sq-42) @[Cluster Architecture](conversation://sq-42) ',
    );
  });

  testWidgets(
    'Composer renders inline command icons and autocompletes /commands mid-input',
    (tester) async {
      final ctrl = _UxTestController();
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrap(
          ChatPage(
            controller: ctrl,
            sidebarCollapsed: false,
            onToggleSidebar: () {},
            inspectorOpen: false,
            inspectorTab: InspectorTab.overview,
            onOpenInspectorTab: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      final field = find.byType(TextField);
      // 1. Mid-input slash autocomplete via explicit Actions preserves prefix text.
      await tester.enterText(field, 'please run');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Add context'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Actions'));
      await tester.pumpAndSettle();
      await tester.enterText(field, 'please run /pl');
      await tester.pumpAndSettle();
      expect(find.text('plan'), findsOneWidget);

      await tester.tap(find.text('plan'));
      await tester.pumpAndSettle();
      final controller = tester.widget<TextField>(field).controller!;
      expect(controller.text, 'please run /plan ');

      // 2. Inline command icon WidgetSpan renders directly inside EditableText
      // while preserving exact 1:1 UTF-16 length with value.text.
      await tester.enterText(field, '/goal fix everything');
      await tester.pumpAndSettle();
      final editable = tester.widget<EditableText>(find.byType(EditableText));
      final span = editable.controller.buildTextSpan(
        context: tester.element(find.byType(EditableText)),
        style: const TextStyle(fontSize: 14),
        withComposing: false,
      );
      expect(span.toPlainText().length, editable.controller.text.length);
      expect(
        find.descendant(
          of: find.byType(EditableText),
          matching: find.byIcon(Symbols.timer_rounded),
        ),
        findsOneWidget,
      );

      // 3. Regular file paths do NOT render command icons.
      await tester.enterText(field, 'edit lib/ui/pages/chat_page.dart');
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(EditableText),
          matching: find.byIcon(Symbols.timer_rounded),
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'WorkStepsGroupCard ticks smoothly every second even after earlier steps completed, and virtualizes huge expanded diffs',
    (tester) async {
      var now = DateTime.utc(2026, 12, 25, 12, 0, 4);
      final fakeClock = Clock(() => now);
      final start = now.subtract(const Duration(seconds: 4));
      final earlierDone = start.add(const Duration(seconds: 2));
      final bigDiff = List.generate(1500, (i) => '+ line $i').join('\n');

      await withClock(fakeClock, () async {
        String? openedUri;
        await tester.pumpWidget(
          _wrap(
            WorkStepsGroupCard(
              steps: [
                ChatStep(
                  index: 0,
                  kind: ChatStepKind.codeAction,
                  rawType: 'CODE_ACTION',
                  status: 'DONE',
                  title: 'Edited',
                  text: 'big_file.py',
                  subtitle: '+1500 -0',
                  fileUri: 'file:///workspace/big_file.py',
                  codeOrOutput: bigDiff,
                  startedAt: start,
                  completedAt: earlierDone,
                ),
                ChatStep(
                  index: 1,
                  kind: ChatStepKind.runCommand,
                  rawType: 'RUN_COMMAND',
                  status: 'RUNNING',
                  title: 'Running tests',
                  text: 'flutter test',
                  startedAt: earlierDone,
                ),
              ],
              showThinking: true,
              codeFontSize: 13,
              isActiveTurn: true,
              focusTitle: 'Verifying changes',
              onOpenFile: (uri) => openedUri = uri,
            ),
          ),
        );
        await tester.pump();

        // Must NOT freeze at 2s (earlierDone - start); must show exact 4s.
        expect(find.text('Verifying changes  2s'), findsNothing);
        expect(find.text('Verifying changes  4s'), findsOneWidget);

        // Advance fake clock and periodic timer to verify ticking each second.
        now = now.add(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('Verifying changes  5s'), findsOneWidget);

        now = now.add(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('Verifying changes  6s'), findsOneWidget);

        // Expand the 1500-line codeAction step — must virtualize via ListView
        // (NOT create 1500 SelectableText widgets!).
        await tester.tap(find.text('big_file.py'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(SelectableText), findsNothing);
        expect(find.byType(ListView), findsOneWidget);
        expect(find.text('+ line 0'), findsOneWidget);

        // Direct "Open file" action works even on expandable rows.
        await tester.tap(find.byTooltip('Open file'));
        await tester.pump();
        expect(openedUri, 'file:///workspace/big_file.py');

        // Stop active timers before test teardown.
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );

  testWidgets('AgyFileIcon resolves Antigravity icons for all file types and #L fragments', (
    tester,
  ) async {
    late Brightness brightness;
    late ColorScheme scheme;
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) {
            brightness = Theme.of(context).brightness;
            scheme = Theme.of(context).colorScheme;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    IconData iconFor(String path, {bool dir = false}) => AgyFileIcon.resolve(
      path,
      isDirectory: dir,
      expanded: false,
      brightness: brightness,
      scheme: scheme,
    ).$1;

    expect(iconFor('repultion.exe'), Symbols.settings_applications_rounded);
    expect(iconFor('file:///d:/build/repultion.exe'), Symbols.settings_applications_rounded);
    expect(iconFor('verify_svg_fit.py'), Symbols.data_object_rounded);
    expect(iconFor('file:///d:/repo/main.dart#L10-L20'), Symbols.flutter_dash_rounded);
    expect(iconFor('d:/repo/service.rs#L42'), Symbols.settings_suggest_rounded);
    expect(iconFor('Dockerfile'), Symbols.view_in_ar_rounded);
    expect(iconFor('CMakeLists.txt'), Symbols.build_rounded);
    expect(iconFor('flake.nix'), Symbols.ac_unit_rounded);
    expect(iconFor('pubspec.lock'), Symbols.lock_rounded);
    expect(iconFor('README.md'), Symbols.article_rounded);
    expect(iconFor('spec.pdf'), Symbols.picture_as_pdf_rounded);
    expect(iconFor('archive.zip'), Symbols.folder_zip_rounded);
    expect(iconFor('font.ttf'), Symbols.font_download_rounded);
    expect(iconFor('index.html'), Symbols.html_rounded);
    expect(iconFor('theme.css'), Symbols.css_rounded);
    expect(iconFor('api.proto'), Symbols.hub_rounded);
    expect(iconFor('schema.sql'), Symbols.storage_rounded);
    expect(iconFor('cert.pem'), Symbols.vpn_key_rounded);
    expect(iconFor('demo.mp4'), Symbols.movie_rounded);
    expect(iconFor('clip.mp3'), Symbols.audio_file_rounded);
    expect(iconFor('libagy_core.so'), Symbols.extension_rounded);
    expect(iconFor('LICENSE'), Symbols.gavel_rounded);
    expect(iconFor('.env.local'), Symbols.tune_rounded);
  });
}
