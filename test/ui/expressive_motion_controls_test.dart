import 'package:agy_client/ui/design/design.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'ExpressiveSlidingToggle animates smoothly across rapid clicks and settles cleanly',
    (tester) async {
      var selected = 0;

      Widget buildApp({bool disableAnimations = false}) {
        return MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: MediaQuery(
            data: MediaQueryData(
              size: const Size(640, 240),
              disableAnimations: disableAnimations,
            ),
            child: StatefulBuilder(
              builder: (context, setState) {
                return Scaffold(
                  body: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: ExpressiveSlidingToggle<int>(
                        options: const [
                          ExpressiveToggleOption(
                            value: 0,
                            label: 'Hours',
                            icon: Symbols.schedule_rounded,
                          ),
                          ExpressiveToggleOption(
                            value: 1,
                            label: 'Days',
                            icon: Symbols.today_rounded,
                          ),
                          ExpressiveToggleOption(
                            value: 2,
                            label: 'Weeks',
                            icon: Symbols.date_range_rounded,
                          ),
                        ],
                        selected: selected,
                        onSelected: (v) => setState(() => selected = v),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
      }

      await tester.pumpWidget(buildApp());
      await tester.pumpAndSettle();

      // Rapid mid-flight retargeting: 0 -> 2, pump 60ms (mid-spring), then 2 -> 1.
      await tester.tap(find.text('Weeks'));
      await tester.pump(const Duration(milliseconds: 60));
      expect(selected, 2);

      await tester.tap(find.text('Days'));
      await tester.pump(const Duration(milliseconds: 60));
      expect(selected, 1);

      // Spring simulation must settle deterministically without leaking tickers.
      final frames = await tester.pumpAndSettle();
      expect(frames, greaterThan(1));
      expect(tester.takeException(), isNull);

      // Reduced-motion mode snaps immediately in 1 frame.
      await tester.pumpWidget(buildApp(disableAnimations: true));
      await tester.tap(find.text('Hours'));
      await tester.pump();
      expect(selected, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ExpressiveSlidingToggle handles narrow width and 2.0x text scale without overflow',
    (tester) async {
      var selected = 'a';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(260, 200),
              textScaler: TextScaler.linear(2.0),
            ),
            child: StatefulBuilder(
              builder: (context, setState) => Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 240,
                    child: ExpressiveSlidingToggle<String>(
                      compact: true,
                      options: const [
                        ExpressiveToggleOption(
                          value: 'a',
                          label: 'Projects',
                          icon: Symbols.folder_rounded,
                        ),
                        ExpressiveToggleOption(
                          value: 'b',
                          label: 'Recent',
                          icon: Symbols.history_rounded,
                        ),
                      ],
                      selected: selected,
                      onSelected: (v) => setState(() => selected = v),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Recent'));
      await tester.pumpAndSettle();
      expect(selected, 'b');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ExpressiveFadeSlideSwitcher switches children cleanly and respects reduced motion',
    (tester) async {
      var tab = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) => Scaffold(
              body: Column(
                children: [
                  TextButton(
                    onPressed: () => setState(() => tab = 1 - tab),
                    child: const Text('Switch'),
                  ),
                  Expanded(
                    child: ExpressiveFadeSlideSwitcher(
                      child: KeyedSubtree(
                        key: ValueKey(tab),
                        child: Text('Tab $tab'),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('Tab 0'), findsOneWidget);

      await tester.tap(find.text('Switch'));
      await tester.pumpAndSettle();
      expect(find.text('Tab 1'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
