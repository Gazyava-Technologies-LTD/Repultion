import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/create_project_dialog.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agy_client/ui/design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/layout_fixtures.dart';

const _longPlan = 'Antigravity Advanced Research and Development Membership';
const _project = ProjectItem(id: 'created', name: 'New project');

class _Controller extends LayoutSweepController {
  late final creation =
      Completer<({bool ok, ProjectItem? project, String? error})>();

  @override
  Future<({bool ok, ProjectItem? project, String? error})> createProject({
    List<String> folderPathsOrUris = const [],
    String? name,
    bool isRemote = false,
    bool reportError = true,
  }) => creation.future;

  @override
  String get openedFileUri => 'file:///layout-sweep-workspace/example.dart';

  @override
  String openedFileContent = 'original content';

  @override
  bool openedFileDirty = false;

  void reloadFile(String content) {
    openedFileContent = content;
    notifyListeners();
  }

  @override
  void updateOpenedFileContent(String next) {
    openedFileDirty = true;
    reloadFile(next);
  }

  @override
  List<AccountProfile> get accounts => const [
    AccountProfile(id: 'default', appDataDir: 'default', planName: _longPlan),
  ];
}

void main() {
  late _Controller ctrl;

  setUp(() {
    ctrl = _Controller();
    addTearDown(ctrl.dispose);
  });

  Future<void> pump(
    WidgetTester tester,
    Widget home, {
    Brightness brightness = Brightness.light,
    double textScale = 1,
  }) async {
    tester.view.physicalSize = const Size(920, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: brightness,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: home,
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final coverDialog in [false, true]) {
    testWidgets('SHELL-02 delayed creation (covered: $coverDialog)', (
      tester,
    ) async {
      late NavigatorState root;
      CreateProjectDialogOutcome? outcome;
      await pump(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                root = Navigator.of(context);
                outcome = await showCreateProjectDialog(
                  context: context,
                  controller: ctrl,
                  initialRemote: true,
                );
              },
              child: const Text('Open project dialog'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open project dialog'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), _project.name);
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Create Project'));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(Dialog), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(Dialog), findsOneWidget);

      if (coverDialog) {
        unawaited(
          root.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Unrelated route')),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }
      ctrl.creation.complete((ok: true, project: _project, error: null));
      await tester.pumpAndSettle();
      if (coverDialog) {
        expect(find.text('Unrelated route'), findsOneWidget);
        expect(outcome, isNull);
        root.pop();
        await tester.pumpAndSettle();
      }
      expect(outcome?.project, _project);
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('Open project dialog'), findsOneWidget);
    });
  }

  testWidgets('SHELL-10 sidebar Plugins reselects its tab', (tester) async {
    await pump(tester, AgyAppShell(controller: ctrl));
    final sidebarPlugins = find.text('Plugins');
    final extensions = find.byType(ExtensionsPage);
    await tester.tap(sidebarPlugins);
    await tester.pumpAndSettle();
    Finder tab(String label) =>
        find.descendant(of: extensions, matching: find.text(label));

    await tester.ensureVisible(tab('Marketplace'));
    await tester.tap(tab('Marketplace'));
    await tester.pumpAndSettle();
    expect(tester.widget<ExtensionsPage>(extensions).initialTab, 4);
    await tester.tap(sidebarPlugins);
    await tester.pumpAndSettle();
    expect(tester.widget<ExtensionsPage>(extensions).initialTab, 1);
    expect(find.text(sweepPluginName).hitTestable(), findsOneWidget);
  });

  testWidgets('SHELL-09 outgoing Extensions is inert during the transition', (
    tester,
  ) async {
    await pump(tester, AgyAppShell(controller: ctrl));
    await tester.tap(find.text('Plugins'));
    await tester.pumpAndSettle();
    final extensions = find.byType(ExtensionsPage);
    final back = find.descendant(of: extensions, matching: find.text('Chat'));
    final focus = Focus.of(tester.element(back));
    focus.requestFocus();
    await tester.pump();
    expect(focus.hasFocus, isTrue);

    await tester.tap(back);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(extensions, findsOneWidget);
    expect(back.hitTestable(), findsNothing);
    expect(focus.hasFocus, isFalse);
    expect(
      find.ancestor(
        of: extensions,
        matching: find.byWidgetPredicate(
          (widget) => widget is ExcludeSemantics && widget.excluding,
        ),
      ),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(extensions, findsNothing);
  });

  testWidgets('SHELL-11 same-file refresh preserves dirty edits', (
    tester,
  ) async {
    await pump(
      tester,
      Scaffold(
        body: InspectorPanel(
          controller: ctrl,
          activeTab: InspectorTab.files,
          onTabChanged: (_) {},
          onClose: () {},
        ),
      ),
    );
    await tester.tap(find.text('Edit'));
    await tester.pump();
    final editor = find.widgetWithText(TextField, 'original content');
    final buffer = tester.widget<TextField>(editor).controller!;

    ctrl.reloadFile('reopened content');
    await tester.pump();
    expect(buffer.text, 'reopened content');

    await tester.enterText(
      find.widgetWithText(TextField, 'reopened content'),
      'unsaved edit',
    );
    ctrl.reloadFile('another refresh');
    await tester.pump();
    expect(buffer.text, 'unsaved edit');
  });

  testWidgets('SHELL-12 disabled model rejects tap and Enter', (tester) async {
    const disabled = ModelOption(
      label: 'Gemini Pro',
      id: 'gemini',
      disabled: true,
    );
    const available = ModelOption(label: 'Claude Sonnet 4.6', id: 'claude');
    ModelOption? selected;
    await pump(
      tester,
      Scaffold(
        body: Align(
          alignment: Alignment.bottomLeft,
          child: ModelPickerButton(
            models: const [disabled, available],
            selected: available,
            quotaGroups: const [],
            onSelected: (model) => selected = model,
          ),
        ),
      ),
    );
    await tester.tap(find.byType(ModelPickerButton));
    await tester.pumpAndSettle();
    final option = find.text(disabled.label);
    expect(
      tester.getSemantics(option),
      matchesSemantics(
        label: disabled.label,
        isButton: true,
        hasEnabledState: true,
        hasSelectedState: true,
      ),
    );
    await tester.tap(option);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(selected, isNull);
    expect(option, findsOneWidget);
  });

  for (final brightness in Brightness.values) {
    testWidgets('SHELL-14 long plan badge in ${brightness.name}', (
      tester,
    ) async {
      await pump(
        tester,
        Scaffold(
          body: SettingsPage(
            controller: ctrl,
            initialOpenAccount: true,
            onBackToChat: () {},
          ),
        ),
        brightness: brightness,
        textScale: 2,
      );
      final badge = find.byTooltip(_longPlan);
      await tester.ensureVisible(badge);
      expect(badge.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('SHELL-16 enabled border meets 3:1 for every seed', (
    tester,
  ) async {
    for (final brightness in Brightness.values) {
      for (final (seed, name) in kAgySeedPalette) {
        final theme = buildAgyTheme(
          brightness: brightness,
          seedColor: Color(seed),
        );
        late Color border;
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Builder(
              builder: (context) {
                border = agyFieldDecoration(context)
                    .enabledBorder!
                    .borderSide
                    .color;
                return const SizedBox.shrink();
              },
            ),
          ),
        );
        final surface = theme.colorScheme.surface;
        final a = Color.alphaBlend(border, surface).computeLuminance();
        final b = surface.computeLuminance();
        final ratio = a >= b
            ? (a + 0.05) / (b + 0.05)
            : (b + 0.05) / (a + 0.05);
        expect(
          ratio,
          greaterThanOrEqualTo(3),
          reason: '$name ${brightness.name}',
        );
      }
    }
  });

  testWidgets('SHELL-13 loading indicator stops and resumes ticking', (
    tester,
  ) async {
    Future<void> setState({
      required bool reducedMotion,
      bool tickerEnabled = true,
    }) => tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: TickerMode(
          enabled: tickerEnabled,
          child: MediaQuery(
            data: MediaQueryData(disableAnimations: reducedMotion),
            child: const AgyLoadingIndicator(color: Colors.blue),
          ),
        ),
      ),
    );
    await setState(reducedMotion: true);
    expect(AgyLoadingIndicator.debugIsClockActive, isFalse);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
    await setState(reducedMotion: false, tickerEnabled: true);
    expect(AgyLoadingIndicator.debugIsClockActive, isTrue);
    expect(tester.binding.transientCallbackCount, lessThanOrEqualTo(1));
    expect(tester.binding.hasScheduledFrame, isFalse);
    await setState(reducedMotion: false, tickerEnabled: false);
    await tester.pump(const Duration(seconds: 1));
    expect(AgyLoadingIndicator.debugIsClockActive, isFalse);
    expect(tester.binding.transientCallbackCount, 0);
    await setState(reducedMotion: false, tickerEnabled: true);
    expect(AgyLoadingIndicator.debugIsClockActive, isTrue);
    await setState(reducedMotion: true, tickerEnabled: true);
    await tester.pump(const Duration(seconds: 1));
    expect(AgyLoadingIndicator.debugIsClockActive, isFalse);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets(
    'SHELL-13b muted spinner stays unsubscribed while sibling spinner animates',
    (tester) async {
      final mutedTicker = ValueNotifier<bool>(false);
      addTearDown(mutedTicker.dispose);
      const activeKey = ValueKey('active-spinners');
      const mutedKey = ValueKey('muted-spinners');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                const TickerMode(
                  enabled: true,
                  child: Column(
                    key: activeKey,
                    children: [
                      AgyLoadingIndicator(color: Colors.blue),
                      AgyExpressiveLoadingIndicator(),
                      AgyFourDotSpinner(),
                    ],
                  ),
                ),
                ValueListenableBuilder<bool>(
                  valueListenable: mutedTicker,
                  builder: (_, enabled, _) => TickerMode(
                    enabled: enabled,
                    child: const Column(
                      key: mutedKey,
                      children: [
                        AgyLoadingIndicator(color: Colors.red),
                        AgyExpressiveLoadingIndicator(),
                        AgyFourDotSpinner(),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      expect(AgyLoadingIndicator.debugIsClockActive, isTrue);
      for (final paint in tester.widgetList<CustomPaint>(
        find.descendant(
          of: find.byKey(activeKey),
          matching: find.byType(CustomPaint),
        ),
      )) {
        expect(AgyLoadingIndicator.debugIsPainterSubscribed(paint), isTrue);
      }
      for (final paint in tester.widgetList<CustomPaint>(
        find.descendant(
          of: find.byKey(mutedKey),
          matching: find.byType(CustomPaint),
        ),
      )) {
        expect(AgyLoadingIndicator.debugIsPainterSubscribed(paint), isFalse);
      }

      // Re-enabling TickerMode dynamically subscribes the muted spinners.
      mutedTicker.value = true;
      await tester.pump();
      for (final paint in tester.widgetList<CustomPaint>(
        find.descendant(
          of: find.byKey(mutedKey),
          matching: find.byType(CustomPaint),
        ),
      )) {
        expect(AgyLoadingIndicator.debugIsPainterSubscribed(paint), isTrue);
      }

      // Disabling TickerMode again immediately unsubscribes them even while
      // the sibling spinners keep the shared clock running.
      mutedTicker.value = false;
      await tester.pump();
      expect(AgyLoadingIndicator.debugIsClockActive, isTrue);
      for (final paint in tester.widgetList<CustomPaint>(
        find.descendant(
          of: find.byKey(mutedKey),
          matching: find.byType(CustomPaint),
        ),
      )) {
        expect(AgyLoadingIndicator.debugIsPainterSubscribed(paint), isFalse);
      }
    },
  );
}
