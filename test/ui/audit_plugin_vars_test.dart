import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/controllers/settings.dart';
import 'package:agy_client/ui/pages/plugin_detail_view.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _PluginVarsRpcController extends HermeticTestController {
  _PluginVarsRpcController({
    required super.backend,
    required this.handlers,
  });

  final Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>
      handlers;
  final List<(String method, Map<String, dynamic> body)> calls = [];

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    calls.add((method, Map<String, dynamic>.from(body)));
    final handler = handlers[method];
    if (handler != null) return handler(body);
    return const {};
  }
}

void main() {
  testWidgets('save without loaded details does not wipe stored secrets', (tester) async {
    SettingsController.geminiSettingsWrite = Future.value();
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final getPluginCompleter = Completer<Map<String, dynamic>>();
    Map<String, dynamic> storedConfig = {
      'plugins': {
        'acme-dir': {
          'enabled': true,
          'mcp': {
            'acme_api': {
              'variables': {
                'API_KEY': 'stored-secret',
                'BASE_URL': 'https://old.example',
              },
            },
          },
        },
      },
    };
    Map<String, dynamic> pluginSummary({Map<String, dynamic>? userConfig}) => {
      'id': 'acme-dir',
      'name': 'acme',
      'displayName': 'Acme Kit',
      'path': '/plugins/acme-dir',
      'enabled': true,
      'readme': '',
      'mcpServers': [
        {
          'serverName': 'acme_api',
          'originalServerName': 'api',
          'variables': [
            {'name': 'API_KEY', 'title': 'API Key', 'secret': true},
            {'name': 'BASE_URL', 'title': 'Base URL', 'secret': false},
          ],
        },
      ],
      'userConfig': ?userConfig,
    };

    final ctrl = _PluginVarsRpcController(
      backend: FakeNativeBackend(serverState: 'running'),
      handlers: {
        'GetAllPlugins': (_) async => {
          'plugins': [pluginSummary()],
        },
        'GetPlugin': (_) => getPluginCompleter.future,
        'JetboxReadUserConfig': (_) async => {'userConfig': storedConfig},
        'JetboxWriteState': (body) async {
          storedConfig = Map<String, dynamic>.from(body['userConfig'] as Map);
          return {'success': true};
        },
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: PluginDetailView(
            controller: ctrl,
            pluginKey: 'acme-dir',
            onBack: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    // While GetPlugin is held open, tapping Save must not write empty secrets.
    final saveText = find.text('Save & Restart MCP');
    expect(saveText, findsOneWidget);
    final saveButton = tester.widget<ButtonStyleButton>(
      find.ancestor(of: saveText, matching: find.bySubtype<ButtonStyleButton>()).first,
    );
    expect(saveButton.onPressed, isNull);
    await tester.tap(saveText, warnIfMissed: false);
    await tester.pump();

    expect(
      ctrl.calls.where(
        (c) => c.$1 == 'JetboxWriteState' || c.$1 == 'JetboxWriteUserConfig',
      ),
      isEmpty,
    );

    // Complete GetPlugin with stored variables and verify fields are populated.
    getPluginCompleter.complete({
      'plugin': pluginSummary(
        userConfig: {
          'mcp': {
            'acme_api': {
              'variables': {
                'API_KEY': 'stored-secret',
                'BASE_URL': 'https://old.example',
              },
            },
          },
        },
      ),
    });
    await tester.pumpAndSettle();

    final fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields, hasLength(2));
    expect(fields[0].controller?.text, 'stored-secret');
    expect(fields[1].controller?.text, 'https://old.example');

    // Clicking Save without modifying any field must not trigger a write.
    await tester.tap(saveText);
    await tester.pumpAndSettle();
    expect(
      ctrl.calls.where((c) => c.$1 == 'JetboxWriteState'),
      isEmpty,
    );

    // Edit only BASE_URL and save: stored API_KEY must be preserved.
    await tester.enterText(find.byType(TextField).at(1), 'https://new.example');
    await tester.pump();
    await tester.tap(saveText);
    await tester.pumpAndSettle();

    final writeCall = ctrl.calls.where((c) => c.$1 == 'JetboxWriteState').single;
    final writtenVars =
        ((((writeCall.$2['userConfig'] as Map)['plugins'] as Map)['acme-dir']
                as Map)['mcp']
            as Map)['acme_api']['variables'] as Map;
    expect(writtenVars, {
      'API_KEY': 'stored-secret',
      'BASE_URL': 'https://new.example',
    });
  });

  testWidgets('untouched plugin variable updates on userConfig change while dirty field stays intact', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var apiKey = 'secret-v1';
    var baseUrl = 'https://v1.example';
    Map<String, dynamic> pluginPayload() => {
      'id': 'acme-dir',
      'name': 'acme',
      'displayName': 'Acme Kit',
      'path': '/plugins/acme-dir',
      'enabled': true,
      'readme': '# Acme',
      'mcpServers': [
        {
          'serverName': 'acme_api',
          'originalServerName': 'api',
          'variables': [
            {'name': 'API_KEY', 'title': 'API Key', 'secret': true},
            {'name': 'BASE_URL', 'title': 'Base URL', 'secret': false},
          ],
        },
      ],
      'userConfig': {
        'mcp': {
          'acme_api': {
            'variables': {
              'API_KEY': apiKey,
              'BASE_URL': baseUrl,
            },
          },
        },
      },
    };

    final ctrl = _PluginVarsRpcController(
      backend: FakeNativeBackend(serverState: 'running'),
      handlers: {
        'GetAllPlugins': (_) async => {
          'plugins': [pluginPayload()],
        },
        'GetPlugin': (_) async => {'plugin': pluginPayload()},
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: PluginDetailView(
            controller: ctrl,
            pluginKey: 'acme-dir',
            onBack: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Edit BASE_URL so it becomes dirty; leave API_KEY untouched.
    await tester.enterText(find.byType(TextField).at(1), 'https://dirty.example');
    await tester.pump();

    // Push updated userConfig from LS for both fields.
    apiKey = 'secret-v2';
    baseUrl = 'https://v2.example';
    await ctrl.refreshPlugins();
    await tester.pumpAndSettle();

    final fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields[0].controller?.text, 'secret-v2');
    expect(fields[1].controller?.text, 'https://dirty.example');
  });

  testWidgets('saving reverted value (old -> new -> Save -> old -> Save) writes both updates', (tester) async {
    SettingsController.geminiSettingsWrite = Future.value();
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Map<String, dynamic> storedConfig = {
      'plugins': {
        'acme-dir': {
          'mcp': {
            'acme_api': {
              'variables': {
                'API_KEY': 'old-secret',
                'BASE_URL': 'https://old.example',
              },
            },
          },
        },
      },
    };
    Map<String, dynamic> pluginPayload() => {
      'id': 'acme-dir',
      'name': 'acme',
      'displayName': 'Acme Kit',
      'path': '/plugins/acme-dir',
      'enabled': true,
      'readme': '# Acme',
      'mcpServers': [
        {
          'serverName': 'acme_api',
          'originalServerName': 'api',
          'variables': [
            {'name': 'API_KEY', 'title': 'API Key', 'secret': true},
            {'name': 'BASE_URL', 'title': 'Base URL', 'secret': false},
          ],
        },
      ],
      'userConfig': {
        'mcp': {
          'acme_api': {
            'variables': {
              'API_KEY': 'old-secret',
              'BASE_URL': 'https://old.example',
            },
          },
        },
      },
    };

    final ctrl = _PluginVarsRpcController(
      backend: FakeNativeBackend(serverState: 'running'),
      handlers: {
        'GetAllPlugins': (_) async => {
          'plugins': [pluginPayload()],
        },
        'GetPlugin': (_) async => {'plugin': pluginPayload()},
        'JetboxReadUserConfig': (_) async => {'userConfig': storedConfig},
        'JetboxWriteState': (body) async {
          storedConfig = Map<String, dynamic>.from(body['userConfig'] as Map);
          return {'success': true};
        },
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: PluginDetailView(
            controller: ctrl,
            pluginKey: 'acme-dir',
            onBack: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final saveText = find.text('Save & Restart MCP');
    await tester.enterText(find.byType(TextField).at(1), 'https://new.example');
    await tester.pump();
    await tester.tap(saveText);
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).at(1), 'https://old.example');
    await tester.pump();
    await tester.tap(saveText);
    await tester.pumpAndSettle();

    final writes = ctrl.calls.where((c) => c.$1 == 'JetboxWriteState').toList();
    expect(writes, hasLength(2));
    Map<dynamic, dynamic> varsFromWrite((String, Map<String, dynamic>) call) =>
        ((((call.$2['userConfig'] as Map)['plugins'] as Map)['acme-dir']
                as Map)['mcp']
            as Map)['acme_api']['variables'] as Map;
    expect(varsFromWrite(writes[0]), {
      'API_KEY': 'old-secret',
      'BASE_URL': 'https://new.example',
    });
    expect(varsFromWrite(writes[1]), {
      'API_KEY': 'old-secret',
      'BASE_URL': 'https://old.example',
    });
  });

  testWidgets('explicitly clearing a secret sends empty string without wiping other secrets', (tester) async {
    SettingsController.geminiSettingsWrite = Future.value();
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Map<String, dynamic> storedConfig = {
      'plugins': {
        'acme-dir': {
          'mcp': {
            'acme_api': {
              'variables': {
                'API_KEY': 'stored-secret',
                'TOKEN': 'other-secret',
              },
            },
          },
        },
      },
    };
    Map<String, dynamic> pluginPayload() => {
      'id': 'acme-dir',
      'name': 'acme',
      'displayName': 'Acme Kit',
      'path': '/plugins/acme-dir',
      'enabled': true,
      'readme': '# Acme',
      'mcpServers': [
        {
          'serverName': 'acme_api',
          'originalServerName': 'api',
          'variables': [
            {'name': 'API_KEY', 'title': 'API Key', 'secret': true},
            {'name': 'TOKEN', 'title': 'Token', 'secret': true},
          ],
        },
      ],
      'userConfig': {
        'mcp': {
          'acme_api': {
            'variables': {
              'API_KEY': 'stored-secret',
              'TOKEN': 'other-secret',
            },
          },
        },
      },
    };

    final ctrl = _PluginVarsRpcController(
      backend: FakeNativeBackend(serverState: 'running'),
      handlers: {
        'GetAllPlugins': (_) async => {
          'plugins': [pluginPayload()],
        },
        'GetPlugin': (_) async => {'plugin': pluginPayload()},
        'JetboxReadUserConfig': (_) async => {'userConfig': storedConfig},
        'JetboxWriteState': (body) async {
          storedConfig = Map<String, dynamic>.from(body['userConfig'] as Map);
          return {'success': true};
        },
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: PluginDetailView(
            controller: ctrl,
            pluginKey: 'acme-dir',
            onBack: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).at(0), '');
    await tester.pump();
    await tester.tap(find.text('Save & Restart MCP'));
    await tester.pumpAndSettle();

    final writeCall = ctrl.calls.where((c) => c.$1 == 'JetboxWriteState').single;
    final writtenVars =
        ((((writeCall.$2['userConfig'] as Map)['plugins'] as Map)['acme-dir']
                as Map)['mcp']
            as Map)['acme_api']['variables'] as Map;
    expect(writtenVars, {
      'API_KEY': '',
      'TOKEN': 'other-secret',
    });
  });

  testWidgets('partial live mcp userConfig fetches missing variables and merges nested keys', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final getPluginCompleter = Completer<Map<String, dynamic>>();
    Map<String, dynamic> liveUserConfig = {
      'mcp': {
        'acme_api': <String, dynamic>{},
      },
    };
    Map<String, dynamic> pluginPayload(Map<String, dynamic> userConfig) => {
      'id': 'acme-dir',
      'name': 'acme',
      'displayName': 'Acme Kit',
      'path': '/plugins/acme-dir',
      'enabled': true,
      'readme': '# Acme',
      'mcpServers': [
        {
          'serverName': 'acme_api',
          'originalServerName': 'api',
          'variables': [
            {'name': 'API_KEY', 'title': 'API Key', 'secret': true},
            {'name': 'BASE_URL', 'title': 'Base URL', 'secret': false},
          ],
        },
      ],
      'userConfig': userConfig,
    };

    final ctrl = _PluginVarsRpcController(
      backend: FakeNativeBackend(serverState: 'running'),
      handlers: {
        'GetAllPlugins': (_) async => {
          'plugins': [pluginPayload(liveUserConfig)],
        },
        'GetPlugin': (_) => getPluginCompleter.future,
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: PluginDetailView(
            controller: ctrl,
            pluginKey: 'acme-dir',
            onBack: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    // Missing variables map under mcp['acme_api'] must trigger GetPlugin and block Save.
    expect(ctrl.calls.where((c) => c.$1 == 'GetPlugin'), hasLength(1));
    final saveButton = tester.widget<ButtonStyleButton>(
      find
          .ancestor(
            of: find.text('Save & Restart MCP'),
            matching: find.bySubtype<ButtonStyleButton>(),
          )
          .first,
    );
    expect(saveButton.onPressed, isNull);

    getPluginCompleter.complete({
      'plugin': pluginPayload({
        'mcp': {
          'acme_api': {
            'variables': {
              'API_KEY': 'detailed-secret',
              'BASE_URL': 'https://detailed.example',
            },
          },
        },
      }),
    });
    await tester.pumpAndSettle();

    var fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields[0].controller?.text, 'detailed-secret');
    expect(fields[1].controller?.text, 'https://detailed.example');

    // Partial live update specifying only BASE_URL must preserve detailed API_KEY.
    liveUserConfig = {
      'mcp': {
        'acme_api': {
          'variables': {
            'BASE_URL': 'https://live.example',
          },
        },
      },
    };
    await ctrl.refreshPlugins();
    await tester.pumpAndSettle();

    fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields[0].controller?.text, 'detailed-secret');
    expect(fields[1].controller?.text, 'https://live.example');
  });

  testWidgets('empty live mcp map triggers GetPlugin before enabling save', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final getPluginCompleter = Completer<Map<String, dynamic>>();
    Map<String, dynamic> pluginPayload(Map<String, dynamic> userConfig) => {
      'id': 'acme-dir',
      'name': 'acme',
      'displayName': 'Acme Kit',
      'path': '/plugins/acme-dir',
      'enabled': true,
      'readme': '# Acme',
      'mcpServers': [
        {
          'serverName': 'acme_api',
          'originalServerName': 'api',
          'variables': [
            {'name': 'API_KEY', 'title': 'API Key', 'secret': true},
          ],
        },
      ],
      'userConfig': userConfig,
    };

    final ctrl = _PluginVarsRpcController(
      backend: FakeNativeBackend(serverState: 'running'),
      handlers: {
        'GetAllPlugins': (_) async => {
          'plugins': [
            pluginPayload({'mcp': <String, dynamic>{}}),
          ],
        },
        'GetPlugin': (_) => getPluginCompleter.future,
      },
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshPlugins();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: PluginDetailView(
            controller: ctrl,
            pluginKey: 'acme-dir',
            onBack: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    expect(ctrl.calls.where((c) => c.$1 == 'GetPlugin'), hasLength(1));
    final saveButton = tester.widget<ButtonStyleButton>(
      find
          .ancestor(
            of: find.text('Save & Restart MCP'),
            matching: find.bySubtype<ButtonStyleButton>(),
          )
          .first,
    );
    expect(saveButton.onPressed, isNull);

    getPluginCompleter.complete({
      'plugin': pluginPayload({
        'mcp': {
          'acme_api': {
            'variables': {'API_KEY': 'loaded-secret'},
          },
        },
      }),
    });
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller?.text, 'loaded-secret');
  });
}
