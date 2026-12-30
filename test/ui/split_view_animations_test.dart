import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/shell/layout.dart';
import 'package:agy_client/ui/shell/workspace.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _SplitAnimTestController extends HermeticTestController {
  _SplitAnimTestController({required super.backend});

  void seedConversations(List<ConversationSummary> items) {
    conversationState.conversations = items;
  }

  void seedSplitSideQuestionSteps(
    String cascadeId,
    List<ChatStep> steps, {
    required int forkCount,
  }) {
    conversationState.sideQuestionForkStepCounts[cascadeId] = forkCount;
    conversationState.splitStepsByIndex.clear();
    for (final s in steps) {
      conversationState.splitStepsByIndex[s.index] = s;
    }
    conversationState.invalidateSteps(split: true);
  }

  void setSplitRunState(
    String cascadeId, {
    required String status,
    required bool idle,
  }) {
    conversationState.setRunState(cascadeId, (status: status, idle: idle));
    chatController.notifyConversationSlices(split: true, cascadeId: cascadeId);
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'GetAuthStatus') {
      return {
        'authResult': {'hasValidAuth': true},
      };
    }
    if (method == 'GetCascadeModelConfigData') {
      return {'clientModelConfigs': const <dynamic>[]};
    }
    if (method == 'GetCascadeTrajectorySteps') {
      return {'steps': const <dynamic>[]};
    }
    if (method == 'GetAllCascadeTrajectories') {
      return {
        'trajectorySummaries': {
          'split-a': {
            'trajectoryId': 'traj-a',
            'summary': 'First Split',
            'lastModifiedTime': '2026-12-30T20:00:00Z',
          },
          'split-b': {
            'trajectoryId': 'traj-b',
            'summary': 'Second Split',
            'lastModifiedTime': '2026-12-30T20:01:00Z',
          },
        },
      };
    }
    return const {};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget wrap(Widget child) => MaterialApp(
    supportedLocales: supportedUiLocales,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: Scaffold(body: child),
  );

  group('Split View animations', () {
    testWidgets(
      'WorkspacePanel keeps full opacity at rest and fades smoothly near edge while closing',
      (tester) async {
        await tester.pumpWidget(
          wrap(
            const Row(
              children: [
                WorkspacePanel(
                  width: 360,
                  targetWidth: 360,
                  alignment: Alignment.centerLeft,
                  child: SizedBox(width: 360, child: Text('Split body')),
                ),
              ],
            ),
          ),
        );
        expect(find.text('Split body'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(WorkspacePanel),
            matching: find.byType(Opacity),
          ),
          findsNothing,
        );

        // Closing at 17.5% width -> keeps closing child mounted with ~0.5 edge opacity.
        await tester.pumpWidget(
          wrap(
            const Row(
              children: [
                WorkspacePanel(
                  width: 63,
                  targetWidth: 0,
                  alignment: Alignment.centerLeft,
                  child: null,
                ),
              ],
            ),
          ),
        );
        expect(find.text('Split body'), findsOneWidget);
        final opacity = tester.widget<Opacity>(
          find.descendant(
            of: find.byType(WorkspacePanel),
            matching: find.byType(Opacity),
          ),
        );
        expect(opacity.opacity, closeTo(0.5, 0.02));
      },
    );

    testWidgets(
      'WorkspacePanelSwitcher uses ExpressiveSlidingToggle and preserves selection semantics',
      (tester) async {
        var inspectorSelected = false;
        await tester.pumpWidget(
          wrap(
            StatefulBuilder(
              builder: (context, setState) => SizedBox(
                width: 320,
                child: WorkspacePanelSwitcher(
                  inspectorSelected: inspectorSelected,
                  onSelect: (v) => setState(() => inspectorSelected = v),
                ),
              ),
            ),
          ),
        );

        expect(find.byType(ExpressiveSlidingToggle<bool>), findsOneWidget);

        bool isSelected(String label) => tester
            .widgetList<Semantics>(
              find.ancestor(
                of: find.text(label),
                matching: find.byType(Semantics),
              ),
            )
            .any((s) => s.properties.selected == true);

        expect(isSelected('Split view'), isTrue);
        expect(isSelected('Inspector'), isFalse);

        await tester.tap(find.text('Inspector'));
        await tester.pumpAndSettle();

        expect(isSelected('Inspector'), isTrue);
        expect(isSelected('Split view'), isFalse);
      },
    );

    testWidgets(
      'SplitChatPane animates status strip, header switch, and /btw Show/Hide cleanly',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _SplitAnimTestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        ctrl.seedConversations([
          ConversationSummary(
            cascadeId: 'split-a',
            trajectoryId: 'traj-a',
            title: 'First Split',
            lastModifiedTime: DateTime.utc(2026, 12, 30, 20, 0),
          ),
          ConversationSummary(
            cascadeId: 'split-b',
            trajectoryId: 'traj-b',
            title: 'Second Split',
            lastModifiedTime: DateTime.utc(2026, 12, 30, 20, 1),
          ),
        ]);

        await ctrl.openSplitConversation('split-a', isSideQuestion: true);
        ctrl.seedSplitSideQuestionSteps(
          'split-a',
          [
            ChatStep.fromJson(0, {
              'type': 'CORTEX_STEP_TYPE_USER_INPUT',
              'status': 'CORTEX_STEP_STATUS_DONE',
              'userInput': {'userResponse': 'Parent prompt'},
            }),
            ChatStep.fromJson(1, {
              'type': 'CORTEX_STEP_TYPE_USER_INPUT',
              'status': 'CORTEX_STEP_STATUS_DONE',
              'userInput': {'userResponse': 'Side question'},
            }),
          ],
          forkCount: 1,
        );

        await tester.pumpWidget(
          wrap(
            SizedBox(
              width: 420,
              height: 640,
              child: SplitChatPane(
                controller: ctrl,
                onOpenFile: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Toggle /btw Show -> Hide without ScrollController errors.
        expect(find.text('Show'), findsOneWidget);
        await tester.tap(find.text('Show'));
        await tester.pumpAndSettle();
        expect(find.text('Hide'), findsOneWidget);
        expect(find.text('Parent prompt'), findsOneWidget);

        await tester.tap(find.text('Hide'));
        await tester.pumpAndSettle();
        expect(find.text('Show'), findsOneWidget);

        // Switch split conversation -> header animates smoothly to new title.
        await ctrl.openSplitConversation('split-b', isSideQuestion: false);
        await tester.pumpAndSettle();
        expect(find.text('Second Split'), findsOneWidget);

        // Show & hide running status strip cleanly.
        ctrl.setSplitRunState(
          'split-b',
          status: 'CASCADE_RUN_STATUS_RUNNING',
          idle: false,
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('split_running_status_strip')),
          findsOneWidget,
        );

        ctrl.setSplitRunState(
          'split-b',
          status: 'CASCADE_RUN_STATUS_IDLE',
          idle: true,
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('split_running_status_strip')),
          findsNothing,
        );
        await tester.pumpAndSettle();
      },
    );
  });
}
