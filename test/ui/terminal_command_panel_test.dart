import 'package:agy_client/core/models.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  Widget wrap(Widget child) => MaterialApp(
    supportedLocales: supportedUiLocales,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: Scaffold(
      body: SingleChildScrollView(
        child: SizedBox(width: 680, child: child),
      ),
    ),
  );

  group('Terminal command panel (1:1 Antigravity 2.0)', () {
    test('shortenTerminalCwd shortens long paths by segment', () {
      expect(shortenTerminalCwd(r'd:\app'), r'd:\app');
      expect(
        shortenTerminalCwd(r'd:\Progs\Github\AgyClient', maxChars: 24),
        r'…\Progs\Github\AgyClient',
      );
      expect(
        shortenTerminalCwd(r'd:\Progs\Github\AgyClient', maxChars: 18),
        r'…\Github\AgyClient',
      );
      expect(
        shortenTerminalCwd('/home/user/workspace/deep/project', maxChars: 16),
        '…/deep/project',
      );
    });

    testWidgets(
      'shows full multi-line command without maxLines: 2 cap, cwd tooltip, error icon, and 300px output',
      (tester) async {
        const multiLineCmd =
            "python -c '\nimport base64, re\nprint(1)\nprint(2)\nprint(3)\n'";
        const step = ChatStep(
          index: 1,
          kind: ChatStepKind.runCommand,
          rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
          status: 'CORTEX_STEP_STATUS_ERROR',
          title: 'Decode proto fields',
          subtitle: r'd:\Progs\Github\AgyClient',
          text: multiLineCmd,
          codeOrOutput: 'Command exited with code 1.\nTraceback...',
          exitCode: 1,
        );

        await tester.pumpWidget(
          wrap(
            const WorkStepsGroupCard(
              steps: [step],
              showThinking: false,
              codeFontSize: 13,
              isActiveTurn: false,
            ),
          ),
        );

        // Expand group then expand command step.
        await tester.tap(find.text('Ran 1 command'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('decode proto fields'));
        await tester.pumpAndSettle();

        final cmdText = tester.widget<SelectableText>(
          find.byWidgetPredicate(
            (w) => w is SelectableText && w.data == multiLineCmd,
          ),
        );
        expect(cmdText.maxLines, isNull);
        expect(find.byTooltip(r'd:\Progs\Github\AgyClient'), findsOneWidget);
        expect(find.byTooltip('Copy command'), findsOneWidget);
        expect(find.byTooltip('Exit code 1'), findsOneWidget);

        final outputBox = tester.widget<VirtualizedStepCodeBox>(
          find.byType(VirtualizedStepCodeBox),
        );
        expect(outputBox.maxHeight, 300);
      },
    );

    testWidgets(
      'long multi-line command exposes Expand command / Collapse command toggle',
      (tester) async {
        final longCmd = List.generate(14, (i) => 'echo line_${i + 1}').join('\n');
        final step = ChatStep(
          index: 1,
          kind: ChatStepKind.runCommand,
          rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
          status: 'CORTEX_STEP_STATUS_DONE',
          title: 'Run long script',
          subtitle: r'd:\Progs\Github\AgyClient',
          text: longCmd,
          codeOrOutput: 'Command exited with code 0.',
          exitCode: 0,
        );

        await tester.pumpWidget(
          wrap(
            WorkStepsGroupCard(
              steps: [step],
              showThinking: false,
              codeFontSize: 13,
              isActiveTurn: false,
            ),
          ),
        );

        await tester.tap(find.text('Ran 1 command'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('run long script'));
        await tester.pumpAndSettle();

        expect(find.byTooltip('Expand command'), findsOneWidget);
        await tester.tap(find.byTooltip('Expand command'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Collapse command'), findsOneWidget);

        await tester.tap(find.byTooltip('Collapse command'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Expand command'), findsOneWidget);
      },
    );
  });
}
