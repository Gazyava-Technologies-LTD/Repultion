import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agy_client/core/cluster/models.dart';
import 'package:agy_client/core/memrova.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

typedef _FakeRouteHandler =
    ({int statusCode, Object payload}) Function(
      String method,
      Uri uri,
      Map<String, String> headers,
      Object? body,
    );

class _FakeHeaders implements HttpHeaders {
  final Map<String, String> map = {};
  @override
  ContentType? contentType;

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    map[name.toLowerCase()] = value.toString();
  }

  @override
  String? value(String name) => map[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this.method, this.uri, this.handler);

  @override
  final String method;
  @override
  final Uri uri;
  final _FakeRouteHandler handler;
  @override
  final _FakeHeaders headers = _FakeHeaders();
  @override
  bool followRedirects = true;
  final BytesBuilder _body = BytesBuilder();

  @override
  void add(List<int> data) => _body.add(data);

  @override
  Future<HttpClientResponse> close() async {
    final raw = utf8.decode(_body.takeBytes());
    final decoded = raw.trim().isEmpty ? null : jsonDecode(raw);
    final res = handler(method, uri, Map.of(headers.map), decoded);
    return _FakeResponse(res.statusCode, utf8.encode(jsonEncode(res.payload)));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeResponse(this.statusCode, this._bytes);

  @override
  final int statusCode;
  final List<int> _bytes;

  @override
  int get contentLength => _bytes.length;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream.value(_bytes).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this.handler);

  final _FakeRouteHandler handler;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _FakeRequest(method, url, handler);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('Memrova protocol helpers', () {
    test('normalizeMemrovaEndpoint allows HTTPS and loopback HTTP only', () {
      expect(
        normalizeMemrovaEndpoint('http://127.0.0.1:4190/'),
        'http://127.0.0.1:4190',
      );
      expect(
        normalizeMemrovaEndpoint('http://[::1]:4190'),
        'http://[::1]:4190',
      );
      expect(
        normalizeMemrovaEndpoint('https://memrova.example.com'),
        'https://memrova.example.com',
      );
      expect(
        () => normalizeMemrovaEndpoint('http://memrova.example.com'),
        throwsFormatException,
      );
      expect(
        () => normalizeMemrovaEndpoint('https://user:pass@memrova.example.com'),
        throwsFormatException,
      );
      expect(
        () => normalizeMemrovaEndpoint('https://memrova.example.com/v1'),
        throwsFormatException,
      );
    });

    test('redactMemrovaText scrubs tokens, keys, passwords, and null bytes', () {
      const raw =
          'Authorization: Bearer supersecret_token_123456\n'
          'key=AIzaSyA12345678901234567890123456\n'
          'password="MySecretPassword123"\u0000';
      final cleaned = redactMemrovaText(raw);
      expect(cleaned, isNot(contains('supersecret_token_123456')));
      expect(cleaned, isNot(contains('AIzaSyA12345678901234567890123456')));
      expect(cleaned, isNot(contains('MySecretPassword123')));
      expect(cleaned, isNot(contains('\u0000')));
      expect(cleaned, contains('[REDACTED]'));
    });

    test('ClientSettings round-trips Memrova fields with legacy defaults', () {
      final legacy = ClientSettings.fromJson(const {'themeMode': 'dark'});
      expect(legacy.memrovaEnabled, isFalse);
      expect(legacy.memrovaUrl, 'http://127.0.0.1:4190');
      expect(legacy.memrovaToken, isEmpty);
      expect(legacy.memrovaAutoSync, isTrue);
      expect(legacy.memrovaSwarmAutoHandoff, isTrue);

      final updated = legacy.copyWith(
        memrovaEnabled: true,
        memrovaUrl: 'https://memrova.example.com',
        memrovaToken: 'tok_1234567890123456789012345678901234567890',
        memrovaProjectId: 'repultion',
        memrovaProjectBindings: const {'file:///repo': 'repultion'},
      );
      final reloaded = ClientSettings.fromJson(updated.toJson());
      expect(reloaded.memrovaEnabled, isTrue);
      expect(reloaded.memrovaUrl, 'https://memrova.example.com');
      expect(reloaded.memrovaProjectId, 'repultion');
      expect(reloaded.memrovaProjectBindings['file:///repo'], 'repultion');
    });
  });

  group('MemrovaLocalRegistration', () {
    test(
      'registers and removes MCP server + SKILL.md while preserving other servers',
      () async {
        final home = await Directory.systemTemp.createTemp('memrova_reg_');
        addTearDown(() async {
          if (await home.exists()) await home.delete(recursive: true);
        });

        final mcpFile = File(
          p.join(home.path, '.gemini', 'antigravity', 'mcp_config.json'),
        );
        await mcpFile.parent.create(recursive: true);
        await mcpFile.writeAsString(
          jsonEncode({
            'mcpServers': {
              'existing': {
                'command': 'other-mcp',
                'args': ['serve'],
              },
            },
          }),
        );

        final reg = MemrovaLocalRegistration(homeDir: home.path);
        final before = await reg.inspect();
        expect(before.mcpRegistered, isFalse);
        expect(before.skillInstalled, isFalse);

        final after = await reg.register(
          cliPath: '/opt/memrova/apps/cli/dist/index.js',
          memrovaHomePath: '/var/memrova',
        );
        expect(after.mcpRegistered, isTrue);
        expect(after.skillInstalled, isTrue);

        final decoded =
            jsonDecode(await mcpFile.readAsString()) as Map<String, dynamic>;
        final servers = decoded['mcpServers'] as Map<String, dynamic>;
        expect(servers.containsKey('existing'), isTrue);
        expect(servers['memrova'], {
          'command': 'node',
          'args': [
            '/opt/memrova/apps/cli/dist/index.js',
            'mcp',
            '--home',
            '/var/memrova',
          ],
          'disabled': false,
        });
        expect(
          await File(after.skillPath).readAsString(),
          contains('name: memrova'),
        );

        final removed = await reg.remove();
        expect(removed.mcpRegistered, isFalse);
        expect(removed.skillInstalled, isFalse);
        final afterRemove =
            jsonDecode(await mcpFile.readAsString()) as Map<String, dynamic>;
        final remainingServers =
            afterRemove['mcpServers'] as Map<String, dynamic>;
        expect(remainingServers.containsKey('existing'), isTrue);
        expect(remainingServers.containsKey('memrova'), isFalse);
      },
    );

    test(
      'refuses to overwrite non-regular directory at mcp_config.json',
      () async {
        final home = await Directory.systemTemp.createTemp('memrova_nonreg_');
        addTearDown(() async {
          if (await home.exists()) await home.delete(recursive: true);
        });
        await Directory(
          p.join(home.path, '.gemini', 'antigravity', 'mcp_config.json'),
        ).create(recursive: true);

        final reg = MemrovaLocalRegistration(homeDir: home.path);
        await expectLater(
          () => reg.register(cliPath: '/opt/cli.js', memrovaHomePath: ''),
          throwsA(isA<FileSystemException>()),
        );
      },
    );
  });

  group('MemrovaController end-to-end against hermetic /v1 handler', () {
    test(
      'pairing, project binding, sync push/dedupe, context, handoff, search, and Swarm auto-handoff',
      () async {
        final pushedOps = <Map<String, dynamic>>[];
        final savedHandoffs = <Map<String, dynamic>>[];
        final savedMemories = <Map<String, dynamic>>[];
        final projects = <String>['atlas'];

        ({int statusCode, Object payload}) handleRequest(
          String method,
          Uri uri,
          Map<String, String> headers,
          Object? decodedBody,
        ) {
          if (uri.path == '/health') {
            return (statusCode: 200, payload: {'ok': true});
          }
          if (headers['x-memrova-protocol'] != '1') {
            return (
              statusCode: 400,
              payload: {
                'code': 'missing_protocol',
                'message': 'missing x-memrova-protocol',
                'request_id': 'req-1',
                'retryable': false,
              },
            );
          }
          if (uri.path == '/v1/pairings/claim') {
            return (
              statusCode: 200,
              payload: {
                'id': '11111111-2222-3333-4444-555555555555',
                'token': 'abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG',
              },
            );
          }
          if (headers['authorization'] !=
              'Bearer abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG') {
            return (
              statusCode: 401,
              payload: {
                'code': 'unauthorized',
                'message': 'invalid bearer token',
                'request_id': 'req-auth',
                'retryable': false,
              },
            );
          }

          switch ('$method ${uri.path}') {
            case 'GET /v1/capabilities':
              return (
                statusCode: 200,
                payload: {
                  'protocol': '1',
                  'fts5': true,
                  'vectorVersion': 'v1',
                  'features': ['sync', 'handoffs', 'context'],
                },
              );
            case 'GET /v1/projects':
              return (statusCode: 200, payload: projects);
            case 'POST /v1/projects':
              final id = (decodedBody as Map)['id'].toString();
              if (!projects.contains(id)) projects.add(id);
              return (statusCode: 200, payload: {'id': id});
            case 'POST /v1/bindings':
              return (
                statusCode: 200,
                payload: {
                  'project_id': (decodedBody as Map)['project_id'].toString(),
                },
              );
            case 'GET /v1/sync/pull':
              return (
                statusCode: 200,
                payload: {
                  'stream': uri.queryParameters['stream'] ?? 'global',
                  'epoch': 'ep1',
                  'cursor': 'cur1',
                  'barrier': 'bar1',
                  'events': const [],
                  'more': false,
                },
              );
            case 'POST /v1/sync/push':
              final ops = ((decodedBody as Map)['operations'] as List)
                  .cast<Map<String, dynamic>>();
              pushedOps.addAll(ops);
              return (
                statusCode: 200,
                payload: {
                  'stream': decodedBody['stream'],
                  'epoch': decodedBody['epoch'],
                  'results': [
                    for (var i = 0; i < ops.length; i++)
                      {
                        'op_id': ops[i]['op_id'],
                        'outcome': 'applied',
                        'revision': 1,
                        'server_seq': i + 1,
                      },
                  ],
                },
              );
            case 'POST /v1/context':
              return (
                statusCode: 200,
                payload: {
                  'context_id': '22222222-3333-4444-5555-666666666666',
                  'prepared_at': '2026-12-30T16:00:00Z',
                  'policy': 1,
                  'budget': 4000,
                  'counter': 'utf8-byte-upper-bound',
                  'estimated_tokens': 142,
                  'state': 'resume',
                  'warnings': ['Modified file missing in local tree: lib/foo.dart'],
                  'mode': 'hybrid',
                  'included': [
                    {
                      'entity_id': 'handoff_task_1',
                      'revision': 2,
                      'reason': 'active branch handoff',
                    },
                  ],
                  'skipped': const [],
                  'text': 'Resume decision: write JSONL line-by-line.',
                  'delivery': 'prepared',
                },
              );
            case 'GET /v1/handoffs':
              return (
                statusCode: 200,
                payload: [
                  for (var i = 0; i < savedHandoffs.length; i++)
                    {
                      'entity_id': savedHandoffs[i]['entity_id'],
                      'revision': i + 1,
                      'payload': savedHandoffs[i]['payload'],
                    },
                ],
              );
            case 'POST /v1/handoffs':
              savedHandoffs.add(decodedBody as Map<String, dynamic>);
              return (
                statusCode: 200,
                payload: {
                  'op_id': decodedBody['op_id'],
                  'outcome': 'applied',
                  'revision': savedHandoffs.length,
                  'server_seq': 10 + savedHandoffs.length,
                },
              );
            case 'POST /v1/memories':
              savedMemories.add(decodedBody as Map<String, dynamic>);
              return (
                statusCode: 200,
                payload: {
                  'op_id': decodedBody['op_id'],
                  'outcome': 'applied',
                  'revision': 1,
                  'server_seq': 20,
                },
              );
            case 'POST /v1/search':
              return (
                statusCode: 200,
                payload: {
                  'messages': [
                    {
                      'stream': 'project:repultion',
                      'id': 'a' * 64,
                      'conversation_id': 'b' * 64,
                      'seq': 0,
                      'redacted_text': 'Export JSONL decision',
                      'payload': '{}',
                    },
                  ],
                  'memories': {
                    'mode': 'hybrid',
                    'hits': [
                      {
                        'entity_id': 'mem_1',
                        'revision': 1,
                        'payload': {
                          'kind': 'decision',
                          'body': 'Use JSONL streaming export',
                          'status': 'user_stated',
                          'evidence': [
                            {'message_id': 'a' * 64},
                          ],
                        },
                        'score': 0.92,
                        'reasons': ['semantic match'],
                      },
                    ],
                  },
                },
              );
            default:
              return (
                statusCode: 404,
                payload: {
                  'code': 'not_found',
                  'message': uri.path,
                  'request_id': 'req-404',
                  'retryable': false,
                },
              );
          }
        }

        var currentSettings = const ClientSettings(
          activeWorkspaceUri: 'file:///d:/repo/repultion',
          memrovaUrl: 'http://127.0.0.1:4190',
        );
        final steps = [
          ChatStep(
            index: 0,
            kind: ChatStepKind.userInput,
            rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
            status: 'CORTEX_STEP_STATUS_DONE',
            title: 'User',
            text: 'Ship Memrova integration with Bearer secret_token_123456',
          ),
          ChatStep(
            index: 1,
            kind: ChatStepKind.plannerResponse,
            rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            status: 'CORTEX_STEP_STATUS_DONE',
            title: 'Assistant',
            text: 'Implemented /v1 client and UI.',
          ),
        ];

        final ctrl = MemrovaController(
          readSettings: () => currentSettings,
          updateSettings: (next) => currentSettings = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => 'cid-42',
          readActiveSteps: () => steps,
          readActiveConversationTitle: () => 'Memrova task',
          readActiveModelLabel: () => 'Gemini Pro',
          httpClientFactory: () => _FakeHttpClient(handleRequest),
          gitRunner: (args) async {
            if (args.contains('--abbrev-ref')) {
              return (exitCode: 0, stdout: 'feat/memrova\n', stderr: '');
            }
            if (args.contains('HEAD')) {
              return (exitCode: 0, stdout: 'abcdef1234567\n', stderr: '');
            }
            if (args.contains('remote.origin.url')) {
              return (
                exitCode: 0,
                stdout:
                    'https://github.com/Gazyava-Technologies-LTD/Repultion\n',
                stderr: '',
              );
            }
            return (
              exitCode: 0,
              stdout: ' M lib/core/memrova.dart\n',
              stderr: '',
            );
          },
        );
        addTearDown(ctrl.dispose);

        // 1. Pairing claims token and fetches capabilities/projects.
        final paired = await ctrl.claimPairingCode(
          '0123456789abcdef.abcdefghijklmnopqrstuvwxyz012345',
          deviceName: 'Repultion Dev',
        );
        expect(paired, isTrue, reason: ctrl.lastError);
        expect(ctrl.isConfigured, isTrue);
        expect(ctrl.capabilities?.supportsHybrid, isTrue);
        expect(ctrl.projects, contains('atlas'));

        // 2. Bind current workspace creates & binds project:repultion.
        final bound = await ctrl.bindCurrentWorkspace('repultion');
        expect(bound, isTrue, reason: ctrl.lastError);
        expect(ctrl.activeStream, 'project:repultion');
        expect(
          currentSettings.memrovaProjectBindings['file:///d:/repo/repultion'],
          'repultion',
        );

        // 3. Sync pushes redacted messages once and deduplicates repeat calls.
        final syncedIds = await ctrl.syncConversationSteps(
          cascadeId: 'cid-42',
          steps: steps,
          title: 'Memrova task',
        );
        expect(syncedIds, hasLength(2));
        expect(pushedOps, hasLength(2));
        final firstMsg = pushedOps.first['payload'] as Map<String, dynamic>;
        expect(firstMsg['source'], 'antigravity');
        expect(
          firstMsg['redacted_text'],
          isNot(contains('secret_token_123456')),
        );

        await ctrl.syncConversationSteps(cascadeId: 'cid-42', steps: steps);
        expect(pushedOps, hasLength(2));

        // 4. Save handoff + save memory note + inspect context & search.
        final handoffOk = await ctrl.saveHandoff(
          goal: 'Finish Memrova integration',
          nextStep: 'Run full CI test suite',
          done: const ['Added HTTP client'],
          pending: const ['Check macOS clippy'],
        );
        expect(handoffOk, isTrue, reason: ctrl.lastError);
        expect(savedHandoffs, hasLength(1));
        expect(
          (savedHandoffs.first['payload'] as Map)['dirty_paths'],
          contains('lib/core/memrova.dart'),
        );

        final memOk = await ctrl.saveMemoryNote(
          kind: 'decision',
          body: 'Store Memrova project bindings per workspace URI.',
        );
        expect(memOk, isTrue, reason: ctrl.lastError);
        expect(savedMemories, hasLength(1));

        await ctrl.refreshInspector();
        expect(ctrl.contextPacket?.state, 'resume');
        expect(ctrl.contextPacket?.warnings, hasLength(1));
        expect(ctrl.handoffs, hasLength(1));

        await ctrl.searchMemory('JSONL');
        expect(ctrl.searchResult?.mode, 'hybrid');
        expect(ctrl.searchResult?.memories, hasLength(1));

        // 5. Swarm auto-handoff records completed & failed slices.
        await ctrl.recordSwarmHandoff(
          prompt: 'Refactor cluster and verify UI',
          outcome: HarnessRunOutcome.partial,
          slices: const [
            HarnessSlice(
              profileId: 'default',
              accountLabel: 'Lead',
              rosterName: 'node-1',
              title: 'Cluster',
              prompt: 'Fix cluster',
              status: HarnessNodeRunStatus.completed,
            ),
            HarnessSlice(
              profileId: 'acc_2',
              accountLabel: 'Peer 2',
              rosterName: 'node-2',
              title: 'UI',
              prompt: 'Fix UI',
              status: HarnessNodeRunStatus.failed,
              error: 'timeout',
            ),
          ],
          boardMessages: const [],
          synthesizedOutput: 'Partial Swarm summary.',
        );
        expect(savedHandoffs, hasLength(2));
        final swarmPayload =
            savedHandoffs.last['payload'] as Map<String, dynamic>;
        expect(swarmPayload['lifecycle'], 'in_progress');
        expect(swarmPayload['done'], ['@node-1: Cluster']);
        expect(swarmPayload['failed_attempts'], ['@node-2: UI (timeout)']);
      },
    );
  });
}
