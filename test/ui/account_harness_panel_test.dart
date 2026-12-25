import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/account_harness_panel.dart';
import 'package:agy_client/ui/widgets/markdown_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/layout_fixtures.dart';

class _PlanAccountsController extends LayoutSweepController {
  @override
  List<AccountProfile> get accounts => const [
    AccountProfile(
      id: 'default',
      appDataDir: 'default',
      label: 'Free worker',
      planName: 'Google AI Free',
    ),
    AccountProfile(
      id: 'team',
      appDataDir: 'team',
      label: 'Team worker',
      planName: 'Google AI Team',
    ),
  ];
}

void main() {
  testWidgets('cluster node surfaces animate and show the actual plan badge', (
    tester,
  ) async {
    final controller = _PlanAccountsController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AccountHarnessPanel(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('TEAM'), findsOneWidget);
    expect(find.text('PRO'), findsNothing);
    final team = tester.element(find.text('Team worker'));
    final scheme = Theme.of(team).colorScheme;
    Material surface() => team.findAncestorWidgetOfExactType<Material>()!;
    expect(surface().color, scheme.surfaceContainerHigh);
    expect(surface().clipBehavior, Clip.antiAlias);

    controller.harness.toggleProfileSelected('team');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(surface().color, isNot(scheme.surfaceContainerHigh));
    expect(surface().color, isNot(Colors.transparent));
    await tester.pumpAndSettle();
    expect(surface().color, Colors.transparent);
  });

  testWidgets('a worker result uses a local ink surface and still expands', (
    tester,
  ) async {
    final controller = LayoutSweepController();
    addTearDown(controller.dispose);
    controller.harness.loadHistoryRun(
      HarnessRunRecord(
        id: 'completed-run',
        timestamp: DateTime(2026, 1, 1),
        mode: HarnessMode.autoSplit,
        workspaceMode: HarnessWorkspaceMode.readOnly,
        prompt: 'Summarize the workspace',
        phase: HarnessPhase.completed,
        slices: const [
          HarnessSlice(
            profileId: 'default',
            accountLabel: 'Worker',
            title: 'Summarize the files',
            prompt: 'Inspect the workspace files',
            status: HarnessNodeRunStatus.completed,
            outputText: 'Finished reviewing the workspace.',
          ),
        ],
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AccountHarnessPanel(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();

    final title = find.text('Summarize the files');
    await tester.scrollUntilVisible(
      title,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(title);
    await tester.pumpAndSettle();
    final element = tester.element(title);
    final surface = element.findAncestorWidgetOfExactType<Material>()!;
    expect(element.findAncestorWidgetOfExactType<InkWell>(), isNotNull);
    expect(surface.clipBehavior, Clip.antiAlias);
    expect(surface.color, Colors.transparent);
    expect(find.byType(AgyMarkdownView), findsNothing);

    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(
      tester.widget<AgyMarkdownView>(find.byType(AgyMarkdownView)).data,
      'Finished reviewing the workspace.',
    );
  });

  testWidgets('cluster prompt fields retain a rounded outline on focus', (
    tester,
  ) async {
    final controller = LayoutSweepController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(
          body: SizedBox(
            width: 340,
            child: AccountHarnessPanel(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> checkFocusedOutline(Finder field) async {
      final decorator = find.descendant(
        of: field,
        matching: find.byType(InputDecorator),
      );
      await tester.ensureVisible(field);
      await tester.pumpAndSettle();
      final initial = tester.widget<InputDecorator>(decorator);
      expect(initial.isFocused, isFalse);
      final enabled = initial.decoration.enabledBorder! as OutlineInputBorder;

      await tester.tap(field);
      await tester.pumpAndSettle();
      final focused = tester.widget<InputDecorator>(decorator);
      final outline = focused.decoration.focusedBorder;
      final scheme = Theme.of(tester.element(decorator)).colorScheme;
      expect(focused.isFocused, isTrue);
      expect(
        outline,
        isA<OutlineInputBorder>()
            .having(
              (border) => border.borderRadius,
              'radius',
              enabled.borderRadius,
            )
            .having(
              (border) => border.borderSide.color,
              'color',
              scheme.primary,
            )
            .having(
              (border) => border.borderSide.width,
              'width',
              greaterThan(0),
            ),
      );
      expect(enabled.borderRadius.topLeft.x, greaterThan(0));
    }

    await checkFocusedOutline(find.byType(TextField));
    final customMode = find.text('Custom');
    await tester.ensureVisible(customMode);
    await tester.pumpAndSettle();
    await tester.tap(customMode);
    await tester.pumpAndSettle();
    await checkFocusedOutline(
      find.widgetWithText(
        TextField,
        'Assigned sub-task for $sweepAccountEmail…',
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'timedOut slice uses hourglass_disabled icon and Retry is shown for timedOut and cancelled',
    (tester) async {
      final controller = LayoutSweepController();
      addTearDown(controller.dispose);
      controller.harness.loadHistoryRun(
        HarnessRunRecord(
          id: 'timeout-cancel-run',
          timestamp: DateTime(2026, 1, 1),
          mode: HarnessMode.autoSplit,
          workspaceMode: HarnessWorkspaceMode.readOnly,
          prompt: 'Run tasks',
          phase: HarnessPhase.error,
          outcome: HarnessRunOutcome.timedOut,
          slices: const [
            HarnessSlice(
              profileId: 'default',
              accountLabel: 'Worker 1',
              title: 'Timed out slice',
              prompt: 'Task 1',
              status: HarnessNodeRunStatus.timedOut,
              error: 'Cascade timed out',
            ),
            HarnessSlice(
              profileId: 'second',
              accountLabel: 'Worker 2',
              title: 'Cancelled slice',
              prompt: 'Task 2',
              status: HarnessNodeRunStatus.cancelled,
            ),
          ],
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AccountHarnessPanel(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byIcon(Icons.hourglass_disabled),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.hourglass_disabled), findsOneWidget);
      expect(find.byTooltip('Retry node'), findsNWidgets(2));
    },
  );
}
