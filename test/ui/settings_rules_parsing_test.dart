import 'dart:io' show Platform;

import 'package:agy_client/core/models.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/pages/settings/conversations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _RulesSettingsController extends HermeticTestController {
  _RulesSettingsController({required super.backend});

  List<CustomizationItem> seededRules = const [];

  @override
  List<CustomizationItem> get rules => seededRules;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CustomizationItem protobuf scope parsing', () {
    test('parses projectScope map in GetAllRules without leaking raw Map string', () {
      final item = CustomizationItem.fromRule({
        'title': '',
        'scope': {
          'projectScope': {
            'filePath': 'AGENTS.md',
            'absoluteFilePath':
                'file:///C:/Users/Matveu/.gemini/config/plugins/agent-instructions/rules/AGENTS.md',
            'description': 'Global agent instructions',
          },
        },
        'textMemory': {'content': '# AGENTS.md\nCore instructions'},
      });

      expect(item.name, 'agent-instructions / AGENTS.md');
      expect(item.scope, 'Project');
      expect(item.scope, isNot(contains('{')));
      expect(item.description, 'Global agent instructions');
      expect(
        item.path.replaceAll('\\', '/'),
        Platform.isWindows
            ? 'C:/Users/Matveu/.gemini/config/plugins/agent-instructions/rules/AGENTS.md'
            : '/C:/Users/Matveu/.gemini/config/plugins/agent-instructions/rules/AGENTS.md',
      );
    });

    test('parses globalScope and content fallback snippet when description is absent', () {
      final item = CustomizationItem.fromRule({
        'scope': {
          'globalScope': {
            'absoluteFilePath':
                'file:///C:/Users/Matveu/.gemini/config/plugins/material-design-3-ui/rules/AGENTS.md',
          },
        },
        'textMemory': {
          'content': '---\ndescription: M3\n---\n# Material Design 3 UI/UX\nDetails',
        },
      });

      expect(item.name, 'material-design-3-ui / AGENTS.md');
      expect(item.scope, 'Global');
      expect(item.description, 'Material Design 3 UI/UX');
    });

    test('parses workflow/skill scope maps cleanly and drops raw map strings', () {
      final skill = CustomizationItem.fromWorkflowSpec('skill', {
        'name': 'gdrive',
        'path': 'file:///C:/skills/gdrive/SKILL.md',
        'scope': {'globalScope': const <String, dynamic>{}},
      });
      expect(skill.name, 'gdrive');
      expect(skill.scope, 'Global');
      expect(
        skill.path.replaceAll('\\', '/'),
        Platform.isWindows
            ? 'C:/skills/gdrive/SKILL.md'
            : '/C:/skills/gdrive/SKILL.md',
      );

      final rawLeak = CustomizationItem.fromRule({
        'title': 'Legacy',
        'scope': '{projectScope: {filePath: AGENTS.md}}',
      });
      expect(rawLeak.scope, isEmpty);
    });
  });

  testWidgets('ConversationSettings renders parsed rules cleanly without overflow', (
    tester,
  ) async {
    final backend = FakeNativeBackend(nativeLoaded: false, serverState: 'running');
    final ctrl = _RulesSettingsController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    ctrl.seededRules = [
      CustomizationItem.fromRule({
        'title': '',
        'scope': {
          'projectScope': {
            'filePath': 'AGENTS.md',
            'absoluteFilePath':
                'file:///C:/Users/Matveu/.gemini/config/plugins/agent-instructions/rules/AGENTS.md',
          },
        },
      }),
      CustomizationItem.fromRule({
        'title': '',
        'scope': {
          'projectScope': {
            'filePath': 'AGENTS.md',
            'absoluteFilePath':
                'file:///C:/Users/Matveu/.gemini/config/plugins/material-design-3-ui/rules/AGENTS.md',
          },
        },
      }),
    ];

    await tester.pumpWidget(
      MaterialApp(
        supportedLocales: supportedUiLocales,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: Scaffold(
          body: SizedBox(
            width: 680,
            height: 700,
            child: ConversationSettings(ctrl, <String>{}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Rules (2)'), findsOneWidget);
    expect(find.text('agent-instructions / AGENTS.md'), findsOneWidget);
    expect(find.text('material-design-3-ui / AGENTS.md'), findsOneWidget);
    expect(find.text('Project'), findsNWidgets(2));
    expect(find.textContaining('projectScope'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
