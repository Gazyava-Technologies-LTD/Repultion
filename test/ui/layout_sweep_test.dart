import 'package:agy_client/l10n/strings.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/pages/inspector/overview.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/account_switcher_popover.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:agy_client/ui/widgets/permission_picker_popover.dart';
import 'package:agy_client/ui/widgets/popover_motion.dart';
import 'package:agy_client/ui/widgets/sidecar_panel.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/layout_fixtures.dart';

final _appLocation = RegExp(
  r'(?:package:agy_client/|lib/)(ui/[^\s():]+\.dart:\d+)(?::\d+)?',
);
final _widgetLocation = RegExp(
  r'error-causing widget was:\s*[^\n]*?\s([^\s]+\.dart:\d+)(?::\d+)?',
);

String _location(String diagnostics, StackTrace? stack) {
  final widget = _widgetLocation.firstMatch(diagnostics)?.group(1);
  final appWidget = _appLocation.firstMatch(widget ?? '')?.group(1);
  if (appWidget != null) return 'lib/$appWidget';
  final appFrame = _appLocation.firstMatch('${stack ?? ''}')?.group(1);
  return appFrame == null ? widget ?? 'unavailable' : 'lib/$appFrame';
}

String _cell(String value) =>
    value.replaceAll(RegExp(r'\s+'), ' ').replaceAll('|', r'\|').trim();

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

Future<void> _hotkey(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  try {
    await tester.sendKeyEvent(key);
  } finally {
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  }
}

Finder _field(String hint) => find.widgetWithText(TextField, hint);

void main() {
  for (final locale in supportedUiLocales) {
    group('Layout sweep ${locale.languageCode}', () => _registerSweep(locale));
  }
}

void _registerSweep(Locale locale) {
  final language = locale.languageCode;
  String tr(String message) => translate(language, message);

  const sizes = [
    Size(920, 620),
    Size(1340, 860),
    Size(1920, 1080),
    Size(2560, 1440),
  ];
  const scales = [1.0, 1.3, 2.0];
  const settingsPages = {
    'Application': 'Application',
    'Appearance': 'Appearance',
    'Shortcuts': 'Shortcuts',
    'Notifications': 'Notifications',
    'Models': 'Models',
    'Environment': 'Environment',
    'Browser': 'Browser & Billing',
    sweepProjectName: sweepProjectName,
    'Conversations': 'Conversations',
    sweepAccountEmail: 'Account & Authentication',
  };
  const inspectorTabs = {
    'Overview': InspectorTab.overview,
    'Review': InspectorTab.diffs,
    'Files': InspectorTab.files,
    'Git': InspectorTab.git,
    'Terminal': InspectorTab.terminal,
    'Sidecars': InspectorTab.sidecars,
    'Swarm': InspectorTab.swarm,
  };

  final table = <String>[];
  final coverageFailures = <String>[];
  var rendered = 0;
  tearDownAll(() {
    debugPrintSynchronously(
      'screen | size | textScale | theme | error | widget file and line',
    );
    for (final row in table) {
      debugPrintSynchronously(row);
    }
    debugPrintSynchronously(
      'Layout sweep: $rendered scenarios reached, ${table.length} error reports, '
      '${coverageFailures.length} coverage failures.',
    );
    for (final failure in coverageFailures) {
      debugPrintSynchronously('Coverage failure: $failure');
    }
    expect(coverageFailures, isEmpty);
    expect(table.length, 0, reason: 'See the layout sweep table above.');
  });

  for (final size in sizes) {
    for (final scale in scales) {
      for (final theme in Brightness.values) {
        final dimensions = '${size.width.toInt()}x${size.height.toInt()}';
        final variant = '$dimensions | $scale | ${theme.name}';
        testWidgets(variant, (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          final controller = LayoutSweepController(uiLanguage: language);
          final previousHandler = FlutterError.onError;
          var screen = 'Start chat';

          void record(
            Object error,
            StackTrace? stack, [
            String diagnostics = '',
          ]) {
            final summary = error is FlutterError
                ? error.diagnostics.first.toDescription()
                : error.toString().split('\n').first;
            table.add(
              '$screen | $variant | ${_cell(summary)} | ${_location(diagnostics, stack)}',
            );
          }

          void drainExceptions() {
            for (
              var error = tester.takeException();
              error != null;
              error = tester.takeException()
            ) {
              record(error, null);
            }
          }

          Future<void> visit(
            String name,
            Future<void> Function() action,
          ) async {
            screen = name;
            try {
              await action();
              rendered++;
            } on TestFailure catch (error) {
              coverageFailures.add(
                '$screen | $variant | ${_cell(error.toString())}',
              );
            } catch (error, stack) {
              if (error is FlutterError) record(error, stack);
              coverageFailures.add(
                '$screen | $variant | ${_cell(error.toString())}',
              );
            } finally {
              drainExceptions();
            }
          }

          FlutterError.onError = (details) {
            record(
              details.exception,
              details.stack,
              details
                  .toDiagnosticsNode(style: DiagnosticsTreeStyle.error)
                  .toStringDeep(wrapWidth: 4096)
                  .replaceAll('\\', '/'),
            );
          };
          try {
            final chat = find.byType(ChatPage);
            final inspector = find.byType(InspectorPanel);
            final composer = _field(
              tr('Ask anything, @ to mention, / for actions'),
            );
            final settings = find.byType(SettingsPage);
            final lists = find.descendant(
              of: settings,
              matching: find.byType(ListView),
            );
            final overlay = find.byType(PopoverFocus);

            await visit('Start chat', () async {
              controller.startServer();
              await tester.pumpWidget(
                MaterialApp(
                  locale: locale,
                  supportedLocales: supportedUiLocales,
                  localizationsDelegates: GlobalMaterialLocalizations.delegates,
                  theme: buildAgyTheme(
                    brightness: theme,
                    seedColor: const Color(kAgyDefaultSeedArgb),
                  ),
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(context)
                        .copyWith(textScaler: TextScaler.linear(scale)),
                    child: child!,
                  ),
                  home: AgyAppShell(controller: controller),
                ),
              );
              await _pump(tester);
              final context = tester.element(chat);
              expect(MediaQuery.sizeOf(context), size);
              expect(MediaQuery.textScalerOf(context).scale(10), 10 * scale);
              expect(Theme.of(context).brightness, theme);
              final userName = controller.authStatus.userName.trim();
              final expectedGreeting = userName.isNotEmpty
                  ? translate(language, "Good to see you, {0}. What's next?", [
                      userName,
                    ])
                  : translate(language, "Good to see you. What's next?");
              expect(
                find.textContaining(expectedGreeting),
                findsOneWidget,
              );
            });

            await visit('Conversation with steps', () async {
              controller.showConversation();
              await _pump(tester);
              final approval = find.text(tr('Action requires approval'));
              expect(approval, findsOneWidget);

              final timeline = find
                  .descendant(
                    of: find
                        .descendant(
                          of: chat,
                          matching: find.byType(CustomScrollView),
                        )
                        .first,
                    matching: find.byType(Scrollable),
                  )
                  .first;
              final work = find.textContaining(
                tr('Worked for {0}').split('{0}').first.trim(),
              );
              await tester.scrollUntilVisible(work, 200, scrollable: timeline);
              await Scrollable.ensureVisible(
                tester.element(work),
                alignment: 0.5,
              );
              await _pump(tester);
              await tester.tap(work);
              await _pump(tester);
              final thought = find.text(
                translate(language, 'Thought for {0}', ['4s']),
              );
              await tester.scrollUntilVisible(
                thought,
                160,
                scrollable: timeline,
              );
              await Scrollable.ensureVisible(
                tester.element(thought),
                alignment: 0.5,
              );
              await _pump(tester);
              await tester.tap(thought);
              await _pump(tester);
              expect(
                find.text('Inspect the desktop workspace'),
                findsOneWidget,
              );
              final diff = find.text('Update the viewport defaults');
              await tester.scrollUntilVisible(diff, -160, scrollable: timeline);
              final diffRow = find
                  .ancestor(of: diff, matching: find.byType(InkWell))
                  .first;
              await Scrollable.ensureVisible(
                tester.element(diffRow),
                alignment: 0.5,
              );
              await _pump(tester);
              await tester.tap(diffRow);
              await _pump(tester);
              expect(find.text('+ const width = 1340;'), findsOneWidget);
            });

            for (final entry in inspectorTabs.entries) {
              await visit('Inspector / ${entry.key}', () async {
                tester.widget<ChatPage>(chat).onOpenInspectorTab(entry.value);
                await _pump(tester);
                if (entry.value == InspectorTab.overview) {
                  expect(find.byType(OverviewFloatingOverlay), findsOneWidget);
                  return;
                }
                expect(
                  tester.widget<InspectorPanel>(inspector).activeTab,
                  entry.value,
                );
                if (entry.value == InspectorTab.terminal) {
                  expect(find.byType(AnsiTerminalView), findsOneWidget);
                }
                if (entry.value == InspectorTab.sidecars) {
                  expect(find.byType(NativeSidecarsPanel), findsOneWidget);
                }
              });
            }
            if (inspector.evaluate().isNotEmpty) {
              tester.widget<InspectorPanel>(inspector).onClose();
              await _pump(tester);
            }

            for (final (name, trigger) in [
              ('Model picker', find.byType(ModelPickerButton)),
              ('Permission picker', find.byType(PermissionPickerButton)),
              ('Account switcher', find.byType(AccountSwitcherPill)),
            ]) {
              await visit(name, () async {
                await tester.tap(trigger);
                await _pump(tester);
                expect(overlay, findsOneWidget);
              });
              await tester.sendKeyEvent(LogicalKeyboardKey.escape);
              await _pump(tester);
            }

            await visit('Command palette', () async {
              await _hotkey(tester, LogicalKeyboardKey.keyK);
              await _pump(tester);
              expect(
                _field(tr('Search chats, projects, files, or commands…')),
                findsOneWidget,
              );
            });
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            await _pump(tester);

            Future<void> sweepSettingsContent(String title) async {
              final content = lists.at(1);
              expect(
                find.descendant(of: content, matching: find.text(title)),
                findsWidgets,
              );
              final scrollable = find
                  .descendant(of: content, matching: find.byType(Scrollable))
                  .first;
              final position = tester
                  .state<ScrollableState>(scrollable)
                  .position;
              // Settings uses lazy ListViews, so render rows below the fold too.
              for (
                var frame = 0;
                frame < 40 && position.pixels < position.maxScrollExtent;
                frame++
              ) {
                position.jumpTo(
                  (position.pixels + position.viewportDimension * 0.8)
                      .clamp(0, position.maxScrollExtent)
                      .toDouble(),
                );
                await _pump(tester);
              }
              expect(position.pixels, position.maxScrollExtent);
            }

            await visit('Settings / General', () async {
              await _hotkey(tester, LogicalKeyboardKey.comma);
              await _pump(tester);
              await sweepSettingsContent(tr('General'));
            });
            for (final entry in settingsPages.entries) {
              await visit('Settings / ${entry.value}', () async {
                final label = find.text(tr(entry.key));
                if (entry.key == sweepAccountEmail) {
                  await tester.tap(
                    find.descendant(of: settings, matching: label).first,
                  );
                } else {
                  final nav = lists.first;
                  final item = find.descendant(of: nav, matching: label);
                  final scrollable = find
                      .descendant(of: nav, matching: find.byType(Scrollable))
                      .first;
                  await tester.scrollUntilVisible(
                    item,
                    100,
                    scrollable: scrollable,
                  );
                  await tester.tap(item);
                }
                await _pump(tester);
                await sweepSettingsContent(tr(entry.value));
              });
            }
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            await _pump(tester);

            await visit('Extensions', () async {
              await tester.tap(find.text(tr('Plugins')));
              await _pump(tester);
              expect(find.byType(ExtensionsPage), findsOneWidget);
              expect(find.text(sweepPluginName), findsOneWidget);
            });
            await visit('Split chat /btw', () async {
              final back = find.descendant(
                of: find.byType(ExtensionsPage),
                matching: find.byIcon(Symbols.arrow_back_rounded),
              );
              expect(back, findsOneWidget);
              await tester.tap(back);
              await _pump(tester);
              await tester.enterText(
                composer,
                '/btw What changed in the viewport?',
              );
              await tester.sendKeyEvent(LogicalKeyboardKey.enter);
              await _pump(tester);
              expect(find.byType(SplitChatPane), findsOneWidget);
            });
          } finally {
            try {
              screen = 'Teardown';
              await tester.pumpWidget(const SizedBox.shrink());
              controller.dispose();
              drainExceptions();
            } finally {
              FlutterError.onError = previousHandler;
            }
          }
        });
      }
    }
  }
}
