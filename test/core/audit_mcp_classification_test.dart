import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/extensions/content.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _McpRpcController extends HermeticTestController {
  _McpRpcController({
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

Future<_McpRpcController> _startedController({
  required List<Map<String, dynamic>> plugins,
  required List<Map<String, dynamic>> mcpStates,
}) async {
  final ctrl = _McpRpcController(
    backend: FakeNativeBackend(serverState: 'running'),
    handlers: {
      'GetAllPlugins': (_) async => {'plugins': plugins},
      'GetMcpServerStates': (_) async => {'states': mcpStates},
      'ToggleMcpServer': (_) async => const {},
    },
  );
  addTearDown(ctrl.dispose);
  await ctrl.initialize();
  await ctrl.refreshPlugins();
  await ctrl.refreshMcpServers();
  return ctrl;
}

void main() {
  test('user MCP server sharing a plugin-name prefix stays toggleable', () async {
    final ctrl = await _startedController(
      plugins: [
        {
          'id': 'context7',
          'name': 'context7',
          'displayName': 'Context7',
          'path': '/plugins/context7',
          'enabled': true,
          'mcpServers': [
            {
              'serverName': 'context7_context7',
              'originalServerName': 'context7',
            },
          ],
        },
      ],
      mcpStates: [
        {
          'spec': {'serverName': 'context7_selfhosted', 'disabled': false},
          'status': 'CONNECTED',
        },
      ],
    );

    expect(ctrl.isPluginMcpServer('context7_selfhosted'), isFalse);
    expect(ctrl.userMcpServers.map((s) => s.name), ['context7_selfhosted']);
    expect(ctrl.pluginMcpServers, isEmpty);

    await ctrl.toggleMcpServer('context7_selfhosted', false);
    expect(
      ctrl.calls.where((c) => c.$1 == 'ToggleMcpServer').single.$2,
      {'serverName': 'context7_selfhosted', 'enable': false},
    );
  });

  test('user server whose name equals a plugin originalServerName stays toggleable', () async {
    final ctrl = await _startedController(
      plugins: [
        {
          'id': 'ghp-dir',
          'name': 'ghp',
          'displayName': 'GitHub Plugin',
          'path': '/plugins/ghp-dir',
          'enabled': true,
          'mcpServers': [
            {
              'serverName': 'ghp_github',
              'originalServerName': 'github',
            },
          ],
        },
      ],
      mcpStates: [
        {
          'spec': {'serverName': 'github', 'disabled': false},
          'status': 'CONNECTED',
        },
      ],
    );

    expect(ctrl.isPluginMcpServer('github'), isFalse);
    expect(ctrl.userMcpServers.map((s) => s.name), ['github']);
    expect(ctrl.pluginMcpServers, isEmpty);

    await ctrl.toggleMcpServer('github', false);
    expect(
      ctrl.calls.where((c) => c.$1 == 'ToggleMcpServer').single.$2,
      {'serverName': 'github', 'enable': false},
    );
  });

  testWidgets('plugin MCP server with explicit LS plugin source is classified as plugin-managed and matches live server', (tester) async {
    final ctrl = await _startedController(
      plugins: [
        {
          'id': 'ghp-dir',
          'name': 'ghp',
          'displayName': 'GitHub Plugin',
          'path': '/plugins/ghp-dir',
          'enabled': true,
          'mcpServers': [
            {
              'serverName': 'ghp_github',
              'originalServerName': 'github',
            },
          ],
        },
      ],
      mcpStates: [
        {
          'spec': {
            'serverName': 'ghp_github',
            'pluginId': 'ghp-dir',
            'disabled': false,
          },
          'status': 'CONNECTED',
          'tools': [
            {'name': 'list_prs'},
          ],
        },
        {
          'spec': {'serverName': 'github', 'disabled': false},
          'status': 'CONNECTED',
          'tools': [
            {'name': 'user_tool_1'},
            {'name': 'user_tool_2'},
          ],
        },
      ],
    );

    expect(ctrl.isPluginMcpServer('ghp_github'), isTrue);
    expect(ctrl.isPluginMcpServer('github'), isFalse);
    expect(ctrl.pluginMcpServers.map((s) => s.name), ['ghp_github']);
    expect(ctrl.userMcpServers.map((s) => s.name), ['github']);

    await ctrl.toggleMcpServer('ghp_github', false);
    expect(ctrl.calls.where((c) => c.$1 == 'ToggleMcpServer'), isEmpty);
    expect(ctrl.inAppNotice, contains('GitHub Plugin'));

    final plugin = ctrl.findPluginByKey('ghp-dir')!;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => buildMcpServersSection(context, ctrl, plugin),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('ghp_github'), findsOneWidget);
    expect(find.text('1 tools · CONNECTED'), findsOneWidget);
    expect(find.text('github'), findsNothing);
    expect(find.text('2 tools · CONNECTED'), findsNothing);
  });

  testWidgets('plugin detail MCP section ignores user server matching originalServerName', (tester) async {
    final ctrl = await _startedController(
      plugins: [
        {
          'id': 'ghp-dir',
          'name': 'ghp',
          'displayName': 'GitHub Plugin',
          'path': '/plugins/ghp-dir',
          'enabled': true,
          'mcpServers': [
            {
              'serverName': 'ghp_github',
              'originalServerName': 'github',
            },
          ],
        },
      ],
      mcpStates: [
        {
          'spec': {'serverName': 'github', 'disabled': false},
          'status': 'CONNECTED',
          'tools': [
            {'name': 'user_tool_1'},
          ],
        },
      ],
    );

    final plugin = ctrl.findPluginByKey('ghp-dir')!;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => buildMcpServersSection(context, ctrl, plugin),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('1 tools · CONNECTED'), findsNothing);
    expect(find.text('Enabled'), findsNothing);
  });

  test('findPluginForMcpServer honors explicit LS plugin source and ignores originalServerName-only entries', () async {
    final ctrl = await _startedController(
      plugins: [
        {
          'id': 'ghp-dir',
          'name': 'ghp',
          'displayName': 'GitHub Plugin',
          'path': '/plugins/ghp-dir',
          'enabled': true,
          'mcpServers': [
            {'originalServerName': 'github'},
            {'serverName': 'ghp_api', 'originalServerName': 'api'},
          ],
        },
        {
          'id': 'other-dir',
          'name': 'other',
          'displayName': 'Other Plugin',
          'path': '/plugins/other-dir',
          'enabled': true,
          'mcpServers': const [],
        },
      ],
      mcpStates: const [],
    );

    const userOriginal = McpServerItem(name: 'github', status: 'CONNECTED');
    const userPrefix = McpServerItem(name: 'ghp_custom', status: 'CONNECTED');
    const explicitOwner = McpServerItem(
      name: 'ghp_github',
      pluginName: 'ghp-dir',
      status: 'CONNECTED',
    );
    const mismatchedOwner = McpServerItem(
      name: 'ghp_api',
      pluginName: 'other-dir',
      status: 'CONNECTED',
    );

    expect(ctrl.findPluginForMcpServer(userOriginal), isNull);
    expect(ctrl.findPluginForMcpServer(userPrefix), isNull);
    expect(ctrl.findPluginForMcpServer(explicitOwner)?.id, 'ghp-dir');
    expect(ctrl.findPluginForMcpServer(mismatchedOwner)?.id, 'other-dir');
  });

  test('unqualified plugin serverName without LS plugin source leaves user server toggleable', () async {
    final ctrl = await _startedController(
      plugins: [
        {
          'id': 'ghp-dir',
          'name': 'ghp',
          'displayName': 'GitHub Plugin',
          'path': '/plugins/ghp-dir',
          'enabled': true,
          'mcpServers': [
            {'serverName': 'github', 'originalServerName': 'github'},
            {'serverName': 'slack', 'originalServerName': ''},
            {'serverName': 'other_foo', 'originalServerName': 'foo'},
            {'serverName': 'ghp_api', 'originalServerName': 'api'},
          ],
        },
      ],
      mcpStates: [
        {
          'spec': {'serverName': 'github', 'disabled': false},
          'status': 'CONNECTED',
        },
        {
          'spec': {'serverName': 'slack', 'disabled': false},
          'status': 'CONNECTED',
        },
        {
          'spec': {'serverName': 'other_foo', 'disabled': false},
          'status': 'CONNECTED',
        },
        {
          'spec': {'serverName': 'ghp_api', 'disabled': false},
          'status': 'CONNECTED',
        },
      ],
    );

    expect(ctrl.isPluginMcpServer('github'), isFalse);
    expect(ctrl.isPluginMcpServer('slack'), isFalse);
    expect(ctrl.isPluginMcpServer('other_foo'), isFalse);
    expect(ctrl.isPluginMcpServer('ghp_api'), isTrue);
    expect(ctrl.userMcpServers.map((s) => s.name), ['github', 'slack', 'other_foo']);
    expect(ctrl.pluginMcpServers.map((s) => s.name), ['ghp_api']);

    await ctrl.toggleMcpServer('github', false);
    expect(
      ctrl.calls.where((c) => c.$1 == 'ToggleMcpServer').single.$2,
      {'serverName': 'github', 'enable': false},
    );
  });
}
