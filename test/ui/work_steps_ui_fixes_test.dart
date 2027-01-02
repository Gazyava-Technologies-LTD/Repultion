import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('compactStepCommandLabel skips bare here-string openers and leading newlines', () {
    expect(
      compactStepCommandLabel("@'\nimport pathlib\nprint('hi')\n'@ | python -"),
      "import pathlib print('hi')",
    );
    expect(
      compactStepCommandLabel('\n\n  git status --short  \n'),
      'git status --short',
    );
    expect(compactStepCommandLabel("@'"), "@'");
  });

  testWidgets(
    'VirtualizedStepCodeBox renders both vertical and horizontal Scrollbars for wide multi-line output',
    (tester) async {
      final wideOutput = List.generate(
        30,
        (i) =>
            '$i  -rw-r--r-- 1 antigravity antigravity 519070 Dec 25 16:32 /home/antigravity/yandex-port/yandex-extracted/opt/yandex/browser/resources/very_long_filename_$i.pak',
      ).join('\n');

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: SizedBox(
              width: 360,
              child: VirtualizedStepCodeBox(
                text: wideOutput,
                fontSize: 12,
                diffMode: false,
                maxHeight: 200,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Both vertical and horizontal Scrollbars must be present.
      final scrollbars = tester.widgetList<Scrollbar>(find.byType(Scrollbar)).toList();
      expect(scrollbars.length, 2);
      expect(scrollbars.every((s) => s.thumbVisibility == true), isTrue);

      // Horizontal SingleChildScrollView should be scrollable beyond 0.
      final hScroll = find.byWidgetPredicate(
        (w) =>
            w is SingleChildScrollView &&
            w.scrollDirection == Axis.horizontal,
      );
      expect(hScroll, findsOneWidget);
      final hState = tester.widget<SingleChildScrollView>(hScroll);
      expect(hState.controller, isNotNull);
      expect(hState.controller!.position.maxScrollExtent, greaterThan(0));
    },
  );

  testWidgets(
    'WorkStepsGroupCard displays meaningful command preview instead of bare @\'',
    (tester) async {
      final steps = [
        ChatStep(
          index: 1,
          kind: ChatStepKind.runCommand,
          rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
          status: 'CORTEX_STEP_STATUS_DONE',
          title: 'Run Command',
          text: "@'\nimport json\nprint(123)\n'@ | python -",
          codeOrOutput: '123\n',
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: SizedBox(
              width: 600,
              child: WorkStepsGroupCard(
                steps: steps,
                showThinking: true,
                codeFontSize: 13,
                isActiveTurn: true,
                focusTitle: 'Checking output',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text("import json print(123)"), findsOneWidget);
      expect(find.text("@'"), findsNothing);
    },
  );

  testWidgets(
    'MCP step renders live McpStepIndicator, server chip (rea), and progress message while running',
    (tester) async {
      final steps = [
        ChatStep(
          index: 2,
          kind: ChatStepKind.mcpTool,
          rawType: 'CORTEX_STEP_TYPE_MCP_TOOL',
          status: 'CORTEX_STEP_STATUS_RUNNING',
          title: 'analyze_function',
          text: 'sub_140001000',
          mcpServerName: 'rea',
          mcpToolName: 'analyze_function',
          mcpProgressMessage: 'Decompiling CFG…',
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: SizedBox(
              width: 600,
              child: WorkStepsGroupCard(
                steps: steps,
                showThinking: true,
                codeFontSize: 13,
                isActiveTurn: true,
                conversationRunning: true,
                focusTitle: 'Analyzing binary',
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(McpStepIndicator), findsOneWidget);
      expect(find.byType(McpServerChip), findsOneWidget);
      expect(find.text('rea'), findsOneWidget);
      expect(find.text('Decompiling CFG…'), findsOneWidget);
    },
  );

  test('ClientSettings.windowTitleBarStyle resolves Flutter vs Native and Hyprland auto-detection', () {
    const autoSettings = ClientSettings();
    expect(autoSettings.windowTitleBarStyle, 'auto');
    expect(autoSettings.useFlutterTitleBarFor(TargetPlatform.windows), isTrue);
    expect(
      autoSettings.useFlutterTitleBarFor(
        TargetPlatform.linux,
        env: const {'HYPRLAND_INSTANCE_SIGNATURE': 'abc123'},
      ),
      isTrue,
    );
    expect(
      autoSettings.useFlutterTitleBarFor(
        TargetPlatform.linux,
        env: const {'XDG_CURRENT_DESKTOP': 'GNOME'},
      ),
      isFalse,
    );

    final forcedFlutter = autoSettings.copyWith(windowTitleBarStyle: 'flutter');
    expect(
      forcedFlutter.useFlutterTitleBarFor(
        TargetPlatform.linux,
        env: const {'XDG_CURRENT_DESKTOP': 'GNOME'},
      ),
      isTrue,
    );
    expect(
      ClientSettings.fromJson(forcedFlutter.toJson()).windowTitleBarStyle,
      'flutter',
    );

    final forcedNative = autoSettings.copyWith(windowTitleBarStyle: 'native');
    expect(forcedNative.useFlutterTitleBarFor(TargetPlatform.windows), isFalse);
    expect(
      ClientSettings.fromJson(forcedNative.toJson()).windowTitleBarStyle,
      'native',
    );
  });
}
