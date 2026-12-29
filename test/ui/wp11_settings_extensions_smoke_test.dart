import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/ui/pages/extensions_page.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/layout_fixtures.dart';

class _ScrollableSettingsController extends LayoutSweepController {
  @override
  List<String> get logs => List.generate(60, (index) => 'Log entry $index');

  @override
  BackendUpdateStatus get backendUpdateStatus => BackendUpdateStatus(
    currentVersion: '1.0.0',
    latestVersion: '1.1.0',
    updateAvailable: true,
    releases: [
      HubReleaseInfo(
        version: '1.1.0',
        improvements: List.generate(32, (index) => 'Improvement $index'),
      ),
    ],
  );
}

class _UnavailableMarketplace implements HttpClient {
  @override
  set connectionTimeout(Duration? value) {}

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    throw const HttpException('Unavailable in test');
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _pumpPage(
  WidgetTester tester, {
  required Size size,
  required double scale,
  bool extensions = false,
  LayoutSweepController? settingsController,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  final controller = settingsController ?? LayoutSweepController();
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAgyTheme(
        brightness: Brightness.light,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(
        body: extensions
            ? ExtensionsPage(
                controller: controller,
                sidebarCollapsed: false,
                onToggleSidebar: () {},
                onBackToChat: () {},
              )
            : Dialog(
                insetPadding: const EdgeInsets.all(24),
                constraints: const BoxConstraints(
                  maxWidth: 1020,
                  maxHeight: 740,
                ),
                child: SettingsPage(
                  controller: controller,
                  onBackToChat: () {},
                ),
              ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openSection(
  WidgetTester tester,
  String label,
  Finder content,
) async {
  final nav = find.byType(ListView).first;
  final item = label == sweepAccountEmail
      ? find.text(label).first
      : find.descendant(of: nav, matching: find.text(label));
  if (label != sweepAccountEmail) {
    await tester.scrollUntilVisible(
      item,
      140,
      scrollable: find.descendant(of: nav, matching: find.byType(Scrollable)),
    );
    await Scrollable.ensureVisible(tester.element(item), alignment: 0.5);
    await tester.pumpAndSettle();
  }
  expect(item.hitTestable(), findsOneWidget);
  await tester.tap(item.hitTestable());
  await tester.pumpAndSettle();
  expect(content, findsOneWidget);
  await tester.ensureVisible(content);
  await tester.pumpAndSettle();
  expect(content.hitTestable(), findsOneWidget);
}

Future<void> _visitExtensions(WidgetTester tester) async {
  final tabs = find.descendant(
    of: find.byType(SingleChildScrollView),
    matching: find.byType(Scrollable),
  );
  for (final (label, content) in [
    (
      'MCP Servers (0)',
      find.text('No MCP servers reported by language_server.'),
    ),
    ('Plugins (1)', find.text(sweepPluginName)),
    ('Customizations (0)', find.text('Skills (0)')),
    ('Automation (0)', find.text('Scheduled Triggers (0)')),
    ('Marketplace', find.textContaining('Failed to load Marketplace:')),
  ]) {
    final tab = find.text(label);
    await tester.scrollUntilVisible(tab, 120, scrollable: tabs.first);
    await tester.tap(tab);
    await tester.pumpAndSettle();
    expect(content.hitTestable(), findsOneWidget);
  }
}

void main() {
  testWidgets('Settings fields align with their adjacent controls', (tester) async {
    await _pumpPage(tester, size: const Size(1340, 860), scale: 1);
    final search = find.widgetWithText(TextField, 'Search settings');
    final input = find.descendant(of: search, matching: find.byType(EditableText));
    final icon = find.byIcon(Symbols.search_rounded);
    final hint = find.text('Search settings');
    expect(tester.getSize(search).height, inInclusiveRange(32, 36));
    final navRow = find.ancestor(of: find.text('Application'), matching: find.byType(InkWell)).first;
    expect(tester.getSize(navRow).height, inInclusiveRange(30, 34));
    expect(tester.getCenter(hint).dy, closeTo(tester.getCenter(icon).dy, 1));
    expect(tester.getCenter(input).dy, closeTo(tester.getCenter(icon).dy, 1));
    await tester.enterText(search, 'application');
    await tester.pumpAndSettle();
    expect(tester.getCenter(input).dy, closeTo(tester.getCenter(icon).dy, 1));

    await _openSection(tester, 'Application', find.text('Device name'));
    final field = find.byType(TextField).last;
    final save = find.widgetWithText(FilledButton, 'Save');
    expect(tester.getSize(save).height, inInclusiveRange(32, 36));
    expect(tester.getCenter(field).dy, closeTo(tester.getCenter(save).dy, 1));
    expect(tester.getSize(field).height, closeTo(tester.getSize(save).height, 1));
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('Stacked settings align across rows at 2x', (tester) async {
    await _pumpPage(tester, size: const Size(920, 620), scale: 2);
    final label = find.text('Send message');
    await tester.ensureVisible(label);
    await tester.pumpAndSettle();
    final first = tester.getTopLeft(find.text('Queued messages'));
    final last = tester.getTopLeft(label);
    final action = tester.getTopLeft(find.widgetWithText(FilledButton, 'Enter'));
    expect(last.dx, closeTo(first.dx, 1));
    expect(action.dx, closeTo(last.dx, 1));
    expect(action.dy, greaterThan(tester.getBottomLeft(label).dy));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings keep scroll during a transition and on return', (tester) async {
    await _pumpPage(tester, size: const Size(1024, 600), scale: 1.3);
    final general = find.text('Queued messages');
    final content = find.byType(ListView).last;
    final scroll = find.descendant(of: content, matching: find.byType(Scrollable)).first;
    double offset() => tester.state<ScrollableState>(scroll).position.pixels;
    await tester.drag(content, const Offset(0, -180));
    await tester.pumpAndSettle();
    final previous = offset();
    expect(previous, greaterThan(0));
    final top = tester.getTopLeft(general).dy;

    await tester.tap(find.text('Application').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(tester.getTopLeft(general).dy, closeTo(top, 1));
    await tester.pumpAndSettle();
    expect(offset(), 0);

    await tester.tap(find.text('General').first);
    await tester.pumpAndSettle();
    expect(offset(), closeTo(previous, 1));
    expect(tester.takeException(), isNull);
  });

  for (final section in ['Environment', 'Application']) {
    testWidgets('$section remembers page and nested scroll independently', (
      tester,
    ) async {
      await _pumpPage(
        tester,
        size: const Size(1024, 600),
        scale: 1.3,
        settingsController: _ScrollableSettingsController(),
      );
      final content = find.byType(ListView).last;
      final nested = find.descendant(
        of: content,
        matching: find.byType(SingleChildScrollView),
      );
      ScrollPosition position(Finder container) => tester
          .state<ScrollableState>(
            find.descendant(of: container, matching: find.byType(Scrollable)).first,
          )
          .position;
      Future<void> select(String name) async {
        final item = find.descendant(
          of: find.byType(ListView).first,
          matching: find.text(name),
        );
        await tester.scrollUntilVisible(
          item,
          name == 'General' ? -140 : 140,
          scrollable: find.descendant(
            of: find.byType(ListView).first,
            matching: find.byType(Scrollable),
          ),
        );
        await tester.tap(item);
        await tester.pumpAndSettle();
      }

      await select(section);
      expect(nested, findsOneWidget);
      await Scrollable.ensureVisible(tester.element(nested), alignment: 0.5);
      await tester.pumpAndSettle();
      final outerOffset = position(content).pixels;
      expect(outerOffset, greaterThan(0));
      expect(position(nested).maxScrollExtent, greaterThan(60));
      expect(position(nested).pixels, 0);

      await select('General');
      await select(section);
      expect(position(content).pixels, closeTo(outerOffset, 1));
      expect(position(nested).pixels, 0);

      position(nested).jumpTo(60);
      await tester.pumpAndSettle();
      await select('General');
      await select(section);
      expect(position(content).pixels, closeTo(outerOffset, 1));
      expect(position(nested).pixels, closeTo(60, 1));
      expect(tester.takeException(), isNull);
    });
  }

  const sections = {
    'General': 'Queued messages',
    'Application': 'Notification settings',
    'Appearance': 'Conversation width',
    'Shortcuts': 'Toggle inspector',
    'Notifications': 'Agent completed task',
    'Models': 'Available Models (2)',
    'Environment': 'Download Logs for Support',
    'Browser': 'Use AI Credits',
    'Conversations': 'Other Customizations',
    sweepAccountEmail: 'Account & Authentication',
    sweepProjectName: 'New Conversation',
  };
  for (final entry in sections.entries) {
    testWidgets('Settings smoke / ${entry.key}', (tester) async {
      await _pumpPage(tester, size: const Size(1340, 860), scale: 1);
      await _openSection(tester, entry.key, find.text(entry.value));
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in [
    const Size(920, 620),
    const Size(1340, 860),
    const Size(1920, 1080),
    const Size(2560, 1440),
  ]) {
    final targets = size.width == 920
        ? [
            'General',
            'Application',
            'Appearance',
            'Environment',
            'Conversations',
          ]
        : ['Application', 'Environment'];
    for (final section in targets) {
      testWidgets('Settings layout / $section / $size at 2x', (tester) async {
        await _pumpPage(tester, size: size, scale: 2);
        final content = find.text(sections[section]!);
        await _openSection(tester, section, content);
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final (size, scale) in [
    (const Size(1340, 860), 1.0),
    (const Size(920, 620), 2.0),
  ]) {
    testWidgets('Extensions tabs / $size at ${scale}x', (tester) async {
      await HttpOverrides.runZoned(() async {
        await _pumpPage(tester, size: size, scale: scale, extensions: true);
        await _visitExtensions(tester);
      }, createHttpClient: (_) => _UnavailableMarketplace());
      expect(tester.takeException(), isNull);
    });
  }
}
